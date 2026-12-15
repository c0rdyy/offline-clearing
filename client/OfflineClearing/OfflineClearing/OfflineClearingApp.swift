// Клиент программного комплекса автономных взаиморасчетов и клиринга (docs/05_Клиент.md).
// Одно приложение SwiftUI для iOS 17+ и macOS 14+.
import SwiftUI

@main
struct OfflineClearingApp: App {
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .task {
                    AppNotifications.shared.start()
                    AppSyncController.shared.start()
                }
                // Запуск и возврат на передний план — поводы автосинхронизации (этап E8).
                .onChange(of: scenePhase, initial: true) { _, phase in
                    // На экране — уведомление об исполнении баннером в приложении (этап E10).
                    AppNotifications.shared.appActive = phase == .active
                    if phase == .active { AppSyncController.shared.sceneBecameActive() }
                    #if os(iOS)
                    // Ушли в фон: попросить iOS о фоновой синхронизации (этап E9).
                    if phase == .background { BackgroundSync.schedule() }
                    #endif
                }
        }
        #if os(iOS)
        // Фоновая задача BGAppRefreshTask (этап E9); SwiftUI регистрирует ее при запуске.
        .backgroundTask(.appRefresh(BackgroundSync.identifier)) {
            await BackgroundSync.run()
        }
        #endif
        #if os(macOS)
        .defaultSize(width: 480, height: 640)
        #endif
    }
}
