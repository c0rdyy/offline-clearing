// Криптомодуль клиента (docs/05_Клиент.md, разделы 5–6; T-12).
//
// Ключ участника создается в Secure Enclave с флагами .privateKeyUsage и
// .userPresence: закрытый ключ не покидает устройство, каждая подпись требует
// Face ID, Touch ID или кода. В связке ключей хранится только ссылка на ключ
// (dataRepresentation), которая работает лишь на этом устройстве.
// Программный ключ — для симулятора, где Secure Enclave нет; приложение
// разрешает его только в отладочной сборке.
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
        case .alreadyExists: return "Ключ устройства уже создан"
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

/// Создание, загрузка и удаление ключа устройства.
/// Запись в хранилище: 1 байт вида ключа ‖ данные ключа
/// (ссылка Secure Enclave или закрытый скаляр программного ключа).
public final class DeviceKeyManager {
    public static let account = "device-key"

    private let store: SecretStore
    private let allowSoftwareKey: Bool

    /// allowSoftwareKey — разрешить программный ключ, если Secure Enclave нет.
    /// Приложение передает true только в отладочной сборке (T-12).
    public init(store: SecretStore, allowSoftwareKey: Bool) {
        self.store = store
        self.allowSoftwareKey = allowSoftwareKey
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
        if Self.secureEnclaveAvailable { return .secureEnclave }
        return allowSoftwareKey ? .software : nil
    }

    /// Сохраненный ключ или nil, если его еще нет. Программный ключ в сборке,
    /// где он запрещен, не загружается.
    public func load() throws -> DeviceKey? {
        guard let stored = try store.read(Self.account) else { return nil }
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
        guard try store.read(Self.account) == nil else { throw DeviceKeyError.alreadyExists }
        switch kindToCreate {
        case .secureEnclave?:
            #if canImport(Security) && canImport(CryptoKit)
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &error
            ) else {
                throw error!.takeRetainedValue() as Error
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            try store.write(Data([DeviceKeyKind.secureEnclave.rawValue]) + key.dataRepresentation, for: Self.account)
            return .secureEnclave(key)
            #else
            throw DeviceKeyError.secureEnclaveUnavailable
            #endif
        case .software?:
            let key = P256.Signing.PrivateKey()
            try store.write(Data([DeviceKeyKind.software.rawValue]) + key.rawRepresentation, for: Self.account)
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
        try store.delete(Self.account)
    }
}
