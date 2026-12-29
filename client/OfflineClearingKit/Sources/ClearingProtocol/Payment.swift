// Создание платежа плательщиком (docs/02_Протокол.md, п. 4.1).
// Правила должны совпадать с protocol/payment.py.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Ключ, которым плательщик подписывает транзакции.
public protocol TransactionSigner {
    /// Открытый ключ в формате X9.63, 65 байт.
    var publicKey: Data { get }
    /// Подписывает сообщение и возвращает r‖s. SHA-256 вычисляется внутри.
    ///
    /// Малый s не обязателен, подпись нормализует вызывающий код.
    func sign(_ message: Data) throws -> Data
}

/// Программный ключ P-256 для тестов и отладки в симуляторе.
public struct SoftwareSigner: TransactionSigner {
    public let key: P256.Signing.PrivateKey

    public init(key: P256.Signing.PrivateKey = P256.Signing.PrivateKey()) { self.key = key }

    /// Создает ключ из 32 байт закрытого значения.
    public init(privateScalar: Data) throws {
        self.key = try P256.Signing.PrivateKey(rawRepresentation: privateScalar)
    }

    public var publicKey: Data { key.publicKey.x963Representation }

    public func sign(_ message: Data) throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

/// Причина, по которой платеж нельзя создать. Возникает до подписи.
public struct PaymentError: Error, Equatable {
    /// Причина отказа.
    public enum Code: String, Sendable {
        case wrongKey = "wrong_key"
        case wrongHistory = "wrong_history"
        case invalidAmount = "invalid_amount"
        case certificateNotYetValid = "certificate_not_yet_valid"
        case certificateExpired = "certificate_expired"
        case limitExceeded = "limit_exceeded"
        case selfPayment = "self_payment"
        case pendingPayment = "pending_payment"
    }

    public let code: Code
    public let message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }
}

/// Остаток, доступный для оплаты: предел сертификата минус сумма всех прошлых платежей.
public func availableLimit(certificate: Certificate, lastTransaction: Transaction?) -> Int64 {
    max(certificate.spendCap - (lastTransaction?.cumulative ?? 0), 0)
}

/// Проверяет условия платежа и подписывает новую транзакцию.
///
/// Вызывающий код должен записать транзакцию в журнал до показа QR-кода.
/// `lastTransaction` содержит последний платеж этого плательщика под любым сертификатом,
/// а если платежей еще не было, равен `nil`.
public func createPayment(
    signer: TransactionSigner,
    certificate cert: Certificate,
    lastTransaction last: Transaction?,
    payeeId: UUID,
    amount: Int64,
    now: Int64,
    txId: UUID = UUID()
) throws -> Transaction {
    guard signer.publicKey == cert.publicKey else {
        throw PaymentError(.wrongKey, "Ключ устройства не подходит к этой регистрации")
    }
    if let last, last.payerId != cert.participantId {
        throw PaymentError(.wrongHistory, "Прошлый платёж принадлежит другому участнику")
    }
    guard amount > 0 else { throw PaymentError(.invalidAmount, "Сумма должна быть больше нуля") }
    guard now >= cert.validFrom else {
        throw PaymentError(.certificateNotYetValid, "Срок оплаты без сети ещё не начался. Проверьте время на устройстве")
    }
    guard now <= cert.validUntil else {
        throw PaymentError(.certificateExpired, "Срок оплаты без сети истёк. Синхронизируйтесь, чтобы платить")
    }

    let seq: UInt32
    let prevHash: Data
    let cumulative: Int64
    if let last {
        guard last.seq < UInt32.max else { throw PaymentError(.wrongHistory, "Номера платежей закончились") }
        seq = last.seq + 1
        prevHash = try last.txHash()
        let (sum, overflow) = last.cumulative.addingReportingOverflow(amount)
        guard !overflow else { throw PaymentError(.limitExceeded, "Сумма превышает остаток лимита") }
        cumulative = sum
    } else {
        seq = 1
        prevHash = zeroHash
        cumulative = amount
    }
    guard cumulative <= cert.spendCap else {
        throw PaymentError(.limitExceeded, "Сумма превышает остаток лимита")
    }

    var tx = Transaction(txId: txId, payerId: cert.participantId, payeeId: payeeId, amount: amount, seq: seq,
                         cumulative: cumulative, prevHash: prevHash, createdAt: now, certSerial: cert.serial)
    let signature = try signer.sign(try tx.body())
    guard signature.count == ProtocolCrypto.signatureSize else { throw FormatError("подпись должна занимать 64 байта") }
    tx.signature = ProtocolCrypto.normalizeLowS(signature)
    return tx
}
