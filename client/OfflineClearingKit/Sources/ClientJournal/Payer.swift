// Оплата на стороне плательщика (docs/05_Клиент.md, разделы 3–4; US-2, US-4; этап C7).
//
// Порядок: проверка суммы до подписи → подпись (Face ID / Touch ID) → запись в
// журнал → только потом QR-код. Незавершенная оплата — последняя исходящая
// транзакция с номером больше подтвержденного: после сбоя приложение показывает
// ее код снова, а не создает новую. Подтвержденный номер растет, только когда
// плательщик нажал «Готово», поэтому сбой в любой момент не теряет оплату.
import Foundation
import ClearingProtocol

/// Что запоминается о ходе оплат вне журнала.
public struct PayerState: Codable, Equatable, Sendable {
    /// Чье это состояние: после новой регистрации оно начинается заново.
    public var participantId: UUID?
    /// Наибольший seq оплаты, которую плательщик закрыл кнопкой «Готово».
    public var confirmedSeq: UInt32 = 0
    /// Имена получателей по seq незавершенных оплат (в транзакции имени нет).
    public var payeeNames: [UInt32: String] = [:]
    /// Сертификаты (174 байта), под которыми подписаны незавершенные оплаты и последняя
    /// закрытая оплата, по seq.
    /// Узел выдает новый сертификат при каждой синхронизации, а код оплаты должен
    /// содержать тот сертификат, номер которого указан в транзакции.
    public var certificates: [UInt32: Data] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case participantId, confirmedSeq, payeeNames, certificates
    }

    /// Состояние, сохраненное прежней версией без certificates, читается без потерь.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        participantId = try c.decodeIfPresent(UUID.self, forKey: .participantId)
        confirmedSeq = try c.decodeIfPresent(UInt32.self, forKey: .confirmedSeq) ?? 0
        payeeNames = try c.decodeIfPresent([UInt32: String].self, forKey: .payeeNames) ?? [:]
        certificates = try c.decodeIfPresent([UInt32: Data].self, forKey: .certificates) ?? [:]
    }
}

public protocol PayerStateStore: AnyObject {
    func load() -> PayerState
    func save(_ state: PayerState)
}

public final class InMemoryPayerStateStore: PayerStateStore {
    private var state = PayerState()
    public init() {}
    public func load() -> PayerState { state }
    public func save(_ state: PayerState) { self.state = state }
}

/// Хранение в UserDefaults: там только номер и имя, ничего секретного.
public final class UserDefaultsPayerStateStore: PayerStateStore {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "payer-state") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> PayerState {
        guard let data = defaults.data(forKey: key),
              let state = try? JSONDecoder().decode(PayerState.self, from: data) else { return PayerState() }
        return state
    }

    public func save(_ state: PayerState) {
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: key) }
    }
}

/// Оформленная оплата: что показать плательщику.
public struct OutgoingPayment: Equatable, Sendable {
    public var code: TransactionCode
    /// Текст QR-кода транзакции (Base64URL).
    public var qr: String
    public var payeeName: String?

    public var transaction: Transaction { code.transaction }
    public var payeeShortCode: String { shortCode(code.transaction.payeeId) }
}

public final class Payer {
    public let journal: Journal
    public let certificate: Certificate
    private let state: PayerStateStore

    public init(journal: Journal, certificate: Certificate, state: PayerStateStore) {
        self.journal = journal
        self.certificate = certificate
        self.state = state
    }

    /// Последняя исходящая транзакция этого участника. После сброса регистрации в
    /// журнале остаются платежи прежнего участника: они в расчет не идут.
    public func lastOwnTransaction() throws -> Transaction? {
        try journal.records().filter { $0.direction == .outgoing }
            .compactMap(\.transaction)
            .filter { $0.payerId == certificate.participantId }
            .max { $0.seq < $1.seq }
    }

    private func loadState() -> PayerState {
        let current = state.load()
        guard current.participantId == certificate.participantId else {
            var fresh = PayerState()
            fresh.participantId = certificate.participantId
            return fresh
        }
        return current
    }

    /// Остаток лимита: spend_cap − cumulative последней исходящей транзакции.
    public func available() throws -> Int64 {
        availableLimit(certificate: certificate, lastTransaction: try lastOwnTransaction())
    }

    /// Проверки до подписи (US-2): отказ показывается, не дожидаясь Face ID.
    /// Те же условия createPayment проверит еще раз при подписи.
    public func check(payeeId: UUID, amount: Int64, now: Int64) throws {
        guard payeeId != certificate.participantId else {
            throw PaymentError(.selfPayment, "Это ваш собственный код получателя")
        }
        guard amount > 0 else { throw PaymentError(.invalidAmount, "Сумма должна быть больше нуля") }
        guard now >= certificate.validFrom else {
            throw PaymentError(.certificateNotYetValid, "Срок действия сертификата еще не наступил")
        }
        guard now <= certificate.validUntil else {
            throw PaymentError(.certificateExpired, "Сертификат истек, выполните синхронизацию")
        }
        guard amount <= (try available()) else {
            throw PaymentError(.limitExceeded, "Сумма превышает остаток лимита")
        }
    }

    /// Подписать и записать в журнал. Возвращает управление только после записи;
    /// показывать QR-код можно сразу после возврата. Новая оплата не создается,
    /// пока есть незавершенная.
    public func pay(signer: TransactionSigner, payee: PayeeCode, amount: Int64, now: Int64) throws -> OutgoingPayment {
        let tx = try sign(signer: signer, payee: payee, amount: amount, now: now)
        return try record(tx, payeeName: payee.name, now: now)
    }

    /// Шаг 1: проверки и подпись, журнал не меняется. В приложении выполняется не на
    /// главном потоке: подпись в Secure Enclave ждет Face ID / Touch ID.
    public func sign(signer: TransactionSigner, payee: PayeeCode, amount: Int64, now: Int64) throws -> Transaction {
        if let pending = try pending() {
            throw PaymentError(.pendingPayment,
                               "Есть незавершенная оплата на \(Money.format(pending.transaction.amount)): покажите ее код")
        }
        try check(payeeId: payee.payeeId, amount: amount, now: now)
        return try createPayment(signer: signer, certificate: certificate,
                                 lastTransaction: try lastOwnTransaction(),
                                 payeeId: payee.payeeId, amount: amount, now: now)
    }

    /// Шаг 2: записать подписанную транзакцию в журнал и вернуть код для показа.
    /// Транзакция должна продолжать последнюю записанную, иначе отказ.
    public func record(_ tx: Transaction, payeeName: String?, now: Int64) throws -> OutgoingPayment {
        let last = try lastOwnTransaction()
        guard tx.payerId == certificate.participantId, tx.certSerial == certificate.serial,
              tx.seq == (last?.seq ?? 0) + 1, tx.prevHash == (try last?.txHash() ?? zeroHash) else {
            throw PaymentError(.wrongHistory, "Журнал изменился во время подписи, начните оплату заново")
        }
        try journal.appendOutgoing(tx, recordedAt: now)
        var current = loadState()
        if let payeeName { current.payeeNames[tx.seq] = payeeName }
        current.certificates[tx.seq] = try certificate.toBytes()
        state.save(current)
        let code = TransactionCode(transaction: tx, certificate: certificate)
        return OutgoingPayment(code: code, qr: try code.toQR(), payeeName: payeeName)
    }

    /// Подписанная, но не закрытая кнопкой «Готово» оплата (US-4) или nil.
    public func pending() throws -> OutgoingPayment? {
        guard let tx = try lastOwnTransaction() else { return nil }
        let current = loadState()
        guard tx.seq > current.confirmedSeq else { return nil }
        // После синхронизации или пополнения действует уже другой сертификат: код
        // строится с тем, под которым оплата подписана (его номер указан в транзакции).
        let signedUnder: Certificate
        if tx.certSerial == certificate.serial {
            signedUnder = certificate
        } else if let saved = current.certificates[tx.seq], let cert = try? Certificate(bytes: saved),
                  cert.serial == tx.certSerial, cert.participantId == tx.payerId {
            signedUnder = cert
        } else {
            // Оплата подписана версией приложения, которая сертификат не запоминала:
            // показать ее код нельзя, оплата считается завершенной.
            return nil
        }
        let code = TransactionCode(transaction: tx, certificate: signedUnder)
        return OutgoingPayment(code: code, qr: try code.toQR(), payeeName: current.payeeNames[tx.seq])
    }

    /// Плательщик нажал «Готово»: оплата завершена, код больше не предлагается.
    /// Сертификат и имя последней оплаты остаются, чтобы ее код можно было показать
    /// снова, если «Готово» нажали раньше, чем получатель отсканировал код.
    public func confirm(_ payment: OutgoingPayment) {
        var current = loadState()
        let seq = payment.transaction.seq
        current.confirmedSeq = max(current.confirmedSeq, seq)
        current.payeeNames = current.payeeNames.filter { $0.key >= current.confirmedSeq }
        current.certificates = current.certificates.filter { $0.key >= current.confirmedSeq }
        state.save(current)
    }

    /// Можно ли снова показать код оплаты `seq`: это последняя оплата плательщика
    /// и сертификат, под которым она подписана, известен.
    public func canReopen(seq: UInt32) -> Bool {
        guard let tx = try? lastOwnTransaction(), tx.seq == seq else { return false }
        let current = loadState()
        return tx.certSerial == certificate.serial || current.certificates[seq] != nil
    }

    /// Снова открыть последнюю оплату: тот же код, та же транзакция, новой записи нет.
    /// Возвращает оплату, которая снова считается незавершенной, или nil.
    public func reopen(seq: UInt32) throws -> OutgoingPayment? {
        guard canReopen(seq: seq) else { return nil }
        var current = loadState()
        let previous = current.confirmedSeq
        current.confirmedSeq = min(current.confirmedSeq, seq - 1)
        state.save(current)
        guard let payment = try pending() else {
            current.confirmedSeq = previous
            state.save(current)
            return nil
        }
        return payment
    }
}
