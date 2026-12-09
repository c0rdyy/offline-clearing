// Временный экран этапов C1–C3: модуль протокола, ключ устройства и журнал на реальном
// устройстве. Экраны из docs/05_Клиент.md появятся на этапах C4–C11.
import SwiftUI
import ClearingProtocol

struct ContentView: View {
    @State private var results: [SelfCheck.Result] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Версия протокола", value: "\(protocolVersion)")
                    LabeledContent("Сертификат", value: "\(Certificate.size) байт")
                    LabeledContent("Транзакция", value: "\(Transaction.size) байт")
                    LabeledContent("Код транзакции", value: "\(TransactionCode.size) байт")
                }
                DeviceKeySection()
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
