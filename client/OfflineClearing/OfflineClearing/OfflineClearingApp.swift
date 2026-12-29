import SwiftUI

/// Приложение участника автономных взаиморасчетов для iOS и macOS.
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
                // Запуск и возврат на передний план служат поводом для синхронизации.
                .onChange(of: scenePhase, initial: true) { _, phase in
                    // От этого зависит, показывать уведомление баннером или через систему.
                    AppNotifications.shared.appActive = phase == .active
                    if phase == .active { AppSyncController.shared.sceneBecameActive() }
                    #if os(iOS)
                    // Просим iOS о синхронизации в фоне.
                    if phase == .background { BackgroundSync.schedule() }
                    #endif
                }
        }
        #if os(iOS)
        // SwiftUI регистрирует фоновую задачу при запуске приложения.
        .backgroundTask(.appRefresh(BackgroundSync.identifier)) {
            await BackgroundSync.run()
        }
        #endif
        #if os(macOS)
        .defaultSize(width: 1240, height: 820)
        // Без строки заголовка кнопки окна лежат над боковой панелью.
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        // Синхронизация по ⌘R из любого раздела.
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
