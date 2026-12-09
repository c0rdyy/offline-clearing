// Прием платежа получателем (docs/05_Клиент.md, раздел 3, шаги 6–7; US-3; этап C8).
//
// Девять проверок п. 4.2 протокола по своему журналу, затем запись в журнал, и
// только после записи — «Платеж принят». Повтор того же кода отклоняется
// проверкой 8 (этот платеж уже принят). Сеть не нужна.
import Foundation
import ClearingProtocol

/// Принятый платеж: что показать получателю.
public struct IncomingPayment: Equatable, Sendable {
    public var code: TransactionCode
    public var record: JournalRecord

    public var transaction: Transaction { code.transaction }
    public var payerShortCode: String { shortCode(code.transaction.payerId) }
}

public final class Receiver {
    public let journal: Journal
    public let ownId: UUID
    public let nodePublicKey: Data

    public init(journal: Journal, ownId: UUID, nodePublicKey: Data) {
        self.journal = journal
        self.ownId = ownId
        self.nodePublicKey = nodePublicKey
    }

    /// Проверить отсканированный код и записать платеж. Возвращает управление только
    /// после записи в журнал; при отказе бросает Rejected с причиной для пользователя.
    public func accept(qr: String, now: Int64) throws -> IncomingPayment {
        let code = try verifyIncoming(qr: qr, nodePublicKey: nodePublicKey, ownId: ownId, now: now,
                                      journal: try journal.receiverJournal())
        let record: JournalRecord
        do {
            record = try journal.appendIncoming(code, recordedAt: now)
        } catch JournalError.duplicateTransaction {
            throw Rejected(8, .duplicate, "Этот платеж уже принят")
        }
        return IncomingPayment(code: code, record: record)
    }

    /// Сумма принятых этим участником платежей (для экрана «Получить»).
    public func receivedTotal() throws -> Int64 {
        try journal.records().filter { $0.direction == .incoming }
            .compactMap(\.transaction)
            .filter { $0.payeeId == ownId }
            .reduce(0) { $0 + $1.amount }
    }
}
