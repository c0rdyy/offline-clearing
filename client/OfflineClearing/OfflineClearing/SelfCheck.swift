// Короткая самопроверка модуля протокола на устройстве: разбор кода из тестовых
// векторов и платеж программным ключом с проверкой получателя.
// Полная проверка по всем векторам — `swift test` в client/OfflineClearingKit.
import Foundation
import ClearingProtocol

enum SelfCheck {
    struct Result: Identifiable {
        let id = UUID()
        let title: String
        let passed: Bool
        let detail: String
    }

    // Из test-vectors/formats.json и keys.json.
    private static let payeeQR = "ARKd_vpqMk4rkohs6B4uRyHQmtC-0YTQtdC50L3RjyDCq9Cj0YLRgNC-wrs"

    static func run() -> [Result] {
        var results: [Result] = []
        func check(_ title: String, _ body: () throws -> String) {
            do {
                results.append(Result(title: title, passed: true, detail: try body()))
            } catch {
                results.append(Result(title: title, passed: false, detail: "\(error)"))
            }
        }

        check("Код получателя из эталона") {
            let code = try PayeeCode(qr: payeeQR)
            guard code.name == "Кофейня «Утро»", code.shortCode == "129D" else {
                throw FormatError("получено \(code.name) / \(code.shortCode)")
            }
            return "\(code.name), код \(code.shortCode)"
        }

        check("Платеж и проверка получателя (программный ключ)") {
            let node = SoftwareSigner()
            let payer = SoftwareSigner()
            let payerId = UUID(), payeeId = UUID()
            let now = Int64(Date().timeIntervalSince1970)
            var cert = Certificate(serial: 1, participantId: payerId, publicKey: payer.publicKey,
                                   spendCap: 100_000, validFrom: now - 60, validUntil: now + 7 * 86_400)
            cert.signature = ProtocolCrypto.normalizeLowS(try node.sign(try cert.body()))
            let tx = try createPayment(signer: payer, certificate: cert, lastTransaction: nil,
                                       payeeId: payeeId, amount: 15_000, now: now)
            let qr = try TransactionCode(transaction: tx, certificate: cert).toQR()
            var journal = ReceiverJournal()
            _ = try verifyIncoming(qr: qr, nodePublicKey: node.publicKey, ownId: payeeId, now: now,
                                   journal: journal)
            journal.record(tx)
            do {
                _ = try verifyIncoming(qr: qr, nodePublicKey: node.publicKey, ownId: payeeId, now: now,
                                       journal: journal)
                throw FormatError("повтор не отклонен")
            } catch let rejected as Rejected where rejected.code == .duplicate {}
            return "QR \(qr.utf8.count) символов, повтор отклонен"
        }

        check("Подпись с малым s") {
            let key = SoftwareSigner()
            for i in 0..<32 {
                let signature = ProtocolCrypto.normalizeLowS(try key.sign(Data([UInt8(i)])))
                guard ProtocolCrypto.isLowS(signature),
                      ProtocolCrypto.verify(publicKey: key.publicKey, message: Data([UInt8(i)]),
                                            signature: signature) else {
                    throw FormatError("подпись \(i) не прошла проверку")
                }
            }
            return "32 подписи нормализованы и проверены"
        }
        return results
    }
}
