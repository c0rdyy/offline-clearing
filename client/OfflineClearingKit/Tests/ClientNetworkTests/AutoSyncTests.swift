// Политика автосинхронизации (этап E7, docs/10 п. 3.2): по тесту на каждое правило
// с поддельными часами и синхронизацией, плюс одновременная оплата и синхронизация
// с настоящим Synchronizer против имитации узла (FakeNode из SyncTests).
import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientCrypto
@testable import ClientJournal
@testable import ClientNetwork

/// Поддельная синхронизация: заранее заданные ответы и «ворота», на которых
/// синхронизация ждет, пока тест ее не отпустит.
@MainActor
private final class FakeSync {
    var results: [Result<SyncOutcome, Error>] = []
    var calls = 0
    var gated = false
    private var gate: CheckedContinuation<Void, Never>?

    func run() async throws -> SyncOutcome {
        calls += 1
        if gated {
            await withCheckedContinuation { gate = $0 }
        }
        return try (results.isEmpty ? .success(SyncOutcome()) : results.removeFirst()).get()
    }

    var waiting: Bool { gate != nil }

    func open() {
        gated = false
        gate?.resume()
        gate = nil
    }
}

final class AutoSyncTests: XCTestCase {
    private var clock: TimeInterval = 1_760_000_000
    private var randomValue = 0.5
    private var unsynced = false
    private var retries: [TimeInterval] = []
    private var notified: [String] = []
    private var fake: FakeSync!

    @MainActor
    private func makeAuto(lastSuccessAt: TimeInterval? = nil) -> AutoSync {
        fake = FakeSync()
        let auto = AutoSync(lastSuccessAt: lastSuccessAt,
                            sync: { [unowned self] in try await self.fake.run() },
                            hasUnsyncedEntries: { [unowned self] in self.unsynced },
                            now: { [unowned self] in self.clock },
                            random: { [unowned self] in self.randomValue },
                            scheduleRetry: { [unowned self] in self.retries.append($0) })
        auto.onAttention = { [unowned self] in self.notified.append($0) }
        return auto
    }

    private let offline = NodeClientError.transport("Не удалось подключиться к узлу")
    private let mismatch = NodeClientError.node(status: 409, code: "journal_mismatch",
                                                message: "Журнал не совпадает с ранее принятым узлом")

    /// Дождаться, пока поддельная синхронизация встанет на «ворота».
    @MainActor
    private func waitUntilGated() async throws {
        for _ in 0..<1_000 where !fake.waiting {
            await Task.yield()
        }
        XCTAssertTrue(fake.waiting, "синхронизация не началась")
    }

    // MARK: Одна синхронизация за раз

    @MainActor
    func testTriggerDuringSyncIsQueuedAndRunsOnceAfter() async throws {
        let auto = makeAuto()
        fake.gated = true
        let first = Task { await auto.trigger(.launch) }
        try await waitUntilGated()
        XCTAssertTrue(auto.state.running)

        // Три повода во время синхронизации — одна синхронизация после нее.
        unsynced = true
        let r1 = await auto.trigger(.newEntry)
        let r2 = await auto.trigger(.network)
        let r3 = await auto.trigger(.newEntry)
        XCTAssertEqual([r1, r2, r3], [.queued, .queued, .queued])
        XCTAssertEqual(fake.calls, 1)

        fake.open()
        let result = await first.value
        XCTAssertEqual(result, .synced(SyncOutcome()))
        XCTAssertEqual(fake.calls, 2)
        XCTAssertFalse(auto.state.running)
    }

    @MainActor
    func testQueuedTriggerStillFollowsRules() async throws {
        // Повод во время синхронизации, после которой новых записей нет: пропускается.
        let auto = makeAuto()
        fake.gated = true
        let first = Task { await auto.trigger(.foreground) }
        try await waitUntilGated()
        let queued = await auto.trigger(.background)
        XCTAssertEqual(queued, .queued)
        fake.open()
        _ = await first.value
        XCTAssertEqual(fake.calls, 1)
    }

    // MARK: Пропуск частых поводов

    @MainActor
    func testSkipsWhenSyncedLessThanMinuteAgoAndNothingNew() async {
        let auto = makeAuto()
        let first = await auto.trigger(.launch)
        XCTAssertEqual(first, .synced(SyncOutcome()))
        XCTAssertEqual(auto.state.lastSuccessAt, clock)

        clock += 30
        let skipped = await auto.trigger(.foreground)
        XCTAssertEqual(skipped, .skipped(.recentlySynced))
        let skippedBackground = await auto.trigger(.background)
        XCTAssertEqual(skippedBackground, .skipped(.recentlySynced))
        XCTAssertEqual(fake.calls, 1)

        // Новая запись — синхронизация, хотя минута не прошла.
        unsynced = true
        let withEntry = await auto.trigger(.newEntry)
        XCTAssertEqual(withEntry, .synced(SyncOutcome()))
        XCTAssertEqual(fake.calls, 2)

        // Через минуту без новых записей — тоже синхронизация.
        unsynced = false
        clock += 61
        let later = await auto.trigger(.foreground)
        XCTAssertEqual(later, .synced(SyncOutcome()))
        XCTAssertEqual(fake.calls, 3)
    }

    @MainActor
    func testLastSuccessFromPreviousLaunchCounts() async {
        let auto = makeAuto(lastSuccessAt: clock - 10)
        let result = await auto.trigger(.launch)
        XCTAssertEqual(result, .skipped(.recentlySynced))
        XCTAssertEqual(fake.calls, 0)
    }

    // MARK: Растущая задержка после сетевых ошибок

    @MainActor
    func testBackoffGrowsAndStopsAtThirtyMinutes() async {
        let auto = makeAuto()
        randomValue = 0.5 // без разброса
        var delays: [TimeInterval] = []
        for attempt in 0..<7 {
            fake.results = [.failure(offline)]
            let trigger: SyncTrigger = attempt == 0 ? .newEntry : .retry
            if let retryAt = auto.state.nextRetryAt { clock = retryAt }
            let result = await auto.trigger(trigger)
            guard case let .networkError(_, retryIn) = result else {
                return XCTFail("ожидалась сетевая ошибка, получено \(result)")
            }
            delays.append(retryIn)
        }
        XCTAssertEqual(delays, [30, 60, 120, 300, 900, 1_800, 1_800])
        XCTAssertEqual(retries, delays)
        XCTAssertEqual(auto.state.failures, 7)
        XCTAssertTrue(auto.state.offline)
        // Сетевые ошибки пользователю не показываются.
        XCTAssertNil(auto.state.attention)
        XCTAssertEqual(notified, [])
    }

    @MainActor
    func testBackoffHasRandomSpread() async {
        for (value, expected) in [(0.0, 24.0), (0.999_999, 36.0), (0.25, 27.0)] {
            let auto = makeAuto()
            randomValue = value
            fake.results = [.failure(offline)]
            let result = await auto.trigger(.newEntry)
            guard case let .networkError(_, retryIn) = result else { return XCTFail("\(result)") }
            XCTAssertEqual(retryIn, expected, accuracy: 0.001)
            XCTAssertEqual(auto.state.nextRetryAt ?? 0, clock + expected, accuracy: 0.001)
        }
    }

    @MainActor
    func testTriggersBeforeRetryTimeAreSkipped() async {
        let auto = makeAuto()
        unsynced = true
        fake.results = [.failure(offline)]
        _ = await auto.trigger(.newEntry)
        let retryAt = auto.state.nextRetryAt!

        clock = retryAt - 1
        for trigger in [SyncTrigger.newEntry, .background, .afterClearing, .retry] {
            let result = await auto.trigger(trigger)
            XCTAssertEqual(result, .skipped(.backoff), "\(trigger)")
        }
        XCTAssertEqual(fake.calls, 1)

        clock = retryAt
        let retried = await auto.trigger(.retry)
        XCTAssertEqual(retried, .synced(SyncOutcome()))
        XCTAssertEqual(auto.state.failures, 0)
        XCTAssertNil(auto.state.nextRetryAt)
        XCTAssertFalse(auto.state.offline)
    }

    @MainActor
    func testNetworkLaunchAndForegroundResetBackoff() async {
        for trigger in [SyncTrigger.network, .launch, .foreground] {
            let auto = makeAuto()
            unsynced = true
            fake.results = [.failure(offline), .failure(offline), .failure(offline)]
            _ = await auto.trigger(.newEntry)
            clock = auto.state.nextRetryAt!
            _ = await auto.trigger(.retry)
            XCTAssertEqual(auto.state.failures, 2)

            // Сразу, не дожидаясь назначенной попытки, и задержка снова с 30 с.
            clock += 1
            let result = await auto.trigger(trigger)
            XCTAssertEqual(result, .networkError(message: "\(offline)", retryIn: 30), "\(trigger)")
            XCTAssertEqual(auto.state.failures, 1)
            XCTAssertEqual(fake.calls, 3)
        }
    }

    @MainActor
    func testServerOverloadIsNetworkError() async {
        let auto = makeAuto()
        fake.results = [.failure(NodeClientError.node(status: 429, code: "rate_limited", message: "Слишком часто"))]
        let result = await auto.trigger(.newEntry)
        XCTAssertEqual(result, .networkError(message: "Слишком часто", retryIn: 30))
        XCTAssertEqual(AutoSync.classify(NodeClientError.node(status: 503, code: "http_503", message: "")), .network)
        XCTAssertEqual(AutoSync.classify(NodeClientError.node(status: 502, code: "http_502", message: "")), .network)
    }

    // MARK: Ошибки, которые требуют человека

    @MainActor
    func testAttentionErrorNotifiesOnceAndPausesAutomaticTriggers() async {
        let auto = makeAuto()
        unsynced = true
        fake.results = [.failure(mismatch)]
        let result = await auto.trigger(.newEntry)
        XCTAssertEqual(result, .attention(message: mismatch.description))
        XCTAssertEqual(auto.state.attention, mismatch.description)
        XCTAssertEqual(notified, [mismatch.description])
        XCTAssertTrue(retries.isEmpty, "повтор по таймеру не назначается")

        clock += 3_600
        for trigger in [SyncTrigger.newEntry, .network, .background, .afterClearing, .retry] {
            let skipped = await auto.trigger(trigger)
            XCTAssertEqual(skipped, .skipped(.attention), "\(trigger)")
        }
        XCTAssertEqual(fake.calls, 1)

        // Выход на передний план проверяет еще раз; та же ошибка повторно не уведомляет.
        fake.results = [.failure(mismatch)]
        _ = await auto.trigger(.foreground)
        XCTAssertEqual(fake.calls, 2)
        XCTAssertEqual(notified.count, 1)

        // Оператор исправил, синхронизация прошла — баннер снят.
        _ = await auto.trigger(.foreground)
        XCTAssertNil(auto.state.attention)
        XCTAssertEqual(fake.calls, 3)
    }

    @MainActor
    func testSuspendedParticipantNeedsAttention() async {
        let auto = makeAuto()
        var outcome = SyncOutcome()
        outcome.suspendedMessage = "Участник приостановлен"
        fake.results = [.success(outcome), .success(outcome)]
        _ = await auto.trigger(.launch)
        XCTAssertEqual(auto.state.lastSuccessAt, clock, "журнал на узел ушел")
        XCTAssertEqual(auto.state.attention, "Участник приостановлен")
        XCTAssertEqual(notified, ["Участник приостановлен"])

        clock += 120
        _ = await auto.trigger(.foreground)
        XCTAssertEqual(notified.count, 1, "одно уведомление на одну и ту же ошибку")

        // Участника восстановили — снова можно уведомить, если его приостановят опять.
        _ = await auto.trigger(.manual)
        XCTAssertNil(auto.state.attention)
        fake.results = [.success(outcome)]
        _ = await auto.trigger(.manual)
        XCTAssertEqual(notified.count, 2)
    }

    func testClassification() {
        XCTAssertEqual(AutoSync.classify(NodeClientError.transport("нет сети")), .network)
        XCTAssertEqual(AutoSync.classify(mismatch), .attention)
        XCTAssertEqual(AutoSync.classify(NodeClientError.node(status: 401, code: "sync_key_not_set", message: "")),
                       .attention)
        XCTAssertEqual(AutoSync.classify(NodeClientError.invalidResponse("подпись")), .attention)
        XCTAssertEqual(AutoSync.classify(SyncError.receipt("подпись не принадлежит узлу")), .attention)
        XCTAssertEqual(AutoSync.classify(SyncError.journalAhead), .attention)
    }

    // MARK: Ручная синхронизация

    @MainActor
    func testManualIgnoresSkipBackoffAndAttention() async {
        let auto = makeAuto()
        _ = await auto.trigger(.launch)
        clock += 5
        let recent = await auto.trigger(.manual)
        XCTAssertEqual(recent, .synced(SyncOutcome()))

        fake.results = [.failure(offline)]
        clock += 100
        _ = await auto.trigger(.manual)
        XCTAssertNotNil(auto.state.nextRetryAt)
        let duringBackoff = await auto.trigger(.manual)
        XCTAssertEqual(duringBackoff, .synced(SyncOutcome()))

        fake.results = [.failure(mismatch)]
        clock += 100
        _ = await auto.trigger(.manual)
        let withAttention = await auto.trigger(.manual)
        XCTAssertEqual(withAttention, .synced(SyncOutcome()))
        XCTAssertEqual(fake.calls, 6)
    }

    // MARK: Состояние для строки на главном экране

    @MainActor
    func testStateChangesAreReported() async throws {
        let auto = makeAuto()
        var states: [AutoSync.State] = []
        auto.onStateChange = { states.append($0) }
        fake.gated = true
        let task = Task { await auto.trigger(.launch) }
        try await waitUntilGated()
        XCTAssertEqual(states.last?.running, true)
        fake.open()
        _ = await task.value
        XCTAssertEqual(states.last?.running, false)
        XCTAssertEqual(states.last?.lastSuccessAt, clock)

        fake.results = [.failure(offline)]
        clock += 120
        _ = await auto.trigger(.foreground)
        XCTAssertEqual(states.last?.offline, true)
        XCTAssertEqual(states.last?.lastSuccessAt, clock - 120, "время последней успешной сохраняется")
    }

    // MARK: Текст строки состояния

    func testStatusText() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        // 16 декабря 2026, 01:30 по Москве.
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 1, minute: 30))!
        func at(_ day: Int, _ hour: Int, _ minute: Int, year: Int = 2026, month: Int = 12) -> TimeInterval {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour,
                                               minute: minute))!.timeIntervalSince1970
        }
        var state = AutoSync.State()
        XCTAssertEqual(state.statusText(now: now, calendar: calendar), "Синхронизаций еще не было")
        state.offline = true
        XCTAssertEqual(state.statusText(now: now, calendar: calendar), "Нет связи с узлом, синхронизаций еще не было")
        state.offline = false

        state.lastSuccessAt = now.timeIntervalSince1970 - 20
        XCTAssertEqual(state.statusText(now: now, calendar: calendar), "Синхронизировано только что")
        state.lastSuccessAt = now.timeIntervalSince1970 - 125
        XCTAssertEqual(state.statusText(now: now, calendar: calendar), "Синхронизировано 2 мин назад")
        state.lastSuccessAt = at(16, 0, 5)
        XCTAssertEqual(state.statusText(now: now, calendar: calendar), "Синхронизировано сегодня в 0:05")
        state.lastSuccessAt = at(15, 18, 40)
        state.offline = true
        XCTAssertEqual(state.statusText(now: now, calendar: calendar),
                       "Нет связи с узлом, последняя синхронизация вчера в 18:40")
        state.lastSuccessAt = at(9, 8, 7)
        XCTAssertEqual(state.statusText(now: now, calendar: calendar),
                       "Нет связи с узлом, последняя синхронизация 9 декабря в 8:07")
        state.lastSuccessAt = at(30, 23, 59, year: 2025, month: 11)
        XCTAssertEqual(state.statusText(now: now, calendar: calendar),
                       "Нет связи с узлом, последняя синхронизация 30 ноября 2025 в 23:59")
        state.running = true
        XCTAssertEqual(state.statusText(now: now, calendar: calendar), "Синхронизация…")
    }
}

// MARK: - Одновременная оплата и синхронизация

/// Транспорт, который задерживает первый запрос, пока тест не отпустит его.
private final class GatedTransport: SyncTransport {
    let inner: FakeNode
    private var gate: CheckedContinuation<Void, Never>?
    private var holdFirst = true
    private(set) var entered = false
    private let lock = NSLock()

    init(_ inner: FakeNode) { self.inner = inner }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func sync(_ request: SyncRequest, key: RequestKey) async throws -> SyncResponse {
        let hold = locked { () -> Bool in
            defer { holdFirst = false }
            return holdFirst
        }
        if hold {
            await withCheckedContinuation { continuation in
                locked {
                    gate = continuation
                    entered = true
                }
            }
        }
        return try await inner.sync(request, key: key)
    }

    var isWaiting: Bool { locked { entered } }

    func open() {
        let continuation = locked { () -> CheckedContinuation<Void, Never>? in
            defer { gate = nil }
            return gate
        }
        continuation?.resume()
    }
}

final class AutoSyncPaymentTests: XCTestCase {
    @MainActor
    func testPaymentDuringSyncGoesInNextSync() async throws {
        let node = FakeNode()
        let payment = SoftwareSigner()
        let syncKey = SoftwareSigner()
        let id = UUID()
        let cert = try node.issueCertificate(id: id, publicKey: payment.publicKey, spendCap: 1_000_000)
        let profile = ParticipantProfile(nodeURL: URL(string: "https://node.local")!, participantId: id, name: "A",
                                         certificate: try cert.toBytes(), nodePublicKey: node.key.publicKey,
                                         registeredAt: node.now, syncPublicKey: syncKey.publicKey)
        let profiles = ProfileStore(store: InMemorySecretStore())
        try profiles.save(profile)
        let journal = Journal(storage: InMemoryJournalStorage())
        let transport = GatedTransport(node)
        let synchronizer = Synchronizer(transport: transport, journal: journal, profiles: profiles,
                                        state: InMemorySyncStateStore())
        let payer = Payer(journal: journal, certificate: cert, state: InMemoryPayerStateStore())
        func pay(_ amount: Int64, at offset: Int64) throws {
            let p = try payer.pay(signer: payment, payee: PayeeCode(payeeId: UUID(), name: "B"), amount: amount,
                                  now: node.now + offset)
            payer.confirm(p)
        }

        var clock = TimeInterval(node.now)
        let auto = AutoSync(sync: { try await synchronizer.run(profile: profile, key: .sync(syncKey),
                                                               now: Int64(clock)) },
                            hasUnsyncedEntries: { ((try? journal.unsyncedCount()) ?? 1) > 0 },
                            now: { clock }, random: { 0.5 }, scheduleRetry: { _ in })

        try pay(100, at: 1)
        let first = Task { await auto.trigger(.newEntry) }
        for _ in 0..<10_000 where !transport.isWaiting {
            await Task.yield()
        }
        XCTAssertTrue(transport.isWaiting, "синхронизация не дошла до запроса")

        // Пока первая синхронизация ждет ответа узла, пользователь платит еще раз.
        try pay(250, at: 2)
        clock += 1
        let queued = await auto.trigger(.newEntry)
        XCTAssertEqual(queued, .queued)

        transport.open()
        let result = await first.value
        guard case let .synced(outcome) = result else { return XCTFail("\(result)") }
        // Первый пакет взял запись, которая была в журнале при чтении; новая ушла
        // следующим пакетом той же синхронизации (docs/10, п. 3.2).
        XCTAssertEqual(outcome.batches, 2)
        XCTAssertEqual(outcome.sentEntries, 2)
        XCTAssertEqual(node.entries.count, 2)
        // Запомненный повод после нее пропущен: новых записей уже нет, лишнего запроса не было.
        XCTAssertEqual(node.requests.map(\.fromIndex), [0, 1])
        XCTAssertEqual(try journal.unsyncedCount(), 0)
        XCTAssertEqual(node.keys, [.sync, .sync], "автосинхронизация без ключа платежей")
        XCTAssertNil(auto.state.attention)
    }
}
