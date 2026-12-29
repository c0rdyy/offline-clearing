// Регистрация участника и его профиль на устройстве.
import Foundation
import ClearingProtocol
import ClientCrypto

/// Профиль участника. Хранится в Keychain.
///
/// Открытый ключ узла запоминается при регистрации. Им проверяются сертификаты и квитанции,
/// в том числе без сети.
public struct ParticipantProfile: Codable, Equatable, Sendable {
    public var nodeURL: URL
    public var participantId: UUID
    /// Имя, которое увидит плательщик. От 1 до 32 байт в UTF-8.
    public var name: String
    /// Действующий сертификат в двоичном виде.
    public var certificate: Data
    public var nodePublicKey: Data
    public var registeredAt: Int64
    /// Открытый ключ синхронизации, привязанный на узле, или `nil`, если его нет.
    public var syncPublicKey: Data?

    public init(nodeURL: URL, participantId: UUID, name: String, certificate: Data, nodePublicKey: Data,
                registeredAt: Int64, syncPublicKey: Data? = nil) {
        self.nodeURL = nodeURL
        self.participantId = participantId
        self.name = name
        self.certificate = certificate
        self.nodePublicKey = nodePublicKey
        self.registeredAt = registeredAt
        self.syncPublicKey = syncPublicKey
    }

    /// Привязан ли к участнику ключ синхронизации.
    public var syncKeyEnabled: Bool { syncPublicKey != nil }

    /// Разобранный сертификат участника.
    public func parsedCertificate() throws -> Certificate { try Certificate(bytes: certificate) }
}

/// Сохраняет и загружает профиль участника.
public final class ProfileStore {
    public static let account = "participant-profile"
    private let store: SecretStore

    public init(store: SecretStore) { self.store = store }

    public func load() throws -> ParticipantProfile? {
        guard let data = try store.read(Self.account) else { return nil }
        return try JSONDecoder().decode(ParticipantProfile.self, from: data)
    }

    public func save(_ profile: ParticipantProfile) throws {
        try store.write(try JSONEncoder().encode(profile), for: Self.account)
    }

    public func delete() throws { try store.delete(Self.account) }
}

/// Ошибка в данных для регистрации.
public enum RegistrationError: Error, Equatable, CustomStringConvertible {
    case invalidName
    case invalidAmount
    case invalidCode
    case alreadyRegistered
    case unsupportedProtocol(Int)

    public var description: String {
        switch self {
        case .invalidName: return "Имя должно занимать от 1 до 32 байт (около 16 русских букв)"
        case .invalidAmount: return "Введите сумму резерва больше нуля"
        case .invalidCode: return "Введите код регистрации из 8 символов"
        case .alreadyRegistered: return "Устройство уже зарегистрировано"
        case let .unsupportedProtocol(version): return "Узел работает по версии протокола \(version), приложение — по версии \(protocolVersion)"
        }
    }
}

/// Приводит код регистрации к виду, который ждет узел. Возвращает `nil`, если в коде
/// не 8 символов.
public func normalizeRegistrationCode(_ text: String) -> String? {
    let code = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    return code.count == 8 ? code : nil
}

/// Регистрирует участника на узле и сохраняет его профиль.
///
/// Ключ устройства создается при первой попытке, при повторе используется тот же. Если
/// передан `syncKeys`, вместе с ключом платежей регистрируется ключ синхронизации. Для обоих
/// нужен один запрос и одно подтверждение Face ID. Сертификат из ответа проверяется до
/// сохранения.
public func registerParticipant(client: NodeClient, keys: DeviceKeyManager, syncKeys: DeviceKeyManager? = nil,
                                profiles: ProfileStore, name: String, code: String, reserveAmount: Int64,
                                now: Int64 = Int64(Date().timeIntervalSince1970)) async throws -> ParticipantProfile {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.utf8.count <= PayeeCode.nameMaxBytes else { throw RegistrationError.invalidName }
    guard reserveAmount > 0 else { throw RegistrationError.invalidAmount }
    guard let code = normalizeRegistrationCode(code) else { throw RegistrationError.invalidCode }
    guard try profiles.load() == nil else { throw RegistrationError.alreadyRegistered }

    let info = try await client.nodeInfo()
    guard info.protocolVersion == Int(protocolVersion) else {
        throw RegistrationError.unsupportedProtocol(info.protocolVersion)
    }
    guard ProtocolCrypto.loadPublicKey(info.nodePublicKey) != nil else {
        throw NodeClientError.invalidResponse("открытый ключ узла имеет неверный формат")
    }

    let key = try keys.load() ?? keys.create()
    let syncKey = try syncKeys.map { try $0.load() ?? $0.create() }
    let response = try await client.register(code: code, reserveAmount: reserveAmount, signer: key,
                                             syncKey: syncKey)

    guard response.nodePublicKey == info.nodePublicKey else {
        throw NodeClientError.invalidResponse("ключ узла в ответе не совпадает с ключом из /node")
    }
    let cert = try Certificate(bytes: response.certificate.certificate)
    guard cert.signatureValid(nodePublicKey: info.nodePublicKey) else {
        throw NodeClientError.invalidResponse("сертификат не подписан ключом узла")
    }
    guard cert.publicKey == key.publicKey, cert.participantId == response.participantId else {
        throw NodeClientError.invalidResponse("сертификат выдан не этому устройству")
    }

    let profile = ParticipantProfile(nodeURL: client.baseURL, participantId: response.participantId, name: name,
                                     certificate: response.certificate.certificate,
                                     nodePublicKey: info.nodePublicKey, registeredAt: now,
                                     syncPublicKey: syncKey?.publicKey)
    try profiles.save(profile)
    return profile
}

/// Включает автосинхронизацию для зарегистрированного участника.
///
/// Создает ключ синхронизации, привязывает его на узле и записывает в профиль. Запрос
/// подписывает ключ платежей. Если прошлая попытка прервалась, используется уже созданный ключ.
@discardableResult
public func enableSyncKey(client: NodeClient, profiles: ProfileStore, paymentKey: TransactionSigner,
                          syncKeys: DeviceKeyManager) async throws -> ParticipantProfile {
    guard let profile = try profiles.load() else { throw SyncKeyError.notRegistered }
    let syncKey = try syncKeys.load() ?? syncKeys.create()
    let response = try await client.bindSyncKey(participantId: profile.participantId, syncKey: syncKey,
                                                signer: paymentKey)
    guard response.participantId == profile.participantId, response.syncPublicKey == syncKey.publicKey else {
        throw NodeClientError.invalidResponse("узел привязал другой ключ синхронизации")
    }
    var updated = try profiles.load() ?? profile
    updated.syncPublicKey = syncKey.publicKey
    try profiles.save(updated)
    return updated
}

/// Ошибка привязки ключа синхронизации.
public enum SyncKeyError: Error, Equatable, CustomStringConvertible {
    case notRegistered

    public var description: String {
        switch self {
        case .notRegistered: return "Сначала зарегистрируйте устройство"
        }
    }
}

/// Возвращает ключ синхронизации, если он привязан на узле и есть на устройстве, иначе `nil`.
public func loadSyncKey(for profile: ParticipantProfile, syncKeys: DeviceKeyManager) throws -> DeviceKey? {
    guard let bound = profile.syncPublicKey, let key = try syncKeys.load(), key.publicKey == bound else {
        return nil
    }
    return key
}

/// Удаляет с устройства профиль и ключи участника.
public func deleteRegistration(profiles: ProfileStore, keys: DeviceKeyManager,
                               syncKeys: DeviceKeyManager? = nil) throws {
    try profiles.delete()
    try keys.delete()
    try (syncKeys ?? keys.syncKeys()).delete()
}
