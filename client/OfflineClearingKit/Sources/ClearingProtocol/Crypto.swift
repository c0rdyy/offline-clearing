import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Криптография протокола: ECDSA на кривой P-256 с SHA-256 (docs/02_Протокол.md, раздел 1).
///
/// Подпись хранится как пара чисел r‖s, всего 64 байта, открытый ключ как несжатая точка
/// X9.63, 65 байт.
///
/// Протокол принимает только подписи с малым s, то есть s ≤ n/2. Иначе из подписи (r, s)
/// любой мог бы получить вторую верную подпись (r, n − s), и у одной транзакции появились бы
/// два разных хеша. CryptoKit и Secure Enclave малый s не гарантируют, поэтому свои подписи
/// нужно приводить к нему через `normalizeLowS(_:)`.
public enum ProtocolCrypto {
    public static let publicKeySize = 65
    public static let signatureSize = 64
    public static let hashSize = 32

    /// Порядок n группы точек P-256.
    public static let curveOrder = Data(hex: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")!
    /// Половина порядка: наибольшее допустимое s.
    public static let halfOrder = Data(hex: "7fffffff800000007fffffffffffffffde737d56d38bcf4279dce5617e3192a8")!

    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    // MARK: Ключи

    /// Разбирает открытый ключ. Возвращает `nil`, если точка не лежит на кривой.
    public static func loadPublicKey(_ data: Data) -> P256.Signing.PublicKey? {
        guard data.count == publicKeySize, data.first == 0x04 else { return nil }
        return try? P256.Signing.PublicKey(x963Representation: data)
    }

    // MARK: Формат подписи

    /// Проверяет, что в подписи малый s.
    public static func isLowS(_ signature: Data) -> Bool {
        guard signature.count == signatureSize else { return false }
        return compare(signature.suffix(32), halfOrder) <= 0
    }

    /// Приводит подпись к форме с малым s.
    public static func normalizeLowS(_ signature: Data) -> Data {
        precondition(signature.count == signatureSize, "подпись должна занимать 64 байта (r‖s)")
        let r = signature.prefix(32)
        let s = signature.suffix(32)
        guard compare(s, halfOrder) > 0 else { return Data(signature) }
        return Data(r) + subtract(curveOrder, s)
    }

    /// Переводит подпись из r‖s в DER.
    public static func rawToDER(_ signature: Data) throws -> Data {
        guard signature.count == signatureSize else { throw FormatError("подпись должна занимать 64 байта (r‖s)") }
        return try P256.Signing.ECDSASignature(rawRepresentation: signature).derRepresentation
    }

    /// Переводит подпись из DER в r‖s.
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

    /// Подписывает сообщение программным ключом. Возвращает r‖s с малым s.
    public static func sign(_ message: Data, with key: P256.Signing.PrivateKey) throws -> Data {
        normalizeLowS(try key.signature(for: message).rawRepresentation)
    }

    /// Проверяет подпись r‖s. Подпись с большим s считается неверной.
    public static func verify(publicKey: Data, message: Data, signature: Data) -> Bool {
        guard let key = loadPublicKey(publicKey) else { return false }
        return verify(publicKey: key, message: message, signature: signature)
    }

    /// Проверяет подпись r‖s уже разобранным открытым ключом.
    public static func verify(publicKey: P256.Signing.PublicKey, message: Data, signature: Data) -> Bool {
        guard signature.count == signatureSize else { return false }
        let r = signature.prefix(32), s = signature.suffix(32)
        guard inRange(r), !isZero(s), compare(s, halfOrder) <= 0 else { return false }
        guard let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
        return publicKey.isValidSignature(sig, for: message)
    }

    // MARK: Арифметика 256-битных чисел

    /// Сравнивает два числа по 32 байта. Возвращает −1, 0 или 1.
    static func compare(_ a: Data, _ b: Data) -> Int {
        for (x, y) in zip(a, b) where x != y { return x < y ? -1 : 1 }
        return 0
    }

    /// Вычисляет a − b. Число a должно быть не меньше b.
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

    /// Проверяет, что 0 < v < n.
    static func inRange(_ v: Data) -> Bool { !isZero(v) && compare(v, curveOrder) < 0 }
}
