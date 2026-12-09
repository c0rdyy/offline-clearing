// «Проверка сканера» (этап C6): читает любой код программы — получателя или
// платежа — и показывает, что в нем. Критерий C6: Mac читает код с экрана iPhone
// и наоборот. Временный экран; дальше сканер встроится в оплату (C7) и прием (C8).
import SwiftUI
import ClearingProtocol
import ClientQR

struct ScanCheckView: View {
    @StateObject private var scanner = QRScanner(expected: [.payee, .transaction])

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                ScannerView(scanner: scanner)

                if let result = scanner.result {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 6) {
                            details(result)
                            if let text = scanner.text, let seconds = scanner.seconds {
                                Text("\(text.count) символов, прочитано за \(String(format: "%.1f", seconds)) с")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    } label: {
                        Label("Прочитано", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                }

                Button(scanner.result == nil ? "Запустить камеру" : "Сканировать еще") { scanner.start() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            .padding()
        }
        .navigationTitle("Проверка сканера")
        .onAppear { scanner.start() }
        .onDisappear { scanner.stop() }
    }

    @ViewBuilder
    private func details(_ result: QRContent.Scanned) -> some View {
        switch result {
        case let .payee(code):
            LabeledContent("Вид", value: "код получателя")
            LabeledContent("Получатель", value: code.name)
            LabeledContent("Короткий код", value: code.shortCode)
            Text(code.payeeId.uuidString.lowercased()).font(.caption.monospaced())
        case let .transaction(code):
            let tx = code.transaction
            LabeledContent("Вид", value: "код платежа")
            LabeledContent("Сумма", value: Money.format(tx.amount))
            LabeledContent("Номер платежа", value: "\(tx.seq)")
            LabeledContent("Плательщик", value: String(tx.payerId.uuidString.lowercased().prefix(8)) + "…")
            LabeledContent("Получатель", value: String(tx.payeeId.uuidString.lowercased().prefix(8)) + "…")
        }
    }
}

#Preview {
    NavigationStack { ScanCheckView() }
}
