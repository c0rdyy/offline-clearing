// Автосинхронизация на переднем плане (docs/10, пп. 3.1, 3.2, В7; этап E8).
//
// Поводы: запуск и возврат в приложение (scenePhase), появление сети (NWPathMonitor),
// закрытие экранов оплаты и приема. Решает, синхронизироваться ли, общий объект
// AutoSync (этап E7). Автоматические поводы работают только с ключом синхронизации:
// без него приложение не просит Face ID само, синхронизация остается ручной.
// Ручная синхронизация (В7) — потянуть вниз журнал и экран «Синхронизация» в профиле.
// Пока приложение запущено, таймер забирает отчет через 2 минуты после клиринга по
// расписанию; фоновые запуски — в BackgroundSync (этап E9). Уведомления об исполнении,
// приостановке и ошибках — в AppNotifications (этап E10).
import Foundation
import Network
import Observation
import ClientJournal
import ClientNetwork

enum AppSyncError: Error, CustomStringConvertible {
    case notRegistered
    case keyMissing
    case autoSyncOff

    var description: String {
        switch self {
        case .notRegistered: return "Устройство не зарегистрировано"
        case .keyMissing: return "Ключ устройства не найден"
        case .autoSyncOff:
            return "Автосинхронизация выключена: узел не знает ключа синхронизации. Включите ее на главном экране"
        }
    }
}

@MainActor
@Observable
final class AppSyncController {
    static let shared = AppSyncController()

    /// Состояние для строки на главном экране и баннера.
    private(set) var state = AutoSync.State()
    /// Результат последней успешной синхронизации (экран «Синхронизация»).
    private(set) var lastOutcome: SyncOutcome?

    @ObservationIgnored private var auto: AutoSync?
    @ObservationIgnored private var participantId: UUID?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var clearingTask: Task<Void, Never>?
    @ObservationIgnored private var clearingWakeupAt: Int64?
    @ObservationIgnored private var monitor: NWPathMonitor?
    /// Есть ли сеть по NWPathMonitor; nil — монитор еще не ответил.
    private(set) var networkAvailable: Bool?
    @ObservationIgnored private var launched = false
    /// Запрошена ручная синхронизация: без ключа синхронизации можно подписать ключом платежей.
    /// Сбрасывается в начале синхронизации, которая его использовала (ручной повод мог
    /// дождаться окончания уже идущей автоматической).
    @ObservationIgnored private var manualRequested = false

    private init() {}

    /// Связь для подписи на главном экране.
    enum Connection { case online, noNetwork, nodeUnreachable }

    /// Сети нет — «Без сети» сразу, по монитору. Сеть есть, но последняя попытка
    /// синхронизации не дошла до узла — «Узел недоступен».
    var connection: Connection {
        if networkAvailable == false { return .noNetwork }
        if state.offline { return .nodeUnreachable }
        return .online
    }

    // MARK: Поводы

    /// Следить за сетью, пока приложение запущено (в фоне iOS приложение приостанавливает).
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

    /// Окно стало активным: первый раз — запуск, дальше — возврат на передний план.
    func sceneBecameActive() {
        let trigger: SyncTrigger = launched ? .foreground : .launch
        if !launched, let profile = AppProfile.load(), AppSync.enabled(for: profile) {
            // Зарегистрированы до этапа E10: разрешение на уведомления спросить при первом запуске.
            AppNotifications.shared.profileReady(profile)
        }
        launched = true
        Task { await automatic(trigger) }
    }

    /// Закрыт экран оплаты или приема: в журнале могла появиться запись.
    func entriesChanged() {
        Task { await automatic(.newEntry) }
    }

    private func pathChanged(_ available: Bool) {
        let before = networkAvailable
        networkAvailable = available
        // Первое сообщение монитора при запуске — не появление сети: запуск обрабатывает scenePhase.
        if available, before == false {
            Task { await automatic(.network) }
        }
    }

    /// Автоматический повод: только если ключ синхронизации привязан и есть на устройстве.
    @discardableResult
    func automatic(_ trigger: SyncTrigger) async -> AutoSyncResult? {
        guard let profile = AppProfile.load(), AppSync.enabled(for: profile) else { return nil }
        return await autoSync(for: profile).trigger(trigger)
    }

    /// Ручная синхронизация: ключом синхронизации, а без него ключом платежей с Face ID.
    @discardableResult
    func manual() async -> AutoSyncResult? {
        guard let profile = AppProfile.load() else { return nil }
        let auto = autoSync(for: profile)
        manualRequested = true
        let result = await auto.trigger(.manual)
        if case .queued = result {} else { manualRequested = false }
        return result
    }

    /// Строка состояния; до первой синхронизации в этом запуске — время из прошлых запусков.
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
        // Новый участник (после сброса и регистрации): состояние прежнего не переносится.
        retryTask?.cancel()
        let created = AutoSync(lastSuccessAt: AppJournal.lastSyncAt.map(TimeInterval.init),
                               sync: { [weak self] in
                                   guard let self else { throw CancellationError() }
                                   return try await self.runSync()
                               },
                               hasUnsyncedEntries: {
                                   // Журнал не открылся — считаем, что записи есть: пропускать нельзя.
                                   ((try? AppJournal.journal().unsyncedCount()) ?? 1) > 0
                               },
                               scheduleRetry: { [weak self] delay in self?.scheduleRetry(delay) })
        created.onStateChange = { [weak self] in self?.state = $0 }
        created.onAttention = { [weak self] message in
            // Одно уведомление на ошибку: AutoSync не повторяет его, пока ошибка та же.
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
        // Автоматическая синхронизация никогда не просит Face ID.
        guard key.kind == .sync || allowPaymentKey else { throw AppSyncError.autoSyncOff }
        let synchronizer = Synchronizer(transport: NodeClient(baseURL: profile.nodeURL),
                                        journal: try AppJournal.journal(), profiles: AppProfile.store,
                                        state: AppJournal.syncState)
        let outcome: SyncOutcome
        do {
            outcome = try await synchronizer.run(profile: profile, key: key, now: AppJournal.now)
        } catch let failure as NodeClientError where key.kind == .sync && failure.code == "sync_key_not_set" {
            // Узел не знает ключа синхронизации (например, база узла восстановлена из копии):
            // забыть его, чтобы главный экран снова предложил включение.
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

    /// Пока приложение запущено: забрать отчет через 2 минуты после ближайшего клиринга
    /// по расписанию (docs/10, п. 4.5). На iOS в фоне таймер стоит вместе с приложением,
    /// там работает фоновая задача.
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
