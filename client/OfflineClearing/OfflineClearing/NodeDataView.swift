// Экраны «Служебного» с данными узла: сертификат, последний клиринг и последняя синхронизация.
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

// MARK: - Сертификат

/// Сведения о сертификате и результат проверки подписи узла.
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
                            InfoRow(label: "Лимит", value: Money.format(cert.spendCap)),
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
            Button("К диагностике") { dismiss() }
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

    /// Разделяет шестнадцатеричную строку на пары символов.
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

// MARK: - Обмен с узлом

/// Номер и итоги последнего клиринга, результат последней синхронизации и техническая причина
/// последней ошибки.
struct NodeExchangeView: View {
    let profile: ParticipantProfile?

    @Environment(\.dismiss) private var dismiss
    @State private var state = SyncState()
    @State private var outcome: SyncOutcome?

    var body: some View {
        VStack(spacing: 0) {
            NavHeader(title: "Обмен с узлом") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    section("Последний клиринг")
                    InfoCard(rows: clearingRows)
                    section("Последняя синхронизация")
                    InfoCard(rows: syncRows)
                    if let error = AppErrors.last {
                        section("Последняя ошибка")
                        Text(RuFormat.dayTime(error.at))
                            .font(Theme.footnote).foregroundStyle(Theme.secondary)
                        Text(error.text)
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(Theme.secondary)
                            .textSelection(.enabled)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("К диагностике") { dismiss() }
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
        .onAppear(perform: load)
        .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in load() }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(Theme.font(19, .bold)).tracking(-0.4).foregroundStyle(Theme.text)
            .padding(.top, 30)
            .padding(.bottom, 12)
    }

    private var clearingRows: [InfoRow] {
        var rows: [InfoRow] = []
        if let report = state.lastReport {
            rows = [
                InfoRow(label: "Сеанс", value: "№ \(report.runId)"),
                InfoRow(label: "Завершён", value: RuFormat.dayTime(report.finishedAt)),
                InfoRow(label: "Нетто-позиция", value: Money.format(report.net)),
            ]
        } else {
            rows = [InfoRow(label: "Сеанс", value: "Ещё не было")]
        }
        if let next = BackgroundSyncPlan.clearingText(state.nextClearingAt) {
            rows.append(InfoRow(label: "Следующий клиринг", value: next))
        }
        return rows
    }

    private var syncRows: [InfoRow] {
        var rows = [InfoRow(label: "Время", value: state.lastSyncAt.map { RuFormat.dayTime($0) } ?? "Ещё не было")]
        if let receipt = state.lastReceipt.flatMap({ try? SyncReceipt(bytes: $0) }), let profile {
            let valid = receipt.signatureValid(nodePublicKey: profile.nodePublicKey)
            rows.append(InfoRow(label: "Подпись квитанции", value: valid ? "Проверена" : "Неверна",
                                valueColor: valid ? Theme.done : Theme.error))
            rows.append(InfoRow(label: "Всего записей на узле", value: "\(receipt.entryCount)"))
        }
        if let outcome {
            rows.append(InfoRow(label: "Отправлено записей", value: "\(outcome.sentEntries)"))
            rows.append(InfoRow(label: "Новых для узла", value: "\(outcome.stored)"))
            rows.append(InfoRow(label: "Уже были на узле", value: "\(outcome.duplicates)"))
            rows.append(InfoRow(label: "Отклонено", value: "\(outcome.rejected.count)"))
        }
        return rows
    }

    private func load() {
        state = AppJournal.syncState.load()
        // Число отправленных записей известно только до перезапуска приложения.
        outcome = AppSyncController.shared.lastOutcome
    }
}
