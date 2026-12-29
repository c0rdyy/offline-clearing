// Локальный журнал платежей (docs/02_Протокол.md, раздел 5).
//
// Журнал только дополняется. Каждая запись содержит хеш предыдущей, поэтому изменение или
// удаление записи обнаруживается при проверке цепочки.
import Foundation
import ClearingProtocol

/// Статус записи журнала.
public enum JournalStatus: Int, Sendable, Comparable {
    case unsynced = 0  // хранится только на устройстве
    case synced = 1  // узел подтвердил прием квитанцией
    case cleared = 2  // исполнена в клиринге

    public var title: String {
        switch self {
        case .unsynced: return "не синхронизирована"
        case .synced: return "синхронизирована"
        case .cleared: return "исполнена"
        }
    }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Запись журнала и ее статус.
public struct JournalRecord: Equatable, Sendable {
    public var entry: JournalEntry
    public var status: JournalStatus

    public init(entry: JournalEntry, status: JournalStatus = .unsynced) {
        self.entry = entry
        self.status = status
    }

    public var index: Int64 { entry.index }
    public var direction: Direction { entry.direction }
    public var txHash: Data { entry.txHash }

    /// Транзакция или `nil`, если запись повреждена.
    public var transaction: Transaction? { try? Transaction(bytes: entry.tx) }
}

/// Место хранения записей журнала.
public protocol JournalStorage: AnyObject {
    /// Запись с наибольшим номером.
    func lastRecord() throws -> JournalRecord?
    /// Записи начиная с номера `index`, по возрастанию номера.
    func records(from index: Int64) throws -> [JournalRecord]
    /// Сохраняет новую запись на диск до возврата из метода.
    ///
    /// Запись с уже занятым номером должна отклоняться.
    func insert(_ record: JournalRecord) throws
    /// Повышает статус подходящих записей. Понизить статус нельзя.
    func updateStatus(_ status: JournalStatus, where predicate: (JournalRecord) -> Bool) throws
}

/// Ошибка журнала.
public enum JournalError: Error, Equatable, CustomStringConvertible {
    case duplicateTransaction
    case missingCertificate
    case chainBroken(index: Int64, message: String)

    public var description: String {
        switch self {
        case .duplicateTransaction: return "Эта транзакция уже записана в журнал"
        case .missingCertificate: return "Для входящей транзакции нужен сертификат плательщика"
        case let .chainBroken(index, message): return "Журнал поврежден, запись \(index): \(message)"
        }
    }
}

/// Журнал платежей участника.
public final class Journal {
    public let storage: JournalStorage

    public init(storage: JournalStorage) {
        self.storage = storage
    }

    // MARK: Запись

    /// Записывает свой платеж. Вызывается до показа QR-кода.
    @discardableResult
    public func appendOutgoing(_ tx: Transaction, recordedAt: Int64) throws -> JournalRecord {
        try append(direction: .outgoing, tx: try tx.toBytes(), recordedAt: recordedAt, payerCertificate: nil)
    }

    /// Записывает принятый платеж вместе с сертификатом плательщика.
    ///
    /// Вызывается после проверки платежа и до сообщения о приеме.
    @discardableResult
    public func appendIncoming(_ code: TransactionCode, recordedAt: Int64) throws -> JournalRecord {
        try append(direction: .incoming, tx: try code.transaction.toBytes(), recordedAt: recordedAt,
                   payerCertificate: try code.certificate.toBytes())
    }

    private func append(direction: Direction, tx: Data, recordedAt: Int64, payerCertificate: Data?) throws -> JournalRecord {
        if direction == .incoming, payerCertificate == nil { throw JournalError.missingCertificate }
        let txHash = ProtocolCrypto.sha256(tx)
        guard try !records().contains(where: { $0.txHash == txHash }) else { throw JournalError.duplicateTransaction }
        let entry = try JournalEntry.append(after: try storage.lastRecord()?.entry, direction: direction, tx: tx,
                                            recordedAt: recordedAt, payerCertificate: payerCertificate)
        let record = JournalRecord(entry: entry)
        try storage.insert(record)
        return record
    }

    // MARK: Чтение

    /// Все записи по возрастанию номера.
    public func records() throws -> [JournalRecord] {
        try storage.records(from: 0)
    }

    /// Записи начиная с номера `index`, по возрастанию номера.
    public func records(from index: Int64) throws -> [JournalRecord] {
        try storage.records(from: index)
    }

    /// Последний исходящий платеж. Новый платеж должен продолжать его цепочку.
    public func lastOutgoingTransaction() throws -> Transaction? {
        try records().filter { $0.direction == .outgoing }
            .compactMap(\.transaction)
            .max { $0.seq < $1.seq }
    }

    /// Последняя запись журнала.
    public func lastRecord() throws -> JournalRecord? {
        try storage.lastRecord()
    }

    /// Сведения для проверки повтора и порядка входящих платежей.
    public func receiverJournal() throws -> ReceiverJournal {
        var journal = ReceiverJournal()
        for record in try records() where record.direction == .incoming {
            if let tx = record.transaction { journal.record(tx) }
        }
        return journal
    }

    /// Число записей, которые узел еще не подтвердил.
    public func unsyncedCount() throws -> Int {
        try records().filter { $0.status == .unsynced }.count
    }

    // MARK: Проверка и статусы

    /// Проверяет цепочку хешей всего журнала и возвращает хеш последней записи.
    @discardableResult
    public func verifyChain() throws -> Data {
        do {
            return try verifyJournalChain(records().map(\.entry))
        } catch let error as JournalChainError {
            throw JournalError.chainBroken(index: error.index, message: error.message)
        }
    }

    /// Отмечает записи до номера `index` включительно как принятые узлом.
    public func markSynced(upTo index: Int64) throws {
        try storage.updateStatus(.synced) { $0.index <= index }
    }

    /// Отмечает записи с этими транзакциями как исполненные в клиринге.
    public func markCleared(txHashes: Set<Data>) throws {
        try storage.updateStatus(.cleared) { txHashes.contains($0.txHash) }
    }
}

/// Хранилище в памяти для тестов и предпросмотра.
public final class InMemoryJournalStorage: JournalStorage {
    private var items: [JournalRecord] = []

    public init() {}

    public func lastRecord() throws -> JournalRecord? { items.last }

    public func records(from index: Int64) throws -> [JournalRecord] {
        items.filter { $0.index >= index }
    }

    public func insert(_ record: JournalRecord) throws {
        guard !items.contains(where: { $0.index == record.index }) else {
            throw JournalError.chainBroken(index: record.index, message: "номер уже занят")
        }
        items.append(record)
        items.sort { $0.index < $1.index }
    }

    public func updateStatus(_ status: JournalStatus, where predicate: (JournalRecord) -> Bool) throws {
        for i in items.indices where predicate(items[i]) && items[i].status < status {
            items[i].status = status
        }
    }

    /// Изменяет запись в обход правил журнала. Нужно тестам, чтобы проверить поиск повреждений.
    public func tamper(index: Int64, _ change: (inout JournalRecord) -> Void) {
        if let i = items.firstIndex(where: { $0.index == index }) { change(&items[i]) }
    }
}
