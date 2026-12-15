// Экран «Профиль» (docs/05_Клиент.md, раздел 2; US-7; этап C11): идентификатор,
// сведения о сертификате и пополнение резерва со свободного счета. Пополнение
// требует сети и подтверждения Face ID / Touch ID. Здесь же ручная синхронизация
// (В7, этап E8): экран «Синхронизация» с подробностями и отчетом о клиринге,
// и время следующего клиринга по расписанию (этап E9).
import SwiftUI
import ClearingProtocol
import ClientJournal
import ClientNetwork

struct ProfileView: View {
    let profile: ParticipantProfile
    var onProfileUpdated: (ParticipantProfile) -> Void

    @State private var current: ParticipantProfile?
    @State private var amountText = ""
    @State private var busy = false
    @State private var message = ""
    @State private var failed = false
    @State private var account: (balance: Int64, reserved: Int64)?

    private var shown: ParticipantProfile { current ?? profile }

    var body: some View {
        List {
            Section("Участник") {
                LabeledContent("Имя", value: shown.name)
                LabeledContent("Короткий код", value: shortCode(shown.participantId))
                Text(shown.participantId.uuidString.lowercased())
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                LabeledContent("Узел", value: shown.nodeURL.host ?? shown.nodeURL.absoluteString)
                LabeledContent("Зарегистрирован", value: date(shown.registeredAt))
            }

            Section {
                // Время следующего клиринга из последнего ответа узла (docs/10, п. 4.5; этап E9).
                if let clearing = BackgroundSyncPlan.clearingText(AppJournal.syncState.load().nextClearingAt) {
                    LabeledContent("Следующий клиринг", value: clearing)
                }
                NavigationLink {
                    SyncView(profile: shown) { updated in
                        current = updated
                        onProfileUpdated(updated)
                    }
                } label: {
                    Label("Синхронизация", systemImage: "arrow.triangle.2.circlepath")
                }
            } footer: {
                Text("Журнал уходит на узел сам. Здесь можно синхронизироваться вручную и посмотреть "
                     + "квитанцию и отчет о последнем клиринге.")
            }

            if let cert = try? shown.parsedCertificate() {
                Section("Сертификат") {
                    LabeledContent("Номер", value: "\(cert.serial)")
                    LabeledContent("Предел (spend_cap)", value: Money.format(cert.spendCap))
                    LabeledContent("Действует с", value: date(cert.validFrom))
                    LabeledContent("Действует до", value: date(cert.validUntil))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Открытый ключ устройства").font(.caption).foregroundStyle(.secondary)
                        Text(cert.publicKey.hex)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }

            Section {
                TextField("Сумма, ₽", text: $amountText)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                    .onSubmit(topUp)
                Button(busy ? "Пополнение…" : "Пополнить резерв", action: topUp)
                    .disabled(busy || amountText.isEmpty)
                if let account {
                    LabeledContent("Свободно на счете", value: Money.format(account.balance))
                    LabeledContent("Резерв", value: Money.format(account.reserved))
                }
                if !message.isEmpty {
                    Label(message, systemImage: failed ? "xmark.octagon.fill" : "checkmark.circle.fill")
                        .foregroundStyle(failed ? Color.red : Color.green)
                }
            } header: {
                Text("Пополнение резерва")
            } footer: {
                Text("Сумма переводится со свободного счета в резерв, узел выдает сертификат с большим "
                     + "пределом, и без сети можно потратить больше. Нужна сеть и подтверждение Face ID или Touch ID.")
            }
        }
        .navigationTitle("Профиль")
    }

    private func topUp() {
        guard !busy else { return }
        guard let amount = Money.parseRubles(amountText) else {
            show("Введите сумму в рублях, например 500", failed: true)
            return
        }
        busy = true
        show("Связь с узлом…", failed: false)
        let start = AppProfile.load() ?? shown
        Task { @MainActor in
            defer { busy = false }
            do {
                guard let key = try AppKeys.manager.load() else {
                    show("Ключ устройства не найден", failed: true)
                    return
                }
                let result = try await topUpReserve(client: NodeClient(baseURL: start.nodeURL),
                                                    profiles: AppProfile.store, profile: start,
                                                    signer: key, amount: amount)
                current = result.profile
                account = (result.balance, result.reserved)
                amountText = ""
                show("Резерв пополнен на \(Money.format(amount)), новый предел \(Money.format(result.certificate.spendCap))",
                     failed: false)
                onProfileUpdated(result.profile)
                AppJournal.notifyChanged()
            } catch {
                show("\(error)", failed: true)
            }
        }
    }

    private func show(_ text: String, failed: Bool) {
        message = text
        self.failed = failed
    }

    private func date(_ seconds: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .abbreviated, time: .shortened)
    }
}
