// Пополнение резерва: проверка сертификата из ответа узла и сохранение профиля.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ClearingProtocol
@testable import ClientCrypto
@testable import ClientNetwork

/// Отвечает на вызовы и пополнение; сертификат в ответе задает тест.
private final class TopUpNodeProtocol: URLProtocol {
    static var certificate: Data?
    static var topUpRequests = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var status = 200
        var object: [String: Any]
        if request.url!.path.hasSuffix("/challenges") {
            object = ["challenge_id": UUID().uuidString, "nonce": Data(count: 32).base64EncodedString(),
                      "expires_at": 1_760_000_120]
        } else if let certificate = Self.certificate {
            Self.topUpRequests += 1
            object = ["certificate": ["certificate": certificate.base64EncodedString(), "serial": 2,
                                      "spend_cap": 0, "valid_from": 0, "valid_until": 0] as [String: Any],
                      "balance": 700, "reserved": 1_300]
        } else {
            Self.topUpRequests += 1
            status = 409
            object = ["code": "insufficient_funds", "message": "На счете недостаточно средств: доступно 10,00 ₽"]
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class TopUpTests: XCTestCase {
    private let now: Int64 = 1_760_000_000
    private let nodeKey = SoftwareSigner()
    private let key = SoftwareSigner()
    private let participantId = UUID()
    private var profiles: ProfileStore!
    private var profile: ParticipantProfile!
    private var client: NodeClient!

    override func setUpWithError() throws {
        TopUpNodeProtocol.certificate = nil
        TopUpNodeProtocol.topUpRequests = 0
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TopUpNodeProtocol.self]
        client = NodeClient(baseURL: URL(string: "https://node.test")!,
                            session: URLSession(configuration: configuration))
        profiles = ProfileStore(store: InMemorySecretStore())
        profile = ParticipantProfile(nodeURL: client.baseURL, participantId: participantId, name: "Артем",
                                     certificate: try certificate(cap: 1_000), nodePublicKey: nodeKey.publicKey,
                                     registeredAt: now)
        try profiles.save(profile)
    }

    private func certificate(cap: Int64, participant: UUID? = nil, publicKey: Data? = nil,
                             signedBy signer: SoftwareSigner? = nil) throws -> Data {
        var cert = Certificate(serial: 2, participantId: participant ?? participantId,
                               publicKey: publicKey ?? key.publicKey, spendCap: cap,
                               validFrom: now - 60, validUntil: now + 86_400)
        cert.signature = ProtocolCrypto.normalizeLowS(try (signer ?? nodeKey).sign(try cert.body()))
        return try cert.toBytes()
    }

    private func topUp(_ amount: Int64) async throws -> TopUpResult {
        try await topUpReserve(client: client, profiles: profiles, profile: profile, signer: key, amount: amount)
    }

    private func assertRejected(_ message: String, line: UInt = #line) async throws {
        do {
            _ = try await topUp(300)
            XCTFail("ответ узла принят", line: line)
        } catch let error as NodeClientError {
            XCTAssertEqual(error, .invalidResponse(message), line: line)
        }
        XCTAssertEqual(try profiles.load(), profile, line: line)
    }

    func testNewCertificateIsSaved() async throws {
        TopUpNodeProtocol.certificate = try certificate(cap: 1_300)
        let result = try await topUp(300)
        XCTAssertEqual(result.certificate.spendCap, 1_300)
        XCTAssertEqual(result.balance, 700)
        XCTAssertEqual(result.reserved, 1_300)
        XCTAssertEqual(try profiles.load()?.certificate, TopUpNodeProtocol.certificate)
    }

    func testAmountIsCheckedBeforeRequest() async throws {
        for amount in [Int64(0), -1] {
            do {
                _ = try await topUp(amount)
                XCTFail("сумма \(amount) принята")
            } catch let error as TopUpError {
                XCTAssertEqual(error, .invalidAmount)
            }
        }
        XCTAssertEqual(TopUpNodeProtocol.topUpRequests, 0)
    }

    func testInsufficientFundsKeepsProfile() async throws {
        do {
            _ = try await topUp(300)
            XCTFail("пополнение без средств")
        } catch let error as NodeClientError {
            XCTAssertEqual(error.code, "insufficient_funds")
        }
        XCTAssertEqual(try profiles.load(), profile)
    }

    func testCertificateOfAnotherNodeRejected() async throws {
        TopUpNodeProtocol.certificate = try certificate(cap: 1_300, signedBy: SoftwareSigner())
        try await assertRejected("сертификат не подписан ключом узла")
    }

    func testCertificateOfAnotherParticipantRejected() async throws {
        TopUpNodeProtocol.certificate = try certificate(cap: 1_300, participant: UUID())
        try await assertRejected("сертификат выдан не этому устройству")
        TopUpNodeProtocol.certificate = try certificate(cap: 1_300, publicKey: SoftwareSigner().publicKey)
        try await assertRejected("сертификат выдан не этому устройству")
    }

    func testCapMustGrowByAmount() async throws {
        TopUpNodeProtocol.certificate = try certificate(cap: 1_299)
        try await assertRejected("предел в сертификате не вырос на сумму пополнения")
    }
}
