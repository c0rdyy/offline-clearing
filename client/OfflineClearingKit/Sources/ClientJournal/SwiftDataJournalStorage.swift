// Хранение журнала в SwiftData (T-14). На iOS файлы базы лежат в отдельной папке
// с классом защиты complete: без разблокировки устройства они зашифрованы.
// На macOS классы защиты не действуют, их роль выполняет FileVault.
#if canImport(SwiftData)
import Foundation
import SwiftData
import ClearingProtocol

@Model
public final class JournalEntryModel {
    @Attribute(.unique) public var index: Int64
    public var directionRaw: String
    public var tx: Data
    public var txHash: Data
    public var payerCertificate: Data?
    public var recordedAt: Int64
    public var entryHash: Data
    public var statusRaw: Int

    init(_ record: JournalRecord) {
        index = record.entry.index
        directionRaw = record.entry.direction.rawValue
        tx = record.entry.tx
        txHash = record.entry.txHash
        payerCertificate = record.entry.payerCertificate
        recordedAt = record.entry.recordedAt
        entryHash = record.entry.entryHash
        statusRaw = record.status.rawValue
    }

    var record: JournalRecord {
        JournalRecord(
            entry: JournalEntry(index: index, direction: Direction(rawValue: directionRaw) ?? .outgoing, tx: tx,
                                recordedAt: recordedAt, entryHash: entryHash, payerCertificate: payerCertificate),
            status: JournalStatus(rawValue: statusRaw) ?? .unsynced)
    }
}

/// Хранилище журнала в SwiftData. Пользуйтесь им из одного потока (в приложении — главного).
public final class SwiftDataJournalStorage: JournalStorage {
    public let container: ModelContainer
    private let context: ModelContext

    /// Журнал в папке Application Support/Journal (на iOS с защитой complete).
    public convenience init() throws {
        let directory = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Journal", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                              ofItemAtPath: directory.path)
        #endif
        let configuration = ModelConfiguration("Journal", url: directory.appendingPathComponent("journal.store"))
        try self.init(container: ModelContainer(for: JournalEntryModel.self, configurations: configuration))
        #if os(iOS)
        // Файлы, созданные контейнером (store, -wal, -shm), тоже получают complete.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                                   ofItemAtPath: directory.appendingPathComponent(name).path)
        }
        #endif
    }

    /// Журнал только в памяти (тесты, превью).
    public static func inMemory() throws -> SwiftDataJournalStorage {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        return try SwiftDataJournalStorage(container: ModelContainer(for: JournalEntryModel.self,
                                                                     configurations: configuration))
    }

    public init(container: ModelContainer) throws {
        self.container = container
        self.context = ModelContext(container)
        context.autosaveEnabled = false
    }

    public func lastRecord() throws -> JournalRecord? {
        var descriptor = FetchDescriptor<JournalEntryModel>(sortBy: [SortDescriptor(\.index, order: .reverse)])
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first?.record
    }

    public func records(from index: Int64) throws -> [JournalRecord] {
        let descriptor = FetchDescriptor<JournalEntryModel>(predicate: #Predicate { $0.index >= index },
                                                            sortBy: [SortDescriptor(\.index)])
        return try context.fetch(descriptor).map(\.record)
    }

    public func insert(_ record: JournalRecord) throws {
        let index = record.index
        let existing = FetchDescriptor<JournalEntryModel>(predicate: #Predicate { $0.index == index })
        guard try context.fetchCount(existing) == 0 else {
            throw JournalError.chainBroken(index: index, message: "номер уже занят")
        }
        context.insert(JournalEntryModel(record))
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    public func updateStatus(_ status: JournalStatus, where predicate: (JournalRecord) -> Bool) throws {
        let all = try context.fetch(FetchDescriptor<JournalEntryModel>())
        for model in all where model.statusRaw < status.rawValue && predicate(model.record) {
            model.statusRaw = status.rawValue
        }
        try context.save()
    }
}
#endif
