import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientQR

final class QRCodeTests: XCTestCase {
    func testPayeeContentMatchesReference() throws {
        // Значение из test-vectors/formats.json.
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
    /// Построенный QR-код читается обратно с картинки.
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

final class QRScanFilterTests: XCTestCase {
    private let payeeId = UUID(uuidString: "129dfefa-6a32-4e2b-9288-6ce81e2e4721")!

    func testAcceptsExpectedKind() throws {
        let payee = try QRContent.payee(id: payeeId, name: "Кофейня")
        var filter = QRScanFilter(expected: [.payee])
        guard case let .accepted(scanned, text) = filter.check(["https://example.com", payee]) else {
            return XCTFail("код получателя не принят")
        }
        XCTAssertEqual(text, payee)
        XCTAssertEqual(scanned.kind, .payee)
        guard case let .payee(code) = scanned else { return XCTFail() }
        XCTAssertEqual(code.payeeId, payeeId)
    }

    func testRejectsWrongKindOnce() throws {
        let payee = try QRContent.payee(id: payeeId, name: "Кофейня")
        var filter = QRScanFilter(expected: [.transaction])
        XCTAssertEqual(filter.check([payee]), .rejected("Это код получателя, а нужен код платежа"))
        // Тот же код на следующих кадрах не вызывает новой подсказки.
        XCTAssertEqual(filter.check([payee]), .ignored)
        XCTAssertEqual(filter.check([]), .ignored)
        filter.reset()
        XCTAssertEqual(filter.check([payee]), .rejected("Это код получателя, а нужен код платежа"))
    }

    func testRejectsForeignCodes() {
        var filter = QRScanFilter()
        XCTAssertEqual(filter.check(["https://example.com"]), .rejected("Этот QR-код не относится к приложению"))
        XCTAssertEqual(filter.check(["AAAA"]), .rejected("Этот QR-код не относится к приложению"))
        XCTAssertEqual(filter.check(["AAAA"]), .ignored)
    }
}
