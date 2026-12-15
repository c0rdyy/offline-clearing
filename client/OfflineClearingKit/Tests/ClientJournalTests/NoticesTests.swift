// Тексты уведомлений (docs/10, п. 5.2, В6; этап E10).
import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientJournal

final class NoticesTests: XCTestCase {
    private let me = UUID(uuidString: "0A1B2C3D-0000-4000-8000-000000000001")!
    private let shop = UUID(uuidString: "BEEF0001-0000-4000-8000-000000000002")!
    private let friend = UUID(uuidString: "C0DE0002-0000-4000-8000-000000000003")!

    private func record(_ direction: Direction, amount: Int64, other: UUID, index: Int64 = 0) throws -> JournalRecord {
        let tx = Transaction(txId: UUID(), payerId: direction == .outgoing ? me : other,
                             payeeId: direction == .outgoing ? other : me, amount: amount, seq: UInt32(index + 1),
                             cumulative: amount, prevHash: zeroHash, createdAt: 1_760_000_000, certSerial: 1)
        let entry = try JournalEntry.append(after: nil, direction: direction, tx: try tx.toBytes(),
                                            recordedAt: 1_760_000_000)
        return JournalRecord(entry: entry, status: .synced)
    }

    func testNothingCleared() {
        XCTAssertNil(Notices.cleared([]))
    }

    func testOneOutgoing() throws {
        let notice = try XCTUnwrap(Notices.cleared([record(.outgoing, amount: 15_000, other: shop)]))
        XCTAssertEqual(notice.kind, .cleared)
        XCTAssertEqual(notice.title, "Платеж 150 ₽ исполнен")
        XCTAssertEqual(notice.body, "Получатель BEEF")
    }

    func testOneIncoming() throws {
        let notice = try XCTUnwrap(Notices.cleared([record(.incoming, amount: 2_550, other: friend)]))
        XCTAssertEqual(notice.title, "Зачислено 25,50 ₽")
        XCTAssertEqual(notice.body, "Плательщик C0DE")
    }

    func testSeveralIncomingOnly() throws {
        let notice = try XCTUnwrap(Notices.cleared([
            record(.incoming, amount: 10_000, other: friend, index: 0),
            record(.incoming, amount: 7_550, other: shop, index: 1),
        ]))
        XCTAssertEqual(notice.title, "Клиринг")
        XCTAssertEqual(notice.body, "Исполнено 2 платежа, зачислено 175,50 ₽")
    }

    func testIncomingAndOutgoingTogether() throws {
        let notice = try XCTUnwrap(Notices.cleared([
            record(.outgoing, amount: 4_000, other: shop, index: 0),
            record(.incoming, amount: 10_000, other: friend, index: 1),
            record(.incoming, amount: 7_550, other: friend, index: 2),
        ]))
        XCTAssertEqual(notice.body, "Исполнено 3 платежа, зачислено 175,50 ₽, списано 40 ₽")
    }

    func testPaymentWord() {
        let words = [1, 2, 4, 5, 11, 12, 14, 21, 22, 25, 101, 111].map { Notices.paymentWord($0) }
        XCTAssertEqual(words, ["платеж", "платежа", "платежа", "платежей", "платежей", "платежей", "платежей",
                               "платеж", "платежа", "платежей", "платеж", "платежей"])
    }

    func testServiceNoticesReplaceEachOther() {
        let suspended = Notices.suspended(message: "Участник приостановлен оператором")
        XCTAssertEqual(suspended.title, "Участник приостановлен")
        XCTAssertEqual(suspended.body, "Участник приостановлен оператором")
        XCTAssertEqual(suspended.identifier, Notices.suspended(message: nil).identifier)
        XCTAssertEqual(Notices.suspended(message: nil).body, "Новый сертификат не выдан. Обратитесь к оператору узла")
        XCTAssertEqual(Notices.attention(message: "Журнал не совпадает").identifier, "attention")
        // Уведомления об исполнении не заменяют друг друга.
        let cleared = Notice(kind: .cleared, title: "", body: "")
        XCTAssertNotEqual(cleared.identifier, cleared.identifier)
    }

    func testCertificateExpiring() throws {
        let now: Int64 = 1_760_000_000
        // Сертификат на 7 дней: предупреждение за сутки до конца.
        let week = try XCTUnwrap(Notices.certificateExpiring(validFrom: now, validUntil: now + 7 * 86_400, now: now, scheduledFor: nil))
        XCTAssertEqual(week.fireAt, now + 6 * 86_400)
        XCTAssertEqual(week.notice.kind, .certificateExpiring)
        XCTAssertEqual(week.notice.title, "Сертификат истекает в течение суток")
        // Для того же срока уже назначено: не повторять.
        XCTAssertNil(Notices.certificateExpiring(validFrom: now, validUntil: now + 7 * 86_400, now: now, scheduledFor: now + 7 * 86_400))
        // Осталось меньше суток: сразу.
        XCTAssertEqual(Notices.certificateExpiring(validFrom: now + 3_600 - 7 * 86_400, validUntil: now + 3_600, now: now, scheduledFor: nil)?.fireAt, now)
        // Сертификат на 1 день: за четверть срока, а не сразу после синхронизации.
        XCTAssertEqual(Notices.certificateExpiring(validFrom: now, validUntil: now + 86_400, now: now,
                                                   scheduledFor: nil)?.fireAt, now + 64_800)
        // Уже истек: главный экран показывает это сам.
        XCTAssertNil(Notices.certificateExpiring(validFrom: now - 7 * 86_400, validUntil: now - 1, now: now, scheduledFor: nil))
    }
}
