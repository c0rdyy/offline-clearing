// Экран «Получить» (docs/05_Клиент.md, раздел 2; этап C5): QR-код получателя
// с идентификатором и именем и крупно короткий код из 4 символов для сверки.
// Кнопка «Сканировать оплату» заработает на этапе C8.
import SwiftUI
import ClearingProtocol
import ClientNetwork
import ClientQR

struct ReceiveView: View {
    let profile: ParticipantProfile

    @State private var image: CGImage?
    @State private var check = ""
    @State private var checkPassed = false

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Text(profile.name)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)

                if let image {
                    Image(decorative: image, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 320, maxHeight: 320)
                        .padding(20)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                        .accessibilityLabel("QR-код получателя \(profile.name)")
                } else {
                    Text("Не удалось построить QR-код").foregroundStyle(.red)
                }

                VStack(spacing: 4) {
                    Text(shortCode(profile.participantId))
                        .font(.system(size: 64, weight: .bold, design: .monospaced))
                        .accessibilityLabel("Короткий код \(shortCode(profile.participantId).map(String.init).joined(separator: " "))")
                    Text("Плательщик сверяет имя и этот код со своим экраном")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button {
                } label: {
                    Label("Сканировать оплату", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: 320)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(true)
                Text("Прием платежа появится на этапе C8")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !check.isEmpty {
                    Label(check, systemImage: checkPassed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(checkPassed ? Color.green : Color.red)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                }
            }
            .padding()
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Получить")
        .onAppear(perform: build)
    }

    /// Построить код и прочитать его обратно с картинки: проверка, что в коде
    /// именно идентификатор и имя этого участника.
    private func build() {
        do {
            let text = try QRContent.payee(id: profile.participantId, name: profile.name)
            image = QRImage.make(text, correction: .medium)
            guard let image, let read = QRImage.read(image).first else {
                show("Код не читается с картинки", passed: false)
                return
            }
            guard case let .payee(code) = try QRContent.parse(read),
                  code.payeeId == profile.participantId, code.name == profile.name else {
                show("В коде не те данные", passed: false)
                return
            }
            show("Код читается: \(code.name), \(code.shortCode), \(code.payeeId.uuidString.lowercased()), "
                 + "\(read.count) символов", passed: true)
        } catch {
            show("\(error)", passed: false)
        }
    }

    private func show(_ text: String, passed: Bool) {
        check = text
        checkPassed = passed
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
