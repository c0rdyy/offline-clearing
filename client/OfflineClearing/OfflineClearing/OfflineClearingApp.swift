// Клиент программного комплекса автономных взаиморасчетов и клиринга (docs/05_Клиент.md).
// Одно приложение SwiftUI для iOS 17+ и macOS 14+.
import SwiftUI

@main
struct OfflineClearingApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        #if os(macOS)
        .defaultSize(width: 480, height: 640)
        #endif
    }
}
