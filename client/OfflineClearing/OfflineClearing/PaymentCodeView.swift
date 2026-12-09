// QR-код подписанной оплаты (этап C7, US-2, US-4). Показывается только после
// записи транзакции в журнал. «Готово» закрывает оплату; до этого при каждом
// запуске приложение предлагает показать этот код снова.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientQR

struct PaymentCodeView: View {
    let payment: OutgoingPayment
    var onDone: () -> Void

    @State private var image: CGImage?

    var body: some View {
        VStack(spacing: 16) {
            Text(Money.format(payment.transaction.amount))
                .font(.system(size: 40, weight: .bold))
            VStack(spacing: 2) {
                Text(payment.payeeName ?? "Получатель")
                    .font(.headline)
                Text("код \(payment.payeeShortCode)")
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
            }

            if let image {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 360, maxHeight: 360)
                    .padding(20)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityLabel("QR-код оплаты")
            } else {
                Text("Не удалось построить QR-код").foregroundStyle(.red)
            }

            Text("Платеж № \(payment.transaction.seq) записан в журнал. Покажите код получателю: "
                 + "он нажимает «Сканировать оплату».")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button {
                onDone()
            } label: {
                Text("Готово, получатель принял").frame(maxWidth: 320)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding()
        .frame(maxWidth: .infinity)
        .onAppear {
            // Код транзакции 470 символов: коррекция L, чтобы модули были крупнее.
            image = QRImage.make(payment.qr, correction: .low)
        }
    }
}
