// Ключ синхронизации (этап E5): регистрация с двумя ключами, включение ключа у уже
// зарегистрированного участника, /sync ключом синхронизации, сброс регистрации.
// NodeClient говорит с имитацией узла через URLProtocol: имитация проверяет заголовки
// и подписи по правилам server/app/api/routes.py (README, «Уточнения API узла (этап E)»).
// Проверка с настоящим узлом — NodeSyncTests.testSyncKeyAgainstNode.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ClearingProtocol
@testable import ClientCrypto
@testable import ClientJournal
@testable import ClientNetwork

/// Узел в памяти: вызовы, участники, проверка подписей запросов.
final class MockNode {
    struct Participant {
        let id: UUID
        let paymentKey: Data
        var syncKey: Data?
        let spendCap: Int64
    }

    /// Заголовки и тело принятого подписанного запроса.
    struct Seen {
        let path: String
        let key: String?
        let syncSignature: Bool
        let body: [String: Any]
    }

    let nodeKey = SoftwareSigner()
    var now: Int64 = 1_760_000_000
    var nextClearingAt: Int64? = 1_760_003_600
    var participants: [UUID: Participant] = [:]
    var seen: [Seen] = []
    private var challenges: [String: Data] = [:]
    private var serial: UInt32 = 1

    struct Failure: Error {
        let status: Int
        let code: String
    }

    func handle(method: String, path: String, headers: [String: String], body: Data) throws -> (Int, Any) {
        switch (method, path) {
        case ("GET", "node"):
            return (200, [
                "protocol_version": 1, "node_public_key": nodeKey.publicKey.base64EncodedString(),
                "cert_validity_days": 7, "server_time": now,
                "next_clearing_at": nextClearingAt.map { $0 as Any } ?? NSNull(),
            ] as [String: Any])
        case ("POST", "challenges"):
            let id = UUID().uuidString.lowercased()
            let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            challenges[id] = nonce
            return (200, ["challenge_id": id, "nonce": nonce.base64EncodedString(), "expires_at": now + 120]
                    as [String: Any])
        default:
            break
        }
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
        let kind = headers["x-key"] ?? "payment"
        guard ["payment", "sync"].contains(kind) else { throw Failure(status: 400, code: "invalid_key_kind") }
        if kind == "sync", path != "sync" { throw Failure(status: 403, code: "payment_key_required") }
        guard let id = headers["x-challenge-id"], let nonce = challenges.removeValue(forKey: id) else {
            throw Failure(status: 401, code: "challenge_invalid")
        }
        let message = RequestSigning.message(nonce: nonce, body: body)
        func verify(_ header: String, _ publicKey: Data?, _ code: String) throws {
            guard let value = headers[header], let signature = Data(base64Encoded: value), let publicKey,
                  ProtocolCrypto.verify(publicKey: publicKey, message: message, signature: signature) else {
                throw Failure(status: 401, code: code)
            }
        }
        /// X-Sync-Signature обязателен, если в теле есть ключ синхронизации, и запрещен без него.
        func syncProof() throws -> Data? {
            let key = (json["sync_public_key"] as? String).flatMap { Data(base64Encoded: $0) }
            if let key {
                guard headers["x-sync-signature"] != nil else { throw Failure(status: 401, code: "missing_sync_signature") }
                try verify("x-sync-signature", key, "bad_sync_signature")
            } else if headers["x-sync-signature"] != nil {
                throw Failure(status: 400, code: "unexpected_sync_signature")
            }
            return key
        }
        seen.append(Seen(path: path, key: headers["x-key"], syncSignature: headers["x-sync-signature"] != nil,
                         body: json))

        switch path {
        case "participants/register":
            let paymentKey = try XCTUnwrap((json["public_key"] as? String).flatMap { Data(base64Encoded: $0) })
            try verify("x-signature", paymentKey, "bad_signature")
            let syncKey = try syncProof()
            if syncKey == paymentKey { throw Failure(status: 400, code: "sync_key_same_as_payment") }
            let amount = try XCTUnwrap(json["reserve_amount"] as? Int)
            let participant = Participant(id: UUID(), paymentKey: paymentKey, syncKey: syncKey,
                                          spendCap: Int64(amount))
            participants[participant.id] = participant
            return (200, [
                "participant_id": participant.id.uuidString.lowercased(),
                "certificate": try certificate(participant),
                "node_public_key": nodeKey.publicKey.base64EncodedString(),
                "balance": 0, "reserved": amount,
            ] as [String: Any])
        case "participants/sync-key":
            var participant = try find(json)
            try verify("x-signature", participant.paymentKey, "bad_signature")
            guard let syncKey = try syncProof() else { throw Failure(status: 422, code: "validation_error") }
            participant.syncKey = syncKey
            participants[participant.id] = participant
            return (200, ["participant_id": participant.id.uuidString.lowercased(),
                          "sync_public_key": syncKey.base64EncodedString()])
        case "sync":
            let participant = try find(json)
            if kind == "sync" {
                guard participant.syncKey != nil else { throw Failure(status: 401, code: "sync_key_not_set") }
                try verify("x-signature", participant.syncKey, "bad_signature")
            } else {
                try verify("x-signature", participant.paymentKey, "bad_signature")
            }
            var receipt = SyncReceipt(participantId: participant.id, entryCount: 0, lastEntryHash: zeroHash,
                                      issuedAt: now)
            receipt.signature = ProtocolCrypto.normalizeLowS(try nodeKey.sign(try receipt.body()))
            return (200, [
                "receipt": ["raw": try receipt.toBytes().base64EncodedString()],
                "status": "active", "certificate": try certificate(participant),
                "stored": 0, "duplicates": 0, "rejected": [] as [Any],
                "next_clearing_at": nextClearingAt.map { $0 as Any } ?? NSNull(),
            ] as [String: Any])
        default:
            throw Failure(status: 404, code: "not_found")
        }
    }

    private func find(_ json: [String: Any]) throws -> Participant {
        guard let text = json["participant_id"] as? String, let id = UUID(uuidString: text),
              let participant = participants[id] else { throw Failure(status: 404, code: "participant_not_found") }
        return participant
    }

    private func certificate(_ p: Participant) throws -> [String: Any] {
        serial += 1
        var cert = Certificate(serial: serial, participantId: p.id, publicKey: p.paymentKey, spendCap: p.spendCap,
                               validFrom: now - 60, validUntil: now + 7 * 86_400)
        cert.signature = ProtocolCrypto.normalizeLowS(try nodeKey.sign(try cert.body()))
        return ["certificate": try cert.toBytes().base64EncodedString(), "serial": Int(serial),
                "spend_cap": p.spendCap, "valid_from": cert.validFrom, "valid_until": cert.validUntil]
    }
}

/// Перехватывает запросы NodeClient и отдает их MockNode.
final class MockNodeProtocol: URLProtocol {
    static var node: MockNode?
    private static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.path.replacingOccurrences(of: "/api/v1/", with: "")
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()

        Self.lock.lock()
        let result: (status: Int, object: Any)
        do {
            guard let node = Self.node else { throw MockNode.Failure(status: 500, code: "no_node") }
            result = try node.handle(method: request.httpMethod ?? "GET", path: path, headers: headers, body: body)
        } catch let failure as MockNode.Failure {
            result = (failure.status, ["code": failure.code, "message": failure.code])
        } catch {
            result = (500, ["code": "mock_error", "message": "\(error)"])
        }
        Self.lock.unlock()

        let data = (try? JSONSerialization.data(withJSONObject: result.object)) ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

final class SyncKeyTests: XCTestCase {
    private var node: MockNode!
    private var client: NodeClient!
    private var secrets: InMemorySecretStore!
    private var keys: DeviceKeyManager!
    private var syncKeys: DeviceKeyManager!
    private var profiles: ProfileStore!

    override func setUp() {
        node = MockNode()
        MockNodeProtocol.node = node
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockNodeProtocol.self]
        client = NodeClient(baseURL: URL(string: "https://node.test")!, session: URLSession(configuration: configuration))
        secrets = InMemorySecretStore()
        // Программные ключи и на Mac с Secure Enclave: подпись без Touch ID.
        keys = DeviceKeyManager(store: secrets, allowSoftwareKey: true)
        keys.useSecureEnclave = false
        syncKeys = keys.syncKeys()
        profiles = ProfileStore(store: secrets)
    }

    override func tearDown() {
        MockNodeProtocol.node = nil
    }

    private func register(withSyncKey: Bool) async throws -> ParticipantProfile {
        try await registerParticipant(client: client, keys: keys, syncKeys: withSyncKey ? syncKeys : nil,
                                      profiles: profiles, name: "Артем", code: "ABCD2345", reserveAmount: 50_000,
                                      now: node.now)
    }

    // MARK: Ключи на устройстве

    func testPurposes() {
        XCTAssertEqual(DeviceKeyPurpose.payment.account, "device-key")
        XCTAssertEqual(DeviceKeyPurpose.sync.account, "sync-key")
        XCTAssertTrue(DeviceKeyPurpose.payment.requiresUserPresence)
        XCTAssertFalse(DeviceKeyPurpose.sync.requiresUserPresence)
        XCTAssertEqual(keys.purpose, .payment)
        XCTAssertEqual(syncKeys.purpose, .sync)
    }

    /// Два ключа в одном хранилище под разными именами; удаление одного не трогает другой.
    func testSyncKeyStoredSeparately() throws {
        let payment = try keys.create()
        XCTAssertNil(try syncKeys.load())
        let sync = try syncKeys.create()
        XCTAssertNotEqual(sync.publicKey, payment.publicKey)
        XCTAssertEqual(sync.kind, .software)
        XCTAssertThrowsError(try syncKeys.create()) { XCTAssertEqual($0 as? DeviceKeyError, .alreadyExists) }
        XCTAssertEqual(try syncKeys.load()?.publicKey, sync.publicKey)
        XCTAssertEqual(try keys.load()?.publicKey, payment.publicKey)
        XCTAssertNotNil(try secrets.read("sync-key"))

        try syncKeys.delete()
        XCTAssertNil(try syncKeys.load())
        XCTAssertEqual(try keys.load()?.publicKey, payment.publicKey)

        // Программный ключ синхронизации не загружается в сборке без разрешения.
        _ = try syncKeys.create()
        XCTAssertThrowsError(try DeviceKeyManager(store: secrets, allowSoftwareKey: false, purpose: .sync).load())
    }

    // MARK: Регистрация

    func testRegisterWithSyncKey() async throws {
        let profile = try await register(withSyncKey: true)
        let payment = try XCTUnwrap(try keys.load())
        let sync = try XCTUnwrap(try syncKeys.load())
        XCTAssertEqual(profile.syncPublicKey, sync.publicKey)
        XCTAssertTrue(profile.syncKeyEnabled)
        XCTAssertEqual(try profiles.load(), profile)
        XCTAssertEqual(try profile.parsedCertificate().publicKey, payment.publicKey)

        let request = try XCTUnwrap(node.seen.first { $0.path == "participants/register" })
        XCTAssertEqual(request.key, "payment")
        XCTAssertTrue(request.syncSignature)
        XCTAssertEqual(node.participants[profile.participantId]?.syncKey, sync.publicKey)
        XCTAssertEqual(try loadSyncKey(for: profile, syncKeys: syncKeys)?.publicKey, sync.publicKey)
    }

    func testRegisterWithoutSyncKeyAsInMVP() async throws {
        let profile = try await register(withSyncKey: false)
        XCTAssertNil(profile.syncPublicKey)
        XCTAssertFalse(profile.syncKeyEnabled)
        XCTAssertNil(try syncKeys.load())
        let request = try XCTUnwrap(node.seen.first { $0.path == "participants/register" })
        XCTAssertFalse(request.syncSignature)
        XCTAssertNil(request.body["sync_public_key"], "поле не передается")
        XCTAssertNil(try loadSyncKey(for: profile, syncKeys: syncKeys))
    }

    /// Профиль, сохраненный до этапа E, читается без поля ключа синхронизации.
    func testOldProfileDecodes() throws {
        let profile = ParticipantProfile(nodeURL: URL(string: "https://node")!, participantId: UUID(), name: "А",
                                         certificate: Data(count: 4), nodePublicKey: Data(count: 4), registeredAt: 1)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(profile))
                                 as? [String: Any])
        json["syncPublicKey"] = nil
        try secrets.write(try JSONSerialization.data(withJSONObject: json), for: ProfileStore.account)
        XCTAssertEqual(try profiles.load(), profile)
        XCTAssertNil(try profiles.load()?.syncPublicKey)
    }

    // MARK: Включение у уже зарегистрированных

    func testEnableSyncKeyForRegisteredParticipant() async throws {
        let profile = try await register(withSyncKey: false)
        let payment = try XCTUnwrap(try keys.load())

        let updated = try await enableSyncKey(client: client, profiles: profiles, paymentKey: payment,
                                              syncKeys: syncKeys)
        let sync = try XCTUnwrap(try syncKeys.load())
        XCTAssertEqual(updated.syncPublicKey, sync.publicKey)
        XCTAssertEqual(updated.participantId, profile.participantId)
        XCTAssertEqual(updated.certificate, profile.certificate)
        XCTAssertEqual(try profiles.load(), updated)
        XCTAssertEqual(node.participants[profile.participantId]?.syncKey, sync.publicKey)

        let request = try XCTUnwrap(node.seen.last)
        XCTAssertEqual(request.path, "participants/sync-key")
        XCTAssertEqual(request.key, "payment")
        XCTAssertTrue(request.syncSignature)

        // Повтор (например, ответ потерялся) привязывает тот же ключ устройства.
        _ = try await enableSyncKey(client: client, profiles: profiles, paymentKey: payment, syncKeys: syncKeys)
        XCTAssertEqual(try syncKeys.load()?.publicKey, sync.publicKey)
    }

    func testEnableSyncKeyNeedsRegistration() async throws {
        do {
            _ = try await enableSyncKey(client: client, profiles: profiles, paymentKey: SoftwareSigner(),
                                        syncKeys: syncKeys)
            XCTFail("включение без регистрации")
        } catch {
            XCTAssertEqual(error as? SyncKeyError, .notRegistered)
        }
        XCTAssertTrue(node.seen.isEmpty)
    }

    /// Привязка к чужому участнику: ошибка узла, профиль не меняется.
    func testBindSyncKeyForUnknownParticipant() async throws {
        _ = try await register(withSyncKey: false)
        let payment = try XCTUnwrap(try keys.load())
        let other = SoftwareSigner()
        do {
            _ = try await client.bindSyncKey(participantId: UUID(), syncKey: other, signer: payment)
            XCTFail("чужой участник")
        } catch let error as NodeClientError {
            XCTAssertEqual(error.code, "participant_not_found")
        }
        XCTAssertNil(try profiles.load()?.syncPublicKey)
    }

    // MARK: Синхронизация

    @MainActor
    func testSyncWithSyncKeyAgainstMock() async throws {
        let profile = try await register(withSyncKey: true)
        let sync = try XCTUnwrap(try loadSyncKey(for: profile, syncKeys: syncKeys))
        let state = InMemorySyncStateStore()
        let synchronizer = Synchronizer(transport: client, journal: Journal(storage: InMemoryJournalStorage()),
                                        profiles: profiles, state: state)
        let outcome = try await synchronizer.run(profile: profile, key: .sync(sync), now: node.now)
        XCTAssertEqual(node.seen.last?.path, "sync")
        XCTAssertEqual(node.seen.last?.key, "sync")
        XCTAssertFalse(node.seen.last?.syncSignature ?? true)
        XCTAssertNotNil(outcome.certificate)
        XCTAssertEqual(outcome.nextClearingAt, node.nextClearingAt)
        XCTAssertEqual(state.load().nextClearingAt, node.nextClearingAt)
        let info = try await client.nodeInfo()
        XCTAssertEqual(info.nextClearingAt, node.nextClearingAt)
    }

    /// Ключ синхронизации не привязан на узле: ошибка sync_key_not_set, приложение
    /// синхронизирует ключом платежей.
    @MainActor
    func testSyncKeyNotSetOnNode() async throws {
        let profile = try await register(withSyncKey: false)
        let stray = try syncKeys.create()
        XCTAssertNil(try loadSyncKey(for: profile, syncKeys: syncKeys), "ключ не привязан на узле")
        let synchronizer = Synchronizer(transport: client, journal: Journal(storage: InMemoryJournalStorage()),
                                        profiles: profiles, state: InMemorySyncStateStore())
        do {
            _ = try await synchronizer.run(profile: profile, key: .sync(stray), now: node.now)
            XCTFail("узел принял непривязанный ключ")
        } catch let error as NodeClientError {
            XCTAssertEqual(error.code, "sync_key_not_set")
        }
        let outcome = try await synchronizer.run(profile: profile, signer: try XCTUnwrap(try keys.load()),
                                                 now: node.now)
        XCTAssertEqual(node.seen.last?.key, "payment")
        XCTAssertNotNil(outcome.certificate)
    }

    /// Расписание выключено или узел старше этапа E: next_clearing_at = null или поля нет.
    func testNextClearingAtOptional() async throws {
        node.nextClearingAt = nil
        let info = try await client.nodeInfo()
        XCTAssertNil(info.nextClearingAt)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let old = #"{"protocol_version": 1, "node_public_key": "AA==", "cert_validity_days": 7, "server_time": 1}"#
        XCTAssertNil(try decoder.decode(NodeInfo.self, from: Data(old.utf8)).nextClearingAt)
    }

    // MARK: Сброс

    func testDeleteRegistrationRemovesBothKeys() async throws {
        _ = try await register(withSyncKey: true)
        try deleteRegistration(profiles: profiles, keys: keys)
        XCTAssertNil(try profiles.load())
        XCTAssertNil(try keys.load())
        XCTAssertNil(try syncKeys.load())
    }

    func testSignedHeaders() throws {
        let challenge = Challenge(challengeId: UUID(), nonce: Data(count: 32), expiresAt: 0)
        let payment = SoftwareSigner(), sync = SoftwareSigner()
        let body = Data("{}".utf8)
        let message = RequestSigning.message(nonce: challenge.nonce, body: body)

        let withProof = try NodeClient.signedHeaders(challenge: challenge, body: body, key: .payment(payment),
                                                     syncProof: sync)
        XCTAssertEqual(withProof["X-Key"], "payment")
        XCTAssertEqual(withProof["X-Challenge-Id"], challenge.challengeId.uuidString.lowercased())
        XCTAssertTrue(ProtocolCrypto.verify(publicKey: payment.publicKey, message: message,
                                            signature: Data(base64Encoded: withProof["X-Signature"]!)!))
        XCTAssertTrue(ProtocolCrypto.verify(publicKey: sync.publicKey, message: message,
                                            signature: Data(base64Encoded: withProof["X-Sync-Signature"]!)!))

        let bySync = try NodeClient.signedHeaders(challenge: challenge, body: body, key: .sync(sync), syncProof: nil)
        XCTAssertEqual(bySync["X-Key"], "sync")
        XCTAssertNil(bySync["X-Sync-Signature"])
        XCTAssertTrue(ProtocolCrypto.verify(publicKey: sync.publicKey, message: message,
                                            signature: Data(base64Encoded: bySync["X-Signature"]!)!))
    }
}
