// Политика автосинхронизации (docs/10, п. 3.2; этап E7).
//
// AutoSync решает, запускать ли синхронизацию по очередному поводу, и ведет
// состояние для строки на главном экране. Сам он не знает ни про SwiftUI, ни про
// сеть, ни про таймеры: синхронизацию, проверку журнала, часы, случайный разброс и
// отложенный повтор передает приложение. Поэтому каждое правило проверяется
// тестами с поддельными часами и транспортом (AutoSyncTests).
//
// Правила:
// - одновременно идет не больше одной синхронизации; повод, пришедший во время
//   синхронизации, запоминается и обрабатывается сразу после нее (один раз, сколько
//   бы поводов ни пришло);
// - если последняя успешная синхронизация была меньше минуты назад и в журнале нет
//   новых записей, повод пропускается;
// - после сетевой ошибки следующая попытка через 30 с, 1, 2, 5, 15, 30 минут
//   (дальше каждые 30 минут) со случайным разбросом ±20 %; до этого времени поводы
//   «новая запись», «фон» и «после клиринга» пропускаются; появление сети, запуск и
//   выход на передний план сбрасывают задержку;
// - ошибки, которые требуют человека (журнал не совпадает с узлом, неверная
//   квитанция, участник приостановлен и т. п.), показываются один раз уведомлением;
//   пока такая ошибка не устранена, автоматические поводы, кроме запуска и выхода на
//   передний план, пропускаются;
// - ручная синхронизация (В7) идет всегда, без пропусков и задержек.
import Foundation

/// Повод для синхронизации (docs/10, п. 3.1).
public enum SyncTrigger: Int, Comparable, Sendable, CaseIterable {
    /// Повторная попытка после сетевой ошибки, назначенная самим AutoSync.
    case retry
    /// Периодическая фоновая задача.
    case background
    /// Время следующего клиринга по расписанию прошло.
    case afterClearing
    /// В журнале появилась запись (закрыт экран оплаты или приема).
    case newEntry
    /// Появилась сеть.
    case network
    /// Запуск приложения.
    case launch
    /// Возврат на передний план.
    case foreground
    /// Пользователь попросил синхронизацию сам.
    case manual

    public static func < (lhs: SyncTrigger, rhs: SyncTrigger) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Повод сбрасывает задержку после сетевых ошибок.
    var resetsBackoff: Bool { self == .network || self == .launch || self == .foreground || self == .manual }
    /// Повод проверяет ошибку, которая требует человека, еще раз.
    var retriesAttention: Bool { self == .launch || self == .foreground || self == .manual }
}

/// Что произошло с поводом.
public enum AutoSyncResult: Equatable, Sendable {
    case synced(SyncOutcome)
    /// Сетевая ошибка: следующая попытка через retryIn секунд.
    case networkError(message: String, retryIn: TimeInterval)
    /// Ошибка, которая требует человека.
    case attention(message: String)
    /// Синхронизация уже идет: повод обработается после нее.
    case queued
    case skipped(AutoSyncSkip)
}

public enum AutoSyncSkip: Equatable, Sendable {
    /// Синхронизировались меньше минуты назад, новых записей нет.
    case recentlySynced
    /// Ждем назначенной попытки после сетевой ошибки.
    case backoff
    /// Есть ошибка, которая требует человека.
    case attention
}

/// Как AutoSync понимает ошибку синхронизации.
public enum AutoSyncErrorKind: Equatable, Sendable {
    /// Нет связи с узлом или узел временно не отвечает: повторить позже, пользователю не показывать.
    case network
    /// Повторы не помогут: нужен человек (баннер и одно уведомление).
    case attention
}

@MainActor
public final class AutoSync {
    public struct Config: Sendable {
        /// Поводы чаще этого интервала после успешной синхронизации пропускаются, если нет новых записей.
        public var minInterval: TimeInterval = 60
        /// Задержки после 1-й, 2-й, … сетевой ошибки подряд; дальше — последняя.
        public var backoff: [TimeInterval] = [30, 60, 120, 300, 900, 1_800]
        /// Случайный разброс задержки: ±20 %.
        public var jitter: Double = 0.2

        public init() {}
    }

    public struct State: Equatable, Sendable {
        /// Идет синхронизация.
        public var running = false
        /// Последняя успешная синхронизация (секунды Unix).
        public var lastSuccessAt: TimeInterval?
        /// Последняя попытка закончилась сетевой ошибкой.
        public var offline = false
        /// Сетевых ошибок подряд.
        public var failures = 0
        /// Когда назначена следующая попытка после сетевой ошибки.
        public var nextRetryAt: TimeInterval?
        /// Ошибка, которая требует человека (текст для баннера).
        public var attention: String?

        public init() {}
    }

    public private(set) var state: State {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    /// Изменилось состояние (строка на главном экране, баннер).
    public var onStateChange: (@MainActor (State) -> Void)?
    /// Новая ошибка, которая требует человека: показать уведомление. Одна и та же ошибка
    /// подряд не уведомляет повторно.
    public var onAttention: (@MainActor (String) -> Void)?

    private let config: Config
    private let sync: @MainActor () async throws -> SyncOutcome
    private let hasUnsyncedEntries: @MainActor () -> Bool
    private let now: () -> TimeInterval
    private let random: () -> Double
    private let scheduleRetry: @MainActor (TimeInterval) -> Void
    /// Самый сильный повод, пришедший во время синхронизации.
    private var pending: SyncTrigger?
    /// Последняя ошибка, о которой уже уведомили.
    private var notifiedAttention: String?

    /// - Parameters:
    ///   - sync: одна синхронизация (в приложении — Synchronizer.run ключом синхронизации).
    ///   - hasUnsyncedEntries: есть ли в журнале записи, которых нет на узле.
    ///   - now: часы, секунды Unix.
    ///   - random: случайное число от 0 до 1 для разброса задержки.
    ///   - scheduleRetry: назначить повод .retry через столько секунд.
    public init(config: Config = Config(), lastSuccessAt: TimeInterval? = nil,
                sync: @escaping @MainActor () async throws -> SyncOutcome,
                hasUnsyncedEntries: @escaping @MainActor () -> Bool,
                now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
                random: @escaping () -> Double = { Double.random(in: 0..<1) },
                scheduleRetry: @escaping @MainActor (TimeInterval) -> Void) {
        self.config = config
        self.sync = sync
        self.hasUnsyncedEntries = hasUnsyncedEntries
        self.now = now
        self.random = random
        self.scheduleRetry = scheduleRetry
        var initial = State()
        initial.lastSuccessAt = lastSuccessAt
        self.state = initial
    }

    /// Обработать повод. Если синхронизация уже идет, повод запоминается и
    /// обрабатывается после нее, а вызов сразу возвращает .queued.
    @discardableResult
    public func trigger(_ trigger: SyncTrigger) async -> AutoSyncResult {
        if state.running {
            pending = max(pending ?? trigger, trigger)
            return .queued
        }
        let result = await handle(trigger)
        // Поводы, пришедшие во время синхронизации: обработать один раз самый сильный.
        while let next = pending {
            pending = nil
            _ = await handle(next)
        }
        return result
    }

    private func handle(_ trigger: SyncTrigger) async -> AutoSyncResult {
        let time = now()
        if trigger.resetsBackoff {
            state.failures = 0
            state.nextRetryAt = nil
        }
        if trigger != .manual {
            if state.attention != nil, !trigger.retriesAttention {
                return .skipped(.attention)
            }
            if let retryAt = state.nextRetryAt, time < retryAt {
                return .skipped(.backoff)
            }
            if let last = state.lastSuccessAt, time - last < config.minInterval, !hasUnsyncedEntries() {
                return .skipped(.recentlySynced)
            }
        }

        state.running = true
        defer { state.running = false }
        do {
            let outcome = try await sync()
            succeeded(outcome)
            return .synced(outcome)
        } catch {
            switch Self.classify(error) {
            case .network:
                let delay = networkFailed()
                return .networkError(message: "\(error)", retryIn: delay)
            case .attention:
                let message = "\(error)"
                needsAttention(message)
                return .attention(message: message)
            }
        }
    }

    private func succeeded(_ outcome: SyncOutcome) {
        var next = state
        next.lastSuccessAt = now()
        next.offline = false
        next.failures = 0
        next.nextRetryAt = nil
        next.attention = nil
        state = next
        if let message = outcome.suspendedMessage {
            // Синхронизация прошла, но узел не выдал сертификат: нужен оператор.
            needsAttention(message)
        } else {
            notifiedAttention = nil
        }
    }

    /// Назначить следующую попытку; возвращает задержку в секундах.
    private func networkFailed() -> TimeInterval {
        var next = state
        next.offline = true
        next.failures += 1
        let base = config.backoff[min(next.failures, config.backoff.count) - 1]
        let delay = base * (1 + config.jitter * (2 * random() - 1))
        next.nextRetryAt = now() + delay
        state = next
        scheduleRetry(delay)
        return delay
    }

    private func needsAttention(_ message: String) {
        state.attention = message
        if notifiedAttention != message {
            notifiedAttention = message
            onAttention?(message)
        }
    }

    /// Сетевая это ошибка (повторить позже) или такая, что нужен человек.
    public nonisolated static func classify(_ error: Error) -> AutoSyncErrorKind {
        switch error {
        case NodeClientError.transport:
            return .network
        case let NodeClientError.node(status, _, _) where status == 429 || status >= 500:
            // Лимит запросов Nginx, узел перезапускается или база недоступна.
            return .network
        default:
            // Отказ узла по существу (journal_mismatch, ключ синхронизации не привязан,
            // участник не найден), ответ не прошел проверку, неверная квитанция,
            // ошибка журнала на устройстве: повтор того же запроса не поможет.
            return .attention
        }
    }
}

// MARK: - Строка состояния на главном экране

extension AutoSync.State {
    /// Строка состояния синхронизации (docs/10, п. 3.2): «Синхронизировано 2 мин назад»,
    /// «Нет связи с узлом, последняя синхронизация вчера в 18:40». Сетевые ошибки
    /// видны только так, без сообщений об ошибке.
    public func statusText(now: Date = Date(), calendar: Calendar = .current) -> String {
        if running { return "Синхронизация…" }
        let when = lastSuccessAt.map {
            Self.describe(Date(timeIntervalSince1970: $0), now: now, calendar: calendar)
        }
        if offline {
            return when.map { "Нет связи с узлом, последняя синхронизация \($0)" }
                ?? "Нет связи с узлом, синхронизаций еще не было"
        }
        return when.map { "Синхронизировано \($0)" } ?? "Синхронизаций еще не было"
    }

    private static let months = ["января", "февраля", "марта", "апреля", "мая", "июня", "июля",
                                 "августа", "сентября", "октября", "ноября", "декабря"]

    /// «только что», «5 мин назад», «сегодня в 9:05», «вчера в 18:40», «14 декабря в 18:40».
    static func describe(_ date: Date, now: Date, calendar: Calendar) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "только что" }
        if seconds < 3_600 { return "\(Int(seconds / 60)) мин назад" }
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let time = String(format: "%d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        if calendar.isDate(date, inSameDayAs: now) { return "сегодня в \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "вчера в \(time)"
        }
        var day = "\(parts.day ?? 1) \(months[max(0, min(11, (parts.month ?? 1) - 1))])"
        if parts.year != calendar.component(.year, from: now), let year = parts.year {
            day += " \(year)"
        }
        return "\(day) в \(time)"
    }
}
