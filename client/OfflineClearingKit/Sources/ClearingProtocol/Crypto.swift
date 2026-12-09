// Криптографические примитивы протокола (docs/02_Протокол.md, раздел 1).
//
// - ECDSA на кривой P-256 с SHA-256, подпись r‖s (64 байта), как ее отдает CryptoKit.
// - Открытый ключ: 65 байт, несжатая точка X9.63 (0x04 ‖ X ‖ Y).
// - Подпись с малым s: s ≤ n/2. CryptoKit и Secure Enclave малый s не гарантируют,
//   поэтому собственная подпись нормализуется (normalizeLowS), а проверка
//   отклоняет подписи с большим s. Иначе из (r, s) любой получил бы вторую
//   верную подпись (r, n − s) и второй tx_hash той же транзакции.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public enum ProtocolCrypto {
    public static let publicKeySize = 65
    public static let signatureSize = 64
    public static let hashSize = 32

    /// Порядок группы точек P-256.
    public static let curveOrder = Data(hex: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")!
    /// ⌊n/2⌋.
    public static let halfOrder = Data(hex: "7fffffff800000007fffffffffffffffde737d56d38bcf4279dce5617e3192a8")!

    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    // MARK: Ключи

    /// Разбор 65 байт X9.63 с проверкой, что точка лежит на кривой.
    public static func loadPublicKey(_ data: Data) -> P256.Signing.PublicKey? {
        guard data.count == publicKeySize, data.first == 0x04 else { return nil }
        return try? P256.Signing.PublicKey(x963Representation: data)
    }

    // MARK: Формат подписи

    /// s подписи r‖s не больше n/2.
    public static func isLowS(_ signature: Data) -> Bool {
        guard signature.count == signatureSize else { return false }
        return compare(signature.suffix(32), halfOrder) <= 0
    }

    /// Привести подпись r‖s к форме с s ≤ n/2 (для подписей из CryptoKit и Secure Enclave).
    public static func normalizeLowS(_ signature: Data) -> Data {
        precondition(signature.count == signatureSize, "подпись должна занимать 64 байта (r‖s)")
        let r = signature.prefix(32)
        let s = signature.suffix(32)
        guard compare(s, halfOrder) > 0 else { return Data(signature) }
        return Data(r) + subtract(curveOrder, s)
    }

    /// r‖s → DER.
    public static func rawToDER(_ signature: Data) throws -> Data {
        guard signature.count == signatureSize else { throw FormatError("подпись должна занимать 64 байта (r‖s)") }
        return try P256.Signing.ECDSASignature(rawRepresentation: signature).derRepresentation
    }

    /// DER → r‖s.
    public static func derToRaw(_ der: Data) throws -> Data {
        guard let signature = try? P256.Signing.ECDSASignature(derRepresentation: der) else {
            throw FormatError("подпись DER повреждена")
        }
        let raw = signature.rawRepresentation
        guard inRange(raw.prefix(32)), inRange(raw.suffix(32)) else {
            throw FormatError("r и s должны лежать в диапазоне 1..n−1")
        }
        return raw
    }

    // MARK: Подпись и проверка

    /// Подписать программным ключом и вернуть r‖s с малым s.
    /// Для Secure Enclave то же делает криптомодуль приложения (этап C2).
    public static func sign(_ message: Data, with key: P256.Signing.PrivateKey) throws -> Data {
        normalizeLowS(try key.signature(for: message).rawRepresentation)
    }

    /// Проверить подпись r‖s. Подписи с большим s и неверного формата отклоняются.
    public static func verify(publicKey: Data, message: Data, signature: Data) -> Bool {
        guard let key = loadPublicKey(publicKey) else { return false }
        return verify(publicKey: key, message: message, signature: signature)
    }

    public static func verify(publicKey: P256.Signing.PublicKey, message: Data, signature: Data) -> Bool {
        guard signature.count == signatureSize else { return false }
        let r = signature.prefix(32), s = signature.suffix(32)
        guard inRange(r), !isZero(s), compare(s, halfOrder) <= 0 else { return false }
        guard let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
        return publicKey.isValidSignature(sig, for: message)
    }

    // MARK: Арифметика 256-битных чисел big-endian

    /// −1, 0 или 1, как у сравнения a и b (оба по 32 байта).
    static func compare(_ a: Data, _ b: Data) -> Int {
        for (x, y) in zip(a, b) where x != y { return x < y ? -1 : 1 }
        return 0
    }

    /// a − b при a ≥ b (оба по 32 байта).
    static func subtract(_ a: Data, _ b: Data) -> Data {
        let x = [UInt8](a), y = [UInt8](b)
        var out = [UInt8](repeating: 0, count: 32)
        var borrow = 0
        for i in stride(from: 31, through: 0, by: -1) {
            var d = Int(x[i]) - Int(y[i]) - borrow
            borrow = d < 0 ? 1 : 0
            if d < 0 { d += 256 }
            out[i] = UInt8(d)
        }
        return Data(out)
    }

    static func isZero(_ a: Data) -> Bool { a.allSatisfy { $0 == 0 } }

    /// 0 < v < n.
    static func inRange(_ v: Data) -> Bool { !isZero(v) && compare(v, curveOrder) < 0 }
}
