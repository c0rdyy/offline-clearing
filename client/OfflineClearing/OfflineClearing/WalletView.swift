// «Кошелёк», главный экран (docs/05_Клиент.md, раздел 2; US-5; этап C9; новый дизайн —
// docs/12, шаг 3, кадры «Кошелёк · home», «Оплата · expired», «macOS · mac»).
// Остаток лимита на синей карточке, «Оплатить» и «Получить», карточка синхронизации
// и последние записи журнала. Без ключа синхронизации — предложение «Включить
// автосинхронизацию» (этап E6). Ошибка, которая требует человека, — красная плашка
// с повтором (этап E8). При запуске — предложение показать код незавершенной оплаты (US-4).
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

/// Куда ведут кнопки «Кошелька» внутри его стека навигации.
enum WalletRoute: Hashable {
    case pay, receive, sync
    case detail(Int64)
}

struct WalletView: View {
    @Binding var profile: ParticipantProfile?
    /// Переход в другой раздел: «Все записи» — журнал, аватар — профиль.
    var open: (AppSection) -> Void = { _ in }

    @Environment(\.scenePhase) private var scenePhase
    @State private var summary: AccountSummary?
    @State private var summaryError = ""
    @State private var recent: [JournalItem] = []
    /// Ключ синхронизации привязан и есть на устройстве: предложение включения не нужно.
    @State private var autoSyncEnabled = true
    @State private var route: WalletRoute?
    /// Незавершенная оплата при запуске (US-4).
    @State private var pending: OutgoingPayment?
    @State private var askPending = false
    @State private var checkedPending = false

    private var sync: AppSyncController { AppSyncController.shared }
    private var expired: Bool { summary?.expired == true }

    var body: some View {
        if let current = profile {
            content(current)
                .background(Color.white)
                .navigationDestination(item: $route) { destination(current, $0) }
                .refreshable {
                    _ = await sync.manual()
                    reload()
                }
                .onAppear {
                    reload()
                    checkPending()
                }
                .onChange(of: profile) { reload() }
                // Приложение могло запуститься в фоне на заблокированном iPhone (этап E9): тогда
                // журнал не читался. После разблокировки прочитать его заново.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { reload() }
                }
                // На macOS при возврате с экрана оплаты onAppear не вызывается снова:
                // сводку пересчитываем по уведомлению об изменении журнала.
                .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in reload() }
                // Незавершённая оплата (кадр «pending»): лист снизу поверх кошелька.
                .sheet(isPresented: $askPending) {
                    PendingPaymentSheet(payment: pending) {
                        askPending = false
                        route = .pay
                    } later: {
                        askPending = false
                    }
                }
        }
    }

    @ViewBuilder
    private func destination(_ profile: ParticipantProfile, _ route: WalletRoute) -> some View {
        switch route {
        case .pay:
            PayView(profile: profile)
        case .receive:
            ReceiveView(profile: profile)
        case .sync:
            SyncView(profile: profile) { self.profile = $0 }
        case .detail(let index):
            OperationDetailView(profile: profile, index: index) {
                self.route = nil
                open(.journal)
            }
        }
    }

    // MARK: iPhone

    #if os(iOS)
    private func content(_ profile: ParticipantProfile) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header(profile)
                    .padding(.top, 2)
                VStack(spacing: 13) {
                    attention
                    balanceCard
                    HStack(spacing: 11) { payButtons }
                }
                .padding(.top, 19)
                VStack(spacing: 13) {
                    if !autoSyncEnabled {
                        AutoSyncSection(profile: profile) { self.profile = $0 }
                    }
                    syncCard
                }
                .padding(.top, 19)
                HStack(alignment: .firstTextBaseline) {
                    Text("Журнал").textStyle(Theme.sectionTitle).foregroundStyle(Theme.text)
                    Spacer()
                    Button("Все записи") { open(.journal) }
                        .font(Theme.footnote).foregroundStyle(Theme.primary)
                        .buttonStyle(.plain)
                }
                .padding(.top, 26)
                recentList
                    .padding(.top, 14)
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, 24)
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    /// Аватар с именем слева и состояние сети справа.
    private func header(_ profile: ParticipantProfile) -> some View {
        HStack(spacing: 12) {
            Button { open(.profile) } label: {
                HStack(spacing: 12) {
                    InitialsAvatar(name: profile.name)
                    Text(profile.name)
                        .font(Theme.font(19, .bold)).tracking(-0.42)
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Открыть профиль")
            Spacer(minLength: 8)
            networkLabel
        }
        .frame(height: 42)
    }

    /// Последние три записи без капсул статуса, как в макете.
    @ViewBuilder
    private var recentList: some View {
        if recent.isEmpty {
            Text("Записей пока нет. Первые платежи появятся здесь, журнал доступен и без сети.")
                .font(Theme.footnote).foregroundStyle(Theme.secondary)
                .padding(.vertical, 12)
        } else {
            VStack(spacing: 0) {
                ForEach(Array(recent.prefix(3).enumerated()), id: \.element.id) { offset, item in
                    Button { route = .detail(item.index) } label: {
                        JournalRowView(item: item, subtitle: RuFormat.rowTime(item.createdAt), showStatus: false)
                    }
                    .buttonStyle(.plain)
                    Divider().overlay(Theme.line).padding(.leading, 52)
                }
            }
        }
    }
    #endif

    // MARK: Mac

    #if os(macOS)
    private func content(_ profile: ParticipantProfile) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    MacPageTitle(title: "Кошелёк")
                    Spacer()
                    networkLabel
                }
                attention.padding(.top, Theme.macTitleGap)
                HStack(alignment: .top, spacing: 25) {
                    VStack(spacing: 16) {
                        balanceCard
                        HStack(spacing: 16) { payButtons }
                    }
                    .frame(minWidth: 380, maxWidth: 470)
                    VStack(spacing: 11) {
                        InfoCard(rows: [
                            InfoRow(label: "Потрачено", value: Money.format(summary?.spent ?? 0)),
                            InfoRow(label: "Принято", value: Money.format(summary?.receivedTotal ?? 0)),
                            InfoRow(label: "Синхронизация", value: lastSyncShort),
                            InfoRow(label: "В очереди", value: RuFormat.records(summary?.unsyncedCount ?? 0)),
                        ])
                        Button { route = .sync } label: {
                            ActionLabel(sync.state.running ? "Синхронизация…" : "Синхронизировать", icon: .sync)
                        }
                        .buttonStyle(.action())
                    }
                    .frame(minWidth: 300, maxWidth: Theme.macSide)
                }
                .padding(.top, Theme.macTitleGap)
                if !autoSyncEnabled {
                    AutoSyncSection(profile: profile) { self.profile = $0 }
                        .frame(maxWidth: 470)
                        .padding(.top, 20)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("Последние операции").textStyle(Theme.sectionTitle).foregroundStyle(Theme.text)
                    Spacer()
                    Button("Весь журнал   ›") { open(.journal) }
                        .font(Theme.bodyBold).foregroundStyle(Theme.primary)
                        .buttonStyle(.plain)
                }
                .padding(.top, 52)
                MacJournalTable(items: Array(recent.prefix(5))) { route = .detail($0.index) }
                    .padding(.top, 20)
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, Theme.headerTop)
            .padding(.bottom, 32)
            .frame(maxWidth: Theme.macWidth + 2 * Theme.pagePadding, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var lastSyncShort: String {
        guard let at = summary?.lastSyncAt else { return "не было" }
        return RuFormat.rowTime(at)
    }
    #endif

    // MARK: Общие части

    /// «Без сети» или «В сети» (состояние последней попытки связи с узлом).
    private var networkLabel: some View {
        let connection = sync.connection
        let text: String
        switch connection {
        case .online: text = "В сети"
        case .noNetwork: text = "Без сети"
        case .nodeUnreachable: text = "Узел недоступен"
        }
        return HStack(spacing: 8) {
            AppIcon(icon: connection == .online ? .sync : .offline, size: 17)
            Text(text).font(Theme.footnote).tracking(-0.31)
        }
        .foregroundStyle(connection == .online ? Theme.secondary : Theme.queued)
        .animation(.easeOut(duration: 0.2), value: text)
    }

    @ViewBuilder
    private var balanceCard: some View {
        if let summary {
            BalanceCard(available: Money.format(summary.available),
                        caption: summary.expired ? "Сертификат истёк" : "из \(Money.format(summary.spendCap))",
                        validUntil: summary.expired ? "Обновите сертификат" : "До \(RuFormat.dayTime(summary.validUntil))")
        } else if !summaryError.isEmpty {
            NoticeCard(icon: .alert, text: summaryError, tone: .error)
        } else {
            BalanceCard(available: "…", caption: " ", validUntil: " ")
        }
    }

    @ViewBuilder
    private var payButtons: some View {
        Button { route = .pay } label: { ActionLabel("Оплатить", icon: .pay) }
            .buttonStyle(.action(.dark))
            .disabled(expired)
        Button { route = .receive } label: { ActionLabel("Получить", icon: .receive) }
            .buttonStyle(.action(.soft))
    }

    /// Ошибка, которая требует человека: журнал не совпадает, участник приостановлен.
    @ViewBuilder
    private var attention: some View {
        if let message = sync.state.attention {
            Button {
                Task { _ = await sync.manual() }
            } label: {
                NoticeCard(icon: .alert,
                           text: message + "\nАвтосинхронизация остановлена. Нажмите, чтобы повторить.",
                           tone: .error)
            }
            .buttonStyle(.plain)
            .disabled(sync.state.running)
        }
    }

    /// Карточка «Синхронизация»: когда была последняя и сколько записей ждут отправки.
    private var syncCard: some View {
        Button { route = .sync } label: {
            HStack(spacing: 17) {
                if sync.state.running {
                    ProgressView().controlSize(.small).frame(width: 23, height: 23)
                } else {
                    AppIcon(icon: .sync, size: 23).foregroundStyle(Theme.primary)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Синхронизация").font(Theme.bodyBold).tracking(-0.35).foregroundStyle(Theme.text)
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text(syncSubtitle).font(Theme.caption).tracking(-0.29)
                            .foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                AppIcon(icon: .chevron, size: 17).foregroundStyle(Theme.secondary)
            }
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 19))
            .contentShape(RoundedRectangle(cornerRadius: 19))
        }
        .buttonStyle(.plain)
    }

    /// «В 09:00 · 1 запись в очереди», «Нужен новый сертификат», «Синхронизация…».
    private var syncSubtitle: String {
        if sync.state.running { return "Синхронизация…" }
        if expired { return "Нужен новый сертификат" }
        // Подписанная оплата, код которой получатель ещё не принял (кадр «later»).
        if pending != nil { return "Оплата ждёт показа кода" }
        var parts: [String] = []
        if let at = summary?.lastSyncAt {
            parts.append(Calendar.current.isDateInToday(RuFormat.date(at))
                         ? "В \(RuFormat.time(at))" : RuFormat.dayTime(at))
        } else {
            parts.append("Ещё не было")
        }
        let queued = summary?.unsyncedCount ?? 0
        if queued > 0 {
            parts.append("\(RuFormat.records(queued)) в очереди")
        } else if let report = AppJournal.syncState.load().lastReport,
                  !recent.isEmpty, recent.allSatisfy({ $0.status == .cleared }) {
            parts.append("Клиринг № \(report.runId) завершён")
        } else {
            parts.append(recent.isEmpty ? "Записей нет" : "Все записи на сервере")
        }
        if !autoSyncEnabled { parts.append("вручную") }
        return parts.joined(separator: " · ")
    }

    // MARK: Данные

    private func reload() {
        guard let profile else {
            summary = nil
            return
        }
        autoSyncEnabled = AppSync.enabled(for: profile)
        do {
            let journal = try AppJournal.journal()
            summary = try AccountSummary.make(journal: journal,
                                              certificate: try profile.parsedCertificate(),
                                              lastSyncAt: AppJournal.lastSyncAt, now: AppJournal.now)
            recent = Array(try journal.items().prefix(5))
            pending = try? AppJournal.payer(for: profile).pending()
            summaryError = ""
        } catch {
            summary = nil
            summaryError = "\(error)"
        }
    }

    /// При запуске: если оплата подписана, но получатель её не принял, предложить её код.
    private func checkPending() {
        guard !checkedPending else { return }
        checkedPending = true
        guard let profile, let payment = try? AppJournal.payer(for: profile).pending() else { return }
        pending = payment
        askPending = true
    }
}

/// Лист «Незавершённая оплата» (кадр «Оплата · pending»): значок QR, пояснение,
/// «Показать код» и «Позже». Повторный показ кода лимит не уменьшает.
private struct PendingPaymentSheet: View {
    let payment: OutgoingPayment?
    var show: () -> Void
    var later: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            AppIcon(icon: .qr, size: 28)
                .foregroundStyle(Theme.primary)
                .frame(width: 56, height: 56)
                .background(Theme.primarySoft, in: Circle())
                .padding(.top, 28)
            Text("Незавершённая оплата")
                .textStyle(Theme.sectionTitle).foregroundStyle(Theme.text)
                .padding(.top, 18)
            Text(message)
                .font(Theme.row).tracking(-0.33).foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
            Button(action: show) { ActionLabel("Показать код", icon: .qr) }
                .buttonStyle(.action())
                .padding(.top, 24)
            Button("Позже", action: later)
                .font(Theme.bodyBold).foregroundStyle(Theme.text)
                .frame(maxWidth: .infinity, minHeight: 48)
                .buttonStyle(.plain)
                .padding(.top, 6)
        }
        .padding(.horizontal, Theme.pagePadding)
        .padding(.bottom, 12)
        #if os(macOS)
        .frame(width: 420)
        #endif
        .presentationDetents([.height(360)])
        .presentationCornerRadius(28)
        .presentationDragIndicator(.visible)
    }

    private var message: String {
        guard let payment else { return "Покажите получателю тот же QR-код." }
        let name = payment.payeeName ?? payment.payeeShortCode
        return "Вы уже подписали оплату \(Money.format(payment.transaction.amount)) для \(name). "
            + "Покажите тот же QR-код. Лимит повторно не уменьшится."
    }
}
