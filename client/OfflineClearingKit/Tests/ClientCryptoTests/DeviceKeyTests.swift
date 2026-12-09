import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientCrypto

/// Ключ, который всегда отдает подпись с большим s, как иногда делает Secure Enclave.
private struct HighSSigner: TransactionSigner {
    let inner = SoftwareSigner()
    var publicKey: Data { inner.publicKey }

    func sign(_ message: Data) throws -> Data {
        let low = ProtocolCrypto.normalizeLowS(try inner.sign(message))
        return low.prefix(32) + ProtocolCrypto.subtract(ProtocolCrypto.curveOrder, low.suffix(32))
    }
}

final class DeviceKeyTests: XCTestCase {
    func testSoftwareKeyOnlyWhenAllowed() throws {
        let store = InMemorySecretStore()
        if !DeviceKeyManager.secureEnclaveAvailable {
            XCTAssertNil(DeviceKeyManager(store: store, allowSoftwareKey: false).kindToCreate)
            XCTAssertThrowsError(try DeviceKeyManager(store: store, allowSoftwareKey: false).create()) {
                XCTAssertEqual($0 as? DeviceKeyError, .secureEnclaveUnavailable)
            }
        }
        // Программный ключ, сохраненный в отладке, не загружается в сборке без разрешения.
        let debug = DeviceKeyManager(store: store, allowSoftwareKey: true)
        if !DeviceKeyManager.secureEnclaveAvailable {
            XCTAssertEqual(try debug.create().kind, .software)
            XCTAssertThrowsError(try DeviceKeyManager(store: store, allowSoftwareKey: false).load())
        }
    }

    func testCreateLoadDelete() throws {
        try XCTSkipIf(DeviceKeyManager.secureEnclaveAvailable, "на устройстве с Secure Enclave проверяется в приложении")
        let store = InMemorySecretStore()
        let manager = DeviceKeyManager(store: store, allowSoftwareKey: true)
        XCTAssertNil(try manager.load())
        let created = try manager.create()
        XCTAssertEqual(created.publicKey.count, 65)
        XCTAssertThrowsError(try manager.create()) { XCTAssertEqual($0 as? DeviceKeyError, .alreadyExists) }

        let loaded = try XCTUnwrap(try manager.load())
        XCTAssertEqual(loaded.publicKey, created.publicKey)
        let message = Data("проверка".utf8)
        let signature = try loaded.signNormalized(message)
        XCTAssertTrue(ProtocolCrypto.verify(publicKey: created.publicKey, message: message, signature: signature))

        try manager.delete()
        XCTAssertNil(try manager.load())
    }

    func testCorruptedRecord() throws {
        let store = InMemorySecretStore()
        try store.write(Data([9, 1, 2]), for: DeviceKeyManager.account)
        XCTAssertThrowsError(try DeviceKeyManager(store: store, allowSoftwareKey: true).load()) {
            XCTAssertEqual($0 as? DeviceKeyError, .corrupted)
        }
    }

    /// Подпись с большим s (как от Secure Enclave) после createPayment и
    /// RequestSigning становится малой и проходит строгую проверку.
    func testHighSIsNormalized() throws {
        let signer = HighSSigner()
        let message = Data("abc".utf8)
        let raw = try signer.sign(message)
        XCTAssertFalse(ProtocolCrypto.isLowS(raw))
        XCTAssertFalse(ProtocolCrypto.verify(publicKey: signer.publicKey, message: message, signature: raw))

        let node = SoftwareSigner()
        let now: Int64 = 1_765_003_600
        var cert = Certificate(serial: 7, participantId: UUID(), publicKey: signer.publicKey, spendCap: 1000,
                               validFrom: now - 10, validUntil: now + 100)
        cert.signature = ProtocolCrypto.normalizeLowS(try node.sign(try cert.body()))
        let tx = try createPayment(signer: signer, certificate: cert, lastTransaction: nil, payeeId: UUID(),
                                   amount: 10, now: now)
        XCTAssertTrue(ProtocolCrypto.isLowS(tx.signature))
        XCTAssertTrue(ProtocolCrypto.verify(publicKey: signer.publicKey, message: try tx.body(), signature: tx.signature))

        let header = try RequestSigning.signatureHeader(signer: signer, nonce: Data(count: 32), body: Data())
        XCTAssertTrue(ProtocolCrypto.isLowS(Data(base64Encoded: header)!))
    }
}

final class BenchmarkKeyTests: XCTestCase {
    /// Ключ для замеров подписывает платежи и не сохраняется в хранилище.
    func testBenchmarkKeySignsPayments() throws {
        let key = try DeviceKeyManager.makeBenchmarkKey()
        XCTAssertEqual(key.kind, DeviceKeyManager.secureEnclaveAvailable ? .secureEnclave : .software)
        let timings = try ProtocolBenchmark.run(signer: key, iterations: 3)
        XCTAssertTrue(timings.allSatisfy(\.passed))
    }
}
