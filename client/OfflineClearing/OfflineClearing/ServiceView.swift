import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

/// «Служебное»: номера сертификата и клиринга, проверки сканера, ключа и журнала, замеры
/// и сброс регистрации.
///
/// На iPhone открывается из профиля или с экрана регистрации, на Mac из боковой панели.
struct ServiceView: View {
    @Binding var profile: ParticipantProfile?
    var showsBack = true

    private enum Route: Hashable { case certificate, exchange, scan, key, journal, measure, sync }

    /// Причина, по которой регистрацию нельзя сбросить.
    private struct ResetBlock: Equatable {
        let message: String
        let unsynced: Int
    }

    @Environment(\.dismiss) private var dismiss
    @State private var route: Route?
    @State private var confirmReset = false
    @State private var resetBlock: ResetBlock?
    @State private var resetError = ""

    var body: some View {
        Group {
            if let block = resetBlock {
                ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Сброс недоступен",
                             message: block.message, onClose: { resetBlock = nil }) {
                    if block.unsynced > 0 {
                        InfoCard(rows: [InfoRow(label: "Ждут отправки", value: RuFormat.payments(block.unsynced))])
                    }
                } actions: {
                    if block.unsynced > 0, profile != nil {
                        Button {
                            resetBlock = nil
                            route = .sync
                        } label: { ActionLabel("Синхронизировать", icon: .sync) }
                            .buttonStyle(.action())
                    } else {
                        Button("Понятно") { resetBlock = nil }.buttonStyle(.action())
                    }
                }
            } else {
                content
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .navigationDestination(item: $route) { route in
            switch route {
            case .certificate:
                if let profile { CertificateView(profile: profile) }
            case .exchange:
                NodeExchangeView(profile: profile)
            case .scan:
                ScanCheckView()
            case .key:
                DiagnosticList(title: "Ключ устройства") { DeviceKeySection(registered: profile != nil) }
            case .journal:
                JournalCheckView()
            case .measure:
                MeasureScreen()
            case .sync:
                if let current = profile {
                    SyncView(profile: current) { profile = $0 }
                }
            }
        }
        .alert("Сбросить регистрацию?", isPresented: $confirmReset) {
            Button("Сбросить", role: .destructive, action: reset)
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Ключ устройства и профиль будут удалены. Для новой регистрации понадобится новый код от оператора.")
        }
    }

    /// Действие кнопки «Назад». Для раздела боковой панели на Mac кнопка не нужна.
    private var backAction: (() -> Void)? {
        guard showsBack else { return nil }
        return { dismiss() }
    }

    private var content: some View {
        VStack(spacing: 0) {
            NavHeader(title: "Служебное", onLeading: backAction)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    #if os(macOS)
                    InfoCard(rows: infoRows).padding(.top, Theme.macTitleGap)
                    #else
                    InfoCard(rows: infoRows).padding(.top, 24)
                    #endif
                    VStack(spacing: 16) {
                        if profile != nil { link("Сертификат", icon: .shield, to: .certificate) }
                        link("Обмен с узлом", icon: .sync, to: .exchange)
                        link("Проверка сканера", icon: .scan, to: .scan)
                        link("Ключ устройства", icon: .lock, to: .key)
                        link("Проверка журнала", icon: .clock, to: .journal)
                        link("Замеры и самопроверка", icon: .service, to: .measure)
                    }
                    .padding(.top, 24)
                    if let profile {
                        Text("Участник \(profile.name) · \(shortCode(profile.participantId))")
                            .font(Theme.caption).foregroundStyle(Theme.secondary)
                            .padding(.top, 24)
                    }
                    if !resetError.isEmpty {
                        NoticeCard(icon: .alert, text: resetError, tone: .error).padding(.top, 12)
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if profile != nil {
                Button("Сбросить регистрацию") { confirmReset = true }
                    .buttonStyle(.action(.danger))
                    .actionsFrame()
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 16)
            }
        }
        .pageFrame()
        .background(Color.white)
    }

    private func link(_ title: String, icon: Icon, to destination: Route) -> some View {
        Button { route = destination } label: { ActionLabel(title, icon: icon) }
            .buttonStyle(.action(.outline))
    }

    /// Адрес узла, номера сертификата и клиринга, версия и размеры записей протокола.
    private var infoRows: [InfoRow] {
        var rows = [
            InfoRow(label: "Версия протокола", value: "\(protocolVersion)"),
            InfoRow(label: "Размер сертификата", value: bytes(Certificate.size)),
            InfoRow(label: "Размер транзакции", value: bytes(ClearingProtocol.Transaction.size)),
            InfoRow(label: "Размер кода транзакции", value: bytes(TransactionCode.size)),
        ]
        if let report = AppJournal.syncState.load().lastReport {
            rows.insert(InfoRow(label: "Последний клиринг", value: "№ \(report.runId)"), at: 0)
        }
        if let certificate = try? profile?.parsedCertificate() {
            rows.insert(InfoRow(label: "Сертификат", value: "№ \(certificate.serial)"), at: 0)
        }
        if let url = profile?.nodeURL {
            let host = url.host ?? url.absoluteString
            rows.insert(InfoRow(label: "Адрес узла", value: url.port.map { "\(host):\($0)" } ?? host), at: 0)
        }
        return rows
    }

    private func bytes(_ count: Int) -> String {
        RuFormat.plural(count, "байт", "байта", "байт")
    }

    /// Сбрасывает регистрацию, если в журнале нет незавершенной оплаты и неотправленных записей.
    ///
    /// Иначе они ушли бы от имени нового участника, и узел отклонил бы их.
    private func reset() {
        resetError = ""
        do {
            let unsynced = try AppJournal.journal().unsyncedCount()
            if let current = profile, try AppJournal.payer(for: current).pending() != nil {
                resetBlock = ResetBlock(message: "Сначала завершите оплату: покажите её код получателю.",
                                        unsynced: unsynced)
                return
            }
            guard unsynced == 0 else {
                resetBlock = ResetBlock(message: "Сначала синхронизируйтесь,\nиначе неотправленные платежи пропадут.",
                                        unsynced: unsynced)
                return
            }
            try deleteRegistration(profiles: AppProfile.store, keys: AppKeys.manager, syncKeys: AppKeys.syncManager)
            profile = nil
            AppNotifications.shared.registrationRemoved()
        } catch {
            resetError = "\(error)"
        }
    }
}

// MARK: - Проверки

/// Экран со списком проверок и своим заголовком.
struct DiagnosticList<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            NavHeader(title: title) { dismiss() }
            List { content() }
        }
        .background(Color.white)
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }
}

/// Проверка журнала: число записей и целостность цепочки хешей.
private struct JournalCheckView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var count = 0
    @State private var error: String?

    var body: some View {
        ResultScreen(stamp: ResultStamp(icon: error == nil ? .shield : .alert, tone: error == nil ? .success : .error),
                     title: "Проверка журнала",
                     message: error == nil ? "Проверка завершена." : "Цепочка журнала нарушена.",
                     onClose: { dismiss() }) {
            InfoCard(rows: [
                InfoRow(label: "Записей", value: "\(count)"),
                InfoRow(label: "Цепочка хешей", value: error == nil ? "Верна" : "Нарушена",
                        valueColor: error == nil ? Theme.text : Theme.error),
            ])
            if let error {
                Text(error).font(Theme.caption).foregroundStyle(Theme.error).padding(.top, 12)
            }
        } actions: {
            Button("К диагностике") { dismiss() }.buttonStyle(.action())
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .onAppear(perform: check)
    }

    private func check() {
        do {
            let journal = try AppJournal.journal()
            count = try journal.records().count
            _ = try journal.verifyChain()
            error = nil
        } catch {
            self.error = "\(error)"
        }
    }
}

/// Замеры скорости и самопроверка модуля протокола.
private struct MeasureScreen: View {
    @State private var results: [SelfCheck.Result] = []

    var body: some View {
        DiagnosticList(title: "Замеры и самопроверка") {
            MeasureSection()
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
                        AppIcon(icon: result.passed ? .check : .alert, size: 18)
                            .foregroundStyle(result.passed ? Theme.done : Theme.error)
                    }
                }
                Button("Проверить ещё раз") { results = SelfCheck.run() }
            }
            JournalSection()
        }
        .onAppear { results = SelfCheck.run() }
    }
}
