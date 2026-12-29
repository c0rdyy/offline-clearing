// Синхронизация с работающим узлом. Тесты выполняются, если заданы адрес узла и свежие
// коды регистрации, по два для каждой переменной:
//
//   OC_NODE_URL=http://127.0.0.1:8000 OC_SYNC_CODES=ABCD2345,EFGH6789 \
//   OC_SYNC_KEY_CODES=... swift test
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

        // A трижды платит B без сети, B принимает платежи.
        let payer = Payer(journal: a.journal, certificate: try a.profile.parsedCertificate(), state: a.payerState)
        let receiver = Receiver(journal: b.journal, ownId: b.profile.participantId,
                                nodePublicKey: b.profile.nodePublicKey)
        for amount in [Int64(15_000), 2_500, 1_000] {
            let p = try payer.pay(signer: a.key, payee: PayeeCode(payeeId: b.profile.participantId, name: "B"),
                                  amount: amount, now: now)
            payer.confirm(p)
            _ = try receiver.accept(qr: p.qr, now: now)
        }

        // A отправляет записи пакетами по две.
        let serialBefore = try a.profile.parsedCertificate().serial
        let outA = try await sync(client, &a, batch: 2)
        XCTAssertEqual(outA.batches, 2)
        XCTAssertEqual(outA.stored, 3)
        XCTAssertEqual(outA.acceptedCount, 3)
        XCTAssertTrue(outA.rejected.isEmpty, "\(outA.rejected)")
        XCTAssertNil(outA.suspendedMessage)
        XCTAssertGreaterThan(try a.profile.parsedCertificate().serial, serialBefore)
        XCTAssertTrue(try a.journal.records().allSatisfy { $0.status == .synced })

        // Имитация потери ответа: у копии журнала B нет отметок о синхронизации.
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

        // Без новых записей отправляется пустой пакет, квитанция та же.
        let again = try await sync(client, &a)
        XCTAssertEqual(again.sentEntries, 0)
        XCTAssertEqual(again.acceptedCount, 3)

        // Новая запись отправляется отдельно от прежних.
        let p4 = try payer.pay(signer: a.key, payee: PayeeCode(payeeId: b.profile.participantId, name: "B"),
                               amount: 500, now: now + 1)
        payer.confirm(p4)
        let fourth = try await sync(client, &a)
        XCTAssertEqual(fourth.sentEntries, 1)
        XCTAssertEqual(fourth.stored, 1)
        XCTAssertEqual(fourth.acceptedCount, 4)

        // После пополнения резерва предел и остаток растут на его сумму.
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
        // Сумма больше свободного остатка: узел отказывает, профиль не меняется.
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

    /// A регистрируется сразу с двумя ключами, B привязывает ключ синхронизации позже.
    ///
    /// Сертификат при этом остается на ключе платежей, а пополнить резерв ключом
    /// синхронизации нельзя.
    func testSyncKeyAgainstNode() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["OC_NODE_URL"].flatMap(URL.init(string:)), !url.absoluteString.isEmpty else {
            throw XCTSkip("OC_NODE_URL не задан")
        }
        let codes = (env["OC_SYNC_KEY_CODES"] ?? "").split(separator: ",").map(String.init)
        try XCTSkipIf(codes.count < 2, "нужны два свежих кода в OC_SYNC_KEY_CODES")
        let client = NodeClient(baseURL: url)

        func keys() -> DeviceKeyManager {
            let manager = DeviceKeyManager(store: InMemorySecretStore(), allowSoftwareKey: true)
            manager.useSecureEnclave = false
            return manager
        }
        let aKeys = keys(), bKeys = keys()
        let aProfiles = ProfileStore(store: InMemorySecretStore()), bProfiles = ProfileStore(store: InMemorySecretStore())
        let aProfile = try await registerParticipant(client: client, keys: aKeys, syncKeys: aKeys.syncKeys(),
                                                     profiles: aProfiles, name: "А", code: codes[0],
                                                     reserveAmount: 50_000)
        let bProfile = try await registerParticipant(client: client, keys: bKeys, profiles: bProfiles, name: "Б",
                                                     code: codes[1], reserveAmount: 10_000)
        let aPayment = try XCTUnwrap(try aKeys.load()), bPayment = try XCTUnwrap(try bKeys.load())
        let aSync = try XCTUnwrap(try loadSyncKey(for: aProfile, syncKeys: aKeys.syncKeys()))
        XCTAssertNil(bProfile.syncPublicKey)

        // A платит B без сети, B принимает платеж.
        let now = Int64(Date().timeIntervalSince1970)
        let aJournal = Journal(storage: InMemoryJournalStorage()), bJournal = Journal(storage: InMemoryJournalStorage())
        let payer = Payer(journal: aJournal, certificate: try aProfile.parsedCertificate(),
                          state: InMemoryPayerStateStore())
        let payment = try payer.pay(signer: aPayment, payee: PayeeCode(payeeId: bProfile.participantId, name: "Б"),
                                    amount: 1_000, now: now)
        payer.confirm(payment)
        _ = try Receiver(journal: bJournal, ownId: bProfile.participantId, nodePublicKey: bProfile.nodePublicKey)
            .accept(qr: payment.qr, now: now)

        // A подписывает запрос ключом синхронизации.
        let aState = InMemorySyncStateStore()
        let outA = try await Synchronizer(transport: client, journal: aJournal, profiles: aProfiles, state: aState)
            .run(profile: aProfile, key: .sync(aSync))
        XCTAssertEqual(outA.stored, 1)
        XCTAssertEqual(outA.certificate?.publicKey, aPayment.publicKey)
        XCTAssertTrue(try aJournal.records().allSatisfy { $0.status == .synced })

        // Ключ B еще не привязан на узле.
        let bSyncKeys = bKeys.syncKeys()
        let bStray = try bSyncKeys.create()
        let bSync = Synchronizer(transport: client, journal: bJournal, profiles: bProfiles,
                                 state: InMemorySyncStateStore())
        do {
            _ = try await bSync.run(profile: bProfile, key: .sync(bStray))
            XCTFail("узел принял непривязанный ключ")
        } catch let error as NodeClientError {
            XCTAssertEqual(error.code, "sync_key_not_set")
        }

        // B привязывает уже созданный ключ.
        let bEnabled = try await enableSyncKey(client: client, profiles: bProfiles, paymentKey: bPayment,
                                               syncKeys: bSyncKeys)
        XCTAssertEqual(bEnabled.syncPublicKey, bStray.publicKey)
        let outB = try await bSync.run(profile: bEnabled, key: .sync(try XCTUnwrap(
            try loadSyncKey(for: bEnabled, syncKeys: bSyncKeys))))
        XCTAssertEqual(outB.duplicates, 1, "транзакция уже пришла от A")
        XCTAssertEqual(outB.certificate?.publicKey, bPayment.publicKey)

        // Операции с деньгами узел принимает только с ключом платежей.
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(TopUpRequest(participantId: aProfile.participantId, amount: 100))
        do {
            let _: TopUpResponse = try await client.sendSigned("reserve/top-up", body: body, key: .sync(aSync))
            XCTFail("пополнение ключом синхронизации принято")
        } catch let error as NodeClientError {
            XCTAssertEqual(error.code, "payment_key_required")
        }
    }
}
