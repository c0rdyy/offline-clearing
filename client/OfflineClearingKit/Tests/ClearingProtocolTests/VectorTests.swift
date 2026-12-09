// Модуль протокола на Swift против эталона на Python: те же векторы, что
// и в protocol/tests/test_vectors.py (T-3, этап C1).
import Foundation
import XCTest
@testable import ClearingProtocol

final class VectorTests: XCTestCase {
    var keys: JSON!

    override func setUpWithError() throws {
        keys = try Vectors.load("keys.json")
    }

    func participant(_ name: String) -> JSON { keys.dict("participants").dict(name) }

    // MARK: keys.json

    func testKeys() throws {
        let node = keys.dict("node")
        var all = [node]
        for name in ["A", "B", "C"] { all.append(participant(name)) }
        for k in all {
            let signer = try SoftwareSigner(privateScalar: hex(k["private_scalar"]))
            XCTAssertEqual(signer.publicKey.hex, k["public_key"] as? String)
        }
        let nodePub = hex(node["public_key"])
        for name in ["A", "B", "C"] {
            let p = participant(name)
            let cert = try Certificate(bytes: hex(p.dict("certificate")["raw"]))
            XCTAssertEqual(cert.participantId, uuid(p["id"]))
            XCTAssertTrue(cert.signatureValid(nodePublicKey: nodePub), name)
        }
    }

    // MARK: crypto.json

    func testCrypto() throws {
        let data = try Vectors.load("crypto.json")
        XCTAssertEqual(ProtocolCrypto.curveOrder.hex, data["curve_order"] as? String)
        XCTAssertEqual(ProtocolCrypto.halfOrder.hex, data["half_order"] as? String)
        for (i, c) in data.list("signatures").enumerated() {
            let msg = hex(c["message"]), sig = hex(c["signature"])
            XCTAssertEqual(ProtocolCrypto.verify(publicKey: hex(c["public_key"]), message: msg, signature: sig),
                           c["valid"] as? Bool, "случай \(i) \(c["reason"] ?? "")")
            if let sha = c["sha256"] as? String {
                XCTAssertEqual(ProtocolCrypto.sha256(msg).hex, sha)
            }
            if let der = c["der"] as? String {
                XCTAssertEqual(try ProtocolCrypto.rawToDER(sig).hex, der, "случай \(i)")
                XCTAssertEqual(try ProtocolCrypto.derToRaw(hex(der)), sig, "случай \(i)")
            }
            if let normalized = c["normalized"] as? String {
                XCTAssertFalse(ProtocolCrypto.isLowS(sig))
                XCTAssertEqual(ProtocolCrypto.normalizeLowS(sig).hex, normalized, "случай \(i)")
                XCTAssertTrue(ProtocolCrypto.isLowS(hex(normalized)))
                // Нормализованная подпись проходит проверку тем же ключом.
                XCTAssertTrue(ProtocolCrypto.verify(publicKey: hex(c["public_key"]), message: msg,
                                                    signature: hex(normalized)), "случай \(i)")
            }
        }
    }

    // MARK: formats.json

    func testFormats() throws {
        let data = try Vectors.load("formats.json")
        let sizes = data.dict("sizes")
        XCTAssertEqual(Certificate.size, sizes["certificate"] as? Int)
        XCTAssertEqual(Transaction.size, sizes["transaction"] as? Int)
        XCTAssertEqual(TransactionCode.size, sizes["transaction_code"] as? Int)
        XCTAssertEqual(QRType.maxBytes, sizes["qr_max_bytes"] as? Int)

        for c in data.list("certificates") {
            let cert = try Certificate(bytes: hex(c["raw"]))
            XCTAssertEqual(try cert.body().hex, c["body"] as? String)
            XCTAssertEqual(try cert.toBytes().hex, c["raw"] as? String)
            XCTAssertEqual(cert.serial, UInt32(c["serial"] as! Int))
            XCTAssertEqual(cert.participantId, uuid(c["participant_id"]))
            XCTAssertEqual(cert.publicKey.hex, c["public_key"] as? String)
            XCTAssertEqual(cert.spendCap, int64(c["spend_cap"]))
            XCTAssertEqual(cert.validFrom, int64(c["valid_from"]))
            XCTAssertEqual(cert.validUntil, int64(c["valid_until"]))
            let rebuilt = Certificate(serial: UInt32(c["serial"] as! Int), participantId: uuid(c["participant_id"]),
                                      publicKey: hex(c["public_key"]), spendCap: int64(c["spend_cap"]),
                                      validFrom: int64(c["valid_from"]), validUntil: int64(c["valid_until"]),
                                      signature: hex(c["signature"]))
            XCTAssertEqual(rebuilt, cert)
        }

        for t in data.list("transactions") {
            let tx = try Transaction(bytes: hex(t["raw"]))
            XCTAssertEqual(try tx.body().hex, t["body"] as? String)
            XCTAssertEqual(try tx.txHash().hex, t["tx_hash"] as? String)
            let rebuilt = Transaction(
                txId: uuid(t["tx_id"]), payerId: uuid(t["payer_id"]), payeeId: uuid(t["payee_id"]),
                amount: int64(t["amount"]), seq: UInt32(t["seq"] as! Int), cumulative: int64(t["cumulative"]),
                prevHash: hex(t["prev_hash"]), createdAt: int64(t["created_at"]),
                certSerial: UInt32(t["cert_serial"] as! Int), signature: hex(t["signature"]))
            XCTAssertEqual(rebuilt, tx)
            XCTAssertEqual(try rebuilt.toBytes().hex, t["raw"] as? String)
        }

        for p in data.list("payee_codes") {
            let code = try PayeeCode(qr: p["qr"] as! String)
            XCTAssertEqual(code.payeeId, uuid(p["payee_id"]))
            XCTAssertEqual(code.name, p["name"] as? String)
            XCTAssertEqual(code.shortCode, p["short_code"] as? String)
            XCTAssertEqual(try code.toBytes().hex, p["bytes"] as? String)
            // Обратно: тот же QR-текст, что у эталона.
            XCTAssertEqual(try PayeeCode(payeeId: code.payeeId, name: code.name).toQR(), p["qr"] as? String)
        }

        for c in data.list("transaction_codes") {
            let qr = c["qr"] as! String
            XCTAssertEqual(try Base64URL.decode(qr).hex, c["bytes"] as? String)
            let code = try TransactionCode(qr: qr)
            XCTAssertEqual(try code.transaction.txHash().hex, c["tx_hash"] as? String)
            XCTAssertEqual(try code.toQR(), qr)
            XCTAssertLessThanOrEqual(qr.utf8.count, QRType.maxBytes)
        }

        for c in data.list("invalid") {
            let bytes = hex(c["bytes"])
            let name = "\(c["kind"]!)/\(c["case"]!)"
            switch c["kind"] as! String {
            case "certificate": XCTAssertThrowsError(try Certificate(bytes: bytes), name) { XCTAssert($0 is FormatError) }
            case "transaction": XCTAssertThrowsError(try Transaction(bytes: bytes), name) { XCTAssert($0 is FormatError) }
            case "transaction_code": XCTAssertThrowsError(try TransactionCode(bytes: bytes), name) { XCTAssert($0 is FormatError) }
            case "payee_code": XCTAssertThrowsError(try PayeeCode(bytes: bytes), name) { XCTAssert($0 is FormatError) }
            default: XCTFail("неизвестный вид \(name)")
            }
        }

        var prev = zeroHash
        for e in data.list("journal") {
            let direction = Direction(rawValue: e["direction"] as! String)!
            prev = try entryHash(prevEntryHash: prev, direction: direction, txHash: hex(e["tx_hash"]),
                                 recordedAt: int64(e["recorded_at"]))
            XCTAssertEqual(prev.hex, e["entry_hash"] as? String, "запись \(e["index"]!)")
        }

        for s in data.list("short_codes") {
            XCTAssertEqual(shortCode(uuid(s["id"])), s["short_code"] as? String)
        }
    }

    // MARK: payment.json

    func testPayment() throws {
        let data = try Vectors.load("payment.json")
        let payer = participant(data["payer"] as! String)
        let signer = try SoftwareSigner(privateScalar: hex(payer["private_scalar"]))
        let cert = try Certificate(bytes: hex(data["certificate"]))
        for c in data.list("cases") {
            let name = c["name"] as! String
            let last = try (c["last_tx"] as? String).map { try Transaction(bytes: hex($0)) }
            func pay() throws -> Transaction {
                try createPayment(signer: signer, certificate: cert, lastTransaction: last,
                                  payeeId: uuid(participant(c["payee"] as! String)["id"]),
                                  amount: int64(c["amount"]), now: int64(c["now"]), txId: uuid(c["tx_id"]))
            }
            if let error = c["error"] as? String {
                XCTAssertThrowsError(try pay(), name) { XCTAssertEqual(($0 as? PaymentError)?.code.rawValue, error, name) }
                continue
            }
            // Подпись случайна, как в Secure Enclave: сравниваются тело и проверка подписи.
            let expected = c.dict("expected")
            let tx = try pay()
            XCTAssertEqual(try tx.body().hex, expected["body"] as? String, name)
            XCTAssertTrue(ProtocolCrypto.isLowS(tx.signature), name)
            XCTAssertTrue(ProtocolCrypto.verify(publicKey: cert.publicKey, message: try tx.body(),
                                                signature: tx.signature), name)
            // Подпись эталона над тем же телом тоже проходит.
            XCTAssertTrue(ProtocolCrypto.verify(publicKey: cert.publicKey, message: try tx.body(),
                                                signature: hex(expected["signature"])), name)
        }
    }

    // MARK: receiver.json

    func testReceiver() throws {
        let data = try Vectors.load("receiver.json")
        XCTAssertEqual(clockSkew, int64(data["clock_skew"]))
        for c in data.list("cases") {
            let name = c["name"] as! String
            var journal = ReceiverJournal()
            for raw in c["journal"] as! [String] { journal.record(try Transaction(bytes: hex(raw))) }
            var got: [String: AnyHashable]
            do {
                _ = try verifyIncoming(qr: c["qr"] as! String, nodePublicKey: hex(data["node_public_key"]),
                                       ownId: uuid(data["own_id"]), now: int64(c["now"]), journal: journal)
                got = ["result": "accept"]
            } catch let rejected as Rejected {
                got = ["result": "reject", "check": rejected.check, "code": rejected.code.rawValue]
            }
            let expected = (c["expected"] as! [String: Any]).mapValues { $0 as! AnyHashable }
            XCTAssertEqual(got, expected, name)
        }
    }

    // MARK: node.json (клиенту нужны только цепочки журнала)

    func testJournalChains() throws {
        let data = try Vectors.load("node.json")
        for c in data.list("journal_chains") {
            let name = c["name"] as! String
            let entries = c.list("entries").map { e in
                JournalEntry(index: int64(e["index"]), direction: Direction(rawValue: e["direction"] as! String)!,
                             tx: hex(e["tx"]), recordedAt: int64(e["recorded_at"]), entryHash: hex(e["entry_hash"]))
            }
            var got: [String: AnyHashable]
            do {
                let last = try verifyJournalChain(entries, prevEntryHash: hex(c["prev_entry_hash"]),
                                                  firstIndex: int64(c["first_index"]))
                got = ["result": "ok", "last_entry_hash": last.hex]
            } catch let error as JournalChainError {
                got = ["result": "error", "index": Int(error.index)]
            }
            let expected = (c["expected"] as! [String: Any]).mapValues { $0 as! AnyHashable }
            XCTAssertEqual(got, expected, name)
        }
    }
}
