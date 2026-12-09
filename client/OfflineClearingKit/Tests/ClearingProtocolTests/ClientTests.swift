// Проверки, которых нет в общих векторах: журнал клиента, квитанция, подпись запросов.
import Foundation
import XCTest
@testable import ClearingProtocol

final class ClientTests: XCTestCase {
    func keys() throws -> JSON { try Vectors.load("keys.json") }

    /// Журнал, собранный через JournalEntry.append, совпадает с цепочкой эталона (node.json, «full»).
    func testJournalAppendMatchesReference() throws {
        let chain = try Vectors.load("node.json").list("journal_chains").first { $0["name"] as? String == "full" }!
        var prev: JournalEntry?
        for e in chain.list("entries") {
            let entry = try JournalEntry.append(after: prev, direction: Direction(rawValue: e["direction"] as! String)!,
                                                tx: hex(e["tx"]), recordedAt: int64(e["recorded_at"]))
            XCTAssertEqual(entry.index, int64(e["index"]))
            XCTAssertEqual(entry.entryHash.hex, e["entry_hash"] as? String)
            prev = entry
        }
    }

    /// Квитанция, подписанная эталоном на Python (sign_receipt, RFC 6979).
    func testReceiptFromReference() throws {
        let raw = hex("0152064f53531b2949048f979df2ddb4516e000000000000000380cd9067c1ace9c1a2592ce4602c134ec619b1001f92b7d5d1aa896fc58f59bc000000006933ea504c72d58a7347865eef435ab59d9a09411dad9276c37ac1d89dbf8f1285b5c008063e6defb478ee90d83bfc36a9f3615bb1ca3e28cb359b68ce54b07f007e0fe3")
        let keys = try keys()
        let nodePub = hex(keys.dict("node")["public_key"])
        let receipt = try SyncReceipt(bytes: raw)
        XCTAssertEqual(receipt.participantId, uuid(keys.dict("participants").dict("A")["id"]))
        XCTAssertEqual(receipt.entryCount, 3)
        XCTAssertEqual(receipt.acceptedUpToIndex, 2)
        XCTAssertEqual(receipt.lastEntryHash.hex, "80cd9067c1ace9c1a2592ce4602c134ec619b1001f92b7d5d1aa896fc58f59bc")
        XCTAssertEqual(receipt.issuedAt, 1765010000)
        XCTAssertEqual(try receipt.toBytes(), raw)
        XCTAssertTrue(receipt.signatureValid(nodePublicKey: nodePub))

        var forged = receipt
        forged.entryCount = 4
        XCTAssertFalse(forged.signatureValid(nodePublicKey: nodePub))
        var wrongKind = raw
        wrongKind[1] = 0x01
        XCTAssertThrowsError(try SyncReceipt(bytes: wrongKind))
    }

    func testRequestSignature() throws {
        let a = try keys().dict("participants").dict("A")
        let signer = try SoftwareSigner(privateScalar: hex(a["private_scalar"]))
        let nonce = Data((0..<32).map { UInt8($0) })
        let body = Data(#"{"from_index":0}"#.utf8)
        let header = try RequestSigning.signatureHeader(signer: signer, nonce: nonce, body: body)
        let signature = try XCTUnwrap(Data(base64Encoded: header))
        XCTAssertTrue(ProtocolCrypto.isLowS(signature))
        XCTAssertTrue(ProtocolCrypto.verify(publicKey: signer.publicKey,
                                            message: nonce + ProtocolCrypto.sha256(body), signature: signature))
        XCTAssertFalse(ProtocolCrypto.verify(publicKey: signer.publicKey,
                                             message: nonce + ProtocolCrypto.sha256(body + Data([0x20])),
                                             signature: signature))
    }

    /// Платеж от Swift принимает получатель на Swift, повтор отклоняется (сценарий C7–C8 без UI).
    func testPaymentRoundTrip() throws {
        let keys = try keys()
        let a = keys.dict("participants").dict("A"), b = keys.dict("participants").dict("B")
        let signer = try SoftwareSigner(privateScalar: hex(a["private_scalar"]))
        let cert = try Certificate(bytes: hex(a.dict("certificate")["raw"]))
        let now: Int64 = 1765003600
        var journal = ReceiverJournal()
        var last: Transaction?
        for amount: Int64 in [100, 2500, 40] {
            let tx = try createPayment(signer: signer, certificate: cert, lastTransaction: last,
                                       payeeId: uuid(b["id"]), amount: amount, now: now)
            let qr = try TransactionCode(transaction: tx, certificate: cert).toQR()
            let code = try verifyIncoming(qr: qr, nodePublicKey: hex(keys.dict("node")["public_key"]),
                                          ownId: uuid(b["id"]), now: now + 60, journal: journal)
            journal.record(code.transaction)
            XCTAssertThrowsError(try verifyIncoming(qr: qr, nodePublicKey: hex(keys.dict("node")["public_key"]),
                                                    ownId: uuid(b["id"]), now: now + 60, journal: journal)) {
                XCTAssertEqual(($0 as? Rejected)?.code, .duplicate)
            }
            last = tx
        }
        XCTAssertEqual(last?.seq, 3)
        XCTAssertEqual(availableLimit(certificate: cert, lastTransaction: last), 100_000 - 2640)
    }

    func testBase64URL() throws {
        XCTAssertEqual(Base64URL.encode(Data([0xfb, 0xff])), "-_8")
        XCTAssertEqual(try Base64URL.decode("-_8"), Data([0xfb, 0xff]))
        XCTAssertEqual(try Base64URL.decode("-_8="), Data([0xfb, 0xff]))
        XCTAssertThrowsError(try Base64URL.decode("+/8"))
        XCTAssertThrowsError(try Base64URL.decode(""))
        XCTAssertThrowsError(try Base64URL.decode("A"))
    }

    func testLowSArithmetic() {
        let n = ProtocolCrypto.curveOrder
        let one = Data(repeating: 0, count: 31) + Data([1])
        // n − 1 → 1
        let sig = Data(repeating: 7, count: 32) + ProtocolCrypto.subtract(n, one)
        XCTAssertEqual(ProtocolCrypto.normalizeLowS(sig).suffix(32), one)
        XCTAssertEqual(ProtocolCrypto.normalizeLowS(Data(repeating: 7, count: 32) + one).suffix(32), one)
    }
}
