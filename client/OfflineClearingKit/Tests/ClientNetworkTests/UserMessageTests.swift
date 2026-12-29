import Foundation
import XCTest
@testable import ClearingProtocol
@testable import ClientCrypto
@testable import ClientJournal
@testable import ClientNetwork

final class UserMessageTests: XCTestCase {
    private struct UnknownError: Error {}

    /// Ошибки всех видов, которые может увидеть пользователь.
    private var errors: [Error] {
        let codes = ["invalid_code", "code_expired", "key_in_use", "sync_key_in_use", "participant_not_found",
                     "not_registered", "suspended", "journal_chain", "journal_mismatch", "invalid_batch",
                     "bad_signature", "bad_sync_signature", "challenge_expired", "http_404", "http_502"]
        let node: [Error] = codes.map {
            NodeClientError.node(status: $0 == "http_502" ? 502 : 409, code: $0,
                                 message: "Узел не принял сертификат: клиринг")
        }
        let transport: [Error] = [NSURLErrorServerCertificateUntrusted, NSURLErrorTimedOut,
                                  NSURLErrorCannotConnectToHost].map {
            NodeClientError.transport(NodeClient.describe(NSError(domain: NSURLErrorDomain, code: $0)))
        }
        return node + transport + [
            NodeClientError.invalidResponse("сертификат не подписан ключом узла"),
            NodeClientError.syncGap(expectedFrom: 3, message: "Узел ожидает записи с 3"),
            SyncError.receipt("подпись не принадлежит узлу"), SyncError.journalAhead,
            JournalError.duplicateTransaction, JournalError.missingCertificate,
            JournalError.chainBroken(index: 1, message: "entry_hash"),
            KeychainError(status: -25308, operation: "Чтение из Keychain"),
            DeviceKeyError.secureEnclaveUnavailable, DeviceKeyError.alreadyExists, DeviceKeyError.corrupted,
            DeviceKeyError.invalidSignature, RegistrationError.invalidName, RegistrationError.unsupportedProtocol(2),
            TopUpError.invalidAmount, SyncKeyError.notRegistered, UnknownError(),
        ]
    }

    func testNoProtocolTerms() {
        for error in errors {
            let text = userMessage(for: error).lowercased()
            XCTAssertFalse(text.isEmpty)
            for term in ["клиринг", "сертификат", "узел", "узла", "узлу", "узлом", "квитанц", "транзакц", "хеш",
                         "entry_hash", "keychain", "unknownerror"] {
                XCTAssertFalse(text.contains(term), "\(error): \(text)")
            }
        }
    }

    func testTextByErrorCode() {
        func text(_ status: Int, _ code: String) -> String {
            userMessage(for: NodeClientError.node(status: status, code: code, message: "Сообщение узла"))
        }
        // Сумму доступных средств знает только узел.
        XCTAssertEqual(text(409, "insufficient_funds"), "Сообщение узла")
        XCTAssertEqual(text(502, "http_502"), "Сервер временно не работает. Попробуйте позже")
        XCTAssertEqual(text(401, "challenge_expired"), "Сервер не принял запрос. Попробуйте ещё раз")
        XCTAssertEqual(text(409, "journal_mismatch"),
                       "Платежи на устройстве и на сервере не совпадают. Обратитесь к оператору")
    }
}
