// Временный экран этапов C1–C6: регистрация, сканер, ключ устройства, журнал и самопроверка
// модуля протокола. Экраны из docs/05_Клиент.md появятся на этапах C5–C11.
import SwiftUI
import ClearingProtocol
import ClientNetwork

struct ContentView: View {
    @State private var results: [SelfCheck.Result] = []
    @State private var profile: ParticipantProfile? = AppProfile.load()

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
        }
        .onAppear { results = SelfCheck.run() }
    }
}

#Preview {
    ContentView()
}
