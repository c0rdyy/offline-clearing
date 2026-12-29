// Оплата на стороне плательщика.
//
// Платеж сначала записывается в журнал и только потом показывается получателю, поэтому сбой
// приложения не приводит к его потере. Оплата считается незавершенной, пока плательщик
// не подтвердит, что код принят. До этого приложение показывает прежний код и не создает
// новый платеж.
import Foundation
import ClearingProtocol

/// Сведения о незавершенных оплатах, которых нет в журнале.
public struct PayerState: Codable, Equatable, Sendable {
    /// Участник, к которому относится состояние. После новой регистрации оно начинается заново.
    public var participantId: UUID?
    /// Номер последней завершенной оплаты.
    public var confirmedSeq: UInt32 = 0
    /// Имена получателей по номеру платежа. В самой транзакции имени нет.
    public var payeeNames: [UInt32: String] = [:]
    /// Сертификаты незавершенных оплат и последней завершенной, по номеру платежа.
    ///
    /// Узел выдает новый сертификат при каждой синхронизации, а в код оплаты нужно включить
    /// тот, под которым она подписана.
    public var certificates: [UInt32: Data] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case participantId, confirmedSeq, payeeNames, certificates
    }

    /// Читает и состояние, сохраненное версией приложения без поля `certificates`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        participantId = try c.decodeIfPresent(UUID.self, forKey: .participantId)
        confirmedSeq = try c.decodeIfPresent(UInt32.self, forKey: .confirmedSeq) ?? 0
        payeeNames = try c.decodeIfPresent([UInt32: String].self, forKey: .payeeNames) ?? [:]
        certificates = try c.decodeIfPresent([UInt32: Data].self, forKey: .certificates) ?? [:]
    }
}

/// Место хранения состояния плательщика.
public protocol PayerStateStore: AnyObject {
    func load() -> PayerState
    func save(_ state: PayerState)
}

/// Хранит состояние в памяти. Используется в тестах.
public final class InMemoryPayerStateStore: PayerStateStore {
    private var state = PayerState()
    public init() {}
    public func load() -> PayerState { state }
    public func save(_ state: PayerState) { self.state = state }
}

/// Хранит состояние в `UserDefaults`. Секретных данных в нем нет.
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

/// Подписанная оплата, готовая к показу получателю.
public struct OutgoingPayment: Equatable, Sendable {
    public var code: TransactionCode
    /// Текст для QR-кода.
    public var qr: String
    public var payeeName: String?

    public var transaction: Transaction { code.transaction }
    public var payeeShortCode: String { shortCode(code.transaction.payeeId) }
}

/// Создает и ведет исходящие платежи участника.
public final class Payer {
    public let journal: Journal
    public let certificate: Certificate
    private let state: PayerStateStore

    public init(journal: Journal, certificate: Certificate, state: PayerStateStore) {
        self.journal = journal
        self.certificate = certificate
        self.state = state
    }

    /// Последний исходящий платеж этого участника.
    ///
    /// В журнале могут остаться платежи прежнего участника, они не учитываются.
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

    /// Сколько еще можно потратить без сети.
    public func available() throws -> Int64 {
        availableLimit(certificate: certificate, lastTransaction: try lastOwnTransaction())
    }

    /// Проверяет платеж до подписи, чтобы сообщить об отказе раньше запроса Face ID.
    ///
    /// При подписи те же условия проверяются еще раз.
    public func check(payeeId: UUID, amount: Int64, now: Int64) throws {
        guard payeeId != certificate.participantId else {
            throw PaymentError(.selfPayment, "Это ваш собственный код получателя")
        }
        guard amount > 0 else { throw PaymentError(.invalidAmount, "Сумма должна быть больше нуля") }
        guard now >= certificate.validFrom else {
            throw PaymentError(.certificateNotYetValid, "Срок оплаты без сети ещё не начался. Проверьте время на устройстве")
        }
        guard now <= certificate.validUntil else {
            throw PaymentError(.certificateExpired, "Срок оплаты без сети истёк. Синхронизируйтесь, чтобы платить")
        }
        guard amount <= (try available()) else {
            throw PaymentError(.limitExceeded, "Сумма превышает остаток лимита")
        }
    }

    /// Подписывает платеж и записывает его в журнал.
    ///
    /// После возврата QR-код можно показывать. Пока есть незавершенная оплата, новая
    /// не создается.
    public func pay(signer: TransactionSigner, payee: PayeeCode, amount: Int64, now: Int64) throws -> OutgoingPayment {
        let tx = try sign(signer: signer, payee: payee, amount: amount, now: now)
        return try record(tx, payeeName: payee.name, now: now)
    }

    /// Проверяет и подписывает платеж, не меняя журнал.
    ///
    /// Подпись ждет Face ID или Touch ID, поэтому метод вызывается не на главном потоке.
    public func sign(signer: TransactionSigner, payee: PayeeCode, amount: Int64, now: Int64) throws -> Transaction {
        if let pending = try pending() {
            throw PaymentError(.pendingPayment,
                               "Есть незавершённая оплата на \(Money.format(pending.transaction.amount)): покажите её код")
        }
        try check(payeeId: payee.payeeId, amount: amount, now: now)
        return try createPayment(signer: signer, certificate: certificate,
                                 lastTransaction: try lastOwnTransaction(),
                                 payeeId: payee.payeeId, amount: amount, now: now)
    }

    /// Записывает подписанный платеж в журнал и возвращает код для показа.
    ///
    /// Если платеж не продолжает последнюю запись, метод завершается ошибкой.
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

    /// Незавершенная оплата или `nil`, если ее нет.
    public func pending() throws -> OutgoingPayment? {
        guard let tx = try lastOwnTransaction() else { return nil }
        let current = loadState()
        guard tx.seq > current.confirmedSeq else { return nil }
        // После синхронизации действует уже другой сертификат, а в код нужно включить тот,
        // под которым подписана оплата.
        let signedUnder: Certificate
        if tx.certSerial == certificate.serial {
            signedUnder = certificate
        } else if let saved = current.certificates[tx.seq], let cert = try? Certificate(bytes: saved),
                  cert.serial == tx.certSerial, cert.participantId == tx.payerId {
            signedUnder = cert
        } else {
            // Сертификат этой оплаты не сохранен, поэтому показать ее код нельзя.
            // Считаем ее завершенной.
            return nil
        }
        let code = TransactionCode(transaction: tx, certificate: signedUnder)
        return OutgoingPayment(code: code, qr: try code.toQR(), payeeName: current.payeeNames[tx.seq])
    }

    /// Завершает оплату: больше приложение ее код не предлагает.
    ///
    /// Имя и сертификат сохраняются, чтобы код последней оплаты можно было открыть повторно.
    public func confirm(_ payment: OutgoingPayment) {
        var current = loadState()
        let seq = payment.transaction.seq
        current.confirmedSeq = max(current.confirmedSeq, seq)
        current.payeeNames = current.payeeNames.filter { $0.key >= current.confirmedSeq }
        current.certificates = current.certificates.filter { $0.key >= current.confirmedSeq }
        state.save(current)
    }

    /// Можно ли снова показать код оплаты с номером `seq`.
    ///
    /// Она должна быть последней, а ее сертификат должен быть сохранен.
    public func canReopen(seq: UInt32) -> Bool {
        guard let tx = try? lastOwnTransaction(), tx.seq == seq else { return false }
        let current = loadState()
        return tx.certSerial == certificate.serial || current.certificates[seq] != nil
    }

    /// Снова открывает последнюю оплату с тем же кодом. Новая запись в журнале не создается.
    ///
    /// Возвращает `nil`, если открыть оплату нельзя.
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
