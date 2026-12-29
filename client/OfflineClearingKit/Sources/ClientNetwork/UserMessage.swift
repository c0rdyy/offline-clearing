// Тексты ошибок для пользователя.
//
// Свойство `description` у ошибок описывает причину терминами протокола и нужно для журнала
// событий и «Служебного». На остальных экранах показывается текст из `userMessage(for:)`.
import Foundation
#if canImport(LocalAuthentication) && canImport(Security)
import LocalAuthentication
import Security
#endif
import ClearingProtocol
import ClientCrypto
import ClientJournal

/// Ошибка, у которой есть текст для пользователя.
public protocol UserFacingError: Error {
    var userMessage: String { get }
}

/// Возвращает текст ошибки без терминов протокола.
public func userMessage(for error: Error) -> String {
    if let error = error as? UserFacingError { return error.userMessage }
    if isCancelledByUser(error) { return "Подтверждение отменено" }
    return "Не удалось выполнить действие. Попробуйте ещё раз"
}

/// Отменено ли подтверждение Face ID или Touch ID пользователем либо системой.
public func isCancelledByUser(_ error: Error) -> Bool {
    #if canImport(LocalAuthentication) && canImport(Security)
    var current: NSError? = error as NSError
    while let ns = current {
        if ns.domain == LAErrorDomain,
           [LAError.userCancel.rawValue, LAError.systemCancel.rawValue, LAError.appCancel.rawValue,
            LAError.userFallback.rawValue].contains(ns.code) {
            return true
        }
        if ns.domain == NSOSStatusErrorDomain, ns.code == Int(errSecUserCanceled) { return true }
        current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    #endif
    return false
}

private let badResponse = "Ответ сервера не прошёл проверку. Обратитесь к оператору"
private let journalMismatch = "Платежи на устройстве и на сервере не совпадают. Обратитесь к оператору"

extension NodeClientError: UserFacingError {
    public var userMessage: String {
        switch self {
        case let .transport(message): return message
        case .invalidResponse: return badResponse
        case .syncGap: return journalMismatch
        case let .node(status, code, message): return Self.text(status: status, code: code, message: message)
        }
    }

    /// Выбирает текст по коду ошибки: сообщения узла написаны терминами протокола.
    private static func text(status: Int, code: String, message: String) -> String {
        switch code {
        case "insufficient_funds", "rate_limited":
            return message
        case "invalid_code":
            return "Код регистрации не подходит или уже использован"
        case "code_expired":
            return "Срок кода регистрации истёк. Возьмите у оператора новый"
        case "key_in_use", "sync_key_in_use":
            return "Это устройство уже зарегистрировано. Обратитесь к оператору"
        case "participant_not_found", "not_registered":
            return "Сервер не знает этого участника. Обратитесь к оператору"
        case "suspended":
            return "Оператор приостановил ваш доступ, пополнить резерв нельзя"
        case "journal_chain", "journal_mismatch", "invalid_batch":
            return journalMismatch
        case "bad_signature", "bad_sync_signature":
            return "Сервер не принял подпись этого устройства. Обратитесь к оператору"
        default:
            return status >= 500
                ? "Сервер временно не работает. Попробуйте позже"
                : "Сервер не принял запрос. Попробуйте ещё раз"
        }
    }
}

extension SyncError: UserFacingError {
    public var userMessage: String {
        switch self {
        case .receipt: return badResponse
        case .journalAhead: return journalMismatch
        }
    }
}

extension JournalError: UserFacingError {
    public var userMessage: String {
        switch self {
        case .duplicateTransaction: return "Этот платёж уже есть в журнале"
        case .missingCertificate: return "Код платежа неполный"
        case .chainBroken: return "Журнал на устройстве повреждён. Обратитесь к оператору"
        }
    }
}

extension KeychainError: UserFacingError {
    public var userMessage: String {
        "Нет доступа к защищённым данным. Разблокируйте устройство и попробуйте ещё раз"
    }
}

extension DeviceKeyError: UserFacingError {
    public var userMessage: String {
        switch self {
        case .secureEnclaveUnavailable: return "На этом устройстве нет защищённого хранилища ключей"
        case .alreadyExists, .corrupted: return "Ключ устройства не читается. Обратитесь к оператору"
        case .invalidSignature: return "Не удалось подписать. Попробуйте ещё раз"
        }
    }
}

extension PaymentError: UserFacingError {
    public var userMessage: String { message }
}

extension Rejected: UserFacingError {
    public var userMessage: String { message }
}

extension RegistrationError: UserFacingError {
    public var userMessage: String { description }
}

extension TopUpError: UserFacingError {
    public var userMessage: String { description }
}

extension SyncKeyError: UserFacingError {
    public var userMessage: String { description }
}

extension SyncResponse.RejectedEntry {
    /// Причина отказа для пользователя.
    public var userMessage: String {
        switch code {
        case "not_own_entry": return "он относится к другой регистрации"
        case "unknown_participant": return "получатель не зарегистрирован"
        case "certificate_expired", "certificate_not_yet_valid":
            return "в это время оплата без сети у плательщика не действовала"
        default: return "данные платежа не прошли проверку"
        }
    }
}
