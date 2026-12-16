// Предложение «Включить автосинхронизацию» на главном экране (docs/10, п. 2.4; этап E6).
// Показывается участникам, у которых нет ключа синхронизации: зарегистрированным до
// обновления приложения или потерявшим ключ. Включение — один запрос Face ID или Touch ID:
// приложение создает ключ синхронизации и привязывает его на узле подписью ключом платежей.
// Регистрация по новому коду создает оба ключа сразу, и раздел не появляется.
import SwiftUI
import ClientCrypto
import ClientNetwork

enum AppSync {
    /// Ключ для /sync: ключ синхронизации, если он привязан и есть на устройстве,
    /// иначе ключ платежей (Face ID на каждый пакет, как в MVP).
    static func requestKey(for profile: ParticipantProfile) throws -> RequestKey? {
        if let key = try loadSyncKey(for: profile, syncKeys: AppKeys.syncManager) {
            return .sync(key)
        }
        return try AppKeys.manager.load().map { .payment($0) }
    }

    /// Ключ синхронизации готов: привязан на узле (по профилю) и лежит на устройстве.
    static func enabled(for profile: ParticipantProfile) -> Bool {
        (try? loadSyncKey(for: profile, syncKeys: AppKeys.syncManager)) != nil
    }

    /// Узел не знает ключа синхронизации (sync_key_not_set): забыть его в профиле,
    /// чтобы главный экран снова предложил включение. Возвращает обновленный профиль.
    static func forgetSyncKey() -> ParticipantProfile? {
        guard var profile = AppProfile.load() else { return nil }
        profile.syncPublicKey = nil
        try? AppProfile.store.save(profile)
        return profile
    }
}

struct AutoSyncSection: View {
    let profile: ParticipantProfile
    /// Ключ привязан: главный экран берет обновленный профиль и прячет раздел.
    var onEnabled: (ParticipantProfile) -> Void

    @State private var busy = false
    @State private var error = ""

    /// Карточка на «Кошельке» в стиле нового дизайна (docs/12, шаг 3).
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                AppIcon(icon: .sync, size: 23).foregroundStyle(Theme.primary)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Автосинхронизация выключена")
                        .font(Theme.bodyBold).tracking(-0.35).foregroundStyle(Theme.text)
                    Text("Нужна связь с узлом и одно подтверждение Face ID или Touch ID. Потом журнал "
                         + "уходит на узел сам: ключ синхронизации не может подписать платёж.")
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
                // Сразу отправить журнал уже новым ключом, без Face ID.
                await AppSyncController.shared.automatic(.foreground)
            } catch {
                self.error = "\(error)"
            }
            busy = false
        }
    }
}
