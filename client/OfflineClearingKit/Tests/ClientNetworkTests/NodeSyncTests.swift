// Синхронизация с настоящим узлом (этап C10). Запускается, если заданы адрес узла
// и два свежих кода регистрации:
//   OC_NODE_URL=http://127.0.0.1:8000 OC_SYNC_CODES=ABCD2345,EFGH6789 swift test
import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientCrypto
@testable import ClientJournal
@testable import ClientNetwork

@MainActor
final class NodeSyncTests: XCTestCase {
    private struct Device {
        let key: DeviceKey
        let profiles: ProfileStore
        var profile: ParticipantProfile
        let journal: Journal
        let state = InMemorySyncStateStore()
        let payerState = InMemoryPayerStateStore()
    }

    private func register(_ client: NodeClient, name: String, code: String) async throws -> Device {
        let keys = DeviceKeyManager(store: InMemorySecretStore(), allowSoftwareKey: true)
        let profiles = ProfileStore(store: InMemorySecretStore())
        let profile = try await registerParticipant(client: client, keys: keys, profiles: profiles, name: name,
                                                    code: code, reserveAmount: 100_000)
        return Device(key: try XCTUnwrap(try keys.load()), profiles: profiles, profile: profile,
                      journal: Journal(storage: InMemoryJournalStorage()))
    }

    private func sync(_ client: NodeClient, _ device: inout Device, batch: Int = Synchronizer.batchSize)
        async throws -> SyncOutcome {
        let outcome = try await Synchronizer(transport: client, journal: device.journal, profiles: device.profiles,
                                             state: device.state, batchSize: batch)
            .run(profile: device.profile, signer: device.key)
        device.profile = try XCTUnwrap(try device.profiles.load())
        return outcome
    }

    func testPaymentSyncResumeAgainstNode() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["OC_NODE_URL"].flatMap(URL.init(string:)), !url.absoluteString.isEmpty else {
            throw XCTSkip("OC_NODE_URL не задан")
        }
        let codes = (env["OC_SYNC_CODES"] ?? "").split(separator: ",").map(String.init)
        try XCTSkipIf(codes.count < 2, "нужны два свежих кода в OC_SYNC_CODES")
        let client = NodeClient(baseURL: url)
        var a = try await register(client, name: "Плательщик", code: codes[0])
        var b = try await register(client, name: "Получатель", code: codes[1])
        let now = Int64(Date().timeIntervalSince1970)

        // A платит B три раза без сети, B принимает.
        let payer = Payer(journal: a.journal, certificate: try a.profile.parsedCertificate(), state: a.payerState)
        let receiver = Receiver(journal: b.journal, ownId: b.profile.participantId,
                                nodePublicKey: b.profile.nodePublicKey)
        for amount in [Int64(15_000), 2_500, 1_000] {
            let p = try payer.pay(signer: a.key, payee: PayeeCode(payeeId: b.profile.participantId, name: "B"),
                                  amount: amount, now: now)
            payer.confirm(p)
            _ = try receiver.accept(qr: p.qr, now: now)
        }

        // A: пакетами по 2, квитанция на 3 записи, новый сертификат.
        let serialBefore = try a.profile.parsedCertificate().serial
        let outA = try await sync(client, &a, batch: 2)
        XCTAssertEqual(outA.batches, 2)
        XCTAssertEqual(outA.stored, 3)
        XCTAssertEqual(outA.acceptedCount, 3)
        XCTAssertTrue(outA.rejected.isEmpty, "\(outA.rejected)")
        XCTAssertNil(outA.suspendedMessage)
        XCTAssertGreaterThan(try a.profile.parsedCertificate().serial, serialBefore)
        XCTAssertTrue(try a.journal.records().allSatisfy { $0.status == .synced })

        // B: ответ на первую синхронизацию «потерян» — копия журнала без статусов.
        let lost = Journal(storage: InMemoryJournalStorage())
        for record in try b.journal.records() { try lost.storage.insert(JournalRecord(entry: record.entry)) }
        let outB = try await sync(client, &b)
        XCTAssertEqual(outB.stored, 0, "транзакции уже пришли от A")
        XCTAssertEqual(outB.duplicates, 3)
        XCTAssertEqual(outB.acceptedCount, 3)
        var resumed = Device(key: b.key, profiles: b.profiles, profile: b.profile, journal: lost)
        let outResumed = try await sync(client, &resumed)
        XCTAssertEqual(outResumed.acceptedCount, 3)
        XCTAssertEqual(outResumed.stored, 0)
        XCTAssertTrue(try lost.records().allSatisfy { $0.status == .synced })

        // Повтор без новых записей: пустой пакет, та же квитанция.
        let again = try await sync(client, &a)
        XCTAssertEqual(again.sentEntries, 0)
        XCTAssertEqual(again.acceptedCount, 3)

        // Новая запись после синхронизации уходит одна.
        let p4 = try payer.pay(signer: a.key, payee: PayeeCode(payeeId: b.profile.participantId, name: "B"),
                               amount: 500, now: now + 1)
        payer.confirm(p4)
        let fourth = try await sync(client, &a)
        XCTAssertEqual(fourth.sentEntries, 1)
        XCTAssertEqual(fourth.stored, 1)
        XCTAssertEqual(fourth.acceptedCount, 4)

        // Пополнение резерва (C11): предел растет на сумму, остаток лимита тоже.
        let capBefore = try a.profile.parsedCertificate().spendCap
        let availableBefore = try Payer(journal: a.journal, certificate: try a.profile.parsedCertificate(),
                                        state: a.payerState).available()
        let topUp = try await topUpReserve(client: client, profiles: a.profiles, profile: a.profile,
                                           signer: a.key, amount: 25_000)
        XCTAssertEqual(topUp.certificate.spendCap, capBefore + 25_000)
        XCTAssertEqual(try a.profiles.load()?.parsedCertificate(), topUp.certificate)
        let availableAfter = try Payer(journal: a.journal, certificate: topUp.certificate, state: a.payerState)
            .available()
        XCTAssertEqual(availableAfter, availableBefore + 25_000)
        // Больше свободного остатка: отказ узла, профиль не меняется.
        do {
            _ = try await topUpReserve(client: client, profiles: a.profiles, profile: topUp.profile, signer: a.key,
                                       amount: topUp.balance + 1)
            XCTFail("пополнение сверх счета принято")
        } catch let error as NodeClientError {
            XCTAssertEqual(error.code, "insufficient_funds")
        }
        XCTAssertEqual(try a.profiles.load(), topUp.profile)
        do {
            _ = try await topUpReserve(client: client, profiles: a.profiles, profile: topUp.profile, signer: a.key,
                                       amount: 0)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? TopUpError, .invalidAmount)
        }
    }
}
