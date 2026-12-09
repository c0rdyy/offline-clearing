// Локальный журнал транзакций клиента (docs/02_Протокол.md, раздел 5; docs/05_Клиент.md, раздел 4).
//
// Журнал только дополняется. Каждая запись связана с предыдущей через
// entry_hash = SHA-256(prev_entry_hash ‖ направление ‖ tx_hash ‖ время записи),
// номера идут с 0 без пропусков. Плательщик записывает транзакцию до показа
// QR-кода, получатель — до сообщения «Платеж принят»: append возвращает
// управление только после сохранения.
import Foundation
import ClearingProtocol

/// Статус записи для пользователя (US-5).
public enum JournalStatus: Int, Sendable, Comparable {
    case unsynced = 0  // не синхронизирована
    case synced = 1    // узел принял журнал до этой записи (квитанция)
    case cleared = 2   // транзакция исполнена клирингом

    public var title: String {
        switch self {
        case .unsynced: return "не синхронизирована"
        case .synced: return "синхронизирована"
        case .cleared: return "исполнена"
        }
    }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Запись журнала вместе со статусом.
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

    /// Разобранная транзакция; nil только если запись повреждена.
    public var transaction: Transaction? { try? Transaction(bytes: entry.tx) }
}

/// Где хранятся записи: SwiftData в приложении, память в тестах.
public protocol JournalStorage: AnyObject {
    /// Последняя запись (с наибольшим номером).
    func lastRecord() throws -> JournalRecord?
    /// Записи с номерами от index включительно, по возрастанию номера.
    func records(from index: Int64) throws -> [JournalRecord]
    /// Сохранить новую запись. Возвращает управление только после записи на диск.
    /// Запись с уже существующим номером должна отклоняться.
    func insert(_ record: JournalRecord) throws
    /// Повысить статус записей (статус не понижается).
    func updateStatus(_ status: JournalStatus, where predicate: (JournalRecord) -> Bool) throws
}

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

public final class Journal {
    public let storage: JournalStorage

    public init(storage: JournalStorage) {
        self.storage = storage
    }

    // MARK: Запись

    /// Записать свою исходящую транзакцию. Вызывается до показа QR-кода.
    @discardableResult
    public func appendOutgoing(_ tx: Transaction, recordedAt: Int64) throws -> JournalRecord {
        try append(direction: .outgoing, tx: try tx.toBytes(), recordedAt: recordedAt, payerCertificate: nil)
    }

    /// Записать принятую транзакцию с сертификатом плательщика.
    /// Вызывается после verifyIncoming и до сообщения «Платеж принят».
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

    public func records(from index: Int64) throws -> [JournalRecord] {
        try storage.records(from: index)
    }

    /// Последняя собственная исходящая транзакция (наибольший seq) — для createPayment.
    public func lastOutgoingTransaction() throws -> Transaction? {
        try records().filter { $0.direction == .outgoing }
            .compactMap(\.transaction)
            .max { $0.seq < $1.seq }
    }

    /// Последняя запись журнала, если это исходящий платеж: после перезапуска
    /// приложение предлагает показать его QR-код снова (C7).
    public func lastRecord() throws -> JournalRecord? {
        try storage.lastRecord()
    }

    /// Данные для проверок 8 и 9 получателя.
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

    /// Проверить цепочку entry_hash всего журнала. Возвращает entry_hash последней записи.
    @discardableResult
    public func verifyChain() throws -> Data {
        do {
            return try verifyJournalChain(records().map(\.entry))
        } catch let error as JournalChainError {
            throw JournalError.chainBroken(index: error.index, message: error.message)
        }
    }

    /// Узел принял записи с номерами 0…index (квитанция синхронизации).
    public func markSynced(upTo index: Int64) throws {
        try storage.updateStatus(.synced) { $0.index <= index }
    }

    /// Транзакции исполнены клирингом (cleared_tx_hashes из отчета).
    public func markCleared(txHashes: Set<Data>) throws {
        try storage.updateStatus(.cleared) { txHashes.contains($0.txHash) }
    }
}

/// Хранилище в памяти для тестов и превью.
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

    /// Только для тестов: подменить запись, чтобы проверить обнаружение порчи.
    public func tamper(index: Int64, _ change: (inout JournalRecord) -> Void) {
        if let i = items.firstIndex(where: { $0.index == index }) { change(&items[i]) }
    }
}
