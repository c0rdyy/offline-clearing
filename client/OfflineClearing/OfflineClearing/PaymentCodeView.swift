// QR-код подписанной оплаты (этап C7, US-2, US-4; новый дизайн — кадр «Оплата · code»).
// Показывается только после записи транзакции в журнал. «Получатель принял»
// закрывает оплату после подтверждения; если ее закрыли раньше времени, код последней
// оплаты можно открыть снова из карточки платежа в журнале. Крестик закрывает экран, но оплата остается незавершенной:
// при следующем запуске приложение предложит показать этот код снова.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientQR

struct PaymentCodeView: View {
    let payment: OutgoingPayment
    var onClose: () -> Void
    var onDone: () -> Void

    @State private var image: CGImage?
    @State private var askDone = false
    @State private var failed = false

    var body: some View {
        BlueCodeScreen(title: "QR-код оплаты", details: MacDetails(rows: [
            InfoRow(label: "Получатель", value: payment.payeeName ?? payment.payeeShortCode),
            InfoRow(label: "Номер платежа", value: "№ \(payment.transaction.seq)"),
        ], hint: "Запись уже в журнале. Покажите QR-код получателю и дождитесь подтверждения."),
                       onClose: onClose) {
            Text("\(payment.payeeName ?? "Получатель") · \(payment.payeeShortCode)")
                .font(Theme.font(22, .bold)).tracking(-0.5)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                #if os(macOS)
                .padding(.top, 40)
                #else
                .padding(.top, 70)
                #endif
            Text(Money.format(payment.transaction.amount))
                .font(Theme.font(45, .bold)).tracking(-1.8).monospacedDigit()
                .foregroundStyle(.white)
                .padding(.top, 14)
            QRPlate(image: image, failed: failed, label: "QR-код оплаты")
                .padding(.top, 26)
            Text("Покажите код получателю")
                .font(Theme.font(19, .bold)).tracking(-0.4)
                .foregroundStyle(.white)
                .padding(.top, 40)
            Text("Платёж № \(payment.transaction.seq) подписан\nи сохранён в журнале.")
                .font(Theme.row).tracking(-0.33)
                .foregroundStyle(Color(hex: 0xE5E8FF))
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.top, 12)
                .padding(.bottom, 16)
        } actions: {
            Button { askDone = true } label: { ActionLabel("Получатель принял", icon: .check) }
                .buttonStyle(.action(.light))
        }
        // Код перестанет предлагаться: сначала убедиться, что получатель его отсканировал.
        .confirmationDialog("Получатель отсканировал код?", isPresented: $askDone, titleVisibility: .visible) {
            Button("Да, платёж принят", action: onDone)
            Button("Нет, показать код дальше", role: .cancel) {}
        } message: {
            Text("Если нажать раньше времени, код можно открыть снова в журнале, в карточке этого платежа.")
        }
        .task(id: payment.qr) {
            // Код транзакции 470 символов: коррекция L, чтобы модули были крупнее.
            // Картинка строится не на главном потоке, чтобы переход на экран не подвисал.
            image = await QRImage.makeInBackground(payment.qr, correction: .low)
            failed = image == nil
        }
    }
}
