// Проверка после установки приложения (находка 2 проверки этапа C).
//
// Профиль и ссылка на ключ Secure Enclave лежат в Keychain, а Keychain переживает
// удаление приложения. Журнал (SwiftData) и UserDefaults при удалении пропадают.
// Если оставить профиль, приложение с пустым журналом начнет номера платежей
// заново (seq = 1, cumulative = amount): узел зафиксирует у честного участника
// double_spend, а синхронизация больше не пройдет (узел принял больше записей,
// чем есть на устройстве). Поэтому такая регистрация удаляется, и участник
// регистрируется заново по новому коду оператора.
import Foundation
import ClientCrypto

public enum InstallCheck {
    /// Метка в UserDefaults: приложение на этом устройстве уже запускалось.
    public static let markerKey = "install-marker"
    /// Ключи UserDefaults, которые пишет уже работающая установка (до появления метки).
    public static let stateKeys = ["payer-state", "sync-state"]

    /// Выполнить при запуске до загрузки профиля. Возвращает true, если профиль
    /// и ключи прежней установки (ключ платежей и ключ синхронизации) удалены.
    ///
    /// Установка считается новой, если нет ни метки, ни состояния плательщика или
    /// синхронизации, а журнал пуст. Так обновление прежней версии приложения
    /// (без метки) регистрацию не теряет.
    @discardableResult
    public static func run(defaults: UserDefaults, journalIsEmpty: Bool, profiles: ProfileStore,
                           keys: DeviceKeyManager) throws -> Bool {
        guard !defaults.bool(forKey: markerKey) else { return false }
        let existingInstall = !journalIsEmpty || stateKeys.contains { defaults.object(forKey: $0) != nil }
        var removed = false
        if !existingInstall, try profiles.load() != nil {
            try deleteRegistration(profiles: profiles, keys: keys)
            removed = true
        }
        defaults.set(true, forKey: markerKey)
        return removed
    }
}
