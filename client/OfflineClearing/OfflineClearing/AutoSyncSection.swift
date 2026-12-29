import SwiftUI
import ClientCrypto
import ClientNetwork

/// Выбор ключа, которым подписываются запросы синхронизации.
enum AppSync {
    /// Возвращает ключ синхронизации, а если его нет, ключ платежей.
    ///
    /// Ключ платежей требует подтверждения Face ID или Touch ID на каждый запрос.
    static func requestKey(for profile: ParticipantProfile) throws -> RequestKey? {
        if let key = try loadSyncKey(for: profile, syncKeys: AppKeys.syncManager) {
            return .sync(key)
        }
        return try AppKeys.manager.load().map { .payment($0) }
    }

    /// Привязан ли ключ синхронизации к участнику и есть ли он на устройстве.
    static func enabled(for profile: ParticipantProfile) -> Bool {
        (try? loadSyncKey(for: profile, syncKeys: AppKeys.syncManager)) != nil
    }

    /// Удаляет ключ синхронизации из профиля, если узел его не знает.
    ///
    /// После этого главный экран снова предложит включить автосинхронизацию.
    /// Возвращает обновленный профиль.
    static func forgetSyncKey() -> ParticipantProfile? {
        guard var profile = AppProfile.load() else { return nil }
        profile.syncPublicKey = nil
        try? AppProfile.store.save(profile)
        return profile
    }
}

/// Предложение включить автосинхронизацию на главном экране.
///
/// Показывается, если у участника нет ключа синхронизации. Приложение создает ключ
/// и привязывает его на узле, подписывая запрос ключом платежей. При новой регистрации
/// оба ключа создаются сразу, и предложение не появляется.
struct AutoSyncSection: View {
    let profile: ParticipantProfile
    /// Вызывается с обновленным профилем после привязки ключа.
    var onEnabled: (ParticipantProfile) -> Void

    @State private var busy = false
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                AppIcon(icon: .sync, size: 23).foregroundStyle(Theme.primary)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Автосинхронизация выключена")
                        .font(Theme.bodyBold).tracking(-0.35).foregroundStyle(Theme.text)
                    Text("Подтвердите один раз с Face ID или Touch ID, и платежи будут отправляться сами. "
                         + "Потратить деньги без вашего подтверждения по-прежнему нельзя.")
                        .font(Theme.caption).tracking(-0.29).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button(action: enable) {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Включить автосинхронизацию")
                }
            }
            .buttonStyle(.action(.softAccent))
            .disabled(busy)
            if !error.isEmpty {
                Text(error).font(Theme.caption).foregroundStyle(Theme.error)
            }
        }
        .padding(18)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 19))
    }

    private func enable() {
        busy = true
        error = ""
        Task {
            do {
                guard let paymentKey = try AppKeys.manager.load() else {
                    error = "Ключ устройства не найден"
                    busy = false
                    return
                }
                let updated = try await enableSyncKey(client: NodeClient(baseURL: profile.nodeURL),
                                                      profiles: AppProfile.store, paymentKey: paymentKey,
                                                      syncKeys: AppKeys.syncManager)
                onEnabled(updated)
                AppNotifications.shared.profileReady(updated)
                // Сразу отправляем журнал новым ключом.
                await AppSyncController.shared.automatic(.foreground)
            } catch {
                self.error = AppErrors.text(error)
            }
            busy = false
        }
    }
}
