import Foundation

/// Даты, время и числительные в виде, привычном для русского интерфейса.
enum RuFormat {
    private static let locale = Locale(identifier: "ru_RU")

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateFormat = format
        return formatter
    }

    private static let timeFormatter = formatter("HH:mm")
    private static let dayTimeFormatter = formatter("d MMM, HH:mm")
    private static let dayFormatter = formatter("d MMMM")
    private static let dayYearFormatter = formatter("d MMMM yyyy")
    private static let fullFormatter = formatter("d MMMM yyyy, HH:mm")

    static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

    /// Время, например «09:27».
    static func time(_ seconds: Int64) -> String { timeFormatter.string(from: date(seconds)) }

    /// День и время, например «23 дек., 09:00».
    static func dayTime(_ seconds: Int64) -> String { dayTimeFormatter.string(from: date(seconds)) }

    /// Полная дата и время, например «16 декабря 2026, 09:27».
    static func full(_ seconds: Int64) -> String { fullFormatter.string(from: date(seconds)) }

    /// Время для строки журнала. Если запись не сегодняшняя, добавляется дата.
    static func rowTime(_ seconds: Int64, now: Date = Date()) -> String {
        Calendar.current.isDate(date(seconds), inSameDayAs: now) ? time(seconds) : dayTime(seconds)
    }

    /// Заголовок группы журнала: «Сегодня», «Вчера» или дата. Год указывается, если он не текущий.
    static func dayHeader(_ seconds: Int64, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let day = date(seconds)
        if calendar.isDate(day, inSameDayAs: now) { return "Сегодня" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) { return "Вчера" }
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        return (sameYear ? dayFormatter : dayYearFormatter).string(from: day)
    }

    /// День и время, например «Сегодня, 09:27» или «14 декабря, 18:40».
    static func dayAndTime(_ seconds: Int64, now: Date = Date()) -> String {
        "\(dayHeader(seconds, now: now)), \(time(seconds))"
    }

    /// Число и слово в нужной форме: 1 «запись», 3 «записи», 5 «записей».
    static func plural(_ count: Int, _ one: String, _ few: String, _ many: String) -> String {
        let tens = count % 100, units = count % 10
        if (11...14).contains(tens) { return "\(count) \(many)" }
        switch units {
        case 1: return "\(count) \(one)"
        case 2...4: return "\(count) \(few)"
        default: return "\(count) \(many)"
        }
    }

    static func payments(_ count: Int) -> String { plural(count, "платёж", "платежа", "платежей") }
}
