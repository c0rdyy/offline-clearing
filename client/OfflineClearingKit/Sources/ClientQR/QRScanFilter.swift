import Foundation
import ClearingProtocol

/// Отбирает нужные QR-коды из потока кадров камеры.
///
/// Камера видит один и тот же код много кадров подряд, и рядом могут быть посторонние коды.
/// Фильтр пропускает только коды нужного вида и не повторяет одну и ту же подсказку.
public struct QRScanFilter {
    /// Результат проверки кадра.
    public enum Outcome: Equatable {
        /// Найден нужный код, сканирование можно завершить.
        case accepted(QRContent.Scanned, text: String)
        /// Код не подходит. Причина показывается пользователю.
        case rejected(String)
        /// Кодов в кадре нет или об этом отказе уже сообщалось.
        case ignored
    }

    public let expected: Set<QRKind>
    private var lastRejected: String?

    public init(expected: Set<QRKind> = [.payee, .transaction]) {
        precondition(!expected.isEmpty, "нужен хотя бы один вид кода")
        self.expected = expected
    }

    /// Забывает прежние отказы перед новым сканированием.
    public mutating func reset() { lastRejected = nil }

    /// Проверяет тексты всех QR-кодов одного кадра.
    public mutating func check(_ payloads: [String]) -> Outcome {
        var firstRejection: (text: String, reason: String)?
        for text in payloads {
            do {
                let scanned = try QRContent.parse(text)
                if expected.contains(scanned.kind) {
                    lastRejected = nil
                    return .accepted(scanned, text: text)
                }
                if firstRejection == nil { firstRejection = (text, wrongKind(scanned.kind)) }
            } catch {
                if firstRejection == nil { firstRejection = (text, "Этот QR-код не относится к приложению") }
            }
        }
        guard let rejection = firstRejection, rejection.text != lastRejected else { return .ignored }
        lastRejected = rejection.text
        return .rejected(rejection.reason)
    }

    private func wrongKind(_ kind: QRKind) -> String {
        switch kind {
        case .payee: return "Это код получателя, а нужен код платежа"
        case .transaction: return "Это код платежа, а нужен код получателя"
        }
    }
}
