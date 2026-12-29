// Чтение и запись двоичных данных протокола: числа, UUID, шестнадцатеричные строки, Base64URL.
import Foundation

/// Версия протокола. Записывается в начале каждой двоичной записи.
public let protocolVersion: UInt8 = 1

/// Наибольшее значение суммы и времени. Оно помещается и в `Int64`, и в `bigint` базы узла.
public let maxInt64Value = UInt64(Int64.max)

/// Двоичная запись не соответствует формату протокола.
public struct FormatError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

// MARK: - Запись и чтение big-endian

/// Собирает двоичную запись. Числа записываются старшим байтом вперед.
struct ByteWriter {
    private(set) var data = Data()

    mutating func u8(_ value: UInt8) { data.append(value) }

    mutating func raw(_ value: Data) { data.append(value) }

    mutating func u32(_ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func u64(_ value: UInt64) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    /// Записывает неотрицательное число как 8 байт без знака.
    mutating func int64(_ value: Int64, _ name: String) throws {
        guard value >= 0 else { throw FormatError("\(name) должно быть целым от 0 до 2^63 − 1") }
        u64(UInt64(value))
    }

    mutating func uuid(_ value: UUID) { data.append(value.bytes) }

    mutating func bytes(_ value: Data, count: Int, _ name: String) throws {
        guard value.count == count else { throw FormatError("\(name) должен занимать \(count) байт") }
        data.append(value)
    }
}

/// Читает поля двоичной записи по порядку.
struct ByteReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = Data(data)  // у среза Data индексы могут начинаться не с нуля
        self.offset = 0
    }

    var remaining: Int { data.count - offset }

    mutating func bytes(_ count: Int) -> Data {
        precondition(offset + count <= data.count, "чтение за концом записи")
        let slice = data.subdata(in: offset..<(offset + count))
        offset += count
        return slice
    }

    mutating func u8() -> UInt8 { bytes(1)[0] }

    mutating func u32() -> UInt32 {
        bytes(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }

    mutating func u64() -> UInt64 {
        bytes(8).reduce(0) { ($0 << 8) | UInt64($1) }
    }

    /// Читает 8 байт без знака и проверяет, что число помещается в `Int64`.
    mutating func int64(_ name: String) throws -> Int64 {
        let value = u64()
        guard value <= maxInt64Value else { throw FormatError("\(name) должно быть целым от 0 до 2^63 − 1") }
        return Int64(value)
    }

    mutating func uuid() -> UUID { UUID(bytes: bytes(16))! }
}

// MARK: - UUID

public extension UUID {
    /// 16 байт идентификатора в порядке RFC 4122, как `uuid.UUID.bytes` в Python.
    var bytes: Data {
        withUnsafeBytes(of: uuid) { Data($0) }
    }

    init?(bytes: Data) {
        guard bytes.count == 16 else { return nil }
        let b = [UInt8](bytes)
        self.init(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                         b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

// MARK: - hex

public extension Data {
    /// Шестнадцатеричная строка в нижнем регистре.
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = Self.nibble(chars[i]), let lo = Self.nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        self = out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

// MARK: - Base64URL

/// Base64URL без символов `=`. Используется только в QR-кодах.
public enum Base64URL {
    private static let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    /// Кодирует данные.
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Декодирует строку. Если в ней есть посторонние символы, бросает `FormatError`.
    public static func decode(_ text: String) throws -> Data {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while body.hasSuffix("=") { body.removeLast() }
        guard !body.isEmpty, body.allSatisfy({ alphabet.contains($0) }), body.count % 4 != 1 else {
            throw FormatError("строка не является Base64URL")
        }
        var standard = body.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
        guard let data = Data(base64Encoded: standard) else {
            throw FormatError("строка не является Base64URL")
        }
        return data
    }
}
