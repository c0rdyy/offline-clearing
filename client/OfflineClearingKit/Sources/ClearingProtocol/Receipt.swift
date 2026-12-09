// Квитанция синхронизации (docs/07_Архитектура.md, раздел 5; protocol/receipt.py)
// и подпись запросов к узлу (README, «Уточнения API узла», п. 1).
import Foundation

/// Квитанция узла о приеме журнала, 130 байт:
/// version(1) ‖ kind 0x52(1) ‖ participant_id(16) ‖ entry_count(8) ‖
/// last_entry_hash(32) ‖ issued_at(8) ‖ подпись узла r‖s(64).
public struct SyncReceipt: Equatable, Sendable {
    public static let kind: UInt8 = 0x52
    public static let bodySize = 66
    public static let size = bodySize + ProtocolCrypto.signatureSize  // 130

    public var version: UInt8
    public var participantId: UUID
    /// Число принятых записей: номер последней принятой + 1 (0 — записей нет).
    public var entryCount: Int64
    public var lastEntryHash: Data
    public var issuedAt: Int64
    public var signature: Data

    public init(participantId: UUID, entryCount: Int64, lastEntryHash: Data, issuedAt: Int64,
                signature: Data = Data(count: ProtocolCrypto.signatureSize), version: UInt8 = protocolVersion) {
        self.version = version
        self.participantId = participantId
        self.entryCount = entryCount
        self.lastEntryHash = lastEntryHash
        self.issuedAt = issuedAt
        self.signature = signature
    }

    /// Номер последней принятой записи журнала, nil — записей нет.
    public var acceptedUpToIndex: Int64? { entryCount > 0 ? entryCount - 1 : nil }

    public func body() throws -> Data {
        var w = ByteWriter()
        w.u8(version)
        w.u8(Self.kind)
        w.uuid(participantId)
        try w.int64(entryCount, "entry_count")
        try w.bytes(lastEntryHash, count: ProtocolCrypto.hashSize, "last_entry_hash")
        try w.int64(issuedAt, "issued_at")
        return w.data
    }

    public func toBytes() throws -> Data { try body() + signature }

    public init(bytes data: Data) throws {
        guard data.count == Self.size else { throw FormatError("квитанция должна занимать \(Self.size) байт") }
        var r = ByteReader(data)
        version = r.u8()
        let kind = r.u8()
        guard version == protocolVersion, kind == Self.kind else {
            throw FormatError("неизвестная версия или тип квитанции")
        }
        participantId = r.uuid()
        entryCount = try r.int64("entry_count")
        lastEntryHash = r.bytes(ProtocolCrypto.hashSize)
        issuedAt = try r.int64("issued_at")
        signature = r.bytes(ProtocolCrypto.signatureSize)
    }

    public func signatureValid(nodePublicKey: Data) -> Bool {
        guard let body = try? body() else { return false }
        return ProtocolCrypto.verify(publicKey: nodePublicKey, message: body, signature: signature)
    }
}

public enum RequestSigning {
    /// Сообщение для подписи запроса к узлу: nonce ‖ SHA-256(тело HTTP-запроса байт в байт).
    /// Номер вызова идет в заголовке X-Challenge-Id, подпись r‖s с малым s в обычном
    /// Base64 — в X-Signature.
    public static func message(nonce: Data, body: Data) -> Data {
        nonce + ProtocolCrypto.sha256(body)
    }

    /// Подписать запрос и вернуть значение заголовка X-Signature.
    public static func signatureHeader(signer: TransactionSigner, nonce: Data, body: Data) throws -> String {
        let signature = ProtocolCrypto.normalizeLowS(try signer.sign(message(nonce: nonce, body: body)))
        return signature.base64EncodedString()
    }
}
