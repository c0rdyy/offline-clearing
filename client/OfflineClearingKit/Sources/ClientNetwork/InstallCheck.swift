import Foundation
import ClientCrypto

/// Удаление регистрации, которая осталась от прежней установки приложения.
///
/// Keychain сохраняется при удалении приложения, а журнал и настройки нет. С прежним
/// профилем и пустым журналом нумерация платежей началась бы заново, и узел счел бы это
/// двойным расходованием. Поэтому участник должен зарегистрироваться снова.
public enum InstallCheck {
    /// Признак в `UserDefaults`, что приложение уже запускалось после установки.
    public static let markerKey = "install-marker"
    /// Ключи `UserDefaults`, по которым видно, что приложением уже пользовались.
    public static let stateKeys = ["payer-state", "sync-state"]

    /// Проверяет установку и при необходимости удаляет профиль и ключи.
    ///
    /// Вызывается при запуске до загрузки профиля. Установка считается новой, если нет ни
    /// признака запуска, ни сохраненного состояния, а журнал пуст. Возвращает `true`, если
    /// прежняя регистрация удалена.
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
