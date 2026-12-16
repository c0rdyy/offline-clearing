// Экран «Оплатить» (docs/05_Клиент.md, раздел 3; US-2, US-4; этап C7).
// Сканирование кода получателя → сверка имени и короткого кода → сумма →
// «Подписать» с Face ID / Touch ID → запись в журнал → QR-код транзакции.
// Сеть не нужна. Если есть незавершенная оплата, сразу показывается ее код.
import SwiftUI
import os
import ClearingProtocol
import ClientCrypto
import ClientJournal
import ClientNetwork
import ClientQR

struct PayView: View {
    let profile: ParticipantProfile

    private enum Step: Equatable {
        case scan
        case amount(PayeeCode)
        case code(OutgoingPayment)
    }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = QRScanner(expected: [.payee])
    @State private var step = Step.scan
    @State private var amountText = ""
    @State private var available: Int64?
    @State private var message = ""
    @State private var busy = false
    @State private var loaded = false
    /// Поле суммы получает фокус сразу: на iPhone открывается клавиатура,
    /// на Mac можно печатать без щелчка по полю.
    @FocusState private var amountFocused: Bool
    private static let log = Logger(subsystem: "ru.diplom.OfflineClearing", category: "PayView")

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                switch step {
                case .scan:
                    scanStep
                case let .amount(payee):
                    amountStep(payee)
                case let .code(payment):
                    PaymentCodeView(payment: payment) { finish(payment) }
                }
                if !message.isEmpty {
                    Label(message, systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding()
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Оплатить")
        .onAppear(perform: load)
        .onDisappear {
            scanner.stop()
            // Подписанный платеж уходит на узел без нажатия «Синхронизировать» (этап E8).
            AppSyncController.shared.entriesChanged()
        }
        .onChange(of: scanner.result) { _, result in
            if case let .payee(code)? = result {
                Self.log.info("Код получателя распознан, показан ввод суммы")
                show(.amount(code))
            }
        }
    }

    // MARK: Шаги

    private var scanStep: some View {
        VStack(spacing: 12) {
            ScannerView(scanner: scanner)
            Text("Наведите камеру на QR-код на экране получателя («Получить»)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let available {
                Text("Остаток лимита: \(Money.format(available))").font(.callout)
            }
            if scanner.state == .idle {
                Button("Запустить камеру") { scanner.start() }.buttonStyle(.bordered)
            }
        }
    }

    private func amountStep(_ payee: PayeeCode) -> some View {
        VStack(spacing: 16) {
            GroupBox {
                VStack(spacing: 6) {
                    Text(payee.name)
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text(payee.shortCode)
                        .font(.system(size: 48, weight: .bold, design: .monospaced))
                }
                .frame(maxWidth: .infinity)
            } label: {
                Text("Сверьте имя и код с экраном получателя")
            }

            TextField("Сумма, ₽", text: $amountText)
                .font(.title2)
                .multilineTextAlignment(.center)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
                .focused($amountFocused)
                .onAppear { amountFocused = true }
                .onSubmit { sign(payee) }
            if let available {
                Text("Остаток лимита: \(Money.format(available))")
                    .foregroundStyle(.secondary)
            }

            Button {
                sign(payee)
            } label: {
                Label(busy ? "Подпись…" : "Подписать", systemImage: "signature").frame(maxWidth: 320)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(busy || amountText.isEmpty)

            Button("Другой получатель") {
                amountText = ""
                show(.scan)
                scanner.start()
            }
            .disabled(busy)
        }
    }

    // MARK: Действия

    private func load() {
        guard !loaded else { return }
        loaded = true
        do {
            let payer = try AppJournal.payer(for: profile)
            available = try payer.available()
            if let pending = try payer.pending() {
                step = .code(pending)
                return
            }
        } catch {
            message = "\(error)"
        }
        scanner.start()
    }

    private func show(_ next: Step) {
        message = ""
        step = next
    }

    private func sign(_ payee: PayeeCode) {
        guard !busy else { return }
        guard let amount = Money.parseRubles(amountText) else {
            message = "Введите сумму в рублях, например 150 или 150,50"
            return
        }
        let payer: Payer
        let key: Unchecked<DeviceKey>
        let last: ClearingProtocol.Transaction?
        let now = AppJournal.now
        do {
            payer = try AppJournal.payer(for: profile)
            if let pending = try payer.pending() {
                show(.code(pending))
                return
            }
            // Отказ по лимиту и сроку сертификата — до Face ID (US-2).
            try payer.check(payeeId: payee.payeeId, amount: amount, now: now)
            last = try payer.lastOwnTransaction()
            guard let loaded = try AppKeys.manager.load() else {
                message = "Ключ устройства не найден, зарегистрируйтесь заново"
                return
            }
            key = Unchecked(loaded)
        } catch let error as PaymentError {
            message = error.message
            return
        } catch {
            message = "\(error)"
            return
        }

        busy = true
        message = ""
        let started = ContinuousClock.now  // замер D2: «Подписать» → QR-код, с Face ID
        let certificate = payer.certificate
        let box = Unchecked(payer)
        // Подпись ждет Face ID / Touch ID, поэтому не на главном потоке; журнал
        // в фоне не трогаем. Запись в журнал — снова на главном, до показа кода.
        Task.detached {
            let signed: Result<ClearingProtocol.Transaction, Error>
            do {
                signed = .success(try createPayment(signer: key.value, certificate: certificate, lastTransaction: last,
                                                    payeeId: payee.payeeId, amount: amount, now: now))
            } catch {
                signed = .failure(error)
            }
            await MainActor.run {
                defer { busy = false }
                do {
                    let tx = try signed.get()
                    let payment = try box.value.record(tx, payeeName: payee.name, now: now)
                    available = try? box.value.available()
                    AppJournal.notifyChanged()
                    show(.code(payment))
                    AppTimings.save(AppTimings.seconds(since: started), for: AppTimings.signKey)
                } catch let error as PaymentError {
                    message = error.message
                } catch {
                    message = "Подпись не выполнена: \(error)"
                }
            }
        }
    }

    private func finish(_ payment: OutgoingPayment) {
        if let payer = try? AppJournal.payer(for: profile) { payer.confirm(payment) }
        AppJournal.notifyChanged()
        dismiss()
    }
}

/// Передать в фоновую задачу объект без Sendable. Ключ устройства только подписывает,
/// плательщик используется снова только на главном потоке.
private struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
