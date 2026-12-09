// Регистрация участника (US-1, docs/07_Архитектура.md, раздел 6) и профиль на устройстве.
//
// Открытый ключ узла приложение получает при регистрации (GET /node) и дальше
// проверяет им сертификаты и квитанции без сети (угроза У8 в 03_Модель_угроз.md).
// Профиль — идентификатор, имя, сертификат, ключ узла — хранится в Keychain.
import Foundation
import ClearingProtocol
import ClientCrypto

public struct ParticipantProfile: Codable, Equatable, Sendable {
    public var nodeURL: URL
    public var participantId: UUID
    /// Имя для кода получателя (QR), 1–32 байта UTF-8.
    public var name: String
    /// Действующий сертификат участника, 174 байта.
    public var certificate: Data
    public var nodePublicKey: Data
    public var registeredAt: Int64

    public init(nodeURL: URL, participantId: UUID, name: String, certificate: Data, nodePublicKey: Data,
                registeredAt: Int64) {
        self.nodeURL = nodeURL
        self.participantId = participantId
        self.name = name
        self.certificate = certificate
        self.nodePublicKey = nodePublicKey
        self.registeredAt = registeredAt
    }

    public func parsedCertificate() throws -> Certificate { try Certificate(bytes: certificate) }
}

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

/// Привести код к виду узла: заглавные, без пробелов и дефисов. nil — не 8 символов.
public func normalizeRegistrationCode(_ text: String) -> String? {
    let code = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    return code.count == 8 ? code : nil
}

/// Полная регистрация: сведения об узле, ключ устройства (создается при первой
/// попытке и переиспользуется при повторе), подписанный запрос, проверка
/// сертификата, сохранение профиля.
public func registerParticipant(client: NodeClient, keys: DeviceKeyManager, profiles: ProfileStore,
                                name: String, code: String, reserveAmount: Int64,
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
    let response = try await client.register(code: code, reserveAmount: reserveAmount, signer: key)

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
                                     nodePublicKey: info.nodePublicKey, registeredAt: now)
    try profiles.save(profile)
    return profile
}
