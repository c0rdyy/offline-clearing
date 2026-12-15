// Тексты уведомлений (docs/10, п. 5.2, В6; этап E10). Без UIKit и AppKit: показывает их
// приложение, системным уведомлением или баннером внутри приложения.
//
// Уведомление об исполнении строится по записям журнала, которые синхронизация только что
// перевела в «исполнена» (по cleared_tx_hashes отчета), а не по нетто-позиции: отчет содержит
// позицию только последнего сеанса, а записи — все платежи, исполненные с прошлой синхронизации.
import Foundation
import ClearingProtocol

public struct Notice: Equatable, Sendable {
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

    /// Идентификатор системного уведомления: служебное уведомление того же вида заменяет
    /// прежнее, уведомления об исполнении копятся.
    public var identifier: String {
        kind == .cleared ? "cleared-\(UUID().uuidString)" : kind.rawValue
    }
}

/// Уведомление, которое система должна показать в заданное время (секунды Unix).
public struct ScheduledNotice: Equatable, Sendable {
    public var notice: Notice
    public var fireAt: Int64
}

public enum Notices {
    /// Сколько секунд до конца срока сертификата предупреждать.
    public static let certificateWarning: Int64 = 86_400

    /// Один платеж — отдельное уведомление, несколько — сводка (В6); nil — исполненных нет.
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

    /// Узел синхронизировал журнал, но не выдал сертификат (В6).
    public static func suspended(message: String?) -> Notice {
        Notice(kind: .suspended, title: "Участник приостановлен",
               body: message ?? "Новый сертификат не выдан. Обратитесь к оператору узла")
    }

    /// Ошибка синхронизации, которая требует человека: журнал не совпадает с узлом,
    /// неверная квитанция (docs/10, п. 3.2).
    public static func attention(message: String) -> Notice {
        Notice(kind: .attention, title: "Синхронизация остановлена", body: message)
    }

    /// Предупреждение о конце срока сертификата за сутки (В6). Система показывает его в
    /// fireAt, даже если приложение не запущено; каждая синхронизация выдает новый
    /// сертификат и переназначает предупреждение. Для сертификата короче 4 суток
    /// предупреждение приходит за четверть срока: иначе сертификат на 1 день вызывал бы
    /// уведомление сразу после каждой синхронизации. nil — сертификат уже истек (это видно
    /// на главном экране) или предупреждение для этого срока уже назначено (scheduledFor).
    public static func certificateExpiring(validFrom: Int64, validUntil: Int64, now: Int64,
                                           scheduledFor: Int64?) -> ScheduledNotice? {
        guard validUntil > now, scheduledFor != validUntil else { return nil }
        let lead = min(certificateWarning, max(validUntil - validFrom, 0) / 4)
        let notice = Notice(kind: .certificateExpiring, title: "Сертификат истекает в течение суток",
                            body: "Подключитесь к сети: при синхронизации приложение получит новый "
                                + "сертификат. Без него оплата станет недоступна")
        return ScheduledNotice(notice: notice, fireAt: max(validUntil - lead, now))
    }

    /// «платеж», «платежа», «платежей».
    static func paymentWord(_ count: Int) -> String {
        let lastTwo = count % 100, last = count % 10
        if (11...14).contains(lastTwo) { return "платежей" }
        if last == 1 { return "платеж" }
        if (2...4).contains(last) { return "платежа" }
        return "платежей"
    }
}
