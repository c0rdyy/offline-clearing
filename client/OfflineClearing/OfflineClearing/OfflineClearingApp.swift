// Клиент программного комплекса автономных взаиморасчетов и клиринга (docs/05_Клиент.md).
// Одно приложение SwiftUI для iOS 17+ и macOS 14+.
import SwiftUI

@main
struct OfflineClearingApp: App {
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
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
        // Окно из макета 1240×820 (кадры «06 macOS»); меньше 900×640 не сжимается.
        .defaultSize(width: 1240, height: 820)
        // Без строки заголовка: кнопки окна лежат над боковой панелью, как в макете.
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        // ⌘R — синхронизировать из любого раздела (меню «Файл»).
        .commands {
            CommandGroup(after: .newItem) {
                Button("Синхронизировать") {
                    Task { await AppSyncController.shared.manual() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        #endif
    }
}
