// Временный раздел этапа C3: журнал в SwiftData открывается на устройстве,
// цепочка entry_hash проверяется. Экран журнала (US-5) появится на этапе C9.
import SwiftUI
import ClientJournal

struct JournalSection: View {
    @State private var summary = "…"
    @State private var ok = true

    var body: some View {
        Section("Журнал") {
            Label {
                Text(summary)
            } icon: {
                Image(systemName: ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(ok ? .green : .red)
            }
        }
        .onAppear(perform: check)
    }

    private func check() {
        do {
            let journal = Journal(storage: try SwiftDataJournalStorage())
            let count = try journal.records().count
            try journal.verifyChain()
            summary = "Записей: \(count), цепочка entry_hash верна, не синхронизировано: \(try journal.unsyncedCount())"
            ok = true
        } catch {
            summary = "Ошибка: \(error)"
            ok = false
        }
    }
}
