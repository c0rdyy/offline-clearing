import SwiftUI
import ClearingProtocol
import ClientCrypto
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Ключи этого устройства.
enum AppKeys {
    /// Можно ли хранить ключ без Secure Enclave. Разрешено только в отладочной сборке.
    static var allowSoftwareKey: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    static let manager = DeviceKeyManager(store: KeychainStore(), allowSoftwareKey: allowSoftwareKey)
    /// Ключ синхронизации. Подписывает только запросы синхронизации и не требует Face ID.
    static let syncManager = manager.syncKeys()

    /// Подписывает пробный платеж ключом устройства.
    ///
    /// Сертификат выпускает временный программный узел. Возвращает строку, которую принимает
    /// проверочная программа `client/tools/verify_payment.py`.
    static func signTestPayment(with key: DeviceKey) throws -> String {
        let node = SoftwareSigner()
        let now = Int64(Date().timeIntervalSince1970)
        var cert = Certificate(serial: 1, participantId: UUID(), publicKey: key.publicKey, spendCap: 100_000,
                               validFrom: now - 60, validUntil: now + 7 * 86_400)
        cert.signature = ProtocolCrypto.normalizeLowS(try node.sign(try cert.body()))
        let tx = try createPayment(signer: key, certificate: cert, lastTransaction: nil, payeeId: UUID(),
                                   amount: 15_000, now: now)
        let qr = try TransactionCode(transaction: tx, certificate: cert).toQR()
        return "node=\(node.publicKey.hex) qr=\(qr)"
    }

    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// Раздел «Служебного» для проверки ключа устройства и его подписи.
struct DeviceKeySection: View {
    /// Ключ зарегистрированного участника нельзя удалить отдельно от регистрации.
    var registered = false
    @State private var key: DeviceKey?
    @State private var status = ""
    @State private var output = ""
    @State private var busy = false

    var body: some View {
        Section("Ключ устройства") {
            LabeledContent("Secure Enclave", value: DeviceKeyManager.secureEnclaveAvailable ? "есть" : "нет")
            LabeledContent("Ключ", value: key?.kind.title ?? "не создан")
            if let key {
                Text(key.publicKey.hex)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            if !status.isEmpty {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }

            if key == nil {
                Button("Создать ключ") {
                    run { _ = try AppKeys.manager.create(); return ("Ключ создан", nil) }
                }
                .disabled(busy || AppKeys.manager.kindToCreate == nil)
            } else {
                Button("Подписать тестовый платеж") {
                    guard let key else { return }
                    run {
                        let started = Date()
                        let line = try AppKeys.signTestPayment(with: key)
                        let ms = Int(Date().timeIntervalSince(started) * 1000)
                        return ("Подписано за \(ms) мс вместе с подтверждением", line)
                    }
                }
                .disabled(busy)
                if !registered {
                    Button("Удалить ключ", role: .destructive) {
                        run { try AppKeys.manager.delete(); return ("Ключ удален", "") }
                    }
                    .disabled(busy)
                }
            }

            if !output.isEmpty {
                Text(output)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(4)
                Button("Копировать для verify_payment.py") { AppKeys.copy(output) }
            }
        }
        .onAppear { reload() }
        .onChange(of: registered) { reload() }
    }

    private func reload() {
        do {
            key = try AppKeys.manager.load()
        } catch {
            key = nil
            status = "\(error)"
        }
    }

    /// Выполняет действие с ключом не на главном потоке: подпись ждет Face ID или Touch ID.
    ///
    /// `action` возвращает текст состояния и новый вывод. Если вывод равен `nil`, на экране
    /// остается прежний.
    private func run(_ action: @escaping () throws -> (String, String?)) {
        busy = true
        Task.detached {
            let result: (String, String?)
            do {
                result = try action()
            } catch {
                result = ("Ошибка: \(error)", nil)
            }
            let (message, newOutput) = result
            await MainActor.run {
                reload()
                status = message
                if let newOutput { output = newOutput }
                busy = false
            }
        }
    }
}
