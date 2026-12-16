// Экран «Журнал» (US-5, этап C9; новый дизайн — docs/12, шаг 7, кадры «Журнал · journal,
// jdone», «Кошелёк · empty», «macOS · maclog»). Входящие и исходящие платежи по дням,
// новые сверху, со статусом «На устройстве / На сервере / Исполнена». Внизу —
// проверка цепочки entry_hash всего журнала. Круглая кнопка справа (на Mac — кнопка
// «Синхронизировать») открывает синхронизацию; потянуть список вниз — ручная
// синхронизация (В7, этап E8). Нажатие на строку — подробности платежа.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

struct JournalView: View {
    let profile: ParticipantProfile
    var onProfileUpdated: (ParticipantProfile) -> Void = { _ in }

    private enum Route: Hashable {
        case sync
        case detail(Int64)
    }

    @State private var items: [JournalItem] = []
    @State private var chainOK = true
    @State private var chainError = ""
    @State private var loaded = false
    /// Ошибка ручной синхронизации (автоматическая сетевые ошибки не показывает).
    @State private var syncError = ""
    @State private var route: Route?

    var body: some View {
        content
            .background(Color.white)
            .navigationDestination(item: $route) { route in
                switch route {
                case .sync:
                    SyncView(profile: profile, onProfileUpdated: onProfileUpdated)
                case let .detail(index):
                    OperationDetailView(profile: profile, index: index)
                }
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .onAppear(perform: load)
            .refreshable { await syncNow() }
            .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in load() }
    }

    // MARK: Вид

    #if os(macOS)
    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Журнал").font(Theme.font(32, .bold)).tracking(-1.3).foregroundStyle(Theme.text)
                    .padding(.top, 30)
                if loaded && items.isEmpty {
                    emptyState.padding(.top, 60)
                } else {
                    MacJournalTable(items: items) { route = .detail($0.index) }
                        .padding(.top, 36)
                    chainLine.padding(.top, 36)
                }
                syncErrorLine
                Button { route = .sync } label: { ActionLabel("Синхронизировать", icon: .sync) }
                    .buttonStyle(.action())
                    .frame(width: 276)
                    .padding(.top, 24)
            }
            .padding(.horizontal, 40)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    #else
    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Журнал").textStyle(Theme.screenTitle).foregroundStyle(Theme.text)
                    Spacer()
                    CircleIconButton(icon: .sync, tint: Theme.primary, background: Theme.primarySoft) {
                        route = .sync
                    }
                    .accessibilityLabel("Синхронизация")
                }
                .padding(.top, 8)
                syncErrorLine
                if loaded && items.isEmpty {
                    emptyState.padding(.top, 40)
                } else {
                    ForEach(days, id: \.title) { day in
                        Text(day.title)
                            .font(Theme.footnote).foregroundStyle(Theme.secondary)
                            .padding(.top, 30)
                            .padding(.bottom, 6)
                        ForEach(day.items) { item in
                            Button { route = .detail(item.index) } label: {
                                JournalRowView(item: item, subtitle: "\(RuFormat.time(item.createdAt))  ·  № \(item.seq)")
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if item.id != day.items.last?.id {
                                Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 52)
                            }
                        }
                    }
                    chainNotice.padding(.top, 30)
                }
            }
            .padding(.horizontal, Theme.screenPadding)
            .padding(.bottom, 24)
        }
    }
    #endif

    /// «Записей пока нет» (кадр «Кошелёк · empty»).
    private var emptyState: some View {
        VStack(spacing: 0) {
            ResultStamp(icon: .clock, tone: .success)
            Text("Записей пока нет")
                .textStyle(Theme.resultTitle).foregroundStyle(Theme.text)
                .padding(.top, 35)
            Text("Ваши первые платежи появятся здесь.\nЖурнал доступен и без сети.")
                .font(Theme.row).tracking(-0.33).foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center).lineSpacing(3)
                .padding(.top, 20)
        }
        .frame(maxWidth: .infinity)
    }

    /// Зеленая плашка «Целостность журнала проверена» или красная с причиной.
    private var chainNotice: some View {
        NoticeCard(icon: .shield, text: chainText, tone: chainOK ? .success : .error)
    }

    private var chainLine: some View {
        HStack(spacing: 10) {
            AppIcon(icon: .shield, size: 20)
            Text(chainOK ? "Цепочка из \(RuFormat.records(items.count)) проверена" : chainText)
                .font(Theme.bodyBold)
        }
        .foregroundStyle(chainOK ? Theme.done : Theme.error)
    }

    private var chainText: String {
        guard chainOK else { return "Цепочка журнала нарушена: \(chainError)" }
        let count = items.count
        let all = RuFormat.plural(count, "Единственная запись", "Все \(count) записи", "Все \(count) записей")
        return "Целостность журнала проверена. \(all) " + (count == 1 ? "на месте." : "связаны.")
    }

    @ViewBuilder
    private var syncErrorLine: some View {
        if !syncError.isEmpty {
            NoticeCard(icon: .alert, text: syncError, tone: .error)
                .padding(.top, 16)
        }
    }

    /// Записи по дням: «Сегодня, 16 декабря», «Вчера, 15 декабря», «12 декабря».
    private var days: [(title: String, items: [JournalItem])] {
        var result: [(title: String, items: [JournalItem])] = []
        for item in items {
            let title = RuFormat.dayHeader(item.createdAt)
            if result.last?.title == title {
                result[result.count - 1].items.append(item)
            } else {
                result.append((title, [item]))
            }
        }
        return result
    }

    // MARK: Данные

    /// Потянуть вниз: синхронизироваться вручную и показать новые статусы.
    private func syncNow() async {
        switch await AppSyncController.shared.manual() {
        case let .networkError(message, _)?, let .attention(message)?:
            syncError = message
        default:
            syncError = ""
        }
        load()
    }

    private func load() {
        do {
            let journal = try AppJournal.journal()
            items = try journal.items()
            try journal.verifyChain()
            chainOK = true
            chainError = ""
        } catch {
            chainOK = false
            chainError = "\(error)"
        }
        loaded = true
    }
}

// MARK: - Таблица Mac

/// Таблица журнала на Mac (кадры «macOS · mac, maclog»): шапка на #F4F5F9 высотой 48,
/// строки по 72 pt — контрагент, время и номер, сумма, статус и стрелка.
struct MacJournalTable: View {
    let items: [JournalItem]
    var onSelect: (JournalItem) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                header("Контрагент")
                header("Время")
                header("Сумма")
                header("Статус").frame(width: 170, alignment: .leading)
            }
            .padding(.horizontal, 18)
            .frame(height: 48)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
            ForEach(items) { item in
                Button { onSelect(item) } label: { row(item) }
                    .buttonStyle(.plain)
                Rectangle().fill(Theme.line).frame(height: 1)
            }
        }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(Theme.font(14, .bold)).foregroundStyle(Theme.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ item: JournalItem) -> some View {
        let incoming = item.direction == .incoming
        return HStack(spacing: 0) {
            Text(incoming ? "От \(item.counterparty)" : "Оплата \(item.counterparty)")
                .font(Theme.font(15, .bold)).foregroundStyle(Theme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(RuFormat.time(item.createdAt))   ·   № \(item.seq)")
                .font(Theme.row).monospacedDigit().foregroundStyle(Theme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text((incoming ? "+" : "−") + Money.format(item.amount))
                .font(Theme.row).monospacedDigit().foregroundStyle(incoming ? Theme.done : Theme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                StatusPill(status: item.status)
                Spacer()
                AppIcon(icon: .chevron, size: 17).foregroundStyle(Theme.secondary)
            }
            .frame(width: 170)
        }
        .padding(.horizontal, 18)
        .frame(height: 72)
        .contentShape(Rectangle())
    }
}

// MARK: - Подробности платежа

/// Подробности платежа (кадры «Журнал · detail*»): сумма, контрагент, время, номер
/// записи и путь записи — на устройстве, на сервере, исполнена.
struct OperationDetailView: View {
    let profile: ParticipantProfile
    let index: Int64
    /// «К журналу»: по умолчанию просто назад.
    var onJournal: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var item: JournalItem?
    @State private var error = ""
    /// Последнюю свою оплату можно показать снова, если «Получатель принял»
    /// нажали раньше, чем получатель отсканировал код.
    @State private var canReopen = false
    @State private var reopened: OutgoingPayment?

    var body: some View {
        VStack(spacing: 0) {
            NavHeader(title: item.map { "Платёж № \($0.seq)" } ?? "Платёж") { dismiss() }
            ScrollView {
                if let item {
                    details(item)
                } else if !error.isEmpty {
                    NoticeCard(icon: .alert, text: error, tone: .error).padding(.top, 40)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 12) {
                if canReopen {
                    Button(action: reopen) { ActionLabel("Показать QR-код снова", icon: .qr) }
                        .buttonStyle(.action(.softAccent))
                }
                Button {
                    if let onJournal { onJournal() } else { dismiss() }
                } label: { ActionLabel("К журналу", icon: .clock) }
                    .buttonStyle(.action())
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
        .onAppear(perform: load)
        .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in load() }
        .navigationDestination(isPresented: Binding(get: { reopened != nil },
                                                    set: { if !$0 { reopened = nil } })) {
            if let payment = reopened {
                PaymentCodeView(payment: payment, onClose: { reopened = nil }) {
                    if let payer = try? AppJournal.payer(for: profile) { payer.confirm(payment) }
                    reopened = nil
                    AppJournal.notifyChanged()
                }
            }
        }
    }

    /// Снова открыть код: та же подписанная транзакция, лимит не уменьшается.
    private func reopen() {
        guard let item, let payer = try? AppJournal.payer(for: profile) else { return }
        do {
            reopened = try payer.reopen(seq: item.seq)
            if reopened == nil { error = "Код этого платежа показать нельзя: после него была другая оплата." }
        } catch {
            self.error = "\(error)"
        }
    }

    private func details(_ item: JournalItem) -> some View {
        let incoming = item.direction == .incoming
        return VStack(spacing: 0) {
            Text((incoming ? "+" : "−") + Money.format(item.amount))
                .font(Theme.font(42, .bold)).tracking(-1.7).monospacedDigit()
                .foregroundStyle(incoming ? Theme.done : Theme.text)
                .padding(.top, 76)
            Text("\(incoming ? "Плательщик" : "Получатель") · \(item.counterparty)")
                .font(Theme.font(18)).foregroundStyle(Theme.secondary)
                .padding(.top, 14)
            InfoCard(rows: [
                InfoRow(label: "Время", value: RuFormat.dayTime(item.createdAt)),
                InfoRow(label: "Запись в журнале", value: "\(item.index)"),
            ])
            .padding(.top, 40)
            VStack(alignment: .leading, spacing: 0) {
                stage("На устройстве", done: true, doneText: "Запись сохранена в журнале", waitText: "")
                stage("На сервере", done: item.status != .unsynced,
                      doneText: "Квитанция узла подтверждена", waitText: "Ожидает синхронизации")
                stage("Исполнена", done: item.status == .cleared,
                      doneText: "Расчёт завершён", waitText: "Ожидает клиринга")
            }
            .padding(.top, 34)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.screenPadding)
    }

    /// Этап пути: зеленая галочка и черный заголовок или серые часы.
    private func stage(_ title: String, done: Bool, doneText: String, waitText: String) -> some View {
        HStack(alignment: .top, spacing: 22) {
            AppIcon(icon: done ? .check : .clock, size: 16)
                .foregroundStyle(done ? Theme.done : Theme.secondary)
                .frame(width: 36, height: 36)
                .background(done ? Theme.doneSoft : Theme.surface, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Theme.font(17, .bold)).tracking(-0.37)
                    .foregroundStyle(done ? Theme.text : Theme.secondary)
                Text(done ? doneText : waitText).font(Theme.footnote).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 12)
        .frame(minHeight: 81, alignment: .top)
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? "выполнено" : "ожидает")
    }

    private func load() {
        do {
            item = try AppJournal.journal().items().first { $0.index == index }
            error = item == nil ? "Запись № \(index) не найдена" : ""
            if let item, item.direction == .outgoing, item.status != .cleared,
               let payer = try? AppJournal.payer(for: profile) {
                canReopen = payer.canReopen(seq: item.seq) && (try? payer.pending()) == nil
            } else {
                canReopen = false
            }
        } catch {
            self.error = "\(error)"
        }
    }
}
