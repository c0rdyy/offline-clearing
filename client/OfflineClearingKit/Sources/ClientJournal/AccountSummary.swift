import Foundation
import ClearingProtocol

/// Сводка для главного экрана. Вычисляется по журналу и сертификату, без сети.
public struct AccountSummary: Equatable, Sendable {
    /// Сколько еще можно потратить без сети.
    public var available: Int64
    public var spendCap: Int64
    public var spent: Int64
    public var validUntil: Int64
    /// Сколько секунд осталось до окончания сертификата. Для истекшего 0.
    public var secondsLeft: Int64
    public var unsyncedCount: Int
    /// Сколько платежей узел принял, но еще не исполнил. Отклоненные сюда не входят.
    public var awaitingCount: Int
    /// Сколько платежей узел отклонил.
    public var rejectedCount: Int
    /// Есть ли у участника хотя бы один платеж.
    public var hasPayments: Bool
    /// Время последней синхронизации или `nil`, если ее не было.
    public var lastSyncAt: Int64?
    public var receivedTotal: Int64

    public var expired: Bool { secondsLeft == 0 }

    /// Остаток срока сертификата, например «осталось 5 дн. 3 ч» или «истек».
    public var timeLeftText: String {
        if expired { return "истек" }
        let days = secondsLeft / 86_400, hours = secondsLeft % 86_400 / 3_600, minutes = secondsLeft % 3_600 / 60
        if days > 0 { return "осталось \(days) дн. \(hours) ч" }
        if hours > 0 { return "осталось \(hours) ч \(minutes) мин" }
        return "осталось \(max(minutes, 1)) мин"
    }

    /// Что происходит с платежами, например «Ждут зачисления: 2».
    ///
    /// Если платежи находятся в разных состояниях, сообщает о том, которое требует внимания.
    public var paymentsText: String {
        if !hasPayments && unsyncedCount == 0 { return "Платежей пока нет" }
        if unsyncedCount > 0 { return "Ждут отправки: \(unsyncedCount)" }
        if awaitingCount > 0 { return "Ждут зачисления: \(awaitingCount)" }
        if rejectedCount > 0 { return "Отклонены: \(rejectedCount)" }
        return "Все платежи зачислены"
    }

    /// Вычисляет сводку на момент `now`.
    ///
    /// В `rejected` передаются номера записей, которые отклонил узел.
    public static func make(journal: Journal, certificate: Certificate, lastSyncAt: Int64?,
                            rejected: Set<Int64> = [], now: Int64) throws -> AccountSummary {
        let records = try journal.records()
        // В журнале могут остаться платежи прежнего участника, новый участник их не ждет.
        let sent = records.filter { record in
            guard record.status != .unsynced, let tx = record.transaction else { return false }
            return (record.direction == .outgoing ? tx.payerId : tx.payeeId) == certificate.participantId
        }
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
            awaitingCount: sent.filter { $0.status == .synced && !rejected.contains($0.index) }.count,
            rejectedCount: sent.filter { $0.status == .synced && rejected.contains($0.index) }.count,
            hasPayments: !sent.isEmpty,
            lastSyncAt: lastSyncAt,
            receivedTotal: received)
    }
}

/// Строка журнала для показа пользователю.
public struct JournalItem: Identifiable, Equatable, Sendable {
    public var id: Int64 { index }
    public var index: Int64
    public var direction: Direction
    public var amount: Int64
    /// Короткий код другого участника платежа.
    public var counterparty: String
    /// Номер платежа в цепочке плательщика.
    public var seq: UInt32
    /// Время, когда плательщик создал платеж.
    public var createdAt: Int64
    public var status: JournalStatus
    /// Отклонил ли узел этот платеж. Исполнен он уже не будет.
    public var rejected: Bool

    /// Возвращает `nil`, если транзакцию в записи нельзя разобрать.
    public init?(_ record: JournalRecord, rejected: Bool = false) {
        guard let tx = record.transaction else { return nil }
        index = record.index
        direction = record.direction
        amount = tx.amount
        counterparty = shortCode(record.direction == .outgoing ? tx.payeeId : tx.payerId)
        seq = tx.seq
        createdAt = tx.createdAt
        status = record.status
        self.rejected = rejected && record.status != .cleared
    }
}

extension Journal {
    /// Записи журнала, новые сверху. В `rejected` передаются номера записей, которые отклонил узел.
    public func items(rejected: Set<Int64> = []) throws -> [JournalItem] {
        try records().reversed().compactMap { JournalItem($0, rejected: rejected.contains($0.index)) }
    }
}
