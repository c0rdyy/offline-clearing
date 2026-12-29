import Foundation

/// Разбор и вывод денежных сумм. Внутри программы суммы хранятся в копейках.
public enum Money {
    /// Разбирает сумму в рублях, например «150», «150,5» или «1 500.75».
    ///
    /// Возвращает сумму в копейках. Если это не положительная сумма или после запятой больше
    /// двух знаков, возвращает `nil`.
    public static func parseRubles(_ text: String) -> Int64? {
        let cleaned = text.filter { !$0.isWhitespace && $0 != "₽" }.replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let rublesText = parts.first, !rublesText.isEmpty,
              rublesText.allSatisfy(\.isASCIIDigit) else { return nil }
        var kopecksText = parts.count == 2 ? String(parts[1]) : ""
        guard kopecksText.count <= 2, kopecksText.allSatisfy(\.isASCIIDigit) else { return nil }
        while kopecksText.count < 2 { kopecksText += "0" }
        guard let rubles = Int64(rublesText), let kopecks = Int64(kopecksText) else { return nil }
        let (scaled, overflow1) = rubles.multipliedReportingOverflow(by: 100)
        let (total, overflow2) = scaled.addingReportingOverflow(kopecks)
        guard !overflow1, !overflow2, total > 0 else { return nil }
        return total
    }

    /// Форматирует сумму, например «1 234,50 ₽». Нулевые копейки не выводятся.
    public static func format(_ kopecks: Int64) -> String {
        let sign = kopecks < 0 ? "−" : ""
        let value = kopecks.magnitude
        var digits = String(value / 100)
        var groups: [String] = []
        while digits.count > 3 {
            groups.insert(String(digits.suffix(3)), at: 0)
            digits.removeLast(3)
        }
        groups.insert(digits, at: 0)
        let rubles = groups.joined(separator: "\u{202F}")
        let cents = value % 100
        return cents == 0 ? "\(sign)\(rubles) ₽" : "\(sign)\(rubles),\(cents < 10 ? "0" : "")\(cents) ₽"
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
