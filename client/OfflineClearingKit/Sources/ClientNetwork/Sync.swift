// Синхронизация журнала с узлом.
//
// Записи отправляются пакетами, начиная с первой неподтвержденной. На каждый пакет узел
// отвечает подписанной квитанцией. Если связь оборвалась, записи отправляются повторно:
// уже принятые узел пропускает, поэтому ничего не теряется и не удваивается.
import Foundation
import ClearingProtocol
import ClientJournal

// MARK: - Запрос и ответ

/// Запись журнала в запросе синхронизации.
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

/// Запрос синхронизации: пакет записей журнала.
public struct SyncRequest: Encodable, Equatable, Sendable {
    public let participantId: UUID
    public let fromIndex: Int64
    public let entries: [SyncEntry]
    public let knownClearingRunId: Int64?
}

/// Ответ узла на синхронизацию.
public struct SyncResponse: Decodable, Equatable, Sendable {
    public struct Receipt: Decodable, Equatable, Sendable {
        /// Квитанция в двоичном виде.
        public let raw: Data
    }

    /// Запись, которую узел отклонил, и причина отказа.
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
    /// Время следующего клиринга или `nil`, если расписание выключено.
    public let nextClearingAt: Int64?
}

/// Отчет о последнем клиринге, в котором участвовал участник.
public struct ClearingReport: Codable, Equatable, Sendable {
    /// Итоговый перевод между двумя участниками.
    public struct Transfer: Codable, Equatable, Sendable {
        public let debtorId: UUID
        public let creditorId: UUID
        public let amount: Int64
    }

    public let runId: Int64
    public let finishedAt: Int64
    /// Сколько заплачено и получено в этом клиринге и разница между ними.
    public let paid: Int64
    public let received: Int64
    public let net: Int64
    public let transfers: [Transfer]
    /// Свободный остаток счета и резерв после клиринга.
    public let balance: Int64
    public let reserved: Int64
    public let clearedPaid: Int64
    /// Хеши транзакций, исполненных после последнего известного клиенту клиринга.
    public let clearedTxHashes: [Data]
}

/// Отправка запроса синхронизации. В тестах узел заменяет имитация.
public protocol SyncTransport {
    func sync(_ request: SyncRequest, key: RequestKey) async throws -> SyncResponse
}

extension NodeClient: SyncTransport {}

// MARK: - Состояние синхронизации на устройстве

/// Сведения о последней синхронизации.
public struct SyncState: Codable, Equatable, Sendable {
    public var lastSyncAt: Int64?
    /// Последняя квитанция узла.
    public var lastReceipt: Data?
    public var lastReport: ClearingReport?
    /// Время следующего клиринга по расписанию.
    public var nextClearingAt: Int64?
    /// Номера записей журнала, которые узел отклонил. Такие платежи не будут исполнены.
    ///
    /// Значения нет в состоянии, сохраненном прежними версиями приложения.
    public var rejectedIndexes: Set<Int64>?

    public var knownClearingRunId: Int64? { lastReport?.runId }

    public init() {}
}

/// Место хранения состояния синхронизации.
public protocol SyncStateStore: AnyObject {
    func load() -> SyncState
    func save(_ state: SyncState)
}

/// Хранит состояние в памяти. Используется в тестах.
public final class InMemorySyncStateStore: SyncStateStore {
    private var state = SyncState()
    public init() {}
    public func load() -> SyncState { state }
    public func save(_ state: SyncState) { self.state = state }
}

/// Хранит состояние в `UserDefaults`.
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

/// Результат синхронизации.
public struct SyncOutcome: Equatable, Sendable {
    /// Число отправленных пакетов и записей в них.
    public var batches = 0
    public var sentEntries = 0
    /// Сколько записей узел сохранил и сколько уже знал.
    public var stored = 0
    public var duplicates = 0
    public var rejected: [SyncResponse.RejectedEntry] = []
    /// Сколько всего записей журнала принял узел.
    public var acceptedCount: Int64 = 0
    public var receipt: SyncReceipt?
    /// Новый сертификат или `nil`, если участник приостановлен.
    public var certificate: Certificate?
    public var suspendedMessage: String?
    /// Отчет о клиринге, которого на устройстве еще не было.
    public var newReport: ClearingReport?
    public var clearedCount = 0
    /// Записи, которые стали исполненными. Могут относиться к нескольким клирингам.
    public var clearedRecords: [JournalRecord] = []
    /// Время следующего клиринга или `nil`, если расписание выключено.
    public var nextClearingAt: Int64?
}

/// Ошибка проверки ответа узла.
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

/// Передает журнал на узел и сохраняет полученные сертификат и отчет.
public final class Synchronizer {
    public static let batchSize = 500
    /// Сообщение для участника, которого приостановил оператор.
    public static let suspendedMessage = "Оператор приостановил ваш доступ: пополнить резерв "
        + "и продлить оплату без сети нельзя"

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

    /// Синхронизирует журнал, подписывая каждый пакет ключом платежей.
    @MainActor
    public func run(profile: ParticipantProfile, signer: TransactionSigner,
                    now: Int64 = Int64(Date().timeIntervalSince1970)) async throws -> SyncOutcome {
        try await run(profile: profile, key: .payment(signer), now: now)
    }

    /// Синхронизирует журнал.
    ///
    /// Журнал читается и изменяется на главном потоке, подпись и запросы выполняются в фоне.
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
                // Узел потерял часть записей, например после восстановления из копии.
                // Отправляем их снова с номера, который он ждет.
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
            current.rejectedIndexes = (current.rejectedIndexes ?? []).subtracting(batch.map(\.index))
                .union(response.rejected.map(\.index))
            // Узел сообщает об отказе один раз, поэтому сохраняем его до отправки следующего пакета.
            state.save(current)
            last = response

            let total = Int64(try journal.records().count)
            if receipt.entryCount <= from || receipt.entryCount >= total { break }
            from = receipt.entryCount
        }

        guard let last else { return outcome }
        if last.status == "active", let info = last.certificate {
            outcome.certificate = try saveCertificate(info.certificate, profile: profile)
        } else {
            outcome.suspendedMessage = Self.suspendedMessage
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

    /// Проверяет квитанцию и отмечает подтвержденные записи.
    ///
    /// Квитанция должна быть подписана узлом, выдана этому участнику и совпадать с журналом.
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
        // Запрос мог подписать ключ синхронизации, а в сертификате всегда ключ платежей,
        // поэтому сравниваем с ключом из прежнего сертификата.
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
