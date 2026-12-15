// Обмен с REST API узла (docs/07_Архитектура.md, раздел 5; README, «Уточнения API узла»).
//
// Двоичные записи в JSON передаются в обычном Base64. Защищенные запросы
// подписываются ключом участника: X-Challenge-Id — номер одноразового вызова,
// X-Signature — подпись r‖s с малым s над nonce ‖ SHA-256(тело запроса байт в байт).
// X-Key говорит узлу, каким ключом подписан запрос: payment (ключ платежей, Face ID)
// или sync (ключ синхронизации). X-Sync-Signature — та же строка, подписанная ключом
// синхронизации: доказывает владение им при регистрации и привязке
// (README, «Уточнения API узла (этап E)»).
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ClearingProtocol

/// Ошибка от узла (JSON {code, message}) или сети.
public enum NodeClientError: Error, Equatable, CustomStringConvertible {
    /// Узел отклонил запрос; message — текст узла для пользователя.
    case node(status: Int, code: String, message: String)
    /// Узел недоступен или соединение не установлено.
    case transport(String)
    /// Ответ узла не прошел проверку клиента.
    case invalidResponse(String)
    /// Узел ожидает записи журнала начиная с другого номера (sync_gap).
    case syncGap(expectedFrom: Int64, message: String)

    public var description: String {
        switch self {
        case let .node(_, _, message): return message
        case let .transport(message): return message
        case let .invalidResponse(message): return "Ответ узла не прошел проверку: \(message)"
        case let .syncGap(_, message): return message
        }
    }

    public var code: String? {
        switch self {
        case let .node(_, code, _): return code
        case .syncGap: return "sync_gap"
        default: return nil
        }
    }
}

public struct NodeInfo: Decodable, Equatable, Sendable {
    public let protocolVersion: Int
    public let nodePublicKey: Data
    public let certValidityDays: Int
    public let serverTime: Int64
    /// Следующий клиринг по расписанию (секунды Unix); nil — расписание выключено
    /// или узел старше этапа E.
    public let nextClearingAt: Int64?
}

/// Ключ, которым подписан запрос к узлу, и значение заголовка X-Key.
public struct RequestKey {
    public enum Kind: String, Sendable {
        case payment
        case sync
    }

    public let kind: Kind
    public let signer: TransactionSigner

    public init(kind: Kind, signer: TransactionSigner) {
        self.kind = kind
        self.signer = signer
    }

    /// Ключ платежей: регистрация, привязка ключа синхронизации, пополнение резерва, /sync как в MVP.
    public static func payment(_ signer: TransactionSigner) -> RequestKey { RequestKey(kind: .payment, signer: signer) }
    /// Ключ синхронизации: только /sync, без Face ID.
    public static func sync(_ signer: TransactionSigner) -> RequestKey { RequestKey(kind: .sync, signer: signer) }
}

public struct Challenge: Decodable, Equatable, Sendable {
    public let challengeId: UUID
    public let nonce: Data
    public let expiresAt: Int64
}

public struct CertificateInfo: Decodable, Equatable, Sendable {
    public let certificate: Data
    public let serial: UInt32
    public let spendCap: Int64
    public let validFrom: Int64
    public let validUntil: Int64

    public init(certificate: Data, serial: UInt32, spendCap: Int64, validFrom: Int64, validUntil: Int64) {
        self.certificate = certificate
        self.serial = serial
        self.spendCap = spendCap
        self.validFrom = validFrom
        self.validUntil = validUntil
    }
}

public struct RegistrationResponse: Decodable, Equatable, Sendable {
    public let participantId: UUID
    public let certificate: CertificateInfo
    public let nodePublicKey: Data
    public let balance: Int64
    public let reserved: Int64
}

struct ErrorBody: Decodable {
    let code: String
    let message: String
    let expectedFrom: Int64?
}

public struct TopUpResponse: Decodable, Equatable, Sendable {
    public let certificate: CertificateInfo
    /// Свободный остаток счета и резерв после пополнения.
    public let balance: Int64
    public let reserved: Int64
}

struct TopUpRequest: Encodable {
    let participantId: UUID
    let amount: Int64
}

struct RegisterRequest: Encodable {
    let registrationCode: String
    let publicKey: Data
    let reserveAmount: Int64
    /// Без ключа синхронизации поле не передается (регистрация как в MVP).
    let syncPublicKey: Data?
}

struct SyncKeyRequest: Encodable {
    let participantId: UUID
    let syncPublicKey: Data
}

/// Ответ POST /participants/sync-key.
public struct SyncKeyResponse: Decodable, Equatable, Sendable {
    public let participantId: UUID
    public let syncPublicKey: Data
}

public final class NodeClient {
    public let baseURL: URL
    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// baseURL — адрес узла, например https://192.168.1.10 (путь /api/v1 добавляется сам).
    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
        encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    /// Разобрать адрес, введенный пользователем: «192.168.1.10», «mac.local:8443»,
    /// «https://…». Без схемы подставляется https.
    public static func url(from text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else { return nil }
        return url
    }

    // MARK: Методы API

    public func nodeInfo() async throws -> NodeInfo {
        try await send("GET", "node", body: nil, headers: [:])
    }

    public func challenge() async throws -> Challenge {
        try await send("POST", "challenges", body: Data(), headers: [:])
    }

    /// Регистрация по коду оператора (US-1). Подпись вызова ключом платежей signer
    /// доказывает владение ключом; для Secure Enclave здесь появится запрос Face ID / Touch ID.
    /// syncKey — ключ синхронизации: его открытый ключ уходит в теле, а подпись той же
    /// строки — в X-Sync-Signature (без Face ID).
    public func register(code: String, reserveAmount: Int64, signer: TransactionSigner,
                         syncKey: TransactionSigner? = nil) async throws -> RegistrationResponse {
        let body = try encoder.encode(RegisterRequest(registrationCode: code, publicKey: signer.publicKey,
                                                      reserveAmount: reserveAmount,
                                                      syncPublicKey: syncKey?.publicKey))
        return try await sendSigned("participants/register", body: body, key: .payment(signer), syncProof: syncKey)
    }

    /// Привязать или заменить ключ синхронизации (POST /participants/sync-key).
    /// Запрос подписывает ключ платежей (один запрос Face ID), владение ключом
    /// синхронизации подтверждает X-Sync-Signature.
    public func bindSyncKey(participantId: UUID, syncKey: TransactionSigner,
                            signer: TransactionSigner) async throws -> SyncKeyResponse {
        let body = try encoder.encode(SyncKeyRequest(participantId: participantId, syncPublicKey: syncKey.publicKey))
        return try await sendSigned("participants/sync-key", body: body, key: .payment(signer), syncProof: syncKey)
    }

    /// Синхронизация (US-6): пакет записей журнала, ответ — квитанция, сертификат, отчет.
    /// Ключом платежей — одно подтверждение Face ID / Touch ID на запрос, ключом
    /// синхронизации — без участия пользователя.
    public func sync(_ request: SyncRequest, key: RequestKey) async throws -> SyncResponse {
        try await sendSigned("sync", body: try encoder.encode(request), key: key)
    }

    /// Синхронизация ключом платежей, как в MVP.
    public func sync(_ request: SyncRequest, signer: TransactionSigner) async throws -> SyncResponse {
        try await sync(request, key: .payment(signer))
    }

    /// Пополнение резерва со свободного счета (US-7): новый сертификат с большим пределом.
    /// Только ключом платежей: ключ синхронизации узел отклоняет (payment_key_required).
    public func topUp(participantId: UUID, amount: Int64, signer: TransactionSigner) async throws -> TopUpResponse {
        try await sendSigned("reserve/top-up", body: try encoder.encode(TopUpRequest(participantId: participantId,
                                                                                    amount: amount)),
                             key: .payment(signer))
    }

    /// Получить вызов, подписать тело и отправить запрос.
    func sendSigned<T: Decodable>(_ path: String, body: Data, key: RequestKey,
                                  syncProof: TransactionSigner? = nil) async throws -> T {
        let challenge = try await challenge()
        let headers = try await Task.detached {
            try NodeClient.signedHeaders(challenge: challenge, body: body, key: key, syncProof: syncProof)
        }.value
        return try await send("POST", path, body: body, headers: headers)
    }

    /// Заголовки подписанного запроса: X-Challenge-Id, X-Key, X-Signature и, если
    /// передан syncProof, X-Sync-Signature над той же строкой nonce ‖ SHA-256(тело).
    static func signedHeaders(challenge: Challenge, body: Data, key: RequestKey,
                              syncProof: TransactionSigner?) throws -> [String: String] {
        let signature = try RequestSigning.signatureHeader(signer: key.signer, nonce: challenge.nonce, body: body)
        var headers = [
            "X-Challenge-Id": challenge.challengeId.uuidString.lowercased(),
            "X-Key": key.kind.rawValue,
            "X-Signature": signature,
        ]
        if let syncProof {
            headers["X-Sync-Signature"] = try RequestSigning.signatureHeader(signer: syncProof,
                                                                             nonce: challenge.nonce, body: body)
        }
        return headers
    }

    // MARK: Транспорт

    private func send<T: Decodable>(_ method: String, _ path: String, body: Data?,
                                    headers: [String: String]) async throws -> T {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/v1/" + path))
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let (data, response) = try await perform(request)
        guard (200..<300).contains(response.statusCode) else {
            if let error = try? decoder.decode(ErrorBody.self, from: data) {
                if error.code == "sync_gap", let expected = error.expectedFrom {
                    throw NodeClientError.syncGap(expectedFrom: expected, message: error.message)
                }
                throw NodeClientError.node(status: response.statusCode, code: error.code, message: error.message)
            }
            if response.statusCode == 429 {
                throw NodeClientError.node(status: 429, code: "rate_limited",
                                           message: "Слишком много запросов, повторите через минуту")
            }
            throw NodeClientError.node(status: response.statusCode, code: "http_\(response.statusCode)",
                                       message: "Узел ответил ошибкой \(response.statusCode)")
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw NodeClientError.invalidResponse("неверный формат ответа (\(error))")
        }
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: NodeClientError.transport(Self.describe(error)))
                } else if let response = response as? HTTPURLResponse {
                    continuation.resume(returning: (data ?? Data(), response))
                } else {
                    continuation.resume(throwing: NodeClientError.transport("Узел не ответил"))
                }
            }.resume()
        }
    }

    static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return "Узел недоступен: \(error.localizedDescription)" }
        switch nsError.code {
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorSecureConnectionFailed:
            return "Устройство не доверяет сертификату HTTPS узла. Установите сертификат ca.crt "
                + "из deploy/secrets по инструкции в deploy/README.md"
        case NSURLErrorTimedOut:
            return "Узел не ответил вовремя. Проверьте адрес и что устройство в той же сети"
        case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorNotConnectedToInternet,
             NSURLErrorNetworkConnectionLost:
            return "Не удалось подключиться к узлу. Проверьте адрес, сеть и что узел запущен"
        default:
            return "Узел недоступен: \(error.localizedDescription)"
        }
    }
}
