// «Служебное»: сведения об участнике и сброс регистрации, проверки этапов C1–C6
// (сканер, ключ устройства, журнал, самопроверка модуля протокола), замеры этапа D2.
// Профиль и пополнение резерва (US-7) — экран «Профиль» (ProfileView).
import SwiftUI
import ClearingProtocol
import ClientNetwork

struct ServiceView: View {
    @Binding var profile: ParticipantProfile?
    @State private var results: [SelfCheck.Result] = []

    var body: some View {
        List {
            if profile != nil {
                RegistrationSection(profile: $profile)
            }
            Section("Камера") {
                NavigationLink {
                    ScanCheckView()
                } label: {
                    Label("Проверка сканера", systemImage: "qrcode.viewfinder")
                }
            }
            Section("Размеры записей") {
                LabeledContent("Версия протокола", value: "\(protocolVersion)")
                LabeledContent("Сертификат", value: "\(Certificate.size) байт")
                LabeledContent("Транзакция", value: "\(ClearingProtocol.Transaction.size) байт")
                LabeledContent("Код транзакции", value: "\(TransactionCode.size) байт")
            }
            MeasureSection()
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
        .navigationTitle("Служебное")
        .onAppear { results = SelfCheck.run() }
    }
}
