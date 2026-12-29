import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

/// Экраны, которые открываются с главного экрана.
enum WalletRoute: Hashable {
    case pay, receive, sync
    case detail(Int64)
}

/// Главный экран: остаток для оплаты без сети, основные действия и последние записи журнала.
///
/// При запуске предлагает показать код незавершенной оплаты.
struct WalletView: View {
    @Binding var profile: ParticipantProfile?
    /// Открывает другой раздел приложения.
    var open: (AppSection) -> Void = { _ in }

    @Environment(\.scenePhase) private var scenePhase
    @State private var summary: AccountSummary?
    @State private var summaryError = ""
    @State private var recent: [JournalItem] = []
    /// Есть ли на устройстве ключ синхронизации. Если его нет, предлагается включить
    /// автосинхронизацию.
    @State private var autoSyncEnabled = true
    @State private var route: WalletRoute?
    /// Незавершенная оплата, найденная при запуске.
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
                // Если приложение запустилось в фоне на заблокированном iPhone, журнал прочитать
                // не удалось. Читаем его снова после разблокировки.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { reload() }
                }
                // На macOS onAppear не вызывается при возврате с экрана оплаты, поэтому остаток
                // обновляется по уведомлению об изменении журнала.
                .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in reload() }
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
                    Button("Все платежи") { open(.journal) }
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

    /// Имя участника и состояние сети.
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

    /// Последние записи журнала.
    @ViewBuilder
    private var recentList: some View {
        if recent.isEmpty {
            Text("Платежей пока нет. Они появятся здесь, журнал доступен и без сети.")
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
                            InfoRow(label: "Ждут отправки", value: RuFormat.payments(summary?.unsyncedCount ?? 0)),
                            InfoRow(label: "Ждут зачисления", value: RuFormat.payments(summary?.awaitingCount ?? 0)),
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
                    Text("Последние платежи").textStyle(Theme.sectionTitle).foregroundStyle(Theme.text)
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

    /// Состояние связи с узлом.
    private var networkLabel: some View {
        let connection = sync.connection
        let text: String
        switch connection {
        case .online: text = "В сети"
        case .noNetwork: text = "Без сети"
        case .nodeUnreachable:
            #if os(macOS)
            text = "Нет связи с сервером"
            #else
            text = "Нет связи"
            #endif
        }
        return HStack(spacing: 8) {
            AppIcon(icon: connection == .online ? .sync : .offline, size: 17)
            Text(text).font(Theme.footnote).tracking(-0.31)
        }
        .foregroundStyle(connection == .online ? Theme.secondary : Theme.queued)
        .animation(.easeOut(duration: 0.2), value: text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(connection == .nodeUnreachable ? "Нет связи с сервером" : text)
    }

    @ViewBuilder
    private var balanceCard: some View {
        if let summary {
            if summary.expired {
                BalanceCard(title: "Оплата без сети приостановлена", available: Money.format(summary.available),
                            caption: "остаток из \(Money.format(summary.spendCap))",
                            validUntil: "Нужна синхронизация", icon: .sync)
            } else {
                BalanceCard(available: Money.format(summary.available),
                            caption: "из \(Money.format(summary.spendCap))",
                            validUntil: "Действует до \(RuFormat.dayTime(summary.validUntil))")
            }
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

    /// Ошибка, которую может устранить только человек, например приостановка участника.
    @ViewBuilder
    private var attention: some View {
        if let message = sync.state.attention {
            Button {
                Task { _ = await sync.manual() }
            } label: {
                NoticeCard(icon: .alert,
                           text: message + ".\nАвтосинхронизация остановлена. Нажмите, чтобы повторить.",
                           tone: .error)
            }
            .buttonStyle(.plain)
            .disabled(sync.state.running)
        }
    }

    /// Время последней синхронизации и что происходит с платежами.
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
                            .foregroundStyle(Theme.secondary).lineLimit(2)
                            .multilineTextAlignment(.leading)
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

    /// Короткое описание состояния синхронизации.
    private var syncSubtitle: String {
        if sync.state.running { return "Синхронизация…" }
        if expired { return "Синхронизируйтесь, чтобы платить" }
        // Оплата подписана, но ее код еще не показан получателю.
        if pending != nil { return "Оплата ждёт показа кода" }
        var parts: [String] = []
        if let at = summary?.lastSyncAt {
            parts.append(Calendar.current.isDateInToday(RuFormat.date(at))
                         ? "В \(RuFormat.time(at))" : RuFormat.dayTime(at))
        } else {
            parts.append("Ещё не было")
        }
        if let summary { parts.append(summary.paymentsText) }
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
                                              lastSyncAt: AppJournal.lastSyncAt,
                                              rejected: AppJournal.rejectedIndexes, now: AppJournal.now)
            recent = Array(try journal.items(rejected: AppJournal.rejectedIndexes).prefix(5))
            pending = try? AppJournal.payer(for: profile).pending()
            summaryError = ""
        } catch {
            summary = nil
            summaryError = AppErrors.text(error)
        }
    }

    /// Один раз за запуск предлагает показать код подписанной, но не завершенной оплаты.
    private func checkPending() {
        guard !checkedPending else { return }
        checkedPending = true
        guard let profile, let payment = try? AppJournal.payer(for: profile).pending() else { return }
        pending = payment
        askPending = true
    }
}

/// Окно с предложением показать код незавершенной оплаты. Остаток при этом не меняется.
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
