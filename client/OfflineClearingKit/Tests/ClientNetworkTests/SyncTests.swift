// Синхронизация (этап C10) против имитации узла: пакеты, обрыв связи после того,
// как узел сохранил пакет, sync_gap, квитанции, новый сертификат, отчет о клиринге,
// приостановленный участник. Проверка с настоящим узлом — NodeSyncTests.
import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientCrypto
@testable import ClientJournal
@testable import ClientNetwork

/// Имитация /sync по правилам server/app/services/sync.py.
final class FakeNode: SyncTransport {
    let key = SoftwareSigner()
    var entries: [SyncEntry] = []
    var requests: [SyncRequest] = []
    var status = "active"
    var report: ClearingReport?
    /// Сохранить следующий пакет, но «потерять» ответ.
    var loseNextResponse = false
    var now: Int64 = 1_760_000_000
    var participant: (id: UUID, publicKey: Data, spendCap: Int64)?
    var nextClearingAt: Int64?
    /// Каким ключом подписан каждый запрос (X-Key).
    var keys: [RequestKey.Kind] = []
    private var serial: UInt32 = 1

    func sync(_ request: SyncRequest, key requestKey: RequestKey) async throws -> SyncResponse {
        requests.append(request)
        keys.append(requestKey.kind)
        let expected = Int64(entries.count)
        if request.fromIndex > expected {
            throw NodeClientError.syncGap(expectedFrom: expected, message: "Узел ожидает записи с \(expected)")
        }
        var stored = 0, duplicates = 0
        for entry in request.entries {
            if entry.index < expected {
                XCTAssertEqual(entries[Int(entry.index)].entryHash, entry.entryHash)
                duplicates += 1
            } else if entry.index == Int64(entries.count) {
                entries.append(entry)
                stored += 1
            }
        }
        if loseNextResponse {
            loseNextResponse = false
            throw NodeClientError.transport("Не удалось подключиться к узлу")
        }
        var receipt = SyncReceipt(participantId: request.participantId, entryCount: Int64(entries.count),
                                  lastEntryHash: entries.last?.entryHash ?? zeroHash, issuedAt: now)
        receipt.signature = ProtocolCrypto.normalizeLowS(try key.sign(try receipt.body()))
        var certificate: CertificateInfo?
        if status == "active", let p = participant {
            serial += 1
            var cert = Certificate(serial: serial, participantId: p.id, publicKey: p.publicKey, spendCap: p.spendCap,
                                   validFrom: now - 60, validUntil: now + 7 * 86_400)
            cert.signature = ProtocolCrypto.normalizeLowS(try key.sign(try cert.body()))
            certificate = CertificateInfo(certificate: try cert.toBytes(), serial: serial, spendCap: p.spendCap,
                                          validFrom: cert.validFrom, validUntil: cert.validUntil)
        }
        return SyncResponse(receipt: .init(raw: try receipt.toBytes()), status: status,
                            statusMessage: status == "suspended" ? "Участник приостановлен" : nil,
                            certificate: certificate, stored: stored, duplicates: duplicates, rejected: [],
                            clearingReport: report, nextClearingAt: nextClearingAt)
    }

    func issueCertificate(id: UUID, publicKey: Data, spendCap: Int64) throws -> Certificate {
        participant = (id, publicKey, spendCap)
        var cert = Certificate(serial: serial, participantId: id, publicKey: publicKey, spendCap: spendCap,
                               validFrom: now - 3_600, validUntil: now + 86_400)
        cert.signature = ProtocolCrypto.normalizeLowS(try key.sign(try cert.body()))
        return cert
    }
}

final class SyncTests: XCTestCase {
    private var node: FakeNode!
    private var key: SoftwareSigner!
    private var journal: Journal!
    private var profiles: ProfileStore!
    private var profile: ParticipantProfile!
    private var cert: Certificate!
    private var state: InMemorySyncStateStore!
    private let payerState = InMemoryPayerStateStore()

    override func setUpWithError() throws {
        node = FakeNode()
        key = SoftwareSigner()
        let id = UUID()
        cert = try node.issueCertificate(id: id, publicKey: key.publicKey, spendCap: 1_000_000)
        profile = ParticipantProfile(nodeURL: URL(string: "https://node.local")!, participantId: id, name: "A",
                                     certificate: try cert.toBytes(), nodePublicKey: node.key.publicKey,
                                     registeredAt: node.now)
        profiles = ProfileStore(store: InMemorySecretStore())
        try profiles.save(profile)
        journal = Journal(storage: InMemoryJournalStorage())
        state = InMemorySyncStateStore()
    }

    private func synchronizer(batch: Int = Synchronizer.batchSize) -> Synchronizer {
        Synchronizer(transport: node, journal: journal, profiles: profiles, state: state, batchSize: batch)
    }

    /// n исходящих платежей в журнале.
    @discardableResult
    private func pay(_ n: Int) throws -> [OutgoingPayment] {
        let payer = Payer(journal: journal, certificate: cert, state: payerState)
        return try (0..<n).map { i in
            let p = try payer.pay(signer: key, payee: PayeeCode(payeeId: UUID(), name: "B"), amount: 100,
                                  now: node.now + Int64(i))
            payer.confirm(p)
            return p
        }
    }

    @MainActor
    func testBatchesReceiptsCertificate() async throws {
        try pay(5)
        let outcome = try await synchronizer(batch: 2).run(profile: profile, signer: key, now: node.now + 100)
        XCTAssertEqual(outcome.batches, 3)
        XCTAssertEqual(node.requests.map(\.fromIndex), [0, 2, 4])
        XCTAssertEqual(node.requests.map(\.entries.count), [2, 2, 1])
        XCTAssertEqual(outcome.stored, 5)
        XCTAssertEqual(outcome.duplicates, 0)
        XCTAssertEqual(outcome.acceptedCount, 5)
        XCTAssertTrue(try journal.records().allSatisfy { $0.status == .synced })
        XCTAssertEqual(try synchronizer().firstUnconfirmedIndex(), 5)
        // Новый сертификат сохранен в профиле.
        XCTAssertEqual(outcome.certificate?.serial, 4)
        XCTAssertEqual(try profiles.load()?.parsedCertificate().serial, 4)
        XCTAssertEqual(state.load().lastSyncAt, node.now + 100)
        XCTAssertNotNil(state.load().lastReceipt)

        // Повтор без новых записей: пустой пакет с номера 5, квитанция та же.
        let again = try await synchronizer().run(profile: profile, signer: key)
        XCTAssertEqual(node.requests.last?.fromIndex, 5)
        XCTAssertEqual(node.requests.last?.entries.count, 0)
        XCTAssertEqual(again.acceptedCount, 5)
        XCTAssertEqual(node.entries.count, 5)
    }

    @MainActor
    func testResumeAfterLostResponseWithoutDuplicates() async throws {
        try pay(4)
        node.loseNextResponse = true
        do {
            _ = try await synchronizer(batch: 3).run(profile: profile, signer: key)
            XCTFail("ожидался обрыв")
        } catch let error as NodeClientError {
            guard case .transport = error else { return XCTFail("\(error)") }
        }
        // Узел сохранил 3 записи, устройство об этом не знает.
        XCTAssertEqual(node.entries.count, 3)
        XCTAssertEqual(try synchronizer().firstUnconfirmedIndex(), 0)
        try pay(1)

        let outcome = try await synchronizer(batch: 3).run(profile: profile, signer: key)
        XCTAssertEqual(node.requests.suffix(2).map(\.fromIndex), [0, 3])
        XCTAssertEqual(outcome.duplicates, 3)
        XCTAssertEqual(outcome.stored, 2)
        XCTAssertEqual(node.entries.count, 5)
        XCTAssertEqual(node.entries.map(\.index), [0, 1, 2, 3, 4])
        XCTAssertTrue(try journal.records().allSatisfy { $0.status == .synced })
    }

    @MainActor
    func testSyncGapRestartsFromExpectedIndex() async throws {
        try pay(3)
        _ = try await synchronizer().run(profile: profile, signer: key)
        // Узел восстановлен из копии и помнит только первую запись.
        node.entries = Array(node.entries.prefix(1))
        try pay(1)
        let outcome = try await synchronizer().run(profile: profile, signer: key)
        XCTAssertEqual(node.requests.suffix(2).map(\.fromIndex), [3, 1])
        XCTAssertEqual(outcome.acceptedCount, 4)
        XCTAssertEqual(node.entries.count, 4)
    }

    /// Журнал больше предела одного запроса уходит несколькими пакетами по 500 записей.
    @MainActor
    func testJournalOverBatchLimitIsSplit() async throws {
        var tx: ClearingProtocol.Transaction?
        var entry: JournalEntry?
        for i in 0..<Int64(1_001) {
            tx = try createPayment(signer: key, certificate: cert, lastTransaction: tx, payeeId: UUID(), amount: 1,
                                   now: node.now + i)
            entry = try JournalEntry.append(after: entry, direction: .outgoing, tx: try XCTUnwrap(tx).toBytes(),
                                            recordedAt: node.now + i, payerCertificate: nil)
            try journal.storage.insert(JournalRecord(entry: try XCTUnwrap(entry)))
        }
        let outcome = try await synchronizer().run(profile: profile, signer: key)
        XCTAssertEqual(node.requests.map(\.entries.count), [500, 500, 1])
        XCTAssertEqual(outcome.sentEntries, 1_001)
        XCTAssertEqual(try journal.unsyncedCount(), 0)
    }

    @MainActor
    func testClearingReportMarksClearedOnce() async throws {
        let payments = try pay(3)
        let hashes = try payments.prefix(2).map { try $0.transaction.txHash() }
        node.report = ClearingReport(runId: 7, finishedAt: node.now, paid: 200, received: 0, net: -200,
                                     transfers: [], balance: 5_000, reserved: 999_800, clearedPaid: 200,
                                     clearedTxHashes: hashes)
        let outcome = try await synchronizer().run(profile: profile, signer: key)
        XCTAssertEqual(outcome.newReport?.runId, 7)
        XCTAssertEqual(outcome.clearedCount, 2)
        XCTAssertEqual(outcome.clearedRecords.map(\.index), [0, 1])
        XCTAssertEqual(try journal.records().map(\.status), [.cleared, .cleared, .synced])
        XCTAssertEqual(state.load().knownClearingRunId, 7)
        // Следующая синхронизация сообщает узлу известный сеанс; тот же отчет не новый.
        let again = try await synchronizer().run(profile: profile, signer: key)
        XCTAssertEqual(node.requests.last?.knownClearingRunId, 7)
        XCTAssertNil(again.newReport)
        XCTAssertTrue(again.clearedRecords.isEmpty)
    }

    /// Два сеанса клиринга между синхронизациями: отчет последнего сеанса содержит хеши
    /// всех исполненных с известного сеанса, уведомление — по всем новым записям сразу.
    @MainActor
    func testTwoClearingRunsBetweenSyncsNotifyEverythingOnce() async throws {
        let payments = try pay(3)
        let hashes = try payments.map { try $0.transaction.txHash() }
        node.report = ClearingReport(runId: 7, finishedAt: node.now, paid: 100, received: 0, net: -100,
                                     transfers: [], balance: 5_000, reserved: 999_900, clearedPaid: 100,
                                     clearedTxHashes: [hashes[0]])
        let first = try await synchronizer().run(profile: profile, signer: key)
        XCTAssertEqual(first.clearedRecords.map(\.index), [0])
        // Сеансы 8 и 9 прошли без синхронизации; узел отдает отчет 9 с хешами после сеанса 7.
        node.report = ClearingReport(runId: 9, finishedAt: node.now + 600, paid: 100, received: 0, net: -100,
                                     transfers: [], balance: 5_000, reserved: 999_700, clearedPaid: 300,
                                     clearedTxHashes: [hashes[0], hashes[1], hashes[2]])
        let second = try await synchronizer().run(profile: profile, signer: key)
        XCTAssertEqual(second.clearedRecords.map(\.index), [1, 2])
        XCTAssertEqual(Notices.cleared(second.clearedRecords)?.body, "Исполнено 2 платежа, списано 2 ₽")
    }

    @MainActor
    func testSuspendedParticipantGetsNoCertificate() async throws {
        try pay(1)
        node.status = "suspended"
        let outcome = try await synchronizer().run(profile: profile, signer: key)
        XCTAssertNil(outcome.certificate)
        XCTAssertEqual(outcome.suspendedMessage, "Участник приостановлен")
        XCTAssertEqual(try profiles.load()?.parsedCertificate().serial, cert.serial)
        XCTAssertEqual(try journal.records().first?.status, .synced)
    }

    @MainActor
    func testForeignReceiptIsRejected() async throws {
        try pay(1)
        let other = ParticipantProfile(nodeURL: profile.nodeURL, participantId: profile.participantId, name: "A",
                                       certificate: profile.certificate, nodePublicKey: SoftwareSigner().publicKey,
                                       registeredAt: 0)
        do {
            _ = try await synchronizer().run(profile: other, signer: key)
            XCTFail("квитанция чужого узла")
        } catch let error as SyncError {
            XCTAssertEqual(error, .receipt("подпись не принадлежит узлу"))
        }
        XCTAssertEqual(try journal.records().first?.status, .unsynced)
    }

    /// Ключ синхронизации (этап E5): запрос подписан им, а новый сертификат выдан на
    /// ключ платежей из профиля и все равно принимается. Время следующего клиринга сохраняется.
    @MainActor
    func testSyncWithSyncKeyKeepsPaymentCertificate() async throws {
        try pay(2)
        node.nextClearingAt = node.now + 3_600
        let syncKey = SoftwareSigner()
        let outcome = try await synchronizer().run(profile: profile, key: .sync(syncKey))
        XCTAssertEqual(node.keys, [.sync])
        XCTAssertEqual(outcome.acceptedCount, 2)
        let saved = try XCTUnwrap(try profiles.load()?.parsedCertificate())
        XCTAssertEqual(saved.publicKey, key.publicKey)
        XCTAssertGreaterThan(saved.serial, cert.serial)
        XCTAssertEqual(outcome.nextClearingAt, node.now + 3_600)
        XCTAssertEqual(state.load().nextClearingAt, node.now + 3_600)

        // Ключ платежей, как в MVP; расписание выключили — время пропадает.
        node.nextClearingAt = nil
        let again = try await synchronizer().run(profile: profile, signer: key)
        XCTAssertEqual(node.keys, [.sync, .payment])
        XCTAssertNil(again.nextClearingAt)
        XCTAssertNil(state.load().nextClearingAt)
    }

    /// Сертификат на чужой ключ не сохраняется, каким бы ключом ни был подписан запрос.
    @MainActor
    func testCertificateForOtherKeyRejectedWithSyncKey() async throws {
        node.participant = (profile.participantId, SoftwareSigner().publicKey, 1_000_000)
        do {
            _ = try await synchronizer().run(profile: profile, key: .sync(SoftwareSigner()))
            XCTFail("сертификат на чужой ключ принят")
        } catch let error as NodeClientError {
            XCTAssertEqual(error, .invalidResponse("сертификат выдан не этому устройству"))
        }
        XCTAssertEqual(try profiles.load()?.parsedCertificate().serial, cert.serial)
    }

    func testReportDecodesServerJSON() throws {
        // Формат server/app/services/reports.py.
        let json = """
        {"run_id": 3, "finished_at": 1760000000, "paid": 15000, "received": 2500, "net": -12500,
         "transfers": [{"debtor_id": "129dfefa-6a32-4e2b-9288-6ce81e2e4721",
                        "creditor_id": "229dfefa-6a32-4e2b-9288-6ce81e2e4721", "amount": 12500}],
         "balance": 87500, "reserved": 0, "cleared_paid": 15000,
         "cleared_tx_hashes": ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="]}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let report = try decoder.decode(ClearingReport.self, from: Data(json.utf8))
        XCTAssertEqual(report.net, -12500)
        XCTAssertEqual(report.transfers.first?.amount, 12500)
        XCTAssertEqual(report.clearedTxHashes.first, Data(count: 32))
    }
}
