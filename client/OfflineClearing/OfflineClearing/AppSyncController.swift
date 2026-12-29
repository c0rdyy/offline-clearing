import Foundation
import Network
import Observation
import ClientJournal
import ClientNetwork

/// Причина, по которой синхронизация не началась.
enum AppSyncError: UserFacingError {
    case notRegistered
    case keyMissing
    case autoSyncOff

    var userMessage: String {
        switch self {
        case .notRegistered: return "Устройство не зарегистрировано"
        case .keyMissing: return "Ключ устройства не найден"
        case .autoSyncOff:
            return "Автосинхронизация выключена. Включите её на главном экране"
        }
    }
}

/// Автоматическая синхронизация, пока приложение открыто.
///
/// Синхронизация запускается при открытии приложения и возврате в него, при появлении сети,
/// после оплаты или приема платежа и вскоре после клиринга по расписанию. Решение, пора ли
/// обращаться к узлу, принимает `AutoSync`. Работой в фоне занимается `BackgroundSync`.
///
/// Автоматические запуски используют только ключ синхронизации, поэтому никогда
/// не вызывают запрос Face ID. Без этого ключа синхронизацию запускает пользователь.
@MainActor
@Observable
final class AppSyncController {
    static let shared = AppSyncController()

    /// Состояние синхронизации для главного экрана.
    private(set) var state = AutoSync.State()
    /// Результат последней успешной синхронизации.
    private(set) var lastOutcome: SyncOutcome?

    @ObservationIgnored private var auto: AutoSync?
    @ObservationIgnored private var participantId: UUID?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var clearingTask: Task<Void, Never>?
    @ObservationIgnored private var clearingWakeupAt: Int64?
    @ObservationIgnored private var monitor: NWPathMonitor?
    /// Есть ли сеть. Значения нет, пока система не сообщила состояние.
    private(set) var networkAvailable: Bool?
    @ObservationIgnored private var launched = false
    /// Пользователь запросил синхронизацию сам, поэтому запрос можно подписать ключом платежей.
    ///
    /// Сбрасывается в начале синхронизации, которая использовала этот признак: ручной запуск
    /// может дожидаться окончания автоматического.
    @ObservationIgnored private var manualRequested = false

    private init() {}

    /// Состояние связи с узлом.
    enum Connection { case online, noNetwork, nodeUnreachable }

    /// Отсутствие сети видно сразу, а недоступность узла только после неудачной синхронизации.
    var connection: Connection {
        if networkAvailable == false { return .noNetwork }
        if state.offline { return .nodeUnreachable }
        return .online
    }

    // MARK: Поводы

    /// Начинает следить за состоянием сети.
    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.pathChanged(available) }
        }
        monitor.start(queue: DispatchQueue(label: "ru.diplom.OfflineClearing.network"))
        self.monitor = monitor
        scheduleClearingWakeup()
        #if os(macOS)
        BackgroundSync.startPeriodic()
        #endif
    }

    /// Обрабатывает запуск приложения или возврат на передний план.
    func sceneBecameActive() {
        let trigger: SyncTrigger = launched ? .foreground : .launch
        if !launched, let profile = AppProfile.load(), AppSync.enabled(for: profile) {
            // Участник мог зарегистрироваться в версии приложения без уведомлений.
            AppNotifications.shared.profileReady(profile)
        }
        launched = true
        Task { await automatic(trigger) }
    }

    /// Сообщает, что в журнале могла появиться новая запись.
    func entriesChanged() {
        Task { await automatic(.newEntry) }
    }

    private func pathChanged(_ available: Bool) {
        let before = networkAvailable
        networkAvailable = available
        // Первое сообщение монитора лишь описывает текущее состояние сети. Запуск приложения
        // обрабатывается отдельно.
        if available, before == false {
            Task { await automatic(.network) }
        }
    }

    /// Синхронизируется без участия пользователя, если на устройстве есть ключ синхронизации.
    @discardableResult
    func automatic(_ trigger: SyncTrigger) async -> AutoSyncResult? {
        guard let profile = AppProfile.load(), AppSync.enabled(for: profile) else { return nil }
        return await autoSync(for: profile).trigger(trigger)
    }

    /// Синхронизируется по запросу пользователя.
    ///
    /// Если ключа синхронизации нет, запрос подписывает ключ платежей с подтверждением Face ID.
    @discardableResult
    func manual() async -> AutoSyncResult? {
        guard let profile = AppProfile.load() else { return nil }
        let auto = autoSync(for: profile)
        manualRequested = true
        let result = await auto.trigger(.manual)
        if case .queued = result {} else { manualRequested = false }
        return result
    }

    /// Строка состояния. До первой синхронизации показывает время из прошлого запуска.
    func statusText(now: Date) -> String {
        var shown = state
        if shown.lastSuccessAt == nil {
            shown.lastSuccessAt = AppJournal.lastSyncAt.map(TimeInterval.init)
        }
        return shown.statusText(now: now)
    }

    // MARK: Синхронизация

    private func autoSync(for profile: ParticipantProfile) -> AutoSync {
        if let auto, participantId == profile.participantId { return auto }
        // После сброса регистрации участник новый, состояние прежнего ему не подходит.
        retryTask?.cancel()
        let created = AutoSync(lastSuccessAt: AppJournal.lastSyncAt.map(TimeInterval.init),
                               sync: { [weak self] in
                                   guard let self else { throw CancellationError() }
                                   do {
                                       return try await self.runSync()
                                   } catch {
                                       AppErrors.record(error)
                                       throw error
                                   }
                               },
                               hasUnsyncedEntries: {
                                   // Если журнал не открылся, считаем,
                                   // что неотправленные записи есть.
                                   ((try? AppJournal.journal().unsyncedCount()) ?? 1) > 0
                               },
                               scheduleRetry: { [weak self] delay in self?.scheduleRetry(delay) })
        created.onStateChange = { [weak self] in self?.state = $0 }
        created.onAttention = { [weak self] message in
            // AutoSync сообщает об одной и той же ошибке только один раз.
            let suspended = self?.lastOutcome?.suspendedMessage == message
            AppNotifications.shared.deliver(suspended ? Notices.suspended(message: message)
                                                      : Notices.attention(message: message))
        }
        auto = created
        participantId = profile.participantId
        state = created.state
        return created
    }

    private func runSync() async throws -> SyncOutcome {
        guard let profile = AppProfile.load() else { throw AppSyncError.notRegistered }
        let allowPaymentKey = manualRequested
        manualRequested = false
        guard let key = try AppSync.requestKey(for: profile) else { throw AppSyncError.keyMissing }
        // Автоматическая синхронизация не должна вызывать запрос Face ID.
        guard key.kind == .sync || allowPaymentKey else { throw AppSyncError.autoSyncOff }
        let synchronizer = Synchronizer(transport: NodeClient(baseURL: profile.nodeURL),
                                        journal: try AppJournal.journal(), profiles: AppProfile.store,
                                        state: AppJournal.syncState)
        let outcome: SyncOutcome
        do {
            outcome = try await synchronizer.run(profile: profile, key: key, now: AppJournal.now)
        } catch let failure as NodeClientError where key.kind == .sync && failure.code == "sync_key_not_set" {
            // Узел не знает этого ключа, например после восстановления базы из копии. Забываем
            // ключ, чтобы главный экран снова предложил включить автосинхронизацию.
            _ = AppSync.forgetSyncKey()
            AppJournal.notifyChanged()
            guard allowPaymentKey, let paymentKey = try AppKeys.manager.load() else {
                throw AppSyncError.autoSyncOff
            }
            outcome = try await synchronizer.run(profile: profile, key: .payment(paymentKey), now: AppJournal.now)
        }
        lastOutcome = outcome
        AppJournal.notifyChanged()
        scheduleClearingWakeup()
        if let notice = Notices.cleared(outcome.clearedRecords) {
            AppNotifications.shared.deliver(notice)
        }
        if let certificate = outcome.certificate {
            AppNotifications.shared.scheduleCertificateWarning(certificate)
        }
        return outcome
    }

    /// Назначает синхронизацию вскоре после ближайшего клиринга, чтобы сразу получить отчет.
    ///
    /// На iOS в фоне таймер останавливается вместе с приложением, и отчет забирает фоновая задача.
    private func scheduleClearingWakeup() {
        let clearingAt = AppJournal.syncState.load().nextClearingAt
        guard clearingAt != clearingWakeupAt || clearingTask == nil else { return }
        clearingTask?.cancel()
        clearingTask = nil
        clearingWakeupAt = clearingAt
        guard let delay = BackgroundSyncPlan.delayUntilClearing(now: Date(), nextClearingAt: clearingAt) else {
            return
        }
        clearingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.clearingTask = nil
            await self?.automatic(.afterClearing)
        }
    }

    private func scheduleRetry(_ delay: TimeInterval) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 1) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.automatic(.retry)
        }
    }
}
