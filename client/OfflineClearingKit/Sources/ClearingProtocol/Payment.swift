// Оформление платежа плательщиком (docs/02_Протокол.md, п. 4.1).
// Повторяет protocol/payment.py. Клиент обязан записать возвращенную
// транзакцию в журнал до показа QR-кода.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Ключ, которым плательщик подписывает транзакции.
/// В приложении это ключ в Secure Enclave (этап C2), в тестах — программный ключ.
public protocol TransactionSigner {
    /// Открытый ключ, 65 байт X9.63.
    var publicKey: Data { get }
    /// Подпись r‖s над сообщением (SHA-256 считается внутри). Малый s не обязателен:
    /// createPayment нормализует подпись сам.
    func sign(_ message: Data) throws -> Data
}

/// Программный ключ P-256: для тестов и отладки в симуляторе.
public struct SoftwareSigner: TransactionSigner {
    public let key: P256.Signing.PrivateKey

    public init(key: P256.Signing.PrivateKey = P256.Signing.PrivateKey()) { self.key = key }

    /// Ключ из закрытого скаляра (32 байта), как в test-vectors/keys.json.
    public init(privateScalar: Data) throws {
        self.key = try P256.Signing.PrivateKey(rawRepresentation: privateScalar)
    }

    public var publicKey: Data { key.publicKey.x963Representation }

    public func sign(_ message: Data) throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

/// Отказ в оформлении платежа до подписи.
public struct PaymentError: Error, Equatable {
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

/// Доступный остаток лимита: spend_cap − cumulative.
public func availableLimit(certificate: Certificate, lastTransaction: Transaction?) -> Int64 {
    max(certificate.spendCap - (lastTransaction?.cumulative ?? 0), 0)
}

/// Проверить условия п. 4.1 и подписать новую транзакцию.
///
/// lastTransaction — последняя собственная исходящая транзакция плательщика
/// (под любым сертификатом) или nil, если платежей еще не было.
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
        throw PaymentError(.wrongKey, "Ключ устройства не совпадает с ключом сертификата")
    }
    if let last, last.payerId != cert.participantId {
        throw PaymentError(.wrongHistory, "Предыдущая транзакция принадлежит другому участнику")
    }
    guard amount > 0 else { throw PaymentError(.invalidAmount, "Сумма должна быть больше нуля") }
    guard now >= cert.validFrom else {
        throw PaymentError(.certificateNotYetValid, "Срок действия сертификата еще не наступил")
    }
    guard now <= cert.validUntil else {
        throw PaymentError(.certificateExpired, "Сертификат истек, выполните синхронизацию")
    }

    let seq: UInt32
    let prevHash: Data
    let cumulative: Int64
    if let last {
        guard last.seq < UInt32.max else { throw PaymentError(.wrongHistory, "Номера транзакций исчерпаны") }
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
