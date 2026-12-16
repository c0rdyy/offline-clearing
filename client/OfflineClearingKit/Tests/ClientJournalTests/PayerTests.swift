import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientJournal

/// Подписант, который считает подписи: проверка «отказ до подписи».
private final class CountingSigner: TransactionSigner {
    let inner = SoftwareSigner()
    var count = 0
    var publicKey: Data { inner.publicKey }
    func sign(_ message: Data) throws -> Data {
        count += 1
        return try inner.sign(message)
    }
}

final class PayerTests: XCTestCase {
    private let now: Int64 = 1_760_000_000
    private let node = SoftwareSigner()
    private let payee = PayeeCode(payeeId: UUID(), name: "Кофейня")
    private var signer: CountingSigner!
    private var cert: Certificate!
    private var journal: Journal!
    private var state: InMemoryPayerStateStore!

    override func setUpWithError() throws {
        signer = CountingSigner()
        var c = Certificate(serial: 7, participantId: UUID(), publicKey: signer.publicKey, spendCap: 100_000,
                            validFrom: now - 3_600, validUntil: now + 86_400)
        c.signature = ProtocolCrypto.normalizeLowS(try node.sign(try c.body()))
        cert = c
        journal = Journal(storage: InMemoryJournalStorage())
        state = InMemoryPayerStateStore()
    }

    private func payer() -> Payer { Payer(journal: journal, certificate: cert, state: state) }

    func testPaymentIsJournaledAndAcceptedByPayee() throws {
        let payment = try payer().pay(signer: signer, payee: payee, amount: 15_000, now: now)
        // Запись в журнале есть сразу после возврата, до показа кода.
        let records = try journal.records()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].direction, .outgoing)
        XCTAssertEqual(records[0].transaction, payment.transaction)
        XCTAssertEqual(payment.payeeName, "Кофейня")
        XCTAssertEqual(payment.payeeShortCode, payee.shortCode)
        XCTAssertLessThanOrEqual(payment.qr.count, 1024 * 4 / 3 + 4)
        // Получатель принимает код (проверки 1–9).
        let accepted = try verifyIncoming(qr: payment.qr, nodePublicKey: node.publicKey, ownId: payee.payeeId,
                                          now: now + 5, journal: ReceiverJournal())
        XCTAssertEqual(accepted.transaction.amount, 15_000)
        XCTAssertEqual(try payer().available(), 85_000)
    }

    func testRefusalsHappenBeforeSigning() throws {
        let p = payer()
        XCTAssertThrowsError(try p.pay(signer: signer, payee: payee, amount: 100_001, now: now)) {
            XCTAssertEqual(($0 as? PaymentError)?.code, .limitExceeded)
        }
        XCTAssertThrowsError(try p.pay(signer: signer, payee: payee, amount: 100, now: now + 90_000)) {
            XCTAssertEqual(($0 as? PaymentError)?.code, .certificateExpired)
        }
        let me = PayeeCode(payeeId: cert.participantId, name: "Я")
        XCTAssertThrowsError(try p.pay(signer: signer, payee: me, amount: 100, now: now)) {
            XCTAssertEqual(($0 as? PaymentError)?.code, .selfPayment)
        }
        XCTAssertThrowsError(try p.check(payeeId: payee.payeeId, amount: 0, now: now)) {
            XCTAssertEqual(($0 as? PaymentError)?.code, .invalidAmount)
        }
        XCTAssertEqual(signer.count, 0)
        XCTAssertTrue(try journal.records().isEmpty)
    }

    func testInterruptedPaymentShowsSameCode() throws {
        let first = try payer().pay(signer: signer, payee: payee, amount: 10_000, now: now)
        // «Перезапуск»: новый Payer над тем же журналом и состоянием.
        let restarted = payer()
        let pending = try XCTUnwrap(try restarted.pending())
        XCTAssertEqual(pending.qr, first.qr)
        XCTAssertEqual(pending.payeeName, "Кофейня")
        // Новая оплата не создается, пока прежняя не закрыта.
        XCTAssertThrowsError(try restarted.pay(signer: signer, payee: payee, amount: 500, now: now)) {
            XCTAssertEqual(($0 as? PaymentError)?.code, .pendingPayment)
        }
        XCTAssertEqual(signer.count, 1)

        restarted.confirm(pending)
        XCTAssertNil(try restarted.pending())
        let second = try restarted.pay(signer: signer, payee: payee, amount: 5_000, now: now + 60)
        XCTAssertEqual(second.transaction.seq, 2)
        XCTAssertEqual(second.transaction.cumulative, 15_000)
        XCTAssertEqual(second.transaction.prevHash, try first.transaction.txHash())
        XCTAssertNotNil(try restarted.pending())
        XCTAssertNoThrow(try journal.verifyChain())
    }

    /// Оплата прежней версии приложения, которая сертификат не запоминала: под
    /// новым сертификатом ее код построить нельзя, она считается завершенной.
    func testLegacyPendingUnderOldCertificateIsDropped() throws {
        _ = try payer().pay(signer: signer, payee: payee, amount: 1_000, now: now)
        var legacy = state.load()
        legacy.certificates = [:]
        state.save(legacy)
        var renewed = cert!
        renewed.serial = 8
        renewed.signature = ProtocolCrypto.normalizeLowS(try node.sign(try renewed.body()))
        XCTAssertNil(try Payer(journal: journal, certificate: renewed, state: state).pending())
    }

    func testUserDefaultsStateRoundTrip() {
        let defaults = UserDefaults(suiteName: "payer-tests-\(UUID().uuidString)")!
        let store = UserDefaultsPayerStateStore(defaults: defaults)
        XCTAssertEqual(store.load(), PayerState())
        var s = PayerState()
        s.confirmedSeq = 3
        s.payeeNames[4] = "Кофейня"
        store.save(s)
        XCTAssertEqual(UserDefaultsPayerStateStore(defaults: defaults).load(), s)
    }
}

extension PayerTests {
    func testPaymentsOfPreviousParticipantAreIgnored() throws {
        _ = try payer().pay(signer: signer, payee: payee, amount: 1_000, now: now)
        // Новая регистрация на том же устройстве: другой участник, тот же журнал.
        var other = cert!
        other.participantId = UUID()
        other.signature = ProtocolCrypto.normalizeLowS(try node.sign(try other.body()))
        let p = Payer(journal: journal, certificate: other, state: state)
        XCTAssertNil(try p.pending())
        XCTAssertEqual(try p.available(), 100_000)
        let tx = try p.pay(signer: signer, payee: payee, amount: 2_000, now: now).transaction
        XCTAssertEqual(tx.seq, 1)
        XCTAssertEqual(tx.prevHash, zeroHash)
    }

    /// После синхронизации действует новый сертификат, но незавершенная оплата
    /// показывается с прежним, под которым подписана, и новая оплата не создается.
    func testPendingSurvivesCertificateRenewal() throws {
        let payment = try payer().pay(signer: signer, payee: payee, amount: 500, now: now)
        var renewedCert = Certificate(serial: cert.serial + 1, participantId: cert.participantId,
                                      publicKey: cert.publicKey, spendCap: cert.spendCap + 10_000,
                                      validFrom: now, validUntil: now + 7 * 86_400)
        renewedCert.signature = ProtocolCrypto.normalizeLowS(try node.sign(try renewedCert.body()))
        let renewed = Payer(journal: journal, certificate: renewedCert, state: state)

        let pending = try XCTUnwrap(renewed.pending())
        XCTAssertEqual(pending.code, payment.code)
        XCTAssertEqual(pending.code.certificate.serial, cert.serial)
        XCTAssertThrowsError(try renewed.pay(signer: signer, payee: payee, amount: 100, now: now + 1)) {
            XCTAssertEqual(($0 as? PaymentError)?.code, .pendingPayment)
        }
        // Получатель принимает код с прежним сертификатом.
        XCTAssertNoThrow(try verifyIncoming(qr: pending.qr, nodePublicKey: node.publicKey, ownId: payee.payeeId,
                                            now: now + 5, journal: ReceiverJournal()))
        // «Готово» закрывает оплату, следующая идет под новым сертификатом.
        renewed.confirm(pending)
        XCTAssertNil(try renewed.pending())
        XCTAssertEqual(Array(state.load().certificates.keys), [1])
        // «Готово» нажато раньше времени: тот же код можно открыть снова.
        XCTAssertTrue(renewed.canReopen(seq: 1))
        let reopened = try XCTUnwrap(try renewed.reopen(seq: 1))
        XCTAssertEqual(reopened.code, payment.code)
        XCTAssertEqual(try renewed.pending()?.code, payment.code)
        renewed.confirm(reopened)
        let next = try renewed.pay(signer: signer, payee: payee, amount: 100, now: now + 10)
        XCTAssertEqual(next.transaction.seq, 2)
        XCTAssertEqual(next.code.certificate.serial, renewedCert.serial)
        // Открыть снова можно только последнюю оплату.
        XCTAssertFalse(renewed.canReopen(seq: 1))
        XCTAssertNil(try renewed.reopen(seq: 1))
    }

    /// Состояние прежней версии (без сертификатов) читается без потери подтвержденного номера.
    func testLegacyPayerStateDecodes() throws {
        let json = #"{"confirmedSeq":3,"payeeNames":[4,"Кофейня"]}"#
        let decoded = try JSONDecoder().decode(PayerState.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.confirmedSeq, 3)
        XCTAssertEqual(decoded.payeeNames[4], "Кофейня")
        XCTAssertTrue(decoded.certificates.isEmpty)
    }
}

extension PayerTests {
    func testRecordRejectsStaleTransaction() throws {
        let p = payer()
        let a = try p.sign(signer: signer, payee: payee, amount: 1_000, now: now)
        let b = try p.sign(signer: signer, payee: payee, amount: 2_000, now: now)
        _ = try p.record(a, payeeName: payee.name, now: now)
        // b подписана с тем же seq до записи a: в журнал не попадает.
        XCTAssertThrowsError(try p.record(b, payeeName: payee.name, now: now)) {
            XCTAssertEqual(($0 as? PaymentError)?.code, .wrongHistory)
        }
        XCTAssertEqual(try journal.records().count, 1)
    }
}
