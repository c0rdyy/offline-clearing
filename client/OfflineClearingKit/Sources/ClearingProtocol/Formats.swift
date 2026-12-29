// Двоичные форматы протокола (docs/02_Протокол.md, разделы 2 и 5).
//
// Числа записываются без знака старшим байтом вперед, суммы хранятся в копейках, время
// в секундах Unix. Форматы должны совпадать с protocol/formats.py.
import Foundation

/// Хеш из нулей. Заменяет хеш предыдущей записи в начале цепочки.
public let zeroHash = Data(count: ProtocolCrypto.hashSize)

private func checkSignatureSize(_ signature: Data) throws {
    guard signature.count == ProtocolCrypto.signatureSize else { throw FormatError("подпись должна занимать 64 байта") }
}

// MARK: - Сертификат

/// Сертификат участника: узел подтверждает его ключ и предел трат на срок действия.
public struct Certificate: Equatable, Sendable {
    public static let bodySize = 110
    public static let size = bodySize + ProtocolCrypto.signatureSize  // 174

    public var version: UInt8
    public var serial: UInt32
    public var participantId: UUID
    public var publicKey: Data
    public var spendCap: Int64
    public var validFrom: Int64
    public var validUntil: Int64
    public var signature: Data

    public init(serial: UInt32, participantId: UUID, publicKey: Data, spendCap: Int64,
                validFrom: Int64, validUntil: Int64,
                signature: Data = Data(count: ProtocolCrypto.signatureSize),
                version: UInt8 = protocolVersion) {
        self.version = version
        self.serial = serial
        self.participantId = participantId
        self.publicKey = publicKey
        self.spendCap = spendCap
        self.validFrom = validFrom
        self.validUntil = validUntil
        self.signature = signature
    }

    /// Поля, которые подписывает узел.
    public func body() throws -> Data {
        var w = ByteWriter()
        w.u8(version)
        w.u32(serial)
        w.uuid(participantId)
        try w.bytes(publicKey, count: ProtocolCrypto.publicKeySize, "public_key")
        try w.int64(spendCap, "spend_cap")
        try w.int64(validFrom, "valid_from")
        try w.int64(validUntil, "valid_until")
        return w.data
    }

    /// Двоичная запись: поля и подпись.
    public func toBytes() throws -> Data {
        try checkSignatureSize(signature)
        return try body() + signature
    }

    public init(bytes data: Data) throws {
        guard data.count == Self.size else {
            throw FormatError("сертификат должен занимать \(Self.size) байта, получено \(data.count)")
        }
        var r = ByteReader(data)
        version = r.u8()
        guard version == protocolVersion else { throw FormatError("неподдерживаемая версия сертификата \(version)") }
        serial = r.u32()
        participantId = r.uuid()
        publicKey = r.bytes(ProtocolCrypto.publicKeySize)
        spendCap = try r.int64("spend_cap")
        validFrom = try r.int64("valid_from")
        validUntil = try r.int64("valid_until")
        signature = r.bytes(ProtocolCrypto.signatureSize)
    }

    /// Проверяет подпись узла.
    public func signatureValid(nodePublicKey: Data) -> Bool {
        guard let body = try? body() else { return false }
        return ProtocolCrypto.verify(publicKey: nodePublicKey, message: body, signature: signature)
    }
}

// MARK: - Транзакция

/// Платеж, подписанный плательщиком.
///
/// Платежи одного плательщика образуют цепочку: `seq` растет на единицу, `cumulative`
/// накапливает сумму всех платежей, `prevHash` хранит хеш предыдущей транзакции.
public struct Transaction: Equatable, Sendable {
    public static let bodySize = 113
    public static let size = bodySize + ProtocolCrypto.signatureSize  // 177

    public var version: UInt8
    public var txId: UUID
    public var payerId: UUID
    public var payeeId: UUID
    public var amount: Int64
    public var seq: UInt32
    public var cumulative: Int64
    public var prevHash: Data
    public var createdAt: Int64
    public var certSerial: UInt32
    public var signature: Data

    public init(txId: UUID, payerId: UUID, payeeId: UUID, amount: Int64, seq: UInt32,
                cumulative: Int64, prevHash: Data, createdAt: Int64, certSerial: UInt32,
                signature: Data = Data(count: ProtocolCrypto.signatureSize),
                version: UInt8 = protocolVersion) {
        self.version = version
        self.txId = txId
        self.payerId = payerId
        self.payeeId = payeeId
        self.amount = amount
        self.seq = seq
        self.cumulative = cumulative
        self.prevHash = prevHash
        self.createdAt = createdAt
        self.certSerial = certSerial
        self.signature = signature
    }

    /// Поля, которые подписывает плательщик.
    public func body() throws -> Data {
        guard seq >= 1 else { throw FormatError("seq начинается с 1") }
        var w = ByteWriter()
        w.u8(version)
        w.uuid(txId)
        w.uuid(payerId)
        w.uuid(payeeId)
        try w.int64(amount, "amount")
        w.u32(seq)
        try w.int64(cumulative, "cumulative")
        try w.bytes(prevHash, count: ProtocolCrypto.hashSize, "prev_hash")
        try w.int64(createdAt, "created_at")
        w.u32(certSerial)
        return w.data
    }

    /// Двоичная запись: поля и подпись.
    public func toBytes() throws -> Data {
        try checkSignatureSize(signature)
        return try body() + signature
    }

    /// SHA-256 всей транзакции вместе с подписью.
    public func txHash() throws -> Data {
        ProtocolCrypto.sha256(try toBytes())
    }

    public init(bytes data: Data) throws {
        guard data.count == Self.size else {
            throw FormatError("транзакция должна занимать \(Self.size) байт, получено \(data.count)")
        }
        var r = ByteReader(data)
        version = r.u8()
        guard version == protocolVersion else { throw FormatError("неподдерживаемая версия транзакции \(version)") }
        txId = r.uuid()
        payerId = r.uuid()
        payeeId = r.uuid()
        amount = try r.int64("amount")
        seq = r.u32()
        cumulative = try r.int64("cumulative")
        prevHash = r.bytes(ProtocolCrypto.hashSize)
        createdAt = try r.int64("created_at")
        certSerial = r.u32()
        signature = r.bytes(ProtocolCrypto.signatureSize)
        guard seq >= 1 else { throw FormatError("seq начинается с 1") }
    }
}

// MARK: - QR-коды

/// Виды QR-кодов программы. Вид записан в первом байте.
public enum QRType {
    public static let payee: UInt8 = 0x01
    public static let transaction: UInt8 = 0x02
    /// Наибольший размер содержимого QR-кода.
    public static let maxBytes = 1024
}

/// Короткий код для сверки вслух: первые 4 шестнадцатеричных символа идентификатора.
public func shortCode(_ participantId: UUID) -> String {
    String(participantId.bytes.hex.prefix(4)).uppercased()
}

/// Содержимое QR-кода получателя: вид кода, идентификатор и имя в UTF-8, от 1 до 32 байт.
public struct PayeeCode: Equatable, Sendable {
    public static let nameMaxBytes = 32

    public var payeeId: UUID
    public var name: String

    public init(payeeId: UUID, name: String) {
        self.payeeId = payeeId
        self.name = name
    }

    public var shortCode: String { ClearingProtocol.shortCode(payeeId) }

    public func toBytes() throws -> Data {
        let nameBytes = Data(name.utf8)
        guard !nameBytes.isEmpty, nameBytes.count <= Self.nameMaxBytes else {
            throw FormatError("имя получателя должно занимать от 1 до \(Self.nameMaxBytes) байт UTF-8")
        }
        return Data([QRType.payee]) + payeeId.bytes + nameBytes
    }

    public init(bytes data: Data) throws {
        let data = Data(data)
        guard data.count >= 18, data.count <= 17 + Self.nameMaxBytes else {
            throw FormatError("неверная длина кода получателя")
        }
        guard data[0] == QRType.payee else { throw FormatError("это не код получателя") }
        guard let name = String(data: data.subdata(in: 17..<data.count), encoding: .utf8) else {
            throw FormatError("имя получателя не в UTF-8")
        }
        self.payeeId = UUID(bytes: data.subdata(in: 1..<17))!
        self.name = name
    }

    /// Текст для QR-кода.
    public func toQR() throws -> String { Base64URL.encode(try toBytes()) }

    public init(qr: String) throws { try self.init(bytes: Base64URL.decode(qr)) }
}

/// Содержимое QR-кода платежа: вид кода, транзакция и сертификат плательщика.
public struct TransactionCode: Equatable, Sendable {
    public static let size = 1 + Transaction.size + Certificate.size  // 352

    public var transaction: Transaction
    public var certificate: Certificate

    public init(transaction: Transaction, certificate: Certificate) {
        self.transaction = transaction
        self.certificate = certificate
    }

    public func toBytes() throws -> Data {
        Data([QRType.transaction]) + (try transaction.toBytes()) + (try certificate.toBytes())
    }

    public init(bytes data: Data) throws {
        let data = Data(data)
        guard data.count == Self.size else { throw FormatError("код транзакции должен занимать \(Self.size) байта") }
        guard data[0] == QRType.transaction else { throw FormatError("это не код транзакции") }
        transaction = try Transaction(bytes: data.subdata(in: 1..<(1 + Transaction.size)))
        certificate = try Certificate(bytes: data.subdata(in: (1 + Transaction.size)..<Self.size))
    }

    /// Текст для QR-кода.
    public func toQR() throws -> String { Base64URL.encode(try toBytes()) }

    public init(qr: String) throws { try self.init(bytes: Base64URL.decode(qr)) }
}

// MARK: - Запись журнала

/// Направление платежа относительно владельца журнала.
public enum Direction: String, Sendable, Codable {
    case outgoing = "out"
    case incoming = "in"

    public var byte: UInt8 { self == .outgoing ? 0x01 : 0x02 }
}

/// Вычисляет хеш записи журнала, который связывает ее с предыдущей.
///
/// Формула: SHA-256(prev_entry_hash ‖ направление ‖ tx_hash ‖ время записи). Направление
/// занимает 1 байт, время 8 байт. Для первой записи `prevEntryHash` равен `zeroHash`.
public func entryHash(prevEntryHash: Data, direction: Direction, txHash: Data, recordedAt: Int64) throws -> Data {
    guard prevEntryHash.count == ProtocolCrypto.hashSize, txHash.count == ProtocolCrypto.hashSize else {
        throw FormatError("хеши должны занимать 32 байта")
    }
    var w = ByteWriter()
    w.raw(prevEntryHash)
    w.u8(direction.byte)
    w.raw(txHash)
    try w.int64(recordedAt, "recorded_at")
    return ProtocolCrypto.sha256(w.data)
}

/// Запись локального журнала.
public struct JournalEntry: Equatable, Sendable {
    /// Порядковый номер, начиная с 0.
    public var index: Int64
    public var direction: Direction
    /// Транзакция в двоичном виде.
    public var tx: Data
    public var recordedAt: Int64
    public var entryHash: Data
    /// Сертификат плательщика. Есть только у входящих платежей.
    public var payerCertificate: Data?

    public init(index: Int64, direction: Direction, tx: Data, recordedAt: Int64, entryHash: Data,
                payerCertificate: Data? = nil) {
        self.index = index
        self.direction = direction
        self.tx = tx
        self.recordedAt = recordedAt
        self.entryHash = entryHash
        self.payerCertificate = payerCertificate
    }

    public var txHash: Data { ProtocolCrypto.sha256(tx) }

    /// Создает запись, которая продолжает журнал после `prev`.
    ///
    /// Для первой записи `prev` равен `nil`.
    public static func append(after prev: JournalEntry?, direction: Direction, tx: Data, recordedAt: Int64,
                              payerCertificate: Data? = nil) throws -> JournalEntry {
        let hash = try ClearingProtocol.entryHash(prevEntryHash: prev?.entryHash ?? zeroHash, direction: direction,
                                                  txHash: ProtocolCrypto.sha256(tx), recordedAt: recordedAt)
        return JournalEntry(index: (prev?.index ?? -1) + 1, direction: direction, tx: tx, recordedAt: recordedAt,
                            entryHash: hash, payerCertificate: payerCertificate)
    }
}
