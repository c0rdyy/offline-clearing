import Foundation
import os
import ClientNetwork

/// Ошибки приложения: текст для пользователя и техническая причина для «Служебного».
enum AppErrors {
    /// Техническое описание последней ошибки.
    private(set) static var last: (text: String, at: Int64)?

    private static let log = Logger(subsystem: "ru.diplom.OfflineClearing", category: "errors")

    /// Возвращает текст для пользователя и запоминает техническую причину.
    static func text(_ error: Error) -> String {
        record(error)
        return userMessage(for: error)
    }

    static func record(_ error: Error) {
        last = (String(describing: error), AppJournal.now)
        log.error("\(String(describing: error), privacy: .public)")
    }
}
