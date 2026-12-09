import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientQR

final class QRCodeTests: XCTestCase {
    func testPayeeContentMatchesReference() throws {
        // test-vectors/formats.json, payee_codes[0].
        let id = UUID(uuidString: "129dfefa-6a32-4e2b-9288-6ce81e2e4721")!
        let text = try QRContent.payee(id: id, name: "Кофейня «Утро»")
        XCTAssertEqual(text, "ARKd_vpqMk4rkohs6B4uRyHQmtC-0YTQtdC50L3RjyDCq9Cj0YLRgNC-wrs")
        guard case let .payee(code) = try QRContent.parse(text) else { return XCTFail() }
        XCTAssertEqual(code.payeeId, id)
        XCTAssertEqual(code.shortCode, "129D")
    }

    func testParseKinds() throws {
        let signer = SoftwareSigner()
        var cert = Certificate(serial: 1, participantId: UUID(), publicKey: signer.publicKey, spendCap: 100,
                               validFrom: 0, validUntil: 100)
        cert.signature = ProtocolCrypto.normalizeLowS(try signer.sign(try cert.body()))
        let tx = try createPayment(signer: signer, certificate: cert, lastTransaction: nil, payeeId: UUID(),
                                   amount: 10, now: 50)
        let text = try TransactionCode(transaction: tx, certificate: cert).toQR()
        guard case let .transaction(code) = try QRContent.parse(text) else { return XCTFail() }
        XCTAssertEqual(code.transaction, tx)
        XCTAssertThrowsError(try QRContent.parse(Base64URL.encode(Data([0x07, 1, 2]))))
        XCTAssertThrowsError(try QRContent.parse("не base64"))
    }

    #if canImport(CoreImage)
    /// Сгенерированный код читается обратно (на Mac).
    func testImageRoundTrip() throws {
        let payee = try QRContent.payee(id: UUID(), name: "Иван")
        let tx = String(repeating: "A", count: 470)
        for (text, correction) in [(payee, QRCorrection.medium), (tx, .low)] {
            let image = try XCTUnwrap(QRImage.make(text, correction: correction))
            XCTAssertGreaterThan(image.width, 200)
            XCTAssertEqual(QRImage.read(image), [text])
        }
    }
    #endif
}
