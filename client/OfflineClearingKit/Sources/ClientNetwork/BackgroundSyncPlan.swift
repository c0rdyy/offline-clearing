// Когда просить систему о фоновой синхронизации (docs/10, пп. 3.1, 3.3, 4.5; этап E9).
//
// Фоновую задачу iOS (`BGAppRefreshTask`) можно попросить запустить «не раньше» заданного
// времени, а когда она запустится на самом деле, решает iOS. Приложение просит одно из двух:
// через 30 минут (периодически) или через 2 минуты после ближайшего клиринга по расписанию,
// чтобы забрать отчет о нем, — что раньше. Если время забрать отчет уже прошло, а синхронизации
// после него не было, — как можно скорее. На macOS то же время задает таймер, пока приложение
// запущено, а периодическую синхронизацию — `NSBackgroundActivityScheduler`.
import Foundation

public enum BackgroundSyncPlan {
    /// Периодическая синхронизация в фоне (на macOS — интервал планировщика).
    public static let interval: TimeInterval = 30 * 60
    /// Сколько ждать после клиринга, чтобы узел успел его провести.
    public static let afterClearingDelay: TimeInterval = 120

    public struct Next: Equatable, Sendable {
        /// Не раньше этого времени.
        public let date: Date
        public let trigger: SyncTrigger

        public init(date: Date, trigger: SyncTrigger) {
            self.date = date
            self.trigger = trigger
        }
    }

    /// Когда и по какому поводу запускать следующую фоновую синхронизацию.
    /// - Parameters:
    ///   - nextClearingAt: следующий клиринг из последнего ответа узла (секунды Unix) или nil.
    ///   - lastSuccessAt: время последней успешной синхронизации.
    public static func next(now: Date, nextClearingAt: Int64?, lastSuccessAt: Date?,
                            interval: TimeInterval = interval) -> Next {
        let periodic = Next(date: now.addingTimeInterval(interval), trigger: .background)
        guard let clearingAt = nextClearingAt else { return periodic }
        let collect = Date(timeIntervalSince1970: TimeInterval(clearingAt) + afterClearingDelay)
        if collect > now {
            return collect < periodic.date ? Next(date: collect, trigger: .afterClearing) : periodic
        }
        // Отчет уже можно забрать. Если синхронизация после этого была, а узел не сообщил
        // нового времени (расписание выключили), остается периодическая.
        if let last = lastSuccessAt, last >= collect { return periodic }
        return Next(date: now, trigger: .afterClearing)
    }

    /// Повод для фонового запуска, который начался сейчас.
    public static func trigger(now: Date, nextClearingAt: Int64?, lastSuccessAt: Date?) -> SyncTrigger {
        let planned = next(now: now, nextClearingAt: nextClearingAt, lastSuccessAt: lastSuccessAt)
        return planned.date <= now ? planned.trigger : .background
    }

    /// Через сколько секунд забрать отчет о ближайшем клиринге, пока приложение запущено;
    /// nil — расписания нет или время уже прошло.
    public static func delayUntilClearing(now: Date, nextClearingAt: Int64?) -> TimeInterval? {
        guard let clearingAt = nextClearingAt else { return nil }
        let delay = TimeInterval(clearingAt) + afterClearingDelay - now.timeIntervalSince1970
        return delay > 0 ? delay : nil
    }

    /// Время клиринга для профиля (docs/10, п. 4.5): «сегодня в 15:00», «завтра в 9:30»,
    /// «18 декабря в 15:00»; nil — клиринг по расписанию выключен.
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
