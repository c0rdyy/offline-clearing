// Экран «Синхронизация» (docs/05_Клиент.md, раздел 2; US-6; этап C10): ход передачи
// журнала, квитанция узла, новый сертификат, отчет о последнем клиринге.
// Открывается из профиля (В7, этап E8): обычно журнал уходит сам, здесь — ручная
// синхронизация и подробности. Запросы подписывает ключ синхронизации без
// подтверждения (этап E6); если его нет, ключ платежей, как в MVP: одно
// подтверждение Face ID / Touch ID на каждый пакет до 500 записей.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

struct SyncView: View {
    let profile: ParticipantProfile
    /// Новый сертификат сохранен в профиле: главный экран берет обновленный профиль.
    var onProfileUpdated: (ParticipantProfile) -> Void

    @State private var outcome: SyncOutcome?
    @State private var error = ""
    @State private var unsynced = 0
    @State private var state = SyncState()

    private var busy: Bool { AppSyncController.shared.state.running }

    var body: some View {
        List {
            Section {
                LabeledContent("Узел", value: profile.nodeURL.host ?? profile.nodeURL.absoluteString)
                LabeledContent("Не синхронизировано", value: "\(unsynced)")
                LabeledContent("Последняя синхронизация", value: state.lastSyncAt.map(date) ?? "еще не было")
                Button {
                    Task { await run() }
                } label: {
                    HStack {
                        Label(busy ? "Синхронизация…" : "Синхронизировать",
                              systemImage: "arrow.triangle.2.circlepath")
                        if busy {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(busy)
            } footer: {
                Text("Записи журнала уходят пакетами до 500. Если связь оборвется, следующая синхронизация "
                     + "продолжит с первой неподтвержденной записи: узел отбросит уже принятые.")
            }

            if !error.isEmpty {
                Section {
                    Label(error, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                }
            }

            // Результат ручной синхронизации или последней автоматической в этом запуске.
            if let shown = outcome ?? AppSyncController.shared.lastOutcome {
                resultSection(shown)
            }

            if let report = state.lastReport {
                reportSection(report)
            }
        }
        .navigationTitle("Синхронизация")
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in refresh() }
    }

    // MARK: Разделы

    @ViewBuilder
    private func resultSection(_ outcome: SyncOutcome) -> some View {
        Section("Результат") {
            Label("Узел принял журнал: \(outcome.acceptedCount) записей", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
            LabeledContent("Отправлено записей", value: "\(outcome.sentEntries) в \(outcome.batches) пакетах")
            LabeledContent("Новых для узла", value: "\(outcome.stored)")
            LabeledContent("Уже были на узле", value: "\(outcome.duplicates)")
            if let receipt = outcome.receipt {
                LabeledContent("Квитанция", value: "\(date(receipt.issuedAt)), подпись узла верна")
            }
            ForEach(outcome.rejected, id: \.index) { item in
                Label("Запись \(item.index) отклонена: \(item.message)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if let cert = outcome.certificate {
                LabeledContent("Новый сертификат", value: "№ \(cert.serial)")
                LabeledContent("Предел", value: Money.format(cert.spendCap))
                LabeledContent("Действует до", value: date(cert.validUntil))
            }
            if let message = outcome.suspendedMessage {
                Label(message, systemImage: "hand.raised.fill").foregroundStyle(.red)
            }
            if outcome.newReport != nil {
                Text("Получен отчет о новом клиринге, исполнено записей: \(outcome.clearedCount)")
                    .font(.footnote)
            }
        }
    }

    private func reportSection(_ report: ClearingReport) -> some View {
        Section("Последний клиринг № \(report.runId)") {
            LabeledContent("Завершен", value: date(report.finishedAt))
            LabeledContent("Заплачено", value: Money.format(report.paid))
            LabeledContent("Получено", value: Money.format(report.received))
            LabeledContent("Итог", value: Money.format(report.net))
            LabeledContent("Свободно на счете", value: Money.format(report.balance))
            LabeledContent("Резерв", value: Money.format(report.reserved))
            ForEach(Array(report.transfers.enumerated()), id: \.offset) { _, transfer in
                let outgoing = transfer.debtorId == profile.participantId
                Text(outgoing
                     ? "Перевод \(Money.format(transfer.amount)) участнику \(shortCode(transfer.creditorId))"
                     : "Перевод \(Money.format(transfer.amount)) от участника \(shortCode(transfer.debtorId))")
                    .font(.footnote)
            }
        }
    }

    // MARK: Действия

    @MainActor
    private func run() async {
        guard !busy else { return }
        error = ""
        defer { refresh() }
        switch await AppSyncController.shared.manual() {
        case let .synced(result)?:
            outcome = result
            if let updated = AppProfile.load() { onProfileUpdated(updated) }
        case let .networkError(message, _)?:
            error = message
        case let .attention(message)?:
            error = message
            if let updated = AppProfile.load() { onProfileUpdated(updated) }
        case .queued?:
            // Автосинхронизация уже идет; ручная пройдет сразу после нее.
            error = ""
        case .skipped?, nil:
            error = "Устройство не зарегистрировано"
        }
    }

    private func refresh() {
        state = AppJournal.syncState.load()
        unsynced = (try? AppJournal.journal().unsyncedCount()) ?? 0
    }

    private func date(_ seconds: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .abbreviated, time: .shortened)
    }
}
