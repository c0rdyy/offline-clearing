// Временный экран этапов C1–C7: регистрация, оплата, сканер, ключ устройства, журнал и самопроверка
// модуля протокола. Экраны из docs/05_Клиент.md появятся на этапах C5–C11.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

struct ContentView: View {
    @State private var results: [SelfCheck.Result] = []
    @State private var profile: ParticipantProfile? = AppProfile.load()
    /// Незавершенная оплата при запуске (US-4) и переход к ее коду.
    @State private var pending: OutgoingPayment?
    @State private var askPending = false
    @State private var showPay = false
    @State private var checkedPending = false

    var body: some View {
        NavigationStack {
            List {
                RegistrationSection(profile: $profile)
                Section("Камера") {
                    NavigationLink {
                        ScanCheckView()
                    } label: {
                        Label("Проверка сканера", systemImage: "qrcode.viewfinder")
                    }
                }
                Section {
                    LabeledContent("Версия протокола", value: "\(protocolVersion)")
                    LabeledContent("Сертификат", value: "\(Certificate.size) байт")
                    LabeledContent("Транзакция", value: "\(Transaction.size) байт")
                    LabeledContent("Код транзакции", value: "\(TransactionCode.size) байт")
                }
                DeviceKeySection(registered: profile != nil)
                JournalSection()
                Section("Самопроверка модуля протокола") {
                    ForEach(results) { result in
                        Label {
                            VStack(alignment: .leading) {
                                Text(result.title)
                                if !result.detail.isEmpty {
                                    Text(result.detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: result.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundStyle(result.passed ? .green : .red)
                        }
                    }
                    Button("Проверить еще раз") { results = SelfCheck.run() }
                }
            }
            .navigationTitle("Взаиморасчеты")
            .navigationDestination(isPresented: $showPay) {
                if let profile { PayView(profile: profile) }
            }
            .alert("Незавершенная оплата", isPresented: $askPending, presenting: pending) { _ in
                Button("Показать код") { showPay = true }
                Button("Позже", role: .cancel) {}
            } message: { payment in
                Text("\(Money.format(payment.transaction.amount)) получателю "
                     + "\(payment.payeeName ?? payment.payeeShortCode) подписано, но не завершено. "
                     + "Показать тот же QR-код получателю?")
            }
        }
        .onAppear {
            results = SelfCheck.run()
            checkPending()
        }
    }

    /// При запуске: если оплата подписана, но не закрыта «Готово», предложить ее код.
    private func checkPending() {
        guard !checkedPending else { return }
        checkedPending = true
        guard let profile, let payment = try? AppJournal.payer(for: profile).pending() else { return }
        pending = payment
        askPending = true
    }
}

#Preview {
    ContentView()
}
