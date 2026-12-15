// Синхронизация в фоне (docs/10, пп. 3.1, 3.3, 4.5, В2; этап E9).
//
// iOS: фоновая задача BGAppRefreshTask. Приложение просит запустить ее не раньше времени
// из BackgroundSyncPlan (через 30 минут или через 2 минуты после ближайшего клиринга),
// а запускает ее iOS, когда сочтет нужным. Журнал и Keychain доступны только при
// разблокированном телефоне (В2): на заблокированном задача сразу завершается и только
// просит следующий запуск.
// macOS: BGTaskScheduler нет. Пока приложение запущено, в том числе со свернутым окном,
// NSBackgroundActivityScheduler синхронизирует раз в 30 минут, а отчет о клиринге
// забирает таймер AppSyncController.
import Foundation
import ClientNetwork
#if os(iOS)
import BackgroundTasks
import UIKit
import os
#endif

@MainActor
enum BackgroundSync {
    /// Совпадает с BGTaskSchedulerPermittedIdentifiers в Info.plist.
    nonisolated static let identifier = (Bundle.main.bundleIdentifier ?? "ru.diplom.OfflineClearing") + ".sync"

    private static var lastSuccessAt: Date? {
        AppJournal.lastSyncAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    private static var nextClearingAt: Int64? { AppJournal.syncState.load().nextClearingAt }

    #if os(iOS)
    /// Запись в консоль Xcode: по ней проверяется фоновая задача (README, этап E9).
    private static let log = Logger(subsystem: "ru.diplom.OfflineClearing", category: "background")

    /// Попросить iOS о следующем запуске. Вызывается при уходе приложения в фон и в конце
    /// фоновой задачи; новая просьба заменяет прежнюю.
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = BackgroundSyncPlan.next(now: Date(), nextClearingAt: nextClearingAt,
                                                            lastSuccessAt: lastSuccessAt).date
        // Ошибка на симуляторе (фоновых задач там нет) и при выключенном «Обновлении контента»:
        // синхронизация останется на поводах переднего плана.
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Фоновый запуск. iOS дает около 30 секунд; если время выйдет, SwiftUI отменит задачу,
    /// а неподтвержденные записи уйдут при следующей синхронизации.
    static func run() async {
        defer { schedule() }
        // Телефон заблокирован: журнал и ключи недоступны, не трогаем их (В2).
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

    /// Раз в 30 минут, пока приложение запущено. Когда именно, в пределах допуска
    /// решает система (с учетом питания и нагрузки).
    static func startPeriodic() {
        guard scheduler == nil else { return }
        let scheduler = NSBackgroundActivityScheduler(identifier: identifier)
        scheduler.repeats = true
        scheduler.interval = BackgroundSyncPlan.interval
        scheduler.tolerance = 5 * 60
        scheduler.qualityOfService = .utility
        // Обработчик вызывается не на главном потоке: синхронизация переходит на него сама.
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
