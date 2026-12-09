// Регистрация по коду оператора (US-1, этап C4). Сейчас это раздел временного
// экрана; на этапе C9 он станет первым экраном приложения до регистрации.
import SwiftUI
import ClearingProtocol
import ClientCrypto
import ClientNetwork

enum AppProfile {
    static let store = ProfileStore(store: KeychainStore())

    static func load() -> ParticipantProfile? { try? store.load() }

    static var defaultNodeAddress: String {
        #if os(macOS)
        return "localhost"
        #else
        return ""
        #endif
    }
}

struct RegistrationSection: View {
    @Binding var profile: ParticipantProfile?

    @AppStorage("nodeAddress") private var nodeAddress = AppProfile.defaultNodeAddress
    @State private var name = ""
    @State private var code = ""
    @State private var reserve = ""
    @State private var busy = false
    @State private var message = ""
    @State private var failed = false
    @State private var confirmReset = false

    var body: some View {
        if let profile {
            registered(profile)
        } else {
            form
        }
    }

    private var form: some View {
        Section {
            TextField("Адрес узла, например 192.168.1.10", text: $nodeAddress)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
            TextField("Имя для получения платежей", text: $name)
            TextField("Код регистрации", text: $code)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
            TextField("Сумма резерва, ₽", text: $reserve)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
            Button(busy ? "Регистрация…" : "Зарегистрироваться", action: register)
                .disabled(busy)
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(failed ? .red : .secondary)
            }
        } header: {
            Text("Регистрация")
        } footer: {
            Text("Код выдает оператор узла вместе с открытием счета. Резерв переводится со счета, "
                 + "и в его пределах можно платить без сети. Подпись запроса подтверждается Face ID или Touch ID.")
        }
    }

    private func registered(_ profile: ParticipantProfile) -> some View {
        Section("Участник") {
            NavigationLink {
                PayView(profile: profile)
            } label: {
                Label("Оплатить", systemImage: "arrow.up.forward.circle")
            }
            NavigationLink {
                ReceiveView(profile: profile)
            } label: {
                Label("Получить", systemImage: "qrcode")
            }
            LabeledContent("Имя", value: profile.name)
            LabeledContent("Короткий код", value: shortCode(profile.participantId))
            Text(profile.participantId.uuidString.lowercased())
                .font(.caption.monospaced())
                .textSelection(.enabled)
            if let cert = try? profile.parsedCertificate() {
                LabeledContent("Сертификат №", value: "\(cert.serial)")
                LabeledContent("Предел (spend_cap)", value: Money.format(cert.spendCap))
                LabeledContent("Действует до", value: Date(timeIntervalSince1970: TimeInterval(cert.validUntil))
                    .formatted(date: .abbreviated, time: .shortened))
            }
            LabeledContent("Узел", value: profile.nodeURL.host ?? profile.nodeURL.absoluteString)
            Button("Сбросить регистрацию", role: .destructive) { confirmReset = true }
                .confirmationDialog("Удалить профиль и ключ устройства?", isPresented: $confirmReset) {
                    Button("Удалить", role: .destructive, action: reset)
                } message: {
                    Text("Участник останется на узле. Для новой регистрации нужен новый код от оператора.")
                }
        }
    }

    private func register() {
        guard let url = NodeClient.url(from: nodeAddress) else {
            show("Введите адрес узла", failed: true)
            return
        }
        guard let amount = Money.parseRubles(reserve) else {
            show("Введите сумму резерва в рублях, например 1500", failed: true)
            return
        }
        busy = true
        show("Связь с узлом…", failed: false)
        let name = name, code = code
        Task {
            do {
                let result = try await registerParticipant(client: NodeClient(baseURL: url), keys: AppKeys.manager,
                                                           profiles: AppProfile.store, name: name, code: code,
                                                           reserveAmount: amount)
                profile = result
                show("", failed: false)
            } catch {
                show("\(error)", failed: true)
            }
            busy = false
        }
    }

    private func reset() {
        do {
            try AppProfile.store.delete()
            try AppKeys.manager.delete()
            profile = nil
            show("Регистрация сброшена", failed: false)
        } catch {
            show("\(error)", failed: true)
        }
    }

    private func show(_ text: String, failed: Bool) {
        message = text
        self.failed = failed
    }
}
