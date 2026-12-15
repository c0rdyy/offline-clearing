import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientCrypto
@testable import ClientNetwork

final class InstallCheckTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var secrets: InMemorySecretStore!
    private var profiles: ProfileStore!
    private var keys: DeviceKeyManager!

    override func setUpWithError() throws {
        suite = "install-check-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        secrets = InMemorySecretStore()
        profiles = ProfileStore(store: secrets)
        keys = DeviceKeyManager(store: secrets, allowSoftwareKey: true)
        keys.useSecureEnclave = false
        let key = try keys.create()
        try keys.syncKeys().create()
        try profiles.save(ParticipantProfile(nodeURL: URL(string: "https://node")!, participantId: UUID(),
                                             name: "Аня", certificate: Data(count: Certificate.size),
                                             nodePublicKey: key.publicKey, registeredAt: 0))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    /// Новая установка с профилем из Keychain: профиль и оба ключа удаляются один раз.
    func testFreshInstallRemovesStaleRegistration() throws {
        XCTAssertTrue(try InstallCheck.run(defaults: defaults, journalIsEmpty: true, profiles: profiles, keys: keys))
        XCTAssertNil(try profiles.load())
        XCTAssertNil(try keys.load())
        XCTAssertNil(try keys.syncKeys().load())
        // Новая регистрация после метки больше не удаляется.
        _ = try keys.create()
        XCTAssertFalse(try InstallCheck.run(defaults: defaults, journalIsEmpty: true, profiles: profiles, keys: keys))
        XCTAssertNotNil(try keys.load())
    }

    /// Обновление прежней версии без метки: журнал или состояние есть, регистрация остается.
    func testUpdateKeepsRegistration() throws {
        XCTAssertFalse(try InstallCheck.run(defaults: defaults, journalIsEmpty: false, profiles: profiles, keys: keys))
        XCTAssertNotNil(try profiles.load())

        defaults.removePersistentDomain(forName: suite)
        defaults.set(Data(), forKey: "sync-state")
        XCTAssertFalse(try InstallCheck.run(defaults: defaults, journalIsEmpty: true, profiles: profiles, keys: keys))
        XCTAssertNotNil(try profiles.load())
        XCTAssertNotNil(try keys.load())
        XCTAssertNotNil(try keys.syncKeys().load())
    }
}
