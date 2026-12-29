// Тексты уведомлений. Показывает их приложение.
import Foundation
import ClearingProtocol

/// Уведомление для пользователя.
public struct Notice: Equatable, Sendable {
    /// Вид уведомления.
    public enum Kind: String, Sendable {
        case cleared
        case suspended
        case attention
        case certificateExpiring
    }

    public var kind: Kind
    public var title: String
    public var body: String

    public init(kind: Kind, title: String, body: String) {
        self.kind = kind
        self.title = title
        self.body = body
    }

    /// Идентификатор системного уведомления.
    ///
    /// Уведомления об исполнении накапливаются, остальные заменяют предыдущее того же вида.
    public var identifier: String {
        kind == .cleared ? "cleared-\(UUID().uuidString)" : kind.rawValue
    }
}

/// Уведомление, назначенное на определенное время (секунды Unix).
public struct ScheduledNotice: Equatable, Sendable {
    public var notice: Notice
    public var fireAt: Int64
}

/// Составляет уведомления по событиям приложения.
public enum Notices {
    /// За сколько секунд до окончания сертификата предупреждать.
    public static let certificateWarning: Int64 = 86_400

    /// Сообщает об исполнении платежей.
    ///
    /// Об одном платеже рассказывает подробно, о нескольких кратко. Передавать нужно записи,
    /// которые стали исполненными при последней синхронизации: отчет узла описывает только
    /// последний клиринг, а их с прошлого раза могло быть несколько. Если записей нет,
    /// возвращает `nil`.
    public static func cleared(_ records: [JournalRecord]) -> Notice? {
        let payments = records.compactMap { record in record.transaction.map { (record.direction, $0) } }
        guard !payments.isEmpty else { return nil }
        if payments.count == 1, case let (direction, tx)? = payments.first {
            switch direction {
            case .outgoing:
                return Notice(kind: .cleared, title: "Платеж \(Money.format(tx.amount)) исполнен",
                              body: "Получатель \(shortCode(tx.payeeId))")
            case .incoming:
                return Notice(kind: .cleared, title: "Зачислено \(Money.format(tx.amount))",
                              body: "Плательщик \(shortCode(tx.payerId))")
            }
        }
        let received = payments.filter { $0.0 == .incoming }.reduce(Int64(0)) { $0 + $1.1.amount }
        let paid = payments.filter { $0.0 == .outgoing }.reduce(Int64(0)) { $0 + $1.1.amount }
        var parts = ["исполнено \(payments.count) \(paymentWord(payments.count))"]
        if received > 0 { parts.append("зачислено \(Money.format(received))") }
        if paid > 0 { parts.append("списано \(Money.format(paid))") }
        let body = parts.joined(separator: ", ")
        return Notice(kind: .cleared, title: "Клиринг", body: body.prefix(1).uppercased() + body.dropFirst())
    }

    /// Сообщает, что узел принял журнал, но не выдал сертификат.
    public static func suspended(message: String?) -> Notice {
        Notice(kind: .suspended, title: "Участник приостановлен",
               body: message ?? "Новый сертификат не выдан. Обратитесь к оператору узла")
    }

    /// Сообщает об ошибке синхронизации, которую повтор не исправит.
    public static func attention(message: String) -> Notice {
        Notice(kind: .attention, title: "Синхронизация остановлена", body: message)
    }

    /// Предупреждает о скором окончании сертификата.
    ///
    /// Обычно за сутки. Для сертификата короче 4 суток за четверть его срока, иначе
    /// предупреждение появлялось бы сразу после каждой синхронизации. Возвращает `nil`, если
    /// сертификат уже истек или предупреждение для этого срока назначено (`scheduledFor`).
    public static func certificateExpiring(validFrom: Int64, validUntil: Int64, now: Int64,
                                           scheduledFor: Int64?) -> ScheduledNotice? {
        guard validUntil > now, scheduledFor != validUntil else { return nil }
        let lead = min(certificateWarning, max(validUntil - validFrom, 0) / 4)
        let notice = Notice(kind: .certificateExpiring, title: "Сертификат истекает в течение суток",
                            body: "Подключитесь к сети: при синхронизации приложение получит новый "
                                + "сертификат. Без него оплата станет недоступна")
        return ScheduledNotice(notice: notice, fireAt: max(validUntil - lead, now))
    }

    /// Форма слова «платеж» для числа.
    static func paymentWord(_ count: Int) -> String {
        let lastTwo = count % 100, last = count % 10
        if (11...14).contains(lastTwo) { return "платежей" }
        if last == 1 { return "платеж" }
        if (2...4).contains(last) { return "платежа" }
        return "платежей"
    }
}
