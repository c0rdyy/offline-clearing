import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientJournal

final class AccountSummaryTests: XCTestCase {
    private let now: Int64 = 1_760_000_000
    private let node = SoftwareSigner()

    private func certificate(for key: SoftwareSigner, id: UUID = UUID(), cap: Int64) throws -> Certificate {
        var c = Certificate(serial: 1, participantId: id, publicKey: key.publicKey, spendCap: cap,
                            validFrom: now - 3_600, validUntil: now + 2 * 86_400 + 3 * 3_600)
        c.signature = ProtocolCrypto.normalizeLowS(try node.sign(try c.body()))
        return c
    }

    func testSummaryAndStatuses() throws {
        // A дважды платит B, затем B платит A. Проверяется журнал A.
        let keyA = SoftwareSigner(), keyB = SoftwareSigner()
        let certA = try certificate(for: keyA, cap: 100_000)
        let certB = try certificate(for: keyB, cap: 50_000)
        let journalA = Journal(storage: InMemoryJournalStorage())
        let journalB = Journal(storage: InMemoryJournalStorage())
        let payerA = Payer(journal: journalA, certificate: certA, state: InMemoryPayerStateStore())
        let payerB = Payer(journal: journalB, certificate: certB, state: InMemoryPayerStateStore())
        let codeA = PayeeCode(payeeId: certA.participantId, name: "A")
        let codeB = PayeeCode(payeeId: certB.participantId, name: "B")

        let p1 = try payerA.pay(signer: keyA, payee: codeB, amount: 10_000, now: now)
        payerA.confirm(p1)
        let p2 = try payerA.pay(signer: keyA, payee: codeB, amount: 2_500, now: now + 60)
        payerA.confirm(p2)
        let fromB = try payerB.pay(signer: keyB, payee: codeA, amount: 7_000, now: now + 120)
        _ = try Receiver(journal: journalA, ownId: certA.participantId, nodePublicKey: node.publicKey)
            .accept(qr: fromB.qr, now: now + 130)

        var summary = try AccountSummary.make(journal: journalA, certificate: certA, lastSyncAt: nil, now: now + 200)
        XCTAssertEqual(summary.available, 87_500)
        XCTAssertEqual(summary.spent, 12_500)
        XCTAssertEqual(summary.spendCap, 100_000)
        XCTAssertEqual(summary.receivedTotal, 7_000)  // до клиринга входящие не увеличивают остаток
        XCTAssertEqual(summary.unsyncedCount, 3)
        XCTAssertEqual(summary.paymentsText, "Ждут отправки: 3")
        XCTAssertNil(summary.lastSyncAt)
        XCTAssertEqual(summary.timeLeftText, "осталось 2 дн. 2 ч")

        let items = try journalA.items()
        XCTAssertEqual(items.map(\.index), [2, 1, 0])
        XCTAssertEqual(items.map(\.direction), [.incoming, .outgoing, .outgoing])
        XCTAssertEqual(items.map(\.amount), [7_000, 2_500, 10_000])
        XCTAssertEqual(items[0].counterparty, shortCode(certB.participantId))
        XCTAssertEqual(items[1].counterparty, shortCode(certB.participantId))
        XCTAssertEqual(items.map(\.seq), [1, 2, 1])
        XCTAssertTrue(items.allSatisfy { $0.status == .unsynced })

        // Узел принял записи 0 и 1, затем клиринг исполнил первый платеж.
        try journalA.markSynced(upTo: 1)
        try journalA.markCleared(txHashes: [try p1.transaction.txHash()])
        let statuses = try journalA.items().map(\.status)
        XCTAssertEqual(statuses, [.unsynced, .synced, .cleared])
        summary = try AccountSummary.make(journal: journalA, certificate: certA, lastSyncAt: now + 300, now: now + 400)
        XCTAssertEqual(summary.unsyncedCount, 1)
        XCTAssertEqual(summary.lastSyncAt, now + 300)
        XCTAssertEqual(summary.awaitingCount, 1)
        XCTAssertEqual(summary.paymentsText, "Ждут отправки: 1")

        // «Все платежи зачислены» показывается, только когда исполнены все записи.
        func text(rejected: Set<Int64> = []) throws -> String {
            try AccountSummary.make(journal: journalA, certificate: certA, lastSyncAt: nil, rejected: rejected,
                                    now: now).paymentsText
        }
        try journalA.markSynced(upTo: 2)
        XCTAssertEqual(try text(), "Ждут зачисления: 2")
        try journalA.markCleared(txHashes: [try p2.transaction.txHash()])
        XCTAssertEqual(try text(), "Ждут зачисления: 1")
        XCTAssertEqual(try text(rejected: [2]), "Отклонены: 1")
        try journalA.markCleared(txHashes: [try fromB.transaction.txHash()])
        XCTAssertEqual(try text(rejected: [2]), "Все платежи зачислены")
    }

    func testExpiredAndEmpty() throws {
        let key = SoftwareSigner()
        let cert = try certificate(for: key, cap: 30_000)
        let journal = Journal(storage: InMemoryJournalStorage())
        let fresh = try AccountSummary.make(journal: journal, certificate: cert, lastSyncAt: nil, now: now)
        XCTAssertEqual(fresh.available, 30_000)
        XCTAssertEqual(fresh.unsyncedCount, 0)
        XCTAssertEqual(fresh.paymentsText, "Платежей пока нет")
        XCTAssertTrue(try journal.items().isEmpty)
        let late = try AccountSummary.make(journal: journal, certificate: cert, lastSyncAt: nil,
                                           now: cert.validUntil + 1)
        XCTAssertTrue(late.expired)
        XCTAssertEqual(late.timeLeftText, "истек")
        let soon = try AccountSummary.make(journal: journal, certificate: cert, lastSyncAt: nil,
                                           now: cert.validUntil - 2_500)
        XCTAssertEqual(soon.timeLeftText, "осталось 41 мин")
    }
}
