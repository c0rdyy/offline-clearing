import Foundation

/// Расчет времени фоновой синхронизации.
///
/// Синхронизация нужна через равные промежутки и вскоре после клиринга по расписанию,
/// чтобы получить отчет о нем. Выбирается то, что наступит раньше. Точный момент запуска
/// все равно определяет система.
public enum BackgroundSyncPlan {
    /// Промежуток между фоновыми синхронизациями.
    public static let interval: TimeInterval = 30 * 60
    /// Сколько ждать после начала клиринга, чтобы узел успел его завершить.
    public static let afterClearingDelay: TimeInterval = 120

    /// Следующая фоновая синхронизация.
    public struct Next: Equatable, Sendable {
        /// Самое раннее время запуска.
        public let date: Date
        public let trigger: SyncTrigger

        public init(date: Date, trigger: SyncTrigger) {
            self.date = date
            self.trigger = trigger
        }
    }

    /// Определяет время и повод следующей фоновой синхронизации.
    ///
    /// - Parameters:
    ///   - now: текущее время.
    ///   - nextClearingAt: время следующего клиринга из ответа узла или `nil`.
    ///   - lastSuccessAt: время последней успешной синхронизации.
    ///   - interval: промежуток между синхронизациями.
    public static func next(now: Date, nextClearingAt: Int64?, lastSuccessAt: Date?,
                            interval: TimeInterval = interval) -> Next {
        let periodic = Next(date: now.addingTimeInterval(interval), trigger: .background)
        guard let clearingAt = nextClearingAt else { return periodic }
        let collect = Date(timeIntervalSince1970: TimeInterval(clearingAt) + afterClearingDelay)
        if collect > now {
            return collect < periodic.date ? Next(date: collect, trigger: .afterClearing) : periodic
        }
        // Отчет уже готов. Если после клиринга синхронизация была, а нового времени узел
        // не сообщил, расписание выключено и остается обычный промежуток.
        if let last = lastSuccessAt, last >= collect { return periodic }
        return Next(date: now, trigger: .afterClearing)
    }

    /// Определяет повод для синхронизации, которая началась сейчас.
    public static func trigger(now: Date, nextClearingAt: Int64?, lastSuccessAt: Date?) -> SyncTrigger {
        let planned = next(now: now, nextClearingAt: nextClearingAt, lastSuccessAt: lastSuccessAt)
        return planned.date <= now ? planned.trigger : .background
    }

    /// Через сколько секунд можно забрать отчет о ближайшем клиринге.
    ///
    /// Возвращает `nil`, если расписания нет или это время уже прошло.
    public static func delayUntilClearing(now: Date, nextClearingAt: Int64?) -> TimeInterval? {
        guard let clearingAt = nextClearingAt else { return nil }
        let delay = TimeInterval(clearingAt) + afterClearingDelay - now.timeIntervalSince1970
        return delay > 0 ? delay : nil
    }

    /// Время следующего клиринга для пользователя, например «завтра в 9:30».
    ///
    /// Возвращает `nil`, если клиринг по расписанию выключен.
    public static func clearingText(_ nextClearingAt: Int64?, now: Date = Date(),
                                    calendar: Calendar = .current) -> String? {
        guard let clearingAt = nextClearingAt else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(clearingAt))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let time = String(format: "%d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        if calendar.isDate(date, inSameDayAs: now) { return "сегодня в \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) {
            return "завтра в \(time)"
        }
        let months = AutoSync.State.months
        var day = "\(parts.day ?? 1) \(months[max(0, min(11, (parts.month ?? 1) - 1))])"
        if parts.year != calendar.component(.year, from: now), let year = parts.year {
            day += " \(year)"
        }
        return "\(day) в \(time)"
    }
}
