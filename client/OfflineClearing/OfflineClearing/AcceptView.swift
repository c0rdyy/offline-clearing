// Прием платежа (docs/05_Клиент.md, раздел 3, шаги 6–7; US-3; этап C8). Новый
// дизайн — кадры «Получение · read, accepted, repeat, duplicate, invalid».
// Сканирование кода оплаты → 9 проверок протокола → запись в журнал → только
// потом «Платёж принят». Повторный код — «Платёж уже принят», отказ проверки —
// «Платёж отклонён» с причиной простыми словами. Сеть не нужна.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork
import ClientQR

struct AcceptView: View {
    let profile: ParticipantProfile
    /// «Готово» на экране результата.
    var onDone: () -> Void = {}

    private enum Outcome: Equatable {
        case accepted(IncomingPayment)
        case duplicate(TransactionCode?)
        case rejected(String, check: Int?)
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
        // Вибрация на iPhone: принят — успех, отклонен или уже принят — ошибка.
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
            ResultScreen(stamp: ResultStamp(icon: .check, tone: .success), title: "Платёж принят",
                         message: "Запись сохранена на устройстве.\nДеньги поступят после клиринга.",
                         onClose: onDone) {
                details(amount: payment.transaction.amount, payer: payment.payerShortCode,
                        seq: payment.transaction.seq, timeLabel: "Принят", time: payment.record.entry.recordedAt)
            } actions: {
                Button("Сканировать ещё", action: scanAgain).buttonStyle(.action(.softAccent))
                Button("Готово", action: onDone).buttonStyle(.action())
            }
        case let .duplicate(code):
            ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Платёж уже принят",
                         message: "Этот код уже отсканирован.\nПовторной записи в журнале нет.",
                         onClose: onDone) {
                if let tx = code?.transaction {
                    details(amount: tx.amount, payer: shortCode(tx.payerId), seq: tx.seq,
                            timeLabel: "Подписан", time: tx.createdAt)
                }
            } actions: {
                Button("Другой платёж", action: scanAgain).buttonStyle(.action(.softAccent))
                Button("Готово", action: onDone).buttonStyle(.action())
            }
        case let .rejected(reason, check):
            ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Платёж отклонён",
                         message: "\(reason).\nПопросите плательщика проверить код.",
                         onClose: onDone) {
                InfoCard(rows: [
                    InfoRow(label: "Проверка", value: check.map { "\($0) из 9" } ?? "Запись в журнал"),
                    InfoRow(label: "В журнале", value: "Нет новой записи"),
                ])
            } actions: {
                Button("Сканировать ещё", action: scanAgain).buttonStyle(.action())
            }
        }
    }

    /// Сумма крупно и таблица «Плательщик / Номер платежа / Принят».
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

    /// Проверки и запись идут на главном потоке: Face ID не нужен, журнал открыт здесь.
    private func accept(_ text: String) {
        let started = ContinuousClock.now  // замер D2: проверки п. 4.2 и запись в журнал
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
            outcome = .rejected(rejected.message, check: rejected.check)
        } catch {
            outcome = .rejected("Не удалось записать платёж в журнал: \(error)", check: nil)
        }
    }
}
