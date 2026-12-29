// Проверки платежа получателем (docs/02_Протокол.md, п. 4.2) и проверка цепочки журнала.
// Правила должны совпадать с protocol/verify.py.
import Foundation

/// Допустимое расхождение часов двух устройств, в секундах.
public let clockSkew: Int64 = 10 * 60

/// Платеж не прошел проверку получателя.
///
/// `check` хранит номер проверки от 1 до 9, `message` содержит текст для пользователя.
public struct Rejected: Error, Equatable {
    /// Причина отказа.
    public enum Code: String, Sendable {
        case format
        case certificateSignature = "certificate_signature"
        case certificateMismatch = "certificate_mismatch"
        case certificateExpired = "certificate_expired"
        case certificateNotYetValid = "certificate_not_yet_valid"
        case transactionSignature = "transaction_signature"
        case wrongPayee = "wrong_payee"
        case invalidAmount = "invalid_amount"
        case limitExceeded = "limit_exceeded"
        case duplicate
        case sequence
        case chainMismatch = "chain_mismatch"
    }

    public let check: Int
    public let code: Code
    public let message: String

    public init(_ check: Int, _ code: Code, _ message: String) {
        self.check = check
        self.code = code
        self.message = message
    }
}

/// Сведения из журнала получателя, которые нужны для проверки повтора и порядка платежей.
public struct ReceiverJournal: Sendable {
    public var txIds: Set<UUID> = []
    public var lastByPayer: [UUID: Transaction] = [:]

    public init() {}

    /// Добавляет принятый платеж. Вызывается после записи в журнал.
    public mutating func record(_ tx: Transaction) {
        txIds.insert(tx.txId)
        if let last = lastByPayer[tx.payerId], tx.seq <= last.seq { return }
        lastByPayer[tx.payerId] = tx
    }
}

/// Выполняет девять проверок получателя. Сеть не нужна.
///
/// Возвращает разобранный код или бросает `Rejected`. Сообщать о приеме платежа можно
/// только после того, как он записан в журнал.
public func verifyIncoming(qr: String, nodePublicKey: Data, ownId: UUID, now: Int64,
                           journal: ReceiverJournal) throws -> TransactionCode {
    let code: TransactionCode
    do {
        code = try TransactionCode(qr: qr)
    } catch {
        throw Rejected(1, .format, "Код платежа повреждён или не подходит")
    }
    return try verifyIncoming(code: code, nodePublicKey: nodePublicKey, ownId: ownId, now: now, journal: journal)
}

/// Выполняет те же проверки для двоичного содержимого QR-кода.
public func verifyIncoming(bytes: Data, nodePublicKey: Data, ownId: UUID, now: Int64,
                           journal: ReceiverJournal) throws -> TransactionCode {
    let code: TransactionCode
    do {
        code = try TransactionCode(bytes: bytes)
    } catch {
        throw Rejected(1, .format, "Код платежа повреждён или не подходит")
    }
    return try verifyIncoming(code: code, nodePublicKey: nodePublicKey, ownId: ownId, now: now, journal: journal)
}

/// Выполняет те же проверки для уже разобранного кода.
public func verifyIncoming(code: TransactionCode, nodePublicKey: Data, ownId: UUID, now: Int64,
                           journal: ReceiverJournal) throws -> TransactionCode {
    let tx = code.transaction, cert = code.certificate

    // 1. Формат и версия.
    let txBody: Data
    do {
        txBody = try tx.body()
        _ = try cert.body()
        guard tx.version == protocolVersion, cert.version == protocolVersion,
              tx.signature.count == ProtocolCrypto.signatureSize,
              cert.signature.count == ProtocolCrypto.signatureSize else { throw FormatError("версия") }
    } catch {
        throw Rejected(1, .format, "Код платежа повреждён или не подходит")
    }

    // 2. Подпись узла на сертификате.
    guard cert.signatureValid(nodePublicKey: nodePublicKey) else {
        throw Rejected(2, .certificateSignature, "Не удалось подтвердить регистрацию плательщика")
    }

    // 3. Сертификат принадлежит плательщику и указан в транзакции.
    guard cert.participantId == tx.payerId, cert.serial == tx.certSerial else {
        throw Rejected(3, .certificateMismatch, "Данные плательщика не относятся к этому платежу")
    }

    // 4. Сертификат действует и сейчас, и на момент создания платежа, с учетом допуска.
    let low = cert.validFrom - clockSkew, high = cert.validUntil.addingReportingOverflow(clockSkew)
    let upper = high.overflow ? Int64.max : high.partialValue
    for moment in [now, tx.createdAt] {
        if moment > upper { throw Rejected(4, .certificateExpired, "Срок оплаты без сети у плательщика истёк") }
        if moment < low { throw Rejected(4, .certificateNotYetValid, "Срок оплаты без сети у плательщика ещё не начался") }
    }

    // 5. Подпись плательщика.
    guard ProtocolCrypto.verify(publicKey: cert.publicKey, message: txBody, signature: tx.signature) else {
        throw Rejected(5, .transactionSignature, "Подпись плательщика не подтвердилась")
    }

    // 6. Платеж адресован этому получателю.
    guard tx.payeeId == ownId else { throw Rejected(6, .wrongPayee, "Платёж предназначен другому получателю") }

    // 7. Сумма положительна, а накопленная сумма не превышает предел сертификата.
    guard tx.amount > 0, tx.amount <= tx.cumulative else {
        throw Rejected(7, .invalidAmount, "Неверная сумма платежа")
    }
    guard tx.cumulative <= cert.spendCap else {
        throw Rejected(7, .limitExceeded, "Сумма превышает лимит плательщика")
    }

    // 8. Транзакция еще не принималась.
    guard !journal.txIds.contains(tx.txId) else { throw Rejected(8, .duplicate, "Этот платёж уже принят") }

    // 9. Порядок номеров от этого плательщика.
    if let last = journal.lastByPayer[tx.payerId] {
        guard tx.seq > last.seq else { throw Rejected(9, .sequence, "Нарушен порядок платежей плательщика") }
        guard mayFollow(last, tx) else {
            throw Rejected(9, .chainMismatch, "Платёж не сходится с прошлыми платежами плательщика")
        }
    } else if !plausibleStart(tx) {
        throw Rejected(9, .chainMismatch, "Платёж не сходится с прошлыми платежами плательщика")
    }

    return code
}

/// Проверяет, что `next` идет в цепочке плательщика сразу после `prev`.
public func continues(_ prev: Transaction, _ next: Transaction) -> Bool {
    guard let prevHash = try? prev.txHash() else { return false }
    let (sum, overflow) = prev.cumulative.addingReportingOverflow(next.amount)
    return next.payerId == prev.payerId
        && UInt64(next.seq) == UInt64(prev.seq) + 1
        && next.prevHash == prevHash
        && !overflow && next.cumulative == sum
}

/// Проверяет, что платеж может быть самым ранним из известных у плательщика.
///
/// У первого платежа `prevHash` нулевой, а накопленная сумма равна сумме платежа. Если
/// номер больше 1, до него было `seq − 1` платежей не меньше 1 копейки каждый.
public func plausibleStart(_ tx: Transaction) -> Bool {
    if tx.seq == 1 { return tx.prevHash == zeroHash && tx.cumulative == tx.amount }
    return Decimal(tx.cumulative) >= Decimal(tx.amount) + Decimal(tx.seq) - 1
}

/// Проверяет, что `next` может стоять в цепочке плательщика после `prev`.
///
/// Соседние номера должны точно продолжать друг друга. Если номера пропущены, накопленная
/// сумма обязана вырасти хотя бы на сумму платежа и на 1 копейку за каждый пропуск.
public func mayFollow(_ prev: Transaction, _ next: Transaction) -> Bool {
    guard next.payerId == prev.payerId, next.seq > prev.seq else { return false }
    if next.seq == prev.seq + 1 { return continues(prev, next) }
    let skipped = Decimal(next.seq - prev.seq - 1)
    return Decimal(next.cumulative) >= Decimal(prev.cumulative) + Decimal(next.amount) + skipped
}

// MARK: - Цепочка записей журнала

/// Цепочка журнала нарушена на записи `index`.
public struct JournalChainError: Error, Equatable {
    public let index: Int64
    public let message: String
}

/// Проверяет, что записи продолжают цепочку журнала без пропусков.
///
/// `prevEntryHash` и `firstIndex` описывают место, с которого начинается проверка: хеш
/// последней подтвержденной узлом записи и номер следующей. Возвращает хеш последней записи.
@discardableResult
public func verifyJournalChain(_ entries: [JournalEntry], prevEntryHash: Data = zeroHash,
                               firstIndex: Int64 = 0) throws -> Data {
    var expected = firstIndex
    var current = prevEntryHash
    for entry in entries {
        guard entry.index == expected else {
            throw JournalChainError(index: entry.index, message: "ожидался номер \(expected)")
        }
        let computed: Data
        do {
            computed = try entryHash(prevEntryHash: current, direction: entry.direction, txHash: entry.txHash,
                                     recordedAt: entry.recordedAt)
        } catch {
            throw JournalChainError(index: entry.index, message: "запись повреждена")
        }
        guard computed == entry.entryHash else {
            throw JournalChainError(index: entry.index, message: "entry_hash не продолжает цепочку журнала")
        }
        current = computed
        expected += 1
    }
    return current
}
