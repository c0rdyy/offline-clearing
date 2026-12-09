// Журнал клиента: запись, чтение, проверка цепочки (этап C3).
// Одни и те же проверки выполняются над хранилищем в памяти и, на Mac, над SwiftData.
import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientJournal
#if canImport(SwiftData)
import SwiftData
#endif

final class JournalTests: XCTestCase {
    private var storages: [(String, () throws -> JournalStorage)] {
        var list: [(String, () throws -> JournalStorage)] = [("память", { InMemoryJournalStorage() })]
        #if canImport(SwiftData)
        list.append(("SwiftData", { try SwiftDataJournalStorage.inMemory() }))
        #endif
        return list
    }

    // Сценарий: A платит B два раза, B платит A один раз; журнал A.
    private struct World {
        let node = SoftwareSigner()
        let a = SoftwareSigner(), b = SoftwareSigner()
        let aId = UUID(), bId = UUID()
        let now: Int64 = 1_765_003_600
        var certA: Certificate
        var certB: Certificate

        init() throws {
            certA = Certificate(serial: 1, participantId: aId, publicKey: a.publicKey, spendCap: 100_000,
                                validFrom: now - 60, validUntil: now + 86_400)
            certB = Certificate(serial: 2, participantId: bId, publicKey: b.publicKey, spendCap: 100_000,
                                validFrom: now - 60, validUntil: now + 86_400)
            certA.signature = ProtocolCrypto.normalizeLowS(try node.sign(try certA.body()))
            certB.signature = ProtocolCrypto.normalizeLowS(try node.sign(try certB.body()))
        }
    }

    func testAppendReadAndChain() throws {
        for (name, make) in storages {
            let world = try World()
            let journal = Journal(storage: try make())
            XCTAssertNil(try journal.lastOutgoingTransaction(), name)
            XCTAssertEqual(try journal.verifyChain(), zeroHash, name)

            let tx1 = try createPayment(signer: world.a, certificate: world.certA,
                                        lastTransaction: try journal.lastOutgoingTransaction(),
                                        payeeId: world.bId, amount: 1000, now: world.now)
            try journal.appendOutgoing(tx1, recordedAt: world.now)

            // Входящий платеж от B проходит проверку получателя и записывается с сертификатом.
            let txB = try createPayment(signer: world.b, certificate: world.certB, lastTransaction: nil,
                                        payeeId: world.aId, amount: 300, now: world.now + 5)
            let code = try verifyIncoming(qr: try TransactionCode(transaction: txB, certificate: world.certB).toQR(),
                                          nodePublicKey: world.node.publicKey, ownId: world.aId, now: world.now + 6,
                                          journal: try journal.receiverJournal())
            try journal.appendIncoming(code, recordedAt: world.now + 6)

            let tx2 = try createPayment(signer: world.a, certificate: world.certA,
                                        lastTransaction: try journal.lastOutgoingTransaction(),
                                        payeeId: world.bId, amount: 2500, now: world.now + 10)
            XCTAssertEqual(tx2.seq, 2, name)
            XCTAssertEqual(tx2.prevHash, try tx1.txHash(), name)
            try journal.appendOutgoing(tx2, recordedAt: world.now + 10)

            let records = try journal.records()
            XCTAssertEqual(records.map(\.index), [0, 1, 2], name)
            XCTAssertEqual(records.map(\.direction), [.outgoing, .incoming, .outgoing], name)
            XCTAssertEqual(records[1].entry.payerCertificate, try world.certB.toBytes(), name)
            XCTAssertNil(records[0].entry.payerCertificate, name)
            XCTAssertEqual(try journal.lastOutgoingTransaction(), tx2, name)
            XCTAssertEqual(try journal.lastRecord()?.index, 2, name)
            XCTAssertEqual(try journal.records(from: 1).map(\.index), [1, 2], name)

            // Цепочка совпадает с эталонной функцией и с построением через JournalEntry.append.
            let last = try journal.verifyChain()
            XCTAssertEqual(last, records[2].entry.entryHash, name)
            XCTAssertEqual(try verifyJournalChain(Array(records.dropFirst()).map(\.entry),
                                                  prevEntryHash: records[0].entry.entryHash, firstIndex: 1), last, name)

            // Повтор входящего: проверка 8 по журналу и защита самого журнала.
            XCTAssertThrowsError(try verifyIncoming(code: code, nodePublicKey: world.node.publicKey, ownId: world.aId,
                                                    now: world.now + 7, journal: try journal.receiverJournal()), name) {
                XCTAssertEqual(($0 as? Rejected)?.code, .duplicate)
            }
            XCTAssertThrowsError(try journal.appendIncoming(code, recordedAt: world.now + 7), name) {
                XCTAssertEqual($0 as? JournalError, .duplicateTransaction)
            }
            XCTAssertThrowsError(try journal.appendOutgoing(tx1, recordedAt: world.now + 7), name)
            XCTAssertEqual(try journal.records().count, 3, name)

            // Статусы: квитанция до записи 1, затем клиринг исполнил tx1.
            XCTAssertEqual(try journal.unsyncedCount(), 3, name)
            try journal.markSynced(upTo: 1)
            XCTAssertEqual(try journal.records().map(\.status), [.synced, .synced, .unsynced], name)
            try journal.markCleared(txHashes: [try tx1.txHash()])
            try journal.markSynced(upTo: 2)  // статус не понижается
            XCTAssertEqual(try journal.records().map(\.status), [.cleared, .synced, .synced], name)
            XCTAssertEqual(try journal.unsyncedCount(), 0, name)
        }
    }

    func testDuplicateIndexRejected() throws {
        for (name, make) in storages {
            let storage = try make()
            let entry = try JournalEntry.append(after: nil, direction: .outgoing, tx: Data(repeating: 1, count: 177),
                                                recordedAt: 1)
            try storage.insert(JournalRecord(entry: entry))
            XCTAssertThrowsError(try storage.insert(JournalRecord(entry: entry)), name)
            XCTAssertEqual(try storage.records(from: 0).count, 1, name)
        }
    }

    func testIncomingNeedsCertificateAndTamperDetected() throws {
        let world = try World()
        let storage = InMemoryJournalStorage()
        let journal = Journal(storage: storage)
        for i: Int64 in 0..<3 {
            let tx = try createPayment(signer: world.a, certificate: world.certA,
                                       lastTransaction: try journal.lastOutgoingTransaction(),
                                       payeeId: world.bId, amount: 100, now: world.now + i)
            try journal.appendOutgoing(tx, recordedAt: world.now + i)
        }
        XCTAssertNoThrow(try journal.verifyChain())
        storage.tamper(index: 1) { $0.entry.recordedAt += 1 }
        XCTAssertThrowsError(try journal.verifyChain()) {
            XCTAssertEqual($0 as? JournalError, .chainBroken(index: 1, message: "entry_hash не продолжает цепочку журнала"))
        }
    }

    #if canImport(SwiftData)
    /// Записи переживают пересоздание хранилища поверх того же файла.
    func testSwiftDataPersistsOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("journal.store")
        let world = try World()
        let tx = try createPayment(signer: world.a, certificate: world.certA, lastTransaction: nil,
                                   payeeId: world.bId, amount: 100, now: world.now)
        do {
            let container = try ModelContainer(for: JournalEntryModel.self,
                                               configurations: ModelConfiguration(url: url))
            try Journal(storage: try SwiftDataJournalStorage(container: container)).appendOutgoing(tx, recordedAt: world.now)
        }
        let container = try ModelContainer(for: JournalEntryModel.self, configurations: ModelConfiguration(url: url))
        let journal = Journal(storage: try SwiftDataJournalStorage(container: container))
        XCTAssertEqual(try journal.lastOutgoingTransaction(), tx)
        XCTAssertNoThrow(try journal.verifyChain())
    }
    #endif
}
