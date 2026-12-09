// Сводка для главного экрана и строки экрана «Журнал» (US-5, этап C9).
// Считается по журналу и сертификату без сети.
import Foundation
import ClearingProtocol

public struct AccountSummary: Equatable, Sendable {
    /// spend_cap − cumulative последней своей исходящей транзакции.
    public var available: Int64
    public var spendCap: Int64
    public var spent: Int64
    public var validUntil: Int64
    /// Сколько секунд осталось до конца срока сертификата (0, если истек).
    public var secondsLeft: Int64
    public var unsyncedCount: Int
    /// Время последней синхронизации (секунды Unix) или nil, если ее не было.
    public var lastSyncAt: Int64?
    public var receivedTotal: Int64

    public var expired: Bool { secondsLeft == 0 }

    /// «осталось 5 дн. 3 ч», «осталось 40 мин», «истек».
    public var timeLeftText: String {
        if expired { return "истек" }
        let days = secondsLeft / 86_400, hours = secondsLeft % 86_400 / 3_600, minutes = secondsLeft % 3_600 / 60
        if days > 0 { return "осталось \(days) дн. \(hours) ч" }
        if hours > 0 { return "осталось \(hours) ч \(minutes) мин" }
        return "осталось \(max(minutes, 1)) мин"
    }

    public static func make(journal: Journal, certificate: Certificate, lastSyncAt: Int64?, now: Int64) throws
        -> AccountSummary {
        let records = try journal.records()
        let own = records.filter { $0.direction == .outgoing }.compactMap(\.transaction)
            .filter { $0.payerId == certificate.participantId }
            .max { $0.seq < $1.seq }
        let received = records.filter { $0.direction == .incoming }.compactMap(\.transaction)
            .filter { $0.payeeId == certificate.participantId }
            .reduce(Int64(0)) { $0 + $1.amount }
        return AccountSummary(
            available: availableLimit(certificate: certificate, lastTransaction: own),
            spendCap: certificate.spendCap,
            spent: own?.cumulative ?? 0,
            validUntil: certificate.validUntil,
            secondsLeft: max(certificate.validUntil - now, 0),
            unsyncedCount: records.filter { $0.status == .unsynced }.count,
            lastSyncAt: lastSyncAt,
            receivedTotal: received)
    }
}

/// Строка экрана «Журнал».
public struct JournalItem: Identifiable, Equatable, Sendable {
    public var id: Int64 { index }
    public var index: Int64
    public var direction: Direction
    public var amount: Int64
    /// Короткий код другой стороны: получателя для исходящих, плательщика для входящих.
    public var counterparty: String
    /// Номер платежа в цепочке плательщика.
    public var seq: UInt32
    /// Время подписи плательщиком (created_at).
    public var createdAt: Int64
    public var status: JournalStatus

    /// Повреждена запись или нет, строка показывается; nil только если транзакцию не разобрать.
    public init?(_ record: JournalRecord) {
        guard let tx = record.transaction else { return nil }
        index = record.index
        direction = record.direction
        amount = tx.amount
        counterparty = shortCode(record.direction == .outgoing ? tx.payeeId : tx.payerId)
        seq = tx.seq
        createdAt = tx.createdAt
        status = record.status
    }
}

extension Journal {
    /// Записи для экрана «Журнал», новые сверху.
    public func items() throws -> [JournalItem] {
        try records().reversed().compactMap(JournalItem.init)
    }
}
