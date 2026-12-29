// Ключи устройства.
//
// Ключ платежей создается в Secure Enclave и не покидает устройство. Каждая подпись требует
// Face ID, Touch ID или кода-пароля. В Keychain хранится только ссылка на ключ, которая
// работает лишь на этом устройстве.
//
// Ключ синхронизации тоже находится в Secure Enclave, но подписывает без подтверждения.
// Им подписываются только запросы к узлу. В сертификате этого ключа нет, поэтому создать им
// действительный платеж нельзя.
//
// Программный ключ нужен для симулятора, где нет Secure Enclave.
import Foundation
import ClearingProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Security)
import Security
#endif

/// Где хранится закрытый ключ.
public enum DeviceKeyKind: UInt8, Sendable {
    case secureEnclave = 1
    case software = 2

    public var title: String {
        switch self {
        case .secureEnclave: return "Secure Enclave"
        case .software: return "Программный (отладка)"
        }
    }
}

/// Ошибка создания или использования ключа устройства.
public enum DeviceKeyError: Error, Equatable, CustomStringConvertible {
    case secureEnclaveUnavailable
    case alreadyExists
    case corrupted
    case invalidSignature

    public var description: String {
        switch self {
        case .secureEnclaveUnavailable:
            return "Secure Enclave недоступен, а программный ключ разрешен только в отладочной сборке"
        case .alreadyExists: return "Ключ уже создан"
        case .corrupted: return "Запись ключа в Keychain повреждена"
        case .invalidSignature: return "Подпись не прошла проверку открытым ключом"
        }
    }
}

/// Ключ устройства. Подписывает платежи и запросы к узлу.
public final class DeviceKey: TransactionSigner {
    public let kind: DeviceKeyKind
    public let publicKey: Data
    private let signFunction: (Data) throws -> Data

    init(kind: DeviceKeyKind, publicKey: Data, sign: @escaping (Data) throws -> Data) {
        self.kind = kind
        self.publicKey = publicKey
        self.signFunction = sign
    }

    /// Подписывает сообщение и возвращает r‖s.
    ///
    /// Ключ платежей вызывает запрос Face ID или Touch ID и блокирует поток до ответа, поэтому
    /// на главном потоке этот метод вызывать нельзя.
    public func sign(_ message: Data) throws -> Data {
        try signFunction(message)
    }

    /// Подписывает сообщение, приводит подпись к малому s и проверяет ее.
    public func signNormalized(_ message: Data) throws -> Data {
        let signature = ProtocolCrypto.normalizeLowS(try sign(message))
        guard ProtocolCrypto.verify(publicKey: publicKey, message: message, signature: signature) else {
            throw DeviceKeyError.invalidSignature
        }
        return signature
    }

    static func software(_ key: P256.Signing.PrivateKey) -> DeviceKey {
        DeviceKey(kind: .software, publicKey: key.publicKey.x963Representation) {
            try key.signature(for: $0).rawRepresentation
        }
    }

    #if canImport(Security) && canImport(CryptoKit)
    static func secureEnclave(_ key: SecureEnclave.P256.Signing.PrivateKey) -> DeviceKey {
        DeviceKey(kind: .secureEnclave, publicKey: key.publicKey.x963Representation) {
            try key.signature(for: $0).rawRepresentation
        }
    }
    #endif
}

/// Назначение ключа: подпись платежей или только запросов синхронизации.
public enum DeviceKeyPurpose: Sendable, Equatable {
    case payment
    case sync

    /// Имя записи в хранилище.
    public var account: String {
        switch self {
        case .payment: return DeviceKeyManager.account
        case .sync: return DeviceKeyManager.syncAccount
        }
    }

    /// Требует ли каждая подпись подтверждения Face ID, Touch ID или кода-пароля.
    public var requiresUserPresence: Bool { self == .payment }
}

/// Создает, загружает и удаляет ключ устройства.
///
/// В хранилище записывается вид ключа (1 байт) и его данные: ссылка Secure Enclave
/// или закрытое значение программного ключа.
public final class DeviceKeyManager {
    public static let account = "device-key"
    public static let syncAccount = "sync-key"

    public let purpose: DeviceKeyPurpose
    private let store: SecretStore
    private let allowSoftwareKey: Bool
    /// Создавать ли ключ в Secure Enclave. Тесты отключают это, чтобы не появлялся
    /// запрос Touch ID.
    var useSecureEnclave = DeviceKeyManager.secureEnclaveAvailable

    /// Параметр `allowSoftwareKey` разрешает программный ключ, если Secure Enclave нет.
    /// Включать его следует только в отладочной сборке.
    public init(store: SecretStore, allowSoftwareKey: Bool, purpose: DeviceKeyPurpose = .payment) {
        self.store = store
        self.allowSoftwareKey = allowSoftwareKey
        self.purpose = purpose
    }

    /// Возвращает менеджер ключа синхронизации с тем же хранилищем и настройками.
    public func syncKeys() -> DeviceKeyManager {
        let manager = DeviceKeyManager(store: store, allowSoftwareKey: allowSoftwareKey, purpose: .sync)
        manager.useSecureEnclave = useSecureEnclave
        return manager
    }

    public static var secureEnclaveAvailable: Bool {
        #if canImport(Security) && canImport(CryptoKit)
        return SecureEnclave.isAvailable
        #else
        return false
        #endif
    }

    /// Вид ключа, который можно создать на этом устройстве, или `nil`, если создать нельзя.
    public var kindToCreate: DeviceKeyKind? {
        if useSecureEnclave { return .secureEnclave }
        return allowSoftwareKey ? .software : nil
    }

    /// Возвращает сохраненный ключ или `nil`, если его нет.
    ///
    /// Программный ключ не загружается, если он запрещен в этой сборке.
    public func load() throws -> DeviceKey? {
        guard let stored = try store.read(purpose.account) else { return nil }
        guard let first = stored.first, let kind = DeviceKeyKind(rawValue: first) else {
            throw DeviceKeyError.corrupted
        }
        let data = Data(stored.dropFirst())
        switch kind {
        case .software:
            guard allowSoftwareKey else { throw DeviceKeyError.secureEnclaveUnavailable }
            guard let key = try? P256.Signing.PrivateKey(rawRepresentation: data) else { throw DeviceKeyError.corrupted }
            return .software(key)
        case .secureEnclave:
            #if canImport(Security) && canImport(CryptoKit)
            guard Self.secureEnclaveAvailable else { throw DeviceKeyError.secureEnclaveUnavailable }
            guard let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data) else {
                throw DeviceKeyError.corrupted
            }
            return .secureEnclave(key)
            #else
            throw DeviceKeyError.secureEnclaveUnavailable
            #endif
        }
    }

    /// Создает и сохраняет новый ключ.
    ///
    /// Если ключ уже есть, бросает `alreadyExists`: ключ зарегистрированного участника
    /// нельзя заменить незаметно, его нужно сначала удалить.
    @discardableResult
    public func create() throws -> DeviceKey {
        guard try store.read(purpose.account) == nil else { throw DeviceKeyError.alreadyExists }
        switch kindToCreate {
        case .secureEnclave?:
            #if canImport(Security) && canImport(CryptoKit)
            var flags: SecAccessControlCreateFlags = [.privateKeyUsage]
            if purpose.requiresUserPresence { flags.insert(.userPresence) }
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error
            ) else {
                throw error!.takeRetainedValue() as Error
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            try store.write(Data([DeviceKeyKind.secureEnclave.rawValue]) + key.dataRepresentation, for: purpose.account)
            return .secureEnclave(key)
            #else
            throw DeviceKeyError.secureEnclaveUnavailable
            #endif
        case .software?:
            let key = P256.Signing.PrivateKey()
            try store.write(Data([DeviceKeyKind.software.rawValue]) + key.rawRepresentation, for: purpose.account)
            return .software(key)
        case nil:
            throw DeviceKeyError.secureEnclaveUnavailable
        }
    }

    /// Создает временный ключ для замеров.
    ///
    /// Он не запрашивает Face ID, чтобы в замер не попадало время реакции человека.
    /// Ключ не сохраняется и для платежей не используется. Без Secure Enclave ключ программный.
    public static func makeBenchmarkKey() throws -> DeviceKey {
        #if canImport(Security) && canImport(CryptoKit)
        if secureEnclaveAvailable {
            return .secureEnclave(try SecureEnclave.P256.Signing.PrivateKey())
        }
        #endif
        return .software(P256.Signing.PrivateKey())
    }

    /// Удаляет ссылку на ключ. Без нее ключ в Secure Enclave недоступен.
    public func delete() throws {
        try store.delete(purpose.account)
    }
}
