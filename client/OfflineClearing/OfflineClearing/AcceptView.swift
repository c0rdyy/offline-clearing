import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork
import ClientQR

/// Прием платежа: сканирование кода оплаты, проверка и запись в журнал.
struct AcceptView: View {
    let profile: ParticipantProfile
    /// Вызывается кнопкой «Готово» на экране результата.
    var onDone: () -> Void = {}

    /// Чем закончился прием платежа.
    private enum Outcome: Equatable {
        case accepted(IncomingPayment)
        case duplicate(TransactionCode?)
        /// Причина отказа, совет и номер непройденной проверки.
        case rejected(String, advice: String?, check: Int?)
    }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = QRScanner(expected: [.transaction])
    @State private var outcome: Outcome?

    var body: some View {
        Group {
            if let outcome {
                result(outcome)
            } else {
                ScannerScreen(scanner: scanner, title: "Код оплаты",
                              subtitle: "Наведите камеру на QR-код на экране плательщика.",
                              wrongCodeMessage: "Нужен QR-код оплаты с экрана плательщика, а не код «Получить».",
                              onClose: { dismiss() })
            }
        }
        .animation(Theme.pushTransition, value: outcome)
        // Разная вибрация для принятого и отклоненного платежа.
        .sensoryFeedback(trigger: outcome) { _, new in
            switch new {
            case .accepted?: return .success
            case .duplicate?, .rejected?: return .error
            case nil: return nil
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .task {
            if outcome == nil { await scanner.startAfterTransition() }
        }
        .onDisappear {
            scanner.stop()
            // Принятый платеж сразу отправляется на узел, если есть сеть.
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
            ResultScreen(stamp: ResultStamp(icon: .check, tone: .success), title: "Платёж принят",
                         message: "Платёж сохранён на устройстве.\nДеньги поступят после расчёта.",
                         onClose: onDone) {
                details(amount: payment.transaction.amount, payer: payment.payerShortCode,
                        seq: payment.transaction.seq, timeLabel: "Принят", time: payment.record.entry.recordedAt)
            } actions: {
                Button("Сканировать ещё", action: scanAgain).buttonStyle(.action(.softAccent))
                Button("Готово", action: onDone).buttonStyle(.action())
            }
        case let .duplicate(code):
            ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Платёж уже принят",
                         message: "Этот код уже отсканирован.\nВторой раз платёж не записан.",
                         onClose: onDone) {
                if let tx = code?.transaction {
                    details(amount: tx.amount, payer: shortCode(tx.payerId), seq: tx.seq,
                            timeLabel: "Подписан", time: tx.createdAt)
                }
            } actions: {
                Button("Другой платёж", action: scanAgain).buttonStyle(.action(.softAccent))
                Button("Готово", action: onDone).buttonStyle(.action())
            }
        case let .rejected(reason, advice, check):
            ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Платёж отклонён",
                         message: [reason, advice].compactMap { $0 }.map { $0 + "." }.joined(separator: "\n"),
                         onClose: onDone) {
                InfoCard(rows: [
                    InfoRow(label: "Проверка", value: check.map { "\($0) из 9" } ?? "Запись в журнал"),
                    InfoRow(label: "В журнале", value: "Не записан"),
                ])
            } actions: {
                Button("Сканировать ещё", action: scanAgain).buttonStyle(.action())
            }
        }
    }

    /// Сумма, плательщик, номер и время платежа.
    private func details(amount: Int64, payer: String, seq: UInt32, timeLabel: String, time: Int64) -> some View {
        VStack(spacing: 22) {
            Text("+\(Money.format(amount))")
                .textStyle(Theme.amountLarge).monospacedDigit()
                .foregroundStyle(Theme.text)
            InfoCard(rows: [
                InfoRow(label: "Плательщик", value: payer),
                InfoRow(label: "Номер платежа", value: "№ \(seq)"),
                InfoRow(label: timeLabel, value: RuFormat.dayAndTime(time)),
            ])
        }
    }

    private func scanAgain() {
        outcome = nil
        scanner.start()
    }

    /// Проверяет платеж по протоколу и записывает его в журнал.
    ///
    /// Подпись здесь не нужна, поэтому Face ID не запрашивается и все идет на главном потоке.
    private func accept(_ text: String) {
        let started = ContinuousClock.now  // для экрана замеров
        do {
            let payment = try AppJournal.receiver(for: profile).accept(qr: text, now: AppJournal.now)
            AppTimings.save(AppTimings.seconds(since: started), for: AppTimings.acceptKey)
            outcome = .accepted(payment)
            AppJournal.notifyChanged()
        } catch let rejected as Rejected where rejected.code == .duplicate {
            if case let .transaction(code)? = try? QRContent.parse(text) {
                outcome = .duplicate(code)
            } else {
                outcome = .duplicate(nil)
            }
        } catch let rejected as Rejected {
            outcome = .rejected(rejected.message, advice: Self.advice(for: rejected.code), check: rejected.check)
        } catch {
            AppErrors.record(error)
            outcome = .rejected("Не удалось записать платёж в журнал", advice: userMessage(for: error), check: nil)
        }
    }

    /// Что делать получателю, если платеж не прошел проверку.
    private static func advice(for code: Rejected.Code) -> String? {
        switch code {
        case .certificateExpired: return "Попросите плательщика синхронизироваться"
        case .certificateNotYetValid: return "Проверьте время на обоих устройствах"
        case .duplicate: return nil
        default: return "Попросите плательщика проверить код"
        }
    }
}
