import Foundation
import ClientNetwork
#if os(iOS)
import BackgroundTasks
import UIKit
import os
#endif

/// Синхронизация, когда приложение свернуто.
///
/// На iOS это фоновая задача `BGAppRefreshTask`. Приложение указывает самое раннее время
/// запуска, а точный момент выбирает система. На заблокированном iPhone журнал и ключи
/// недоступны, поэтому задача завершается и назначает следующий запуск.
///
/// На macOS таких задач нет. Пока приложение запущено, синхронизацию раз в 30 минут
/// выполняет `NSBackgroundActivityScheduler`.
@MainActor
enum BackgroundSync {
    /// Идентификатор задачи. Должен совпадать со значением в Info.plist.
    nonisolated static let identifier = (Bundle.main.bundleIdentifier ?? "ru.diplom.OfflineClearing") + ".sync"

    private static var lastSuccessAt: Date? {
        AppJournal.lastSyncAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    private static var nextClearingAt: Int64? { AppJournal.syncState.load().nextClearingAt }

    #if os(iOS)
    /// Журнал событий: по нему видно, запускалась ли фоновая задача.
    private static let log = Logger(subsystem: "ru.diplom.OfflineClearing", category: "background")

    /// Просит iOS о следующем запуске. Новая просьба заменяет прежнюю.
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = BackgroundSyncPlan.next(now: Date(), nextClearingAt: nextClearingAt,
                                                            lastSuccessAt: lastSuccessAt).date
        // Ошибка возможна в симуляторе и при выключенном обновлении контента в настройках iOS.
        // Тогда приложение синхронизируется, только пока открыто.
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Выполняет синхронизацию в фоне.
    ///
    /// iOS дает около 30 секунд. Если времени не хватит, задача отменяется, а неотправленные
    /// записи уйдут при следующей синхронизации.
    static func run() async {
        defer { schedule() }
        // Телефон заблокирован: журнал и ключи прочитать нельзя.
        guard UIApplication.shared.isProtectedDataAvailable else {
            log.notice("Фоновая синхронизация: телефон заблокирован, задача завершена")
            return
        }
        let trigger = BackgroundSyncPlan.trigger(now: Date(), nextClearingAt: nextClearingAt,
                                                 lastSuccessAt: lastSuccessAt)
        let result = await AppSyncController.shared.automatic(trigger)
        let summary: String
        switch result {
        case let .synced(outcome)?: summary = "узел принял журнал, отправлено записей \(outcome.sentEntries)"
        case nil: summary = "автосинхронизация не включена"
        case let other?: summary = String(describing: other)
        }
        log.notice("Фоновая синхронизация (\(String(describing: trigger), privacy: .public)): \(summary, privacy: .public)")
    }
    #endif

    #if os(macOS)
    private static var scheduler: NSBackgroundActivityScheduler?

    /// Запускает синхронизацию раз в 30 минут. Точный момент выбирает система с учетом нагрузки.
    static func startPeriodic() {
        guard scheduler == nil else { return }
        let scheduler = NSBackgroundActivityScheduler(identifier: identifier)
        scheduler.repeats = true
        scheduler.interval = BackgroundSyncPlan.interval
        scheduler.tolerance = 5 * 60
        scheduler.qualityOfService = .utility
        // Обработчик вызывается не на главном потоке, а синхронизация работает на главном.
        scheduler.schedule { @Sendable completion in
            Task { @MainActor in
                await AppSyncController.shared.automatic(.background)
                completion(.finished)
            }
        }
        self.scheduler = scheduler
    }
    #endif
}
