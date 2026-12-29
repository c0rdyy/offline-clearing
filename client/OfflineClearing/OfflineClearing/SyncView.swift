import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

/// Синхронизация вручную: какие платежи ждут отправки, сама отправка и ее результат.
///
/// Обычно журнал отправляется сам. Если ключа синхронизации нет, каждый запрос подписывает
/// ключ платежей с подтверждением Face ID или Touch ID.
struct SyncView: View {
    let profile: ParticipantProfile
    /// Показывать ли кнопку «Назад». В боковой панели Mac это корневой экран раздела.
    var showsBack = true
    /// Вызывается, когда в профиле сохранен новый сертификат.
    var onProfileUpdated: (ParticipantProfile) -> Void

    /// Состояние синхронизации на экране.
    private enum Phase: Equatable {
        case idle
        case failed(String)
        case attention(String)
        case done
    }

    @Environment(\.dismiss) private var dismiss
    @State private var outcome: SyncOutcome?
    @State private var phase = Phase.idle
    @State private var summary: AccountSummary?
    /// Платежи из журнала. По ним отклоненной записи сопоставляется сумма.
    @State private var items: [JournalItem] = []
    @State private var state = SyncState()
    @State private var showReport = false
    @State private var showSuspended = false

    private var backAction: (() -> Void)? {
        guard showsBack else { return nil }
        return { dismiss() }
    }

    private var busy: Bool { AppSyncController.shared.state.running }
    private var unsynced: Int { summary?.unsyncedCount ?? 0 }
    private var awaiting: Int { summary?.awaitingCount ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            NavHeader(title: "Синхронизация", onLeading: backAction)
            ScrollView {
                VStack(spacing: 0) {
                    ResultStamp(icon: stampIcon, tone: stampTone)
                        .padding(.top, Theme.pageTop(40))
                    Text(title)
                        .font(Theme.font(28, .bold)).tracking(-1.1)
                        .foregroundStyle(Theme.text)
                        .multilineTextAlignment(.center)
                        .padding(.top, 30)
                    Text(message)
                        .font(Theme.row).tracking(-0.33).foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.center).lineSpacing(3)
                        .padding(.top, 14)
                    InfoCard(rows: mainRows).padding(.top, 36)
                    if phase == .done, let outcome {
                        if let certificate = outcome.certificate {
                            InfoCard(rows: [InfoRow(label: "Оплата без сети до",
                                                    value: RuFormat.dayTime(certificate.validUntil))])
                                .padding(.top, 12)
                        }
                        ForEach(outcome.rejected, id: \.index) { item in
                            NoticeCard(icon: .alert, text: rejectedText(item), tone: .error)
                                .padding(.top, 12)
                        }
                    }
                    if state.lastReport != nil && phase != .done {
                        Button { showReport = true } label: { ActionLabel("Последний расчёт", icon: .clock) }
                            .buttonStyle(.action(.outline))
                            .padding(.top, 16)
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 12) {
                if phase == .done, outcome?.newReport != nil {
                    Button { showReport = true } label: { ActionLabel("Итоги расчёта", icon: .clock) }
                        .buttonStyle(.action(.softAccent))
                }
                mainButton
            }
            .actionsFrame()
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, 16)
        }
        .pageFrame()
        .background(Color.white)
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .navigationDestination(isPresented: $showReport) {
            if let report = state.lastReport {
                ClearingReportView(report: report, ownId: profile.participantId,
                                   clearedCount: outcome?.newReport != nil ? outcome?.clearedCount : nil)
            }
        }
        .navigationDestination(isPresented: $showSuspended) {
            SuspendedView(message: outcome?.suspendedMessage ?? Synchronizer.suspendedMessage) { showSuspended = false }
        }
        .animation(Theme.pushTransition, value: phase)
        .animation(Theme.pushTransition, value: busy)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in refresh() }
    }

    // MARK: Состояние

    private var stampIcon: Icon {
        switch phase {
        case .failed: return .offline
        case .attention: return .alert
        case .done: return .check
        case .idle: return .sync
        }
    }

    private var stampTone: ResultStamp.Tone {
        if busy { return .accent }
        switch phase {
        case .failed, .idle: return .accent
        case .attention: return .error
        case .done: return .success
        }
    }

    private var title: String {
        if busy { return unsynced > 0 ? "Отправляем платежи" : "Обновляем данные" }
        switch phase {
        case .failed: return "Нет связи с сервером"
        case .attention: return "Нужно ваше внимание"
        case .done: return "Данные обновлены"
        case .idle:
            if unsynced > 0 { return "Ждут отправки: \(unsynced)" }
            return items.isEmpty ? "Платежей пока нет" : "Все платежи отправлены"
        }
    }

    private var message: String {
        if busy {
            return "Ждём ответа сервера."
        }
        switch phase {
        case .failed(let reason):
            return "Платежи сохранены на устройстве.\nПовторите, когда появится сеть.\n\(reason)."
        case .attention(let reason):
            return reason
        case .done:
            guard let summary else { return "" }
            return awaiting > 0
                ? "\(summary.paymentsText).\nЭто произойдёт при следующем расчёте."
                : "\(summary.paymentsText)."
        case .idle:
            // Участник приостановлен или журнал не совпал с сервером: синхронизация это не исправит.
            if let attention = AppSyncController.shared.state.attention { return "\(attention)." }
            return unsynced > 0
                ? "Подключитесь к сети и синхронизируйтесь,\nчтобы их отправить."
                : "Синхронизация обновит баланс\nи продлит оплату без сети."
        }
    }

    private var mainRows: [InfoRow] {
        [
            InfoRow(label: "Последняя синхронизация", value: state.lastSyncAt.map(lastSync) ?? "Ещё не было"),
            InfoRow(label: "Ждут отправки", value: RuFormat.payments(unsynced)),
            InfoRow(label: "Ждут зачисления", value: RuFormat.payments(awaiting)),
        ]
    }

    private func rejectedText(_ entry: SyncResponse.RejectedEntry) -> String {
        let amount = items.first { $0.index == entry.index }.map { " на \(Money.format($0.amount))" } ?? ""
        return "Платёж\(amount) отклонён: \(entry.userMessage)."
    }

    @ViewBuilder
    private var mainButton: some View {
        if busy {
            Button {} label: {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Синхронизация…")
                }
            }
            .buttonStyle(.action())
            .disabled(true)
        } else if phase == .done {
            Button("Готово") { dismiss() }.buttonStyle(.action())
        } else {
            Button { Task { await run() } } label: {
                ActionLabel(phase == .idle ? "Синхронизировать" : "Повторить", icon: .sync)
            }
            .buttonStyle(.action())
        }
    }

    private func lastSync(_ seconds: Int64) -> String {
        Calendar.current.isDateInToday(RuFormat.date(seconds)) ? RuFormat.time(seconds) : RuFormat.dayTime(seconds)
    }

    // MARK: Действия

    @MainActor
    private func run() async {
        guard !busy else { return }
        phase = .idle
        defer { refresh() }
        switch await AppSyncController.shared.manual() {
        case let .synced(result)?:
            outcome = result
            phase = .done
            if let updated = AppProfile.load() { onProfileUpdated(updated) }
            // Оператор приостановил оплату, поэтому новый сертификат не выдан.
            if result.suspendedMessage != nil { showSuspended = true }
        case let .networkError(message, _)?:
            phase = .failed(message)
        case let .attention(message)?:
            phase = .attention(message)
            if let updated = AppProfile.load() { onProfileUpdated(updated) }
        case .queued?:
            // Автоматическая синхронизация уже идет, ручная начнется сразу после нее.
            phase = .idle
        case .skipped?, nil:
            phase = .attention("Устройство не зарегистрировано")
        }
    }

    private func refresh() {
        state = AppJournal.syncState.load()
        items = (try? AppJournal.journal().items(rejected: AppJournal.rejectedIndexes)) ?? []
        // Экран мог получить профиль до синхронизации, поэтому сертификат берем из сохраненного.
        let current = AppProfile.load() ?? profile
        if let journal = try? AppJournal.journal(), let certificate = try? current.parsedCertificate() {
            summary = try? AccountSummary.make(journal: journal, certificate: certificate,
                                               lastSyncAt: AppJournal.lastSyncAt,
                                               rejected: AppJournal.rejectedIndexes, now: AppJournal.now)
        }
        if outcome == nil, let last = AppSyncController.shared.lastOutcome {
            outcome = last
        }
    }
}

// MARK: - Итоги расчета

/// Итоги клиринга для участника: сколько заплачено и получено, остатки и переводы.
///
/// Номер сеанса показывает «Служебное».
struct ClearingReportView: View {
    let report: ClearingReport
    let ownId: UUID
    /// Сколько записей журнала исполнено. Для старых отчетов число неизвестно.
    var clearedCount: Int?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            NavHeader(title: "Итоги расчёта") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Ваш итог").font(Theme.body)
                        Text(signed(report.net))
                            .font(Theme.font(44, .bold)).tracking(-1.8).monospacedDigit()
                            .padding(.top, 14)
                        Text(RuFormat.full(report.finishedAt)).font(Theme.font(15))
                            .padding(.top, 10)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: 172, alignment: .leading)
                    .background { WaveCardBackground() }
                    .padding(.top, Theme.pageTop(26))
                    section("Ваши платежи")
                    InfoCard(rows: [
                        InfoRow(label: "Заплачено", value: Money.format(report.paid)),
                        InfoRow(label: "Получено", value: Money.format(report.received)),
                        InfoRow(label: "Итог", value: signed(report.net)),
                    ])
                    section("После расчёта")
                    InfoCard(rows: [
                        InfoRow(label: "Свободно на счёте", value: Money.format(report.balance)),
                        InfoRow(label: "Резерв", value: Money.format(report.reserved)),
                    ])
                    if !report.transfers.isEmpty {
                        section("Переводы")
                        InfoCard(rows: report.transfers.map(transferRow))
                    }
                    if let clearedCount {
                        Text("Зачислено платежей · \(clearedCount)")
                            .font(Theme.font(14, .bold)).foregroundStyle(Theme.done)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 16)
            }
            Button { dismiss() } label: { ActionLabel("Готово", icon: .check) }
                .buttonStyle(.action())
                .actionsFrame()
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 16)
        }
        .pageFrame()
        .background(Color.white)
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    private func section(_ title: String) -> some View {
        Text(title).font(Theme.font(19, .bold)).tracking(-0.4).foregroundStyle(Theme.text)
            .padding(.top, 30)
            .padding(.bottom, 12)
    }

    private func signed(_ value: Int64) -> String {
        value > 0 ? "+" + Money.format(value) : Money.format(value)
    }

    private func transferRow(_ transfer: ClearingReport.Transfer) -> InfoRow {
        transfer.debtorId == ownId
            ? InfoRow(label: "Участнику \(shortCode(transfer.creditorId))", value: "−" + Money.format(transfer.amount))
            : InfoRow(label: "От участника \(shortCode(transfer.debtorId))", value: "+" + Money.format(transfer.amount),
                      valueColor: Theme.done)
    }
}

// MARK: - Доступ приостановлен

/// Сообщение о том, что оператор приостановил участника. Передавать журнал при этом можно.
struct SuspendedView: View {
    let message: String
    var onBack: () -> Void

    var body: some View {
        ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Доступ приостановлен",
                     message: "\(message).\nОбратитесь к оператору. Отправлять платежи на сервер можно.",
                     onClose: onBack) {
            InfoCard(rows: [
                InfoRow(label: "Оплата без сети", value: "Не продлевается"),
                InfoRow(label: "Пополнение", value: "Недоступно"),
            ])
        } actions: {
            Button("К синхронизации", action: onBack).buttonStyle(.action())
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }
}
