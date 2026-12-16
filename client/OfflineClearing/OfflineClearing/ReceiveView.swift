// Экран «Получить» (docs/05_Клиент.md, раздел 2; этап C5; новый дизайн — кадр
// «Получение · receive»): синий экран с именем, крупным коротким кодом и QR-кодом
// получателя. «Сканировать оплату» открывает прием платежа (AcceptView, этап C8).
// Код строится и читается обратно с картинки: если в нем не те данные, под кодом
// появляется предупреждение.
import SwiftUI
import ClearingProtocol
import ClientNetwork
import ClientQR

struct ReceiveView: View {
    let profile: ParticipantProfile

    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var problem = ""
    @State private var failed = false
    @State private var scanning = false

    var body: some View {
        BlueCodeScreen(title: "Получить",
                       details: .hint("Как получить", "Покажите этот код плательщику. Затем отсканируйте его код оплаты."),
                       onClose: { dismiss() }) {
            Text(profile.name)
                .font(Theme.font(22, .bold)).tracking(-0.5)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                #if os(macOS)
                .padding(.top, 40)
                #else
                .padding(.top, 70)
                #endif
            Text(spacedCode(shortCode(profile.participantId)))
                .font(Theme.font(45, .bold)).monospacedDigit()
                .foregroundStyle(.white)
                .padding(.top, 14)
                .accessibilityLabel("Короткий код \(spacedCode(shortCode(profile.participantId)))")
            QRPlate(image: image, failed: failed, label: "QR-код получателя \(profile.name)")
                .padding(.top, 26)
            Text("Покажите код плательщику")
                .font(Theme.font(19, .bold)).tracking(-0.4)
                .foregroundStyle(.white)
                .padding(.top, 40)
            Text("Затем отсканируйте QR-код оплаты\nна его устройстве.")
                .font(Theme.row).tracking(-0.33)
                .foregroundStyle(Color(hex: 0xE5E8FF))
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.top, 12)
            if !problem.isEmpty {
                Text(problem)
                    .font(Theme.caption)
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(Theme.error, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.top, 12)
            }
            Spacer(minLength: 16)
        } actions: {
            Button { scanning = true } label: { ActionLabel("Сканировать оплату", icon: .scan) }
                .buttonStyle(.action(.light))
        }
        .navigationDestination(isPresented: $scanning) {
            AcceptView(profile: profile) {
                // «Готово» на экране результата возвращает в кошелёк.
                scanning = false
                dismiss()
            }
        }
        .task(id: profile.participantId) {
            let built = await Self.build(id: profile.participantId, name: profile.name)
            image = built.image
            failed = built.image == nil
            problem = built.problem
        }
    }

    /// Построить код и прочитать его обратно с картинки: проверка, что в коде
    /// именно идентификатор и имя этого участника. Выполняется не на главном потоке:
    /// построение и особенно чтение QR-кода с картинки занимают заметное время, и
    /// на главном потоке экран «Получить» открывался с подвисанием.
    private static func build(id: UUID, name: String) async -> (image: CGImage?, problem: String) {
        await Task.detached(priority: .userInitiated) { () -> (image: CGImage?, problem: String) in
            do {
                let text = try QRContent.payee(id: id, name: name)
                guard let image = QRImage.make(text, correction: .medium) else { return (nil, "") }
                guard let read = QRImage.read(image).first else {
                    return (image, "Код не читается с картинки")
                }
                guard case let .payee(code) = try QRContent.parse(read),
                      code.payeeId == id, code.name == name else {
                    return (image, "В коде не те данные")
                }
                return (image, "")
            } catch {
                return (nil, "\(error)")
            }
        }.value
    }
}

#Preview {
    NavigationStack {
        ReceiveView(profile: ParticipantProfile(
            nodeURL: URL(string: "https://localhost")!,
            participantId: UUID(uuidString: "129dfefa-6a32-4e2b-9288-6ce81e2e4721")!,
            name: "Кофейня «Утро»", certificate: Data(), nodePublicKey: Data(), registeredAt: 0))
    }
}
