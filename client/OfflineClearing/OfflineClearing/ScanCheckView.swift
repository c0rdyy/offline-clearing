// «Проверка сканера» (этап C6, новый дизайн — кадр «Служебное · testScan»): читает
// любой код программы, получателя или платежа, и показывает, что в нем.
// Критерий C6: Mac читает код с экрана iPhone и наоборот.
import SwiftUI
import ClearingProtocol
import ClientQR

struct ScanCheckView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = QRScanner(expected: [.payee, .transaction])

    var body: some View {
        Group {
            if let result = scanner.result {
                ResultScreen(stamp: ResultStamp(icon: .shield, tone: .success), title: "Код прочитан",
                             message: readMessage, onClose: { dismiss() }) {
                    InfoCard(rows: rows(result))
                } actions: {
                    Button { scanner.start() } label: { ActionLabel("Сканировать ещё", icon: .scan) }
                        .buttonStyle(.action(.softAccent))
                    Button("К диагностике") { dismiss() }.buttonStyle(.action())
                }
            } else {
                ScannerScreen(scanner: scanner, title: "Проверка сканера",
                              subtitle: "Наведите камеру на код получателя или код платежа.",
                              wrongCodeMessage: "Этот QR-код не относится к программе.",
                              onClose: { dismiss() })
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .onAppear { scanner.start() }
        .onDisappear { scanner.stop() }
    }

    private var readMessage: String {
        guard let text = scanner.text, let seconds = scanner.seconds else { return "Сканер работает." }
        return "\(text.count) символов, прочитано за \(String(format: "%.1f", seconds)) с."
    }

    private func rows(_ result: QRContent.Scanned) -> [InfoRow] {
        switch result {
        case let .payee(code):
            return [
                InfoRow(label: "Вид", value: "Код получателя"),
                InfoRow(label: "Имя", value: code.name),
                InfoRow(label: "Код", value: spacedCode(code.shortCode)),
            ]
        case let .transaction(code):
            let tx = code.transaction
            return [
                InfoRow(label: "Вид", value: "Код платежа"),
                InfoRow(label: "Сумма", value: Money.format(tx.amount)),
                InfoRow(label: "Номер платежа", value: "\(tx.seq)"),
                InfoRow(label: "Плательщик", value: shortCode(tx.payerId)),
                InfoRow(label: "Получатель", value: shortCode(tx.payeeId)),
            ]
        }
    }
}

#Preview {
    NavigationStack { ScanCheckView() }
}
