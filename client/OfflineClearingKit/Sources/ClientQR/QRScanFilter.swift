// Отбор отсканированных кодов (этап C6). Камера видит много кадров подряд и любые
// QR-коды вокруг; фильтр пропускает только коды программы нужного вида и не
// повторяет одну и ту же причину отказа на каждом кадре. Без камеры, проверяется
// тестами на любой платформе.
import Foundation
import ClearingProtocol

public struct QRScanFilter {
    public enum Outcome: Equatable {
        /// Код программы нужного вида: сканирование можно заканчивать.
        case accepted(QRContent.Scanned, text: String)
        /// Код виден, но не подходит; причина для подсказки на экране.
        case rejected(String)
        /// Кодов в кадре нет или этот отказ уже показан.
        case ignored
    }

    public let expected: Set<QRKind>
    private var lastRejected: String?

    public init(expected: Set<QRKind> = [.payee, .transaction]) {
        precondition(!expected.isEmpty, "нужен хотя бы один вид кода")
        self.expected = expected
    }

    /// Начать заново (новое сканирование): прежние отказы снова показываются.
    public mutating func reset() { lastRejected = nil }

    /// Тексты всех QR-кодов одного кадра в порядке распознавания.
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
                if firstRejection == nil { firstRejection = (text, "Это не код программы взаиморасчетов") }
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
