import Foundation
import ClearingProtocol

/// Принятый платеж.
public struct IncomingPayment: Equatable, Sendable {
    public var code: TransactionCode
    public var record: JournalRecord

    public var transaction: Transaction { code.transaction }
    public var payerShortCode: String { shortCode(code.transaction.payerId) }
}

/// Принимает входящие платежи участника. Сеть не нужна.
public final class Receiver {
    public let journal: Journal
    public let ownId: UUID
    public let nodePublicKey: Data

    public init(journal: Journal, ownId: UUID, nodePublicKey: Data) {
        self.journal = journal
        self.ownId = ownId
        self.nodePublicKey = nodePublicKey
    }

    /// Проверяет отсканированный код и записывает платеж в журнал.
    ///
    /// Если проверка не пройдена, бросает `Rejected` с причиной для пользователя. Повторное
    /// сканирование того же кода тоже отклоняется.
    public func accept(qr: String, now: Int64) throws -> IncomingPayment {
        let code = try verifyIncoming(qr: qr, nodePublicKey: nodePublicKey, ownId: ownId, now: now,
                                      journal: try journal.receiverJournal())
        let record: JournalRecord
        do {
            record = try journal.appendIncoming(code, recordedAt: now)
        } catch JournalError.duplicateTransaction {
            throw Rejected(8, .duplicate, "Этот платёж уже принят")
        }
        return IncomingPayment(code: code, record: record)
    }

    /// Сумма всех принятых платежей.
    public func receivedTotal() throws -> Int64 {
        try journal.records().filter { $0.direction == .incoming }
            .compactMap(\.transaction)
            .filter { $0.payeeId == ownId }
            .reduce(0) { $0 + $1.amount }
    }
}
