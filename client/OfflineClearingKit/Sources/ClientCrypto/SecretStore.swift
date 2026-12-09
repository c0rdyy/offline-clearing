// Хранилище секретов клиента (docs/05_Клиент.md, раздел 5).
// В приложении — связка ключей (Keychain) с доступом только на этом устройстве
// при разблокировке; в тестах — память.
import Foundation
#if canImport(Security)
import Security
#endif

/// Небольшие записи по имени: ссылка на ключ, сертификат, открытый ключ узла.
public protocol SecretStore: AnyObject {
    func read(_ account: String) throws -> Data?
    func write(_ data: Data, for account: String) throws
    func delete(_ account: String) throws
}

/// Хранилище в памяти для тестов и превью.
public final class InMemorySecretStore: SecretStore {
    private var items: [String: Data] = [:]
    private let lock = NSLock()

    public init() {}

    public func read(_ account: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return items[account]
    }

    public func write(_ data: Data, for account: String) throws {
        lock.lock(); defer { lock.unlock() }
        items[account] = data
    }

    public func delete(_ account: String) throws {
        lock.lock(); defer { lock.unlock() }
        items[account] = nil
    }
}

/// Ошибка связки ключей с кодом OSStatus.
public struct KeychainError: Error, CustomStringConvertible {
    public let status: Int32
    public let operation: String

    public var description: String {
        var text = "\(operation): OSStatus \(status)"
        #if canImport(Security)
        if let message = SecCopyErrorMessageString(status, nil) as String? { text += " (\(message))" }
        #endif
        if status == -34018 {
            text += ". У приложения нет App ID в профиле: добавьте capability Keychain Sharing и выберите Team"
        }
        return text
    }
}

#if canImport(Security)
/// Связка ключей: data protection keychain (и на macOS), WhenUnlockedThisDeviceOnly.
/// На macOS без App ID в профиле подписи все операции дают -34018.
public final class KeychainStore: SecretStore {
    public let service: String

    public init(service: String = "ru.diplom.OfflineClearing") {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    public func read(_ account: String) throws -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status, operation: "Чтение из Keychain") }
        return out as? Data
    }

    public func write(_ data: Data, for account: String) throws {
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query(account) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(account)
            add.merge(update) { $1 }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status, operation: "Запись в Keychain") }
    }

    public func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status, operation: "Удаление из Keychain")
        }
    }
}
#endif
