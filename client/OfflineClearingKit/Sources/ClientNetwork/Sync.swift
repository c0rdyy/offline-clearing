// Синхронизация журнала с узлом (docs/05_Клиент.md, раздел 4; docs/07_Архитектура.md,
// раздел 5; US-6; этап C10).
//
// Записи уходят начиная с первой неподтвержденной, пакетами до 500. После каждого
// пакета узел присылает подписанную квитанцию, и записи до номера в квитанции
// получают статус «синхронизирована». Если связь оборвалась, следующая синхронизация
// начинается с первой неподтвержденной записи: узел отбрасывает уже принятые
// (повтор безопасен), поэтому записи не теряются и не дублируются.
import Foundation
import ClearingProtocol
import ClientJournal

// MARK: - Запрос и ответ /sync

public struct SyncEntry: Encodable, Equatable, Sendable {
    public let index: Int64
    public let direction: String
    public let tx: Data
    public let payerCertificate: Data?
    public let entryHash: Data
    public let recordedAt: Int64

    public init(_ entry: JournalEntry) {
        index = entry.index
        direction = entry.direction.rawValue
        tx = entry.tx
        payerCertificate = entry.payerCertificate
        entryHash = entry.entryHash
        recordedAt = entry.recordedAt
    }
}

public struct SyncRequest: Encodable, Equatable, Sendable {
    public let participantId: UUID
    public let fromIndex: Int64
    public let entries: [SyncEntry]
    public let knownClearingRunId: Int64?
}

public struct SyncResponse: Decodable, Equatable, Sendable {
    public struct Receipt: Decodable, Equatable, Sendable {
        /// Квитанция целиком (130 байт); остальные поля ответа — ее копия для удобства.
        public let raw: Data
    }

    public struct RejectedEntry: Decodable, Equatable, Sendable {
        public let index: Int64
        public let code: String
        public let message: String
    }

    public let receipt: Receipt
    public let status: String
    public let statusMessage: String?
    public let certificate: CertificateInfo?
    public let stored: Int
    public let duplicates: Int
    public let rejected: [RejectedEntry]
    public let clearingReport: ClearingReport?
    /// Следующий клиринг по расписанию (секунды Unix); nil — расписание выключено
    /// или узел старше этапа E.
    public let nextClearingAt: Int64?
}

/// Отчет о последнем клиринге с участием участника (docs/04_Клиринг.md, раздел 4).
public struct ClearingReport: Codable, Equatable, Sendable {
    public struct Transfer: Codable, Equatable, Sendable {
        public let debtorId: UUID
        public let creditorId: UUID
        public let amount: Int64
    }

    public let runId: Int64
    public let finishedAt: Int64
    /// Сколько участник заплатил и получил в сеансе, и чистая позиция (received − paid).
    public let paid: Int64
    public let received: Int64
    public let net: Int64
    public let transfers: [Transfer]
    /// Счет участника после клиринга: свободный остаток и резерв.
    public let balance: Int64
    public let reserved: Int64
    public let clearedPaid: Int64
    /// tx_hash (SHA-256 всех 177 байт с подписью) транзакций участника, исполненных
    /// после известного клиенту сеанса.
    public let clearedTxHashes: [Data]
}

/// Транспорт синхронизации: NodeClient в приложении, имитация узла в тестах.
/// key — ключ платежей или ключ синхронизации (заголовок X-Key).
public protocol SyncTransport {
    func sync(_ request: SyncRequest, key: RequestKey) async throws -> SyncResponse
}

extension NodeClient: SyncTransport {}

// MARK: - Состояние синхронизации на устройстве

public struct SyncState: Codable, Equatable, Sendable {
    public var lastSyncAt: Int64?
    /// Последняя квитанция узла (130 байт).
    public var lastReceipt: Data?
    public var lastReport: ClearingReport?
    /// Следующий клиринг по расписанию из последнего ответа узла.
    public var nextClearingAt: Int64?

    public var knownClearingRunId: Int64? { lastReport?.runId }

    public init() {}
}

public protocol SyncStateStore: AnyObject {
    func load() -> SyncState
    func save(_ state: SyncState)
}

public final class InMemorySyncStateStore: SyncStateStore {
    private var state = SyncState()
    public init() {}
    public func load() -> SyncState { state }
    public func save(_ state: SyncState) { self.state = state }
}

public final class UserDefaultsSyncStateStore: SyncStateStore {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "sync-state") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> SyncState {
        guard let data = defaults.data(forKey: key),
              let state = try? JSONDecoder().decode(SyncState.self, from: data) else { return SyncState() }
        return state
    }

    public func save(_ state: SyncState) {
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: key) }
    }
}

// MARK: - Синхронизация

public struct SyncOutcome: Equatable, Sendable {
    /// Сколько пакетов отправлено и сколько записей в них было.
    public var batches = 0
    public var sentEntries = 0
    /// Сохранено узлом впервые и отброшено как уже известные.
    public var stored = 0
    public var duplicates = 0
    public var rejected: [SyncResponse.RejectedEntry] = []
    /// Число записей журнала, принятых узлом по последней квитанции.
    public var acceptedCount: Int64 = 0
    public var receipt: SyncReceipt?
    /// Новый сертификат сохранен в профиле (nil — узел не выдал: участник приостановлен).
    public var certificate: Certificate?
    public var suspendedMessage: String?
    /// Отчет о клиринге, если он новее известного устройству.
    public var newReport: ClearingReport?
    public var clearedCount = 0
    /// Записи, которые эта синхронизация перевела в «исполнена» (по ним — уведомление, этап E10).
    /// Если между синхронизациями прошло несколько сеансов клиринга, здесь записи всех сеансов.
    public var clearedRecords: [JournalRecord] = []
    /// Следующий клиринг по расписанию; nil — расписание выключено.
    public var nextClearingAt: Int64?
}

public enum SyncError: Error, Equatable, CustomStringConvertible {
    case receipt(String)
    case journalAhead

    public var description: String {
        switch self {
        case let .receipt(message): return "Квитанция узла не прошла проверку: \(message)"
        case .journalAhead: return "Узел принял больше записей, чем есть в журнале устройства"
        }
    }
}

public final class Synchronizer {
    public static let batchSize = 500

    private let transport: SyncTransport
    private let journal: Journal
    private let profiles: ProfileStore
    private let state: SyncStateStore
    private let batchSize: Int

    public init(transport: SyncTransport, journal: Journal, profiles: ProfileStore, state: SyncStateStore,
                batchSize: Int = Synchronizer.batchSize) {
        precondition((1...Self.batchSize).contains(batchSize))
        self.transport = transport
        self.journal = journal
        self.profiles = profiles
        self.state = state
        self.batchSize = batchSize
    }

    /// Номер первой записи, которую узел еще не подтвердил.
    @MainActor
    public func firstUnconfirmedIndex() throws -> Int64 {
        let records = try journal.records()
        return records.first { $0.status == .unsynced }?.index ?? Int64(records.count)
    }

    /// Синхронизация ключом платежей, как в MVP: Face ID на каждый пакет.
    @MainActor
    public func run(profile: ParticipantProfile, signer: TransactionSigner,
                    now: Int64 = Int64(Date().timeIntervalSince1970)) async throws -> SyncOutcome {
        try await run(profile: profile, key: .payment(signer), now: now)
    }

    /// Передать журнал, проверить квитанции, сохранить новый сертификат и отчет.
    /// key — ключ синхронизации (без Face ID) или ключ платежей.
    ///
    /// Журнал (SwiftData) читается и меняется только на главном потоке; запрос к узлу
    /// идет в фоне, подпись запроса тоже (внутри NodeClient).
    @MainActor
    public func run(profile: ParticipantProfile, key: RequestKey,
                    now: Int64 = Int64(Date().timeIntervalSince1970)) async throws -> SyncOutcome {
        var outcome = SyncOutcome()
        var current = state.load()
        var from = try firstUnconfirmedIndex()
        var restartedAfterGap = false
        var last: SyncResponse?

        while true {
            let batch = Array(try journal.records(from: from).prefix(batchSize))
            let request = SyncRequest(participantId: profile.participantId, fromIndex: from,
                                      entries: batch.map { SyncEntry($0.entry) },
                                      knownClearingRunId: current.knownClearingRunId)
            let response: SyncResponse
            do {
                response = try await transport.sync(request, key: key)
            } catch let NodeClientError.syncGap(expected, _) where expected < from && !restartedAfterGap {
                // Узел потерял часть принятых записей (например, восстановлен из копии):
                // отправляем еще раз с номера, который он ждет.
                restartedAfterGap = true
                from = expected
                continue
            }
            outcome.batches += 1
            outcome.sentEntries += batch.count
            outcome.stored += response.stored
            outcome.duplicates += response.duplicates
            outcome.rejected += response.rejected

            let receipt = try check(response.receipt.raw, profile: profile)
            outcome.receipt = receipt
            outcome.acceptedCount = receipt.entryCount
            current.lastReceipt = response.receipt.raw
            last = response

            let total = Int64(try journal.records().count)
            if receipt.entryCount <= from || receipt.entryCount >= total { break }
            from = receipt.entryCount
        }

        guard let last else { return outcome }
        if last.status == "active", let info = last.certificate {
            outcome.certificate = try saveCertificate(info.certificate, profile: profile)
        } else {
            outcome.suspendedMessage = last.statusMessage
                ?? "Участник приостановлен, новый сертификат не выдан. Обратитесь к оператору узла"
        }
        if let report = last.clearingReport, report.runId != current.knownClearingRunId {
            let hashes = Set(report.clearedTxHashes)
            let newlyCleared = try journal.records().filter { $0.status != .cleared && hashes.contains($0.txHash) }
            try journal.markCleared(txHashes: hashes)
            outcome.clearedCount = newlyCleared.count
            outcome.clearedRecords = newlyCleared
            outcome.newReport = report
            current.lastReport = report
        }
        current.nextClearingAt = last.nextClearingAt
        outcome.nextClearingAt = last.nextClearingAt
        current.lastSyncAt = now
        state.save(current)
        return outcome
    }

    /// Квитанция подписана узлом, выдана этому участнику и совпадает с журналом;
    /// записи до нее получают статус «синхронизирована».
    @MainActor
    private func check(_ raw: Data, profile: ParticipantProfile) throws -> SyncReceipt {
        let receipt: SyncReceipt
        do { receipt = try SyncReceipt(bytes: raw) } catch { throw SyncError.receipt("неверный формат") }
        guard receipt.signatureValid(nodePublicKey: profile.nodePublicKey) else {
            throw SyncError.receipt("подпись не принадлежит узлу")
        }
        guard receipt.participantId == profile.participantId else {
            throw SyncError.receipt("выдана другому участнику")
        }
        guard let index = receipt.acceptedUpToIndex else { return receipt }
        guard let record = try journal.records(from: index).first, record.index == index else {
            throw SyncError.journalAhead
        }
        guard record.entry.entryHash == receipt.lastEntryHash else {
            throw SyncError.receipt("последняя запись не совпадает с журналом устройства")
        }
        try journal.markSynced(upTo: index)
        return receipt
    }

    @MainActor
    private func saveCertificate(_ bytes: Data, profile: ParticipantProfile) throws -> Certificate {
        let cert = try Certificate(bytes: bytes)
        guard cert.signatureValid(nodePublicKey: profile.nodePublicKey) else {
            throw NodeClientError.invalidResponse("сертификат не подписан ключом узла")
        }
        // Запрос мог подписать ключ синхронизации, а в сертификате всегда ключ платежей:
        // сравниваем с ключом из текущего сертификата профиля.
        let paymentKey = try profile.parsedCertificate().publicKey
        guard cert.participantId == profile.participantId, cert.publicKey == paymentKey else {
            throw NodeClientError.invalidResponse("сертификат выдан не этому устройству")
        }
        var updated = try profiles.load() ?? profile
        updated.certificate = bytes
        try profiles.save(updated)
        return cert
    }
}
