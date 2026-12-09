// Проверки получателя (docs/02_Протокол.md, п. 4.2) и цепочки журнала (раздел 5).
// Повторяет protocol/verify.py; проверки узла (п. 4.3) клиенту не нужны.
import Foundation

/// Допустимое расхождение часов устройств, секунды.
public let clockSkew: Int64 = 10 * 60

/// Транзакция отклонена. check — номер несработавшей проверки (1–9),
/// code — машинный код, message — текст для пользователя.
public struct Rejected: Error, Equatable {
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

/// То, что получателю нужно знать из своего журнала для проверок 8 и 9.
public struct ReceiverJournal: Sendable {
    public var txIds: Set<UUID> = []
    public var lastByPayer: [UUID: Transaction] = [:]

    public init() {}

    /// Учесть принятую транзакцию. Вызывается после записи в журнал.
    public mutating func record(_ tx: Transaction) {
        txIds.insert(tx.txId)
        if let last = lastByPayer[tx.payerId], tx.seq <= last.seq { return }
        lastByPayer[tx.payerId] = tx
    }
}

/// Выполнить 9 проверок получателя без сети.
///
/// Возвращает разобранный код при успехе, иначе бросает Rejected. Получатель
/// записывает транзакцию в журнал и вызывает journal.record(tx) до сообщения
/// «Платеж принят».
public func verifyIncoming(qr: String, nodePublicKey: Data, ownId: UUID, now: Int64,
                           journal: ReceiverJournal) throws -> TransactionCode {
    let code: TransactionCode
    do {
        code = try TransactionCode(qr: qr)
    } catch {
        throw Rejected(1, .format, "Код платежа поврежден или имеет неизвестный формат")
    }
    return try verifyIncoming(code: code, nodePublicKey: nodePublicKey, ownId: ownId, now: now, journal: journal)
}

public func verifyIncoming(bytes: Data, nodePublicKey: Data, ownId: UUID, now: Int64,
                           journal: ReceiverJournal) throws -> TransactionCode {
    let code: TransactionCode
    do {
        code = try TransactionCode(bytes: bytes)
    } catch {
        throw Rejected(1, .format, "Код платежа поврежден или имеет неизвестный формат")
    }
    return try verifyIncoming(code: code, nodePublicKey: nodePublicKey, ownId: ownId, now: now, journal: journal)
}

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
        throw Rejected(1, .format, "Код платежа поврежден или имеет неизвестный формат")
    }

    // 2. Подпись узла на сертификате.
    guard cert.signatureValid(nodePublicKey: nodePublicKey) else {
        throw Rejected(2, .certificateSignature, "Сертификат плательщика выдан не этим узлом")
    }

    // 3. Сертификат принадлежит плательщику и указан в транзакции.
    guard cert.participantId == tx.payerId, cert.serial == tx.certSerial else {
        throw Rejected(3, .certificateMismatch, "Сертификат не относится к этому платежу")
    }

    // 4. Текущее время и created_at в сроке действия с учетом допуска.
    let low = cert.validFrom - clockSkew, high = cert.validUntil.addingReportingOverflow(clockSkew)
    let upper = high.overflow ? Int64.max : high.partialValue
    for moment in [now, tx.createdAt] {
        if moment > upper { throw Rejected(4, .certificateExpired, "Сертификат плательщика истек") }
        if moment < low { throw Rejected(4, .certificateNotYetValid, "Сертификат плательщика еще не действует") }
    }

    // 5. Подпись плательщика.
    guard ProtocolCrypto.verify(publicKey: cert.publicKey, message: txBody, signature: tx.signature) else {
        throw Rejected(5, .transactionSignature, "Подпись не сходится")
    }

    // 6. Платеж адресован этому получателю.
    guard tx.payeeId == ownId else { throw Rejected(6, .wrongPayee, "Платеж адресован другому получателю") }

    // 7. amount > 0, amount ≤ cumulative ≤ spend_cap.
    guard tx.amount > 0, tx.amount <= tx.cumulative else {
        throw Rejected(7, .invalidAmount, "Неверная сумма платежа")
    }
    guard tx.cumulative <= cert.spendCap else {
        throw Rejected(7, .limitExceeded, "Сумма превышает лимит плательщика")
    }

    // 8. Транзакция еще не принималась.
    guard !journal.txIds.contains(tx.txId) else { throw Rejected(8, .duplicate, "Этот платеж уже принят") }

    // 9. Порядок номеров от этого плательщика.
    if let last = journal.lastByPayer[tx.payerId] {
        guard tx.seq > last.seq else { throw Rejected(9, .sequence, "Нарушен порядок платежей плательщика") }
        guard mayFollow(last, tx) else {
            throw Rejected(9, .chainMismatch, "Платеж не продолжает предыдущие платежи плательщика")
        }
    } else if !plausibleStart(tx) {
        throw Rejected(9, .chainMismatch, "Платеж не продолжает предыдущие платежи плательщика")
    }

    return code
}

/// next точно продолжает prev в цепочке плательщика.
public func continues(_ prev: Transaction, _ next: Transaction) -> Bool {
    guard let prevHash = try? prev.txHash() else { return false }
    let (sum, overflow) = prev.cumulative.addingReportingOverflow(next.amount)
    return next.payerId == prev.payerId
        && UInt64(next.seq) == UInt64(prev.seq) + 1
        && next.prevHash == prevHash
        && !overflow && next.cumulative == sum
}

/// tx может быть самым ранним известным платежом плательщика.
/// seq = 1 — первый платеж: prev_hash нулевой, cumulative = amount.
/// seq > 1 — до него было seq − 1 платежей не меньше 1 копейки каждый.
public func plausibleStart(_ tx: Transaction) -> Bool {
    if tx.seq == 1 { return tx.prevHash == zeroHash && tx.cumulative == tx.amount }
    return Decimal(tx.cumulative) >= Decimal(tx.amount) + Decimal(tx.seq) - 1
}

/// next может идти после prev в цепочке плательщика (next.seq > prev.seq).
/// Соседние номера должны точно продолжать друг друга; через пропуск накопленная
/// сумма обязана вырасти хотя бы на amount и на 1 копейку за каждый пропущенный платеж.
public func mayFollow(_ prev: Transaction, _ next: Transaction) -> Bool {
    guard next.payerId == prev.payerId, next.seq > prev.seq else { return false }
    if next.seq == prev.seq + 1 { return continues(prev, next) }
    let skipped = Decimal(next.seq - prev.seq - 1)
    return Decimal(next.cumulative) >= Decimal(prev.cumulative) + Decimal(next.amount) + skipped
}

// MARK: - Цепочка записей журнала (раздел 5)

public struct JournalChainError: Error, Equatable {
    public let index: Int64
    public let message: String
}

/// Проверить, что записи продолжают цепочку entry_hash без пропусков.
/// prevEntryHash и firstIndex — последняя подтвержденная узлом запись
/// (для первой синхронизации — нули). Возвращает entry_hash последней записи.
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
