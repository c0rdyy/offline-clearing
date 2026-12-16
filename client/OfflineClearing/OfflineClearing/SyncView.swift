// Экран «Синхронизация» (docs/05_Клиент.md, раздел 2; US-6; этап C10). Новый дизайн —
// docs/12, шаг 8, кадры «Журнал и расчёт · sync, sending, fail, receipt, suspended,
// past, report»: очередь записей, передача журнала, «Узел недоступен», «Журнал принят»
// с квитанцией и новым сертификатом, «Оплата недоступна» при приостановке и экран
// «Итоги клиринга». Обычно журнал уходит сам (В7, этап E8), здесь — ручная
// синхронизация и подробности. Запросы подписывает ключ синхронизации без
// подтверждения (этап E6); если его нет, ключ платежей: одно подтверждение
// Face ID / Touch ID на каждый пакет до 500 записей.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

struct SyncView: View {
    let profile: ParticipantProfile
    /// Новый сертификат сохранен в профиле: главный экран берет обновленный профиль.
    var onProfileUpdated: (ParticipantProfile) -> Void

    private enum Phase: Equatable {
        case idle
        case failed(String)
        case attention(String)
        case done
    }

    @Environment(\.dismiss) private var dismiss
    @State private var outcome: SyncOutcome?
    @State private var phase = Phase.idle
    @State private var unsynced = 0
    @State private var state = SyncState()
    @State private var showReport = false
    @State private var showSuspended = false

    private var busy: Bool { AppSyncController.shared.state.running }

    var body: some View {
        VStack(spacing: 0) {
            NavHeader(title: "Синхронизация") { dismiss() }
            ScrollView {
                VStack(spacing: 0) {
                    ResultStamp(icon: stampIcon, tone: stampTone)
                        .padding(.top, 40)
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
                        InfoCard(rows: resultRows(outcome)).padding(.top, 12)
                        ForEach(outcome.rejected, id: \.index) { item in
                            NoticeCard(icon: .alert, text: "Запись \(item.index) отклонена: \(item.message)",
                                       tone: .error)
                                .padding(.top, 12)
                        }
                    }
                    if state.lastReport != nil && phase != .done {
                        Button { showReport = true } label: { ActionLabel(reportTitle, icon: .clock) }
                            .buttonStyle(.action(.outline))
                            .padding(.top, 16)
                    }
                }
                .padding(.horizontal, Theme.screenPadding)
                .padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 12) {
                if phase == .done, outcome?.newReport != nil {
                    Button { showReport = true } label: { ActionLabel("Итоги клиринга", icon: .clock) }
                        .buttonStyle(.action(.softAccent))
                }
                mainButton
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, Theme.screenPadding)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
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
            SuspendedView(message: outcome?.suspendedMessage) { showSuspended = false }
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
        if busy { return "Передача журнала" }
        switch phase {
        case .failed: return "Узел недоступен"
        case .attention: return "Нужно ваше внимание"
        case .done: return "Журнал принят"
        case .idle: return unsynced > 0 ? "\(RuFormat.records(unsynced)) в очереди" : "Очередь пуста"
        }
    }

    private var message: String {
        if busy {
            return unsynced > 0
                ? "Отправляем \(RuFormat.records(unsynced)) одним пакетом.\nОжидаем подписанную квитанцию."
                : "Запрашиваем у узла новый сертификат\nи итоги клиринга."
        }
        switch phase {
        case .failed(let reason):
            return "Записи остались на устройстве.\nПовторите попытку, когда появится сеть.\n\(reason)"
        case .attention(let reason):
            return reason
        case .done:
            if let outcome, outcome.newReport != nil {
                return "Подпись квитанции проверена.\nПолучены итоги нового клиринга."
            }
            return "Подпись квитанции проверена.\nОжидаем клиринга."
        case .idle:
            return unsynced > 0
                ? "Подключитесь к сети, чтобы передать\nзаписи и обновить сертификат."
                : "Все записи на сервере. Синхронизация\nобновит сертификат и итоги клиринга."
        }
    }

    private var mainRows: [InfoRow] {
        [
            InfoRow(label: "Узел", value: profile.nodeURL.host ?? profile.nodeURL.absoluteString),
            InfoRow(label: "Последняя синхронизация", value: state.lastSyncAt.map(lastSync) ?? "Ещё не было"),
            InfoRow(label: "В очереди", value: unsynced > 0 ? RuFormat.records(unsynced) : "0"),
        ]
    }

    private func resultRows(_ outcome: SyncOutcome) -> [InfoRow] {
        var rows = [
            InfoRow(label: "Отправлено записей", value: "\(outcome.acceptedCount) из \(outcome.sentEntries)"),
            InfoRow(label: "Новых для узла", value: "\(outcome.stored)"),
            InfoRow(label: "Уже были на узле", value: "\(outcome.duplicates)"),
        ]
        if let cert = outcome.certificate {
            rows.append(InfoRow(label: "Новый сертификат", value: "№ \(cert.serial)"))
            rows.append(InfoRow(label: "Действует до", value: RuFormat.dayTime(cert.validUntil)))
        }
        return rows
    }

    private var reportTitle: String {
        guard let report = state.lastReport else { return "Последний клиринг" }
        return "Последний клиринг № \(report.runId)"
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
            // Оператор приостановил оплату: сертификат не выдан (кадр «suspended»).
            if result.suspendedMessage != nil { showSuspended = true }
        case let .networkError(message, _)?:
            phase = .failed(message)
        case let .attention(message)?:
            phase = .attention(message)
            if let updated = AppProfile.load() { onProfileUpdated(updated) }
        case .queued?:
            // Автосинхронизация уже идет; ручная пройдет сразу после нее.
            phase = .idle
        case .skipped?, nil:
            phase = .attention("Устройство не зарегистрировано")
        }
    }

    private func refresh() {
        state = AppJournal.syncState.load()
        unsynced = (try? AppJournal.journal().unsyncedCount()) ?? 0
        if outcome == nil, let last = AppSyncController.shared.lastOutcome {
            outcome = last
        }
    }
}

// MARK: - Итоги клиринга

/// «Итоги клиринга» (кадры «past», «report»): синяя карточка сеанса с итогом,
/// позиция (заплачено, получено, итог), состояние счета после расчета и переводы.
struct ClearingReportView: View {
    let report: ClearingReport
    let ownId: UUID
    /// Сколько записей журнала стали исполненными; nil — неизвестно (старый отчет).
    var clearedCount: Int?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            NavHeader(title: "Итоги клиринга") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Сеанс № \(report.runId)").font(Theme.body)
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
                    .background {
                        ZStack {
                            Theme.primary
                            Image("BalanceWave").resizable().scaledToFill()
                        }
                        .clipShape(RoundedRectangle(cornerRadius: Theme.balanceRadius))
                    }
                    .padding(.top, 26)
                    section("Позиция")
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
                        Text("Исполнено записей · \(clearedCount)")
                            .font(Theme.font(14, .bold)).foregroundStyle(Theme.done)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    }
                }
                .padding(.horizontal, Theme.screenPadding)
                .padding(.bottom, 16)
            }
            Button { dismiss() } label: { ActionLabel("Готово", icon: .check) }
                .buttonStyle(.action())
                .frame(maxWidth: 520)
                .padding(.horizontal, Theme.screenPadding)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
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

// MARK: - Оплата приостановлена

/// «Оплата недоступна» (кадр «suspended»): оператор приостановил оплату, сертификат
/// не выдан, но журнал на сервер передавать можно.
struct SuspendedView: View {
    let message: String?
    var onBack: () -> Void

    var body: some View {
        ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Оплата недоступна",
                     message: message ?? "Оператор приостановил оплату.\nВы можете передать журнал на сервер.",
                     onClose: onBack) {
            InfoCard(rows: [
                InfoRow(label: "Сертификат", value: "Не выдан"),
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
