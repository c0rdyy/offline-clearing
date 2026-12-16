// Главный экран (docs/05_Клиент.md, раздел 2; US-5; этап C9). До регистрации —
// форма регистрации. После — остаток лимита, срок сертификата, время последней
// синхронизации, число несинхронизированных записей и кнопки «Оплатить»,
// «Получить», «Журнал», «Профиль». Без ключа синхронизации — предложение
// «Включить автосинхронизацию» (этап E6). Вместо кнопки «Синхронизировать» —
// строка состояния автосинхронизации и баннер ошибок, которые требуют человека
// (этап E8); ручная синхронизация — в журнале и профиле. Сверху любого экрана —
// баннер «Платеж исполнен», если клиринг прошел, пока приложение открыто (этап E10).
// Проверки этапов C1–C6 — в «Служебном».
// Шаг 2 нового дизайна (docs/12): экран стал вкладкой «Кошелёк» внутри RootView;
// стек навигации, баннер исполнения и профиль — в RootView, «Журнал» и «Профиль» —
// вкладки. Новый вид главного экрана — шаг 3.
import SwiftUI
import Combine
import ClearingProtocol
import ClientJournal
import ClientNetwork

struct ContentView: View {
    @Binding var profile: ParticipantProfile?
    @Environment(\.scenePhase) private var scenePhase
    @State private var summary: AccountSummary?
    @State private var summaryError = ""
    /// Ключ синхронизации привязан и есть на устройстве: предложение включения не нужно.
    @State private var autoSyncEnabled = true
    /// Незавершенная оплата при запуске (US-4) и переход к ее коду.
    @State private var pending: OutgoingPayment?
    @State private var askPending = false
    @State private var showPay = false
    @State private var checkedPending = false

    var body: some View {
        List {
            if let profile {
                attentionSection
                summarySection(profile)
                if !autoSyncEnabled {
                    AutoSyncSection(profile: profile) { updated in
                        self.profile = updated
                    }
                }
                actions(profile)
            } else {
                RegistrationSection(profile: $profile)
            }
            // На Mac «Служебное» — в боковой панели; на iPhone до шага 9 — здесь.
            if profileMissingOrPhone {
                Section {
                    NavigationLink {
                        ServiceView(profile: $profile)
                    } label: {
                        Label("Служебное", systemImage: "wrench.and.screwdriver")
                    }
                }
            }
        }
        .navigationTitle(profile?.name ?? "Взаиморасчеты")
        .navigationDestination(isPresented: $showPay) {
            if let profile { PayView(profile: profile) }
        }
        .alert("Незавершенная оплата", isPresented: $askPending, presenting: pending) { _ in
            Button("Показать код") { showPay = true }
            Button("Позже", role: .cancel) {}
        } message: { payment in
            Text("\(Money.format(payment.transaction.amount)) получателю "
                 + "\(payment.payeeName ?? payment.payeeShortCode) подписано, но не завершено. "
                 + "Показать тот же QR-код получателю?")
        }
        .refreshable { reload() }
        .onAppear {
            reload()
            checkPending()
        }
        .onChange(of: profile) { reload() }
        // Приложение могло запуститься в фоне на заблокированном iPhone (этап E9): тогда
        // журнал не читался. После разблокировки прочитать его заново (профиль — в RootView).
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
        // На macOS при возврате с экрана оплаты onAppear не вызывается снова:
        // сводку пересчитываем по уведомлению об изменении журнала.
        .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in
            reload()
        }
    }

    // MARK: Разделы

    @ViewBuilder
    private func summarySection(_ profile: ParticipantProfile) -> some View {
        Section {
            if let summary {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Можно потратить без сети").font(.subheadline).foregroundStyle(.secondary)
                    Text(Money.format(summary.available))
                        .font(.system(size: 40, weight: .bold))
                        .foregroundStyle(summary.expired ? Color.secondary : Color.primary)
                    Text("из \(Money.format(summary.spendCap)), потрачено \(Money.format(summary.spent))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                LabeledContent("Сертификат") {
                    Text(summary.timeLeftText).foregroundStyle(certificateColor(summary))
                }
                LabeledContent("Действует до", value: date(summary.validUntil))
                syncStatusRow
                LabeledContent("Не синхронизировано") {
                    Text("\(summary.unsyncedCount)")
                        .foregroundStyle(summary.unsyncedCount > 0 ? Color.orange : Color.secondary)
                }
                if summary.receivedTotal > 0 {
                    LabeledContent("Принято", value: Money.format(summary.receivedTotal))
                }
                if summary.expired {
                    Text("Сертификат истек: платить нельзя, нужна синхронизация с узлом")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            } else if !summaryError.isEmpty {
                Label(summaryError, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
        }
    }

    /// Строка состояния синхронизации; без ключа синхронизации — время последней ручной.
    private var syncStatusRow: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let sync = AppSyncController.shared
            HStack(spacing: 8) {
                if sync.state.running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: sync.state.offline ? "wifi.slash" : "checkmark.icloud")
                        .foregroundStyle(sync.state.offline ? Color.orange : Color.secondary)
                }
                Text(autoSyncEnabled ? sync.statusText(now: context.date)
                                     : "Синхронизация вручную: " + lastManualSync)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var lastManualSync: String {
        summary?.lastSyncAt.map(date) ?? "еще не было"
    }

    /// Баннер ошибки, которая требует человека (журнал не совпадает, участник приостановлен).
    @ViewBuilder
    private var attentionSection: some View {
        if let message = AppSyncController.shared.state.attention {
            Section {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Button("Повторить синхронизацию") {
                    Task { await AppSyncController.shared.manual() }
                }
                .disabled(AppSyncController.shared.state.running)
            } footer: {
                Text("Автосинхронизация остановлена до устранения причины. Если ошибка повторяется, "
                     + "обратитесь к оператору узла.")
            }
        }
    }

    private func actions(_ profile: ParticipantProfile) -> some View {
        Section {
            NavigationLink {
                PayView(profile: profile)
            } label: {
                Label("Оплатить", systemImage: "arrow.up.forward.circle")
            }
            .disabled(summary?.expired == true)
            NavigationLink {
                ReceiveView(profile: profile)
            } label: {
                Label("Получить", systemImage: "qrcode")
            }
        }
    }

    private var profileMissingOrPhone: Bool {
        #if os(macOS)
        return profile == nil
        #else
        return true
        #endif
    }

    // MARK: Данные

    private func reload() {
        guard let profile else {
            summary = nil
            return
        }
        autoSyncEnabled = AppSync.enabled(for: profile)
        do {
            summary = try AccountSummary.make(journal: try AppJournal.journal(),
                                              certificate: try profile.parsedCertificate(),
                                              lastSyncAt: AppJournal.lastSyncAt, now: AppJournal.now)
            summaryError = ""
        } catch {
            summary = nil
            summaryError = "\(error)"
        }
    }

    /// При запуске: если оплата подписана, но не закрыта «Готово», предложить ее код.
    private func checkPending() {
        guard !checkedPending else { return }
        checkedPending = true
        guard let profile, let payment = try? AppJournal.payer(for: profile).pending() else { return }
        pending = payment
        askPending = true
    }

    private func certificateColor(_ summary: AccountSummary) -> Color {
        if summary.expired { return .red }
        return summary.secondsLeft < 86_400 ? .orange : .secondary
    }

    private func date(_ seconds: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .abbreviated, time: .shortened)
    }
}

#Preview {
    NavigationStack {
        ContentView(profile: .constant(AppProfile.load()))
    }
}
