import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientJournal

/// Платеж плательщика (Payer) принимается получателем (Receiver) без сети.
final class ReceiverTests: XCTestCase {
    private let now: Int64 = 1_760_000_000
    private let node = SoftwareSigner()
    private let payerKey = SoftwareSigner()
    private let payeeId = UUID()
    private var cert: Certificate!
    private var payer: Payer!
    private var receiverJournal: Journal!

    override func setUpWithError() throws {
        var c = Certificate(serial: 3, participantId: UUID(), publicKey: payerKey.publicKey, spendCap: 50_000,
                            validFrom: now - 3_600, validUntil: now + 86_400)
        c.signature = ProtocolCrypto.normalizeLowS(try node.sign(try c.body()))
        cert = c
        payer = Payer(journal: Journal(storage: InMemoryJournalStorage()), certificate: c,
                      state: InMemoryPayerStateStore())
        receiverJournal = Journal(storage: InMemoryJournalStorage())
    }

    private func receiver(nodeKey: Data? = nil) -> Receiver {
        Receiver(journal: receiverJournal, ownId: payeeId, nodePublicKey: nodeKey ?? node.publicKey)
    }

    private func pay(_ amount: Int64) throws -> OutgoingPayment {
        let p = try payer.pay(signer: payerKey, payee: PayeeCode(payeeId: payeeId, name: "Магазин"),
                              amount: amount, now: now)
        payer.confirm(p)
        return p
    }

    func testAcceptsAndJournalsBeforeReturning() throws {
        let payment = try pay(12_345)
        let accepted = try receiver().accept(qr: payment.qr, now: now + 30)
        XCTAssertEqual(accepted.transaction, payment.transaction)
        XCTAssertEqual(accepted.payerShortCode, shortCode(cert.participantId))
        let records = try receiverJournal.records()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].direction, .incoming)
        XCTAssertEqual(records[0].entry.payerCertificate, try cert.toBytes())
        XCTAssertEqual(try receiver().receivedTotal(), 12_345)
        XCTAssertNoThrow(try receiverJournal.verifyChain())
    }

    func testRepeatIsRejected() throws {
        let payment = try pay(1_000)
        _ = try receiver().accept(qr: payment.qr, now: now)
        // Тот же код второй раз, в том числе после «перезапуска» (новый Receiver).
        XCTAssertThrowsError(try receiver().accept(qr: payment.qr, now: now + 5)) {
            XCTAssertEqual(($0 as? Rejected)?.code, .duplicate)
            XCTAssertEqual(($0 as? Rejected)?.message, "Этот платеж уже принят")
        }
        XCTAssertEqual(try receiverJournal.records().count, 1)
    }

    func testSecondPaymentFromSamePayerFollowsChain() throws {
        let first = try pay(1_000)
        let second = try pay(2_000)
        _ = try receiver().accept(qr: first.qr, now: now)
        _ = try receiver().accept(qr: second.qr, now: now)
        XCTAssertEqual(try receiver().receivedTotal(), 3_000)
        // Старый платеж после нового: нарушен порядок.
        let third = try pay(500)
        receiverJournal = Journal(storage: InMemoryJournalStorage())
        _ = try receiver().accept(qr: third.qr, now: now)
        XCTAssertThrowsError(try receiver().accept(qr: second.qr, now: now)) {
            XCTAssertEqual(($0 as? Rejected)?.check, 9)
        }
    }

    func testRejectionsWithReasons() throws {
        let payment = try pay(1_000)
        // Другой узел выдал сертификат.
        XCTAssertThrowsError(try receiver(nodeKey: SoftwareSigner().publicKey).accept(qr: payment.qr, now: now)) {
            XCTAssertEqual(($0 as? Rejected)?.message, "Сертификат плательщика выдан не этим узлом")
        }
        // Платеж другому получателю.
        let other = Receiver(journal: receiverJournal, ownId: UUID(), nodePublicKey: node.publicKey)
        XCTAssertThrowsError(try other.accept(qr: payment.qr, now: now)) {
            XCTAssertEqual(($0 as? Rejected)?.code, .wrongPayee)
        }
        // Сертификат истек к моменту приема.
        XCTAssertThrowsError(try receiver().accept(qr: payment.qr, now: now + 86_400 + 3_600)) {
            XCTAssertEqual(($0 as? Rejected)?.code, .certificateExpired)
        }
        // Испорченный код.
        XCTAssertThrowsError(try receiver().accept(qr: "AgAA", now: now)) {
            XCTAssertEqual(($0 as? Rejected)?.check, 1)
        }
        XCTAssertTrue(try receiverJournal.records().isEmpty)
    }
}
