// Экран «Профиль» (docs/05_Клиент.md, раздел 2; US-7; этап C11). Новый дизайн —
// docs/12, шаг 9, кадры «Кошелёк · profile, key, reserve, topok, topfail»: имя и
// короткий код, узел, участник, регистрация, сертификат, автосинхронизация,
// следующий клиринг по расписанию (этап E9) и пополнение резерва. Пополнение
// требует сети и подтверждения Face ID / Touch ID. На iPhone справа вверху —
// вход в «Служебное» (на Mac оно в боковой панели).
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

struct ProfileView: View {
    @Binding var profile: ParticipantProfile?

    private enum Route: Hashable { case certificate, topUp, service }

    @State private var route: Route?
    @State private var autoSyncEnabled = true

    var body: some View {
        if let shown = profile {
            ScrollView {
                #if os(macOS)
                VStack(alignment: .leading, spacing: 0) {
                    MacPageTitle(title: "Профиль").padding(.top, Theme.headerTop)
                    HStack(alignment: .top, spacing: Theme.macGap) {
                        column(shown).frame(width: Theme.macColumn)
                        MacDetailsColumn(details: .hint("Пополнение резерва",
                                                        "Для пополнения резерва нужен интернет."))
                            .frame(width: Theme.macSide, alignment: .leading)
                    }
                    .padding(.top, Theme.macTitleGap)
                }
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                #else
                column(shown)
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 24)
                    .frame(maxWidth: 640, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                #endif
            }
            .background(Color.white)
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .navigationDestination(item: $route) { route in
                switch route {
                case .certificate:
                    CertificateView(profile: shown)
                case .topUp:
                    TopUpView(profile: shown) { profile = $0 }
                case .service:
                    ServiceView(profile: $profile)
                }
            }
            .onAppear { autoSyncEnabled = AppSync.enabled(for: shown) }
        }
    }

    private func column(_ shown: ParticipantProfile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header(shown)
            InfoCard(rows: participantRows(shown)).padding(.top, 26)
            if !autoSyncEnabled {
                AutoSyncSection(profile: shown) { updated in
                    profile = updated
                    autoSyncEnabled = true
                }
                .padding(.top, 16)
            }
            if let cert = try? shown.parsedCertificate() {
                Text("Сертификат № \(cert.serial)")
                    .font(Theme.font(19, .bold)).tracking(-0.4).foregroundStyle(Theme.text)
                    .padding(.top, 36)
                    .padding(.bottom, 14)
                InfoCard(rows: [
                    InfoRow(label: "Предел", value: Money.format(cert.spendCap)),
                    InfoRow(label: "Действует до", value: RuFormat.dayTime(cert.validUntil),
                            valueColor: cert.validUntil < AppJournal.now ? Theme.error : Theme.text),
                    InfoRow(label: "Открытый ключ", value: "Подробнее  ›", valueColor: Theme.primary) {
                        route = .certificate
                    },
                ])
            }
            Button { route = .topUp } label: { ActionLabel("Пополнить резерв", icon: .plus) }
                .buttonStyle(.action())
                .frame(maxWidth: 520)
                .padding(.top, 30)
        }
    }

    private func header(_ shown: ParticipantProfile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            #if os(iOS)
            HStack {
                Text("Профиль").textStyle(Theme.screenTitle).foregroundStyle(Theme.text)
                Spacer()
                CircleIconButton(icon: .service) { route = .service }
                    .accessibilityLabel("Служебное")
            }
            .padding(.top, 8)
            #endif
            // На Mac заголовок «Профиль» стоит над обеими колонками (body).
            HStack(spacing: 16) {
                InitialsAvatar(name: shown.name, size: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text(shown.name).font(Theme.font(22, .bold)).tracking(-0.5).foregroundStyle(Theme.text)
                    Text(shortCode(shown.participantId)).font(Theme.font(16, .bold)).foregroundStyle(Theme.primary)
                }
            }
            #if os(iOS)
            .padding(.top, 26)
            #endif
        }
    }

    private func participantRows(_ shown: ParticipantProfile) -> [InfoRow] {
        let id = shown.participantId.uuidString.uppercased().filter { $0 != "-" }
        var rows = [
            InfoRow(label: "Узел", value: shown.nodeURL.host ?? shown.nodeURL.absoluteString),
            InfoRow(label: "Участник", value: "\(id.prefix(4))…\(id.suffix(4))"),
            InfoRow(label: "Регистрация", value: RuFormat.dayTime(shown.registeredAt)),
        ]
        // Время следующего клиринга из последнего ответа узла (docs/10, п. 4.5; этап E9).
        if let clearing = BackgroundSyncPlan.clearingText(AppJournal.syncState.load().nextClearingAt) {
            rows.append(InfoRow(label: "Следующий клиринг", value: clearing))
        }
        return rows
    }
}

// MARK: - Сертификат

/// «Сертификат» (кадр «key»): номер, участник, предел, срок, открытый ключ устройства
/// и проверка подписи узла.
struct CertificateView: View {
    let profile: ParticipantProfile
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            NavHeader(title: "Сертификат") { dismiss() }
            ScrollView {
                if let cert = try? profile.parsedCertificate() {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Сертификат № \(cert.serial)")
                            .font(Theme.font(25, .bold)).tracking(-0.8).foregroundStyle(Theme.text)
                            .padding(.top, Theme.pageTop(30))
                        InfoCard(rows: [
                            InfoRow(label: "Участник", value: shortCode(cert.participantId)),
                            InfoRow(label: "Предел", value: Money.format(cert.spendCap)),
                            InfoRow(label: "Действует с", value: RuFormat.dayTime(cert.validFrom)),
                            InfoRow(label: "Действует до", value: RuFormat.dayTime(cert.validUntil)),
                        ])
                        .padding(.top, 20)
                        Text("Открытый ключ устройства")
                            .font(Theme.font(18, .bold)).tracking(-0.4).foregroundStyle(Theme.text)
                            .padding(.top, 36)
                        Text(Self.grouped(cert.publicKey.hex.uppercased()))
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(Theme.secondary)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
                            .padding(.top, 14)
                        let valid = cert.signatureValid(nodePublicKey: profile.nodePublicKey)
                        NoticeCard(icon: valid ? .shield : .alert,
                                   text: valid ? "Подпись узла проверена." : "Подпись узла не прошла проверку.",
                                   tone: valid ? .success : .error)
                            .padding(.top, 24)
                    }
                    .padding(.horizontal, Theme.pagePadding)
                } else {
                    NoticeCard(icon: .alert, text: "Сертификат не читается", tone: .error)
                        .padding(Theme.screenPadding)
                }
            }
            Button("К профилю") { dismiss() }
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

    /// «04 C7 AD 46 …» парами символов.
    private static func grouped(_ hex: String) -> String {
        var pairs: [String] = []
        var rest = Substring(hex)
        while !rest.isEmpty {
            pairs.append(String(rest.prefix(2)))
            rest = rest.dropFirst(2)
        }
        return pairs.joined(separator: " ")
    }
}

// MARK: - Пополнение резерва

/// «Пополнение резерва» (кадры «reserve», «topok», «topfail»): сумма, остаток без сети
/// после пополнения, «Пополнить резерв» с Face ID, затем экран результата.
struct TopUpView: View {
    let profile: ParticipantProfile
    var onProfileUpdated: (ParticipantProfile) -> Void

    private enum Outcome {
        case done(amount: Int64, result: TopUpResult, available: Int64?)
        case insufficient(amount: Int64, message: String)
        case failed(String)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var amountText = ""
    @State private var busy = false
    @State private var hint = ""
    @State private var outcome: Outcome?
    @State private var available: Int64?
    @FocusState private var focused: Bool

    private var report: ClearingReport? { AppJournal.syncState.load().lastReport }
    private var amount: Int64? { Money.parseRubles(amountText) }

    var body: some View {
        Group {
            if let outcome {
                result(outcome)
            } else {
                form
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .onAppear {
            available = try? AppJournal.payer(for: profile).available()
        }
    }

    private var form: some View {
        VStack(spacing: 0) {
            NavHeader(title: "Пополнение резерва") { dismiss() }
            ScrollView {
                VStack(spacing: 0) {
                    Text("Сумма пополнения").font(Theme.body).foregroundStyle(Theme.secondary)
                        .padding(.top, Theme.pageTop(40))
                    TextField("0 ₽", text: $amountText)
                        .font(Theme.font(54, .bold)).monospacedDigit()
                        .multilineTextAlignment(.center)
                        .textFieldStyle(.plain)
                        .foregroundStyle(Theme.text)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                        .focused($focused)
                        .onSubmit(topUp)
                        .padding(.top, 14)
                    if let available {
                        Text("Доступно без сети после пополнения")
                            .font(Theme.footnote).foregroundStyle(Theme.secondary)
                            .padding(.top, 16)
                        Text(Money.format(available + (amount ?? 0)))
                            .font(Theme.font(23, .bold)).monospacedDigit().foregroundStyle(Theme.primary)
                            .padding(.top, 8)
                    }
                    if let report {
                        InfoCard(rows: [
                            InfoRow(label: "Свободно на счёте", value: Money.format(report.balance)),
                            InfoRow(label: "Текущий резерв", value: Money.format(report.reserved)),
                            InfoRow(label: "Новый резерв", value: Money.format(report.reserved + (amount ?? 0))),
                        ])
                        .padding(.top, 34)
                        Text("Счёт и резерв — по итогам клиринга № \(report.runId), \(RuFormat.dayTime(report.finishedAt)).")
                            .font(Theme.caption).foregroundStyle(Theme.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 8)
                    }
                    NoticeCard(icon: .shield, text: "Узел переведёт сумму со счёта в резерв и выдаст новый сертификат.",
                               tone: .accent)
                        .padding(.top, 20)
                    if !hint.isEmpty {
                        Text(hint).font(Theme.caption).foregroundStyle(Theme.error).padding(.top, 12)
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
            }
            .scrollDismissesKeyboard(.interactively)
            Button(action: topUp) {
                if busy {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small).tint(.white)
                        Text("Связь с узлом…")
                    }
                } else {
                    ActionLabel("Пополнить резерв", icon: .faceid)
                }
            }
            .buttonStyle(.action())
            .disabled(busy || amount == nil)
            .actionsFrame()
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, 16)
        }
        .pageFrame()
        .background(Color.white)
        .onAppear { focused = true }
    }

    @ViewBuilder
    private func result(_ outcome: Outcome) -> some View {
        switch outcome {
        case let .done(amount, result, available):
            ResultScreen(stamp: ResultStamp(icon: .check, tone: .success), title: "Резерв пополнен",
                         message: "\(Money.format(amount)) переведены в резерв.\nНовый сертификат сохранён.",
                         onClose: { dismiss() }) {
                InfoCard(rows: [
                    InfoRow(label: "Резерв", value: Money.format(result.reserved)),
                    InfoRow(label: "Свободно на счёте", value: Money.format(result.balance)),
                    InfoRow(label: "Доступно без сети", value: available.map(Money.format) ?? "—"),
                ])
            } actions: {
                Button("К профилю") { dismiss() }.buttonStyle(.action())
            }
        case let .insufficient(amount, message):
            ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Недостаточно средств",
                         message: "Уменьшите сумму пополнения.\nСертификат и резерв не изменились.",
                         onClose: { dismiss() }) {
                VStack(spacing: 12) {
                    InfoCard(rows: [InfoRow(label: "Запрошено", value: Money.format(amount))])
                    Text(message).font(Theme.caption).foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.center)
                }
            } actions: {
                Button("Изменить сумму") { self.outcome = nil }.buttonStyle(.action())
            }
        case let .failed(message):
            ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Резерв не пополнен",
                         message: "\(message)\nСертификат и резерв не изменились.",
                         onClose: { dismiss() }) {
                Button("Изменить сумму") { self.outcome = nil }.buttonStyle(.action())
            }
        }
    }

    private func topUp() {
        guard !busy else { return }
        guard let amount else {
            hint = "Введите сумму в рублях, например 500"
            return
        }
        hint = ""
        busy = true
        let start = AppProfile.load() ?? profile
        Task { @MainActor in
            defer { busy = false }
            do {
                guard let key = try AppKeys.manager.load() else {
                    outcome = .failed("Ключ устройства не найден.")
                    return
                }
                let result = try await topUpReserve(client: NodeClient(baseURL: start.nodeURL),
                                                    profiles: AppProfile.store, profile: start,
                                                    signer: key, amount: amount)
                onProfileUpdated(result.profile)
                AppJournal.notifyChanged()
                let after = try? AppJournal.payer(for: result.profile).available()
                outcome = .done(amount: amount, result: result, available: after)
            } catch let error as NodeClientError where error.code == "insufficient_funds" {
                outcome = .insufficient(amount: amount, message: error.description)
            } catch {
                outcome = .failed("\(error)")
            }
        }
    }
}
