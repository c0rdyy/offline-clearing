// Правила автоматической синхронизации.
//
// - Одновременно идет не больше одной синхронизации. Поводы, которые пришли во время нее,
//   обрабатываются сразу после, один раз.
// - Если синхронизация была меньше минуты назад и новых записей нет, повод пропускается.
// - После сетевой ошибки пауза перед следующей попыткой растет. Появление сети, запуск
//   приложения и возврат в него сбрасывают эту паузу.
// - Об ошибке, которую не исправит повтор, пользователь узнает один раз. Пока она
//   не устранена, новые попытки идут только при запуске приложения и возврате в него.
// - Синхронизация по просьбе пользователя выполняется всегда.
import Foundation

/// Повод для синхронизации. Значения упорядочены от слабого к сильному.
public enum SyncTrigger: Int, Comparable, Sendable, CaseIterable {
    /// Повтор после сетевой ошибки.
    case retry
    /// Периодический запуск в фоне.
    case background
    /// Прошло время клиринга по расписанию.
    case afterClearing
    /// В журнале появилась запись.
    case newEntry
    /// Появилась сеть.
    case network
    /// Приложение запущено.
    case launch
    /// Приложение вернулось на передний план.
    case foreground
    /// Синхронизацию запросил пользователь.
    case manual

    public static func < (lhs: SyncTrigger, rhs: SyncTrigger) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Сбрасывает ли повод паузу после сетевых ошибок.
    var resetsBackoff: Bool { self == .network || self == .launch || self == .foreground || self == .manual }
    /// Стоит ли по этому поводу повторить попытку после ошибки, требующей внимания.
    var retriesAttention: Bool { self == .launch || self == .foreground || self == .manual }
}

/// Результат обработки повода.
public enum AutoSyncResult: Equatable, Sendable {
    case synced(SyncOutcome)
    /// Сетевая ошибка. Следующая попытка через `retryIn` секунд.
    case networkError(message: String, retryIn: TimeInterval)
    /// Ошибка, которую повтор не исправит.
    case attention(message: String)
    /// Синхронизация уже идет, повод будет обработан после нее.
    case queued
    case skipped(AutoSyncSkip)
}

/// Почему повод пропущен.
public enum AutoSyncSkip: Equatable, Sendable {
    /// Синхронизация была недавно, новых записей нет.
    case recentlySynced
    /// Не закончилась пауза после сетевой ошибки.
    case backoff
    /// Есть неустраненная ошибка, требующая внимания.
    case attention
}

/// Вид ошибки синхронизации.
public enum AutoSyncErrorKind: Equatable, Sendable {
    /// Нет связи с узлом. Попытка повторится позже, пользователю об этом не сообщается.
    case network
    /// Повтор не поможет, нужно участие человека.
    case attention
}

/// Решает, когда синхронизироваться, и хранит состояние синхронизации.
///
/// Класс не зависит от сети, таймеров и интерфейса: все это передает приложение.
/// Поэтому правила можно проверять тестами с поддельными часами.
@MainActor
public final class AutoSync {
    /// Интервалы и паузы.
    public struct Config: Sendable {
        /// Наименьший промежуток между синхронизациями, если новых записей нет.
        public var minInterval: TimeInterval = 60
        /// Паузы после первой, второй и следующих сетевых ошибок подряд. Последняя повторяется.
        public var backoff: [TimeInterval] = [30, 60, 120, 300, 900, 1_800]
        /// Доля случайного отклонения паузы, чтобы устройства не обращались к узлу одновременно.
        public var jitter: Double = 0.2

        public init() {}
    }

    /// Состояние синхронизации.
    public struct State: Equatable, Sendable {
        /// Идет ли синхронизация.
        public var running = false
        /// Время последней успешной синхронизации.
        public var lastSuccessAt: TimeInterval?
        /// Закончилась ли последняя попытка сетевой ошибкой.
        public var offline = false
        /// Число сетевых ошибок подряд.
        public var failures = 0
        /// Время следующей попытки после сетевой ошибки.
        public var nextRetryAt: TimeInterval?
        /// Текст ошибки, требующей внимания.
        public var attention: String?

        public init() {}
    }

    public private(set) var state: State {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    /// Вызывается при изменении состояния.
    public var onStateChange: (@MainActor (State) -> Void)?
    /// Вызывается при новой ошибке, требующей внимания. О той же ошибке повторно не сообщает.
    public var onAttention: (@MainActor (String) -> Void)?

    private let config: Config
    private let sync: @MainActor () async throws -> SyncOutcome
    private let hasUnsyncedEntries: @MainActor () -> Bool
    private let now: () -> TimeInterval
    private let random: () -> Double
    private let scheduleRetry: @MainActor (TimeInterval) -> Void
    /// Самый сильный повод из пришедших во время синхронизации.
    private var pending: SyncTrigger?
    /// Последняя ошибка, о которой уже сообщили.
    private var notifiedAttention: String?

    /// - Parameters:
    ///   - config: интервалы и паузы.
    ///   - lastSuccessAt: время последней успешной синхронизации в прошлых запусках.
    ///   - sync: выполняет одну синхронизацию.
    ///   - hasUnsyncedEntries: сообщает, есть ли записи, которых нет на узле.
    ///   - now: текущее время в секундах Unix.
    ///   - random: случайное число от 0 до 1 для отклонения паузы.
    ///   - scheduleRetry: назначает повод `.retry` через заданное число секунд.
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

    /// Обрабатывает повод для синхронизации.
    ///
    /// Если синхронизация уже идет, запоминает повод и сразу возвращает `.queued`.
    @discardableResult
    public func trigger(_ trigger: SyncTrigger) async -> AutoSyncResult {
        if state.running {
            pending = max(pending ?? trigger, trigger)
            return .queued
        }
        let result = await handle(trigger)
        // Из поводов, пришедших за это время, достаточно обработать самый сильный.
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
                return .networkError(message: userMessage(for: error), retryIn: delay)
            case .attention:
                let message = userMessage(for: error)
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
            // Журнал принят, но сертификат не выдан: участник приостановлен оператором.
            needsAttention(message)
        } else {
            notifiedAttention = nil
        }
    }

    /// Назначает следующую попытку и возвращает паузу в секундах.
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

    /// Определяет, поможет ли повтор исправить ошибку.
    public nonisolated static func classify(_ error: Error) -> AutoSyncErrorKind {
        switch error {
        case NodeClientError.transport:
            return .network
        case let NodeClientError.node(status, _, _) where status == 429 || status >= 500:
            // Узел перегружен, перезапускается или не может подключиться к базе.
            return .network
        default:
            // Узел отклонил запрос, ответ не прошел проверку или поврежден журнал.
            // Такой же запрос снова закончится ошибкой.
            return .attention
        }
    }
}

// MARK: - Строка состояния

extension AutoSync.State {
    /// Строка состояния для главного экрана, например «Синхронизировано 2 мин назад».
    public func statusText(now: Date = Date(), calendar: Calendar = .current) -> String {
        if running { return "Синхронизация…" }
        let when = lastSuccessAt.map {
            Self.describe(Date(timeIntervalSince1970: $0), now: now, calendar: calendar)
        }
        if offline {
            return when.map { "Нет связи с сервером, последняя синхронизация \($0)" }
                ?? "Нет связи с сервером, синхронизаций ещё не было"
        }
        return when.map { "Синхронизировано \($0)" } ?? "Синхронизаций ещё не было"
    }

    static let months = ["января", "февраля", "марта", "апреля", "мая", "июня", "июля",
                                 "августа", "сентября", "октября", "ноября", "декабря"]

    /// Описывает прошедшее время: «5 мин назад», «вчера в 18:40», «14 декабря в 18:40».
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
