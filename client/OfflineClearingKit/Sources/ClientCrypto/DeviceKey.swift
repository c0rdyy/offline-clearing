// Криптомодуль клиента (docs/05_Клиент.md, разделы 5–6; T-12).
//
// Ключ участника создается в Secure Enclave с флагами .privateKeyUsage и
// .userPresence: закрытый ключ не покидает устройство, каждая подпись требует
// Face ID, Touch ID или кода. В связке ключей хранится только ссылка на ключ
// (dataRepresentation), которая работает лишь на этом устройстве.
// Программный ключ — для симулятора, где Secure Enclave нет; приложение
// разрешает его только в отладочной сборке.
//
// Ключ синхронизации (docs/10_Автосинхронизация_и_клиринг.md, раздел 2.2) —
// второй ключ в Secure Enclave с .privateKeyUsage и без .userPresence: подписывает
// только служебные запросы к узлу без Face ID. Ссылка на него хранится под именем
// sync-key рядом с ключом платежей (device-key). Его открытого ключа нет в
// сертификате, поэтому транзакцию им подписать бессмысленно.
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

/// Ключ устройства: подписывает транзакции и запросы к узлу.
/// sign возвращает r‖s; малый s обеспечивают createPayment и RequestSigning,
/// а signNormalized — для остальных случаев.
public final class DeviceKey: TransactionSigner {
    public let kind: DeviceKeyKind
    public let publicKey: Data
    private let signFunction: (Data) throws -> Data

    init(kind: DeviceKeyKind, publicKey: Data, sign: @escaping (Data) throws -> Data) {
        self.kind = kind
        self.publicKey = publicKey
        self.signFunction = sign
    }

    /// Подпись r‖s. Для Secure Enclave вызывает запрос Face ID / Touch ID
    /// и блокирует поток до ответа, поэтому не вызывайте ее на главном потоке.
    public func sign(_ message: Data) throws -> Data {
        try signFunction(message)
    }

    /// Подпись r‖s с малым s, проверенная своим открытым ключом.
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

/// Назначение ключа: ключ платежей (Face ID на каждую подпись) или ключ синхронизации.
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

    /// Каждая подпись требует Face ID, Touch ID или кода (.userPresence).
    public var requiresUserPresence: Bool { self == .payment }
}

/// Создание, загрузка и удаление ключа устройства.
/// Запись в хранилище: 1 байт вида ключа ‖ данные ключа
/// (ссылка Secure Enclave или закрытый скаляр программного ключа).
public final class DeviceKeyManager {
    public static let account = "device-key"
    public static let syncAccount = "sync-key"

    public let purpose: DeviceKeyPurpose
    private let store: SecretStore
    private let allowSoftwareKey: Bool
    /// Создавать ключ в Secure Enclave, если он есть. Тесты выключают, чтобы ключ был
    /// программным и подпись не спрашивала Touch ID на Mac.
    var useSecureEnclave = DeviceKeyManager.secureEnclaveAvailable

    /// allowSoftwareKey — разрешить программный ключ, если Secure Enclave нет.
    /// Приложение передает true только в отладочной сборке (T-12).
    public init(store: SecretStore, allowSoftwareKey: Bool, purpose: DeviceKeyPurpose = .payment) {
        self.store = store
        self.allowSoftwareKey = allowSoftwareKey
        self.purpose = purpose
    }

    /// Менеджер ключа синхронизации с тем же хранилищем и тем же правилом для программного ключа.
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

    /// Вид ключа, который будет создан на этом устройстве, или nil, если ключ создать нельзя.
    public var kindToCreate: DeviceKeyKind? {
        if useSecureEnclave { return .secureEnclave }
        return allowSoftwareKey ? .software : nil
    }

    /// Сохраненный ключ или nil, если его еще нет. Программный ключ в сборке,
    /// где он запрещен, не загружается.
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

    /// Создать новый ключ. Если ключ уже есть, бросает alreadyExists:
    /// заменить ключ зарегистрированного участника нельзя, только удалить явно.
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

    /// Временный ключ для замеров (этап D2): в Secure Enclave, если он есть, но без
    /// .userPresence, чтобы время реакции человека на Face ID не попадало в замер.
    /// Не сохраняется и для платежей не используется. Без Secure Enclave — программный.
    public static func makeBenchmarkKey() throws -> DeviceKey {
        #if canImport(Security) && canImport(CryptoKit)
        if secureEnclaveAvailable {
            return .secureEnclave(try SecureEnclave.P256.Signing.PrivateKey())
        }
        #endif
        return .software(P256.Signing.PrivateKey())
    }

    /// Удалить ссылку на ключ. Ключ в Secure Enclave без ссылки недоступен.
    public func delete() throws {
        try store.delete(purpose.account)
    }
}
