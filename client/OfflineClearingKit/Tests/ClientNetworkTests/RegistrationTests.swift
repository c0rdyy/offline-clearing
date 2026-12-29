// Регистрация участника. Тесты с работающим узлом выполняются, если заданы его адрес
// и свежие коды регистрации:
//
//   OC_NODE_URL=http://127.0.0.1:8000 OC_REG_CODES=ABCD2345,EFGH6789 swift test
import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientCrypto
@testable import ClientNetwork

final class RegistrationTests: XCTestCase {
    func testMoney() {
        XCTAssertEqual(Money.parseRubles("150"), 15000)
        XCTAssertEqual(Money.parseRubles("150,5"), 15050)
        XCTAssertEqual(Money.parseRubles(" 1 500.75 ₽"), 150075)
        XCTAssertEqual(Money.parseRubles("0,01"), 1)
        for bad in ["", "0", "1,234", "abc", "1.2.3", "-5", ",5", "92233720368547758,08"] {
            XCTAssertNil(Money.parseRubles(bad), bad)
        }
        XCTAssertEqual(Money.format(150075), "1\u{202F}500,75 ₽")
        XCTAssertEqual(Money.format(100_000_000), "1\u{202F}000\u{202F}000 ₽")
        XCTAssertEqual(Money.format(5), "0,05 ₽")
    }

    func testInputParsing() {
        XCTAssertEqual(normalizeRegistrationCode("abcd-2345"), "ABCD2345")
        XCTAssertEqual(normalizeRegistrationCode(" AB CD 23 45 "), "ABCD2345")
        XCTAssertNil(normalizeRegistrationCode("ABC"))
        XCTAssertEqual(NodeClient.url(from: "192.168.1.10")?.absoluteString, "https://192.168.1.10")
        XCTAssertEqual(NodeClient.url(from: "http://127.0.0.1:8000/")?.absoluteString, "http://127.0.0.1:8000")
        XCTAssertNil(NodeClient.url(from: "ftp://x"))
        XCTAssertNil(NodeClient.url(from: "  "))
    }

    func testProfileStoreRoundTrip() throws {
        let profiles = ProfileStore(store: InMemorySecretStore())
        XCTAssertNil(try profiles.load())
        let profile = ParticipantProfile(nodeURL: URL(string: "https://mac.local")!, participantId: UUID(),
                                         name: "Кофейня", certificate: Data(repeating: 1, count: 174),
                                         nodePublicKey: Data(repeating: 4, count: 65), registeredAt: 10)
        try profiles.save(profile)
        XCTAssertEqual(try profiles.load(), profile)
        try profiles.delete()
        XCTAssertNil(try profiles.load())
    }

    func testValidationBeforeNetwork() async throws {
        // По этому адресу никто не отвечает, значит ошибки ввода найдены до обращения к сети.
        let client = NodeClient(baseURL: URL(string: "http://127.0.0.1:9")!)
        let keys = DeviceKeyManager(store: InMemorySecretStore(), allowSoftwareKey: true)
        let profiles = ProfileStore(store: InMemorySecretStore())
        for (name, code, amount, expected) in [
            ("", "ABCD2345", Int64(100), RegistrationError.invalidName),
            (String(repeating: "я", count: 17), "ABCD2345", 100, .invalidName),
            ("Иван", "ABCD2345", 0, .invalidAmount),
            ("Иван", "ABC", 100, .invalidCode),
        ] {
            do {
                _ = try await registerParticipant(client: client, keys: keys, profiles: profiles, name: name,
                                                  code: code, reserveAmount: amount)
                XCTFail("ожидалась ошибка \(expected)")
            } catch {
                XCTAssertEqual(error as? RegistrationError, expected)
            }
        }
        do {
            _ = try await client.nodeInfo()
            XCTFail("узла нет")
        } catch let error as NodeClientError {
            guard case .transport = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: С работающим узлом

    private func node() throws -> (URL, [String]) {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["OC_NODE_URL"].flatMap(URL.init(string:)), !url.absoluteString.isEmpty else {
            throw XCTSkip("OC_NODE_URL не задан: тесты с узлом пропущены")
        }
        return (url, (env["OC_REG_CODES"] ?? "").split(separator: ",").map(String.init))
    }

    func testNodeInfoAndChallenge() async throws {
        let (url, _) = try node()
        let client = NodeClient(baseURL: url)
        let info = try await client.nodeInfo()
        XCTAssertEqual(info.protocolVersion, 1)
        XCTAssertNotNil(ProtocolCrypto.loadPublicKey(info.nodePublicKey))
        let challenge = try await client.challenge()
        XCTAssertEqual(challenge.nonce.count, 32)
    }

    func testRegistrationAgainstNode() async throws {
        let (url, codes) = try node()
        try XCTSkipIf(codes.count < 2, "нужны два кода в OC_REG_CODES")
        let client = NodeClient(baseURL: url)
        let keys = DeviceKeyManager(store: InMemorySecretStore(), allowSoftwareKey: true)
        let profiles = ProfileStore(store: InMemorySecretStore())

        // Неверный код: узел отказывает, а созданный ключ остается для следующей попытки.
        do {
            _ = try await registerParticipant(client: client, keys: keys, profiles: profiles, name: "Тест",
                                              code: "ZZZZ2222", reserveAmount: 10_000)
            XCTFail("неверный код принят")
        } catch let error as NodeClientError {
            XCTAssertEqual(error.code, "invalid_code")
        }
        let key = try XCTUnwrap(try keys.load())

        // Резерв больше суммы на счете.
        do {
            _ = try await registerParticipant(client: client, keys: keys, profiles: profiles, name: "Тест",
                                              code: codes[1], reserveAmount: Int64.max / 2)
            XCTFail("резерв больше счета принят")
        } catch let error as NodeClientError {
            XCTAssertTrue(["insufficient_funds", "invalid_amount"].contains(error.code ?? ""), "\(error)")
        }

        let profile = try await registerParticipant(client: client, keys: keys, profiles: profiles,
                                                    name: "Кофейня «Утро»", code: codes[0].lowercased(),
                                                    reserveAmount: 150_000)
        let cert = try profile.parsedCertificate()
        XCTAssertEqual(cert.publicKey, key.publicKey)
        XCTAssertEqual(cert.spendCap, 150_000)
        XCTAssertEqual(cert.participantId, profile.participantId)
        XCTAssertTrue(cert.signatureValid(nodePublicKey: profile.nodePublicKey))
        XCTAssertEqual(try profiles.load(), profile)

        // Повторная регистрация на том же устройстве отклоняется без обращения к сети.
        do {
            _ = try await registerParticipant(client: client, keys: keys, profiles: profiles, name: "Тест",
                                              code: codes[1], reserveAmount: 100)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? RegistrationError, .alreadyRegistered)
        }

        // Ключ уже занят другим участником. Код регистрации при этом не расходуется.
        do {
            _ = try await registerParticipant(client: client, keys: keys, profiles: ProfileStore(store: InMemorySecretStore()),
                                              name: "Тест", code: codes[1], reserveAmount: 100)
            XCTFail("повторная регистрация ключа принята")
        } catch let error as NodeClientError {
            XCTAssertEqual(error.code, "key_in_use")
        }

        // Платеж под выданным сертификатом проходит проверку получателя.
        let tx = try createPayment(signer: key, certificate: cert, lastTransaction: nil, payeeId: UUID(),
                                   amount: 5_000, now: max(cert.validFrom, profile.registeredAt))
        _ = try verifyIncoming(code: TransactionCode(transaction: tx, certificate: cert),
                               nodePublicKey: profile.nodePublicKey, ownId: tx.payeeId,
                               now: tx.createdAt, journal: ReceiverJournal())
    }
}
