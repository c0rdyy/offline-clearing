// Экран «Журнал» (US-5, этап C9): входящие и исходящие платежи, новые сверху,
// с суммой, контрагентом (короткий код), временем и статусом. Внизу — проверка
// цепочки entry_hash всего журнала.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

struct JournalView: View {
    let profile: ParticipantProfile

    @State private var items: [JournalItem] = []
    @State private var chain = ""
    @State private var chainOK = true

    var body: some View {
        List {
            if items.isEmpty {
                Text("Записей пока нет").foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                row(item)
            }
            Section {
                Label(chain, systemImage: chainOK ? "checkmark.seal.fill" : "xmark.octagon.fill")
                    .font(.footnote)
                    .foregroundStyle(chainOK ? Color.green : Color.red)
            } footer: {
                Text("Статус меняется при синхронизации: узел присылает квитанцию (синхронизирована), "
                     + "а после клиринга — список исполненных платежей (исполнена).")
            }
        }
        .navigationTitle("Журнал")
        .onAppear(perform: load)
        .refreshable { load() }
    }

    private func row(_ item: JournalItem) -> some View {
        let outgoing = item.direction == .outgoing
        return HStack(spacing: 12) {
            Image(systemName: outgoing ? "arrow.up.right.circle.fill" : "arrow.down.left.circle.fill")
                .font(.title2)
                .foregroundStyle(outgoing ? Color.orange : Color.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(outgoing ? "Оплата \(item.counterparty)" : "От \(item.counterparty)")
                    .font(.body.weight(.medium))
                Text("\(date(item.createdAt)) · № \(item.seq) · запись \(item.index)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text((outgoing ? "−" : "+") + Money.format(item.amount))
                    .font(.body.monospacedDigit().weight(.semibold))
                    .foregroundStyle(outgoing ? Color.primary : Color.green)
                Text(item.status.title)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(statusColor(item.status).opacity(0.18), in: Capsule())
                    .foregroundStyle(statusColor(item.status))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func load() {
        do {
            let journal = try AppJournal.journal()
            items = try journal.items()
            try journal.verifyChain()
            chain = "Цепочка entry_hash из \(items.count) записей верна"
            chainOK = true
        } catch {
            chain = "\(error)"
            chainOK = false
        }
    }

    private func statusColor(_ status: JournalStatus) -> Color {
        switch status {
        case .unsynced: return .orange
        case .synced: return .blue
        case .cleared: return .green
        }
    }

    private func date(_ seconds: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .numeric, time: .shortened)
    }
}
