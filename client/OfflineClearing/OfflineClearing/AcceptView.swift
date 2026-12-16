// Прием платежа (docs/05_Клиент.md, раздел 3, шаги 6–7; US-3; этап C8).
// Сканирование кода оплаты → 9 проверок протокола → запись в журнал → только
// потом «Платеж принят». При отказе — причина простыми словами. Сеть не нужна.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork
import ClientQR

struct AcceptView: View {
    let profile: ParticipantProfile

    private enum Outcome: Equatable {
        case accepted(IncomingPayment)
        case rejected(String, check: Int?)
    }

    @StateObject private var scanner = QRScanner(expected: [.transaction])
    @State private var outcome: Outcome?
    @State private var total: Int64?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let outcome {
                    result(outcome)
                    Button("Сканировать еще") {
                        self.outcome = nil
                        scanner.start()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    ScannerView(scanner: scanner)
                    Text("Наведите камеру на QR-код оплаты на экране плательщика")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if scanner.state == .idle {
                        Button("Запустить камеру") { scanner.start() }.buttonStyle(.bordered)
                    }
                }
                if let total {
                    Text("Всего принято: \(Money.format(total))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Прием оплаты")
        .onAppear {
            updateTotal()
            if outcome == nil { scanner.start() }
        }
        .onDisappear {
            scanner.stop()
            // Принятые платежи уходят на узел без нажатия «Синхронизировать» (этап E8).
            AppSyncController.shared.entriesChanged()
        }
        .onChange(of: scanner.text) { _, text in
            if let text { accept(text) }
        }
    }

    @ViewBuilder
    private func result(_ outcome: Outcome) -> some View {
        switch outcome {
        case let .accepted(payment):
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 72))
                    .foregroundStyle(.green)
                Text("Платеж принят").font(.title.bold())
                Text(Money.format(payment.transaction.amount))
                    .font(.system(size: 44, weight: .bold))
                Text("от плательщика \(payment.payerShortCode), платеж № \(payment.transaction.seq)")
                    .foregroundStyle(.secondary)
                Text("Записан в журнал, запись № \(payment.record.index)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .rejected(reason, check):
            VStack(spacing: 10) {
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: 72))
                    .foregroundStyle(.red)
                Text("Платеж не принят").font(.title.bold())
                Text(reason)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                if let check {
                    Text("Проверка \(check) из 9 (docs/02_Протокол.md, п. 4.2)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Проверки и запись идут на главном потоке: Face ID не нужен, журнал открыт здесь.
    private func accept(_ text: String) {
        let started = ContinuousClock.now  // замер D2: проверки п. 4.2 и запись в журнал
        do {
            let payment = try AppJournal.receiver(for: profile).accept(qr: text, now: AppJournal.now)
            AppTimings.save(AppTimings.seconds(since: started), for: AppTimings.acceptKey)
            outcome = .accepted(payment)
            AppJournal.notifyChanged()
        } catch let rejected as Rejected {
            outcome = .rejected(rejected.message, check: rejected.check)
        } catch {
            outcome = .rejected("Не удалось записать платеж в журнал: \(error)", check: nil)
        }
        updateTotal()
    }

    private func updateTotal() {
        total = try? AppJournal.receiver(for: profile).receivedTotal()
    }
}
