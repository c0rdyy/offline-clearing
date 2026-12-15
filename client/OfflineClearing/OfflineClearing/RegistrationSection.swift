// Регистрация по коду оператора (US-1, этап C4). До регистрации форма — главный
// экран; после — сведения об участнике и сброс регистрации в «Служебном».
import SwiftUI
import ClearingProtocol
import ClientCrypto
import ClientJournal
import ClientNetwork

enum AppProfile {
    static let store = ProfileStore(store: KeychainStore())

    static func load() -> ParticipantProfile? {
        runInstallCheck()
        return try? store.load()
    }

    /// Результат проверки после установки: nil — еще не проведена, .some(nil) — удалять
    /// было нечего, .some(текст) — прежняя регистрация удалена.
    private static var installResult: String??
    private static var installNoticeTaken = false

    /// Один раз за запуск: удалить профиль, оставшийся в Keychain от удаленной
    /// установки приложения (журнал при удалении пропал). Если журнал или Keychain
    /// недоступны (iPhone заблокирован при запуске в фоне, этап E9), ничего не удаляется
    /// и проверка повторяется при следующем обращении к профилю.
    private static func runInstallCheck() {
        guard installResult == nil else { return }
        do {
            let journalIsEmpty = try AppJournal.journal().lastRecord() == nil
            let removed = try InstallCheck.run(defaults: .standard, journalIsEmpty: journalIsEmpty,
                                               profiles: store, keys: AppKeys.manager)
            // InstallCheck удаляет и ключ синхронизации: он лежит рядом с ключом платежей.
            installResult = .some(removed
                ? "Приложение было переустановлено, журнал прежней установки не сохранился. "
                    + "Чтобы номера платежей не начались заново, прежняя регистрация удалена. "
                    + "Получите у оператора новый код и зарегистрируйтесь снова."
                : nil)
        } catch {
            installResult = nil
        }
    }

    /// Сообщение проверки после установки для главного экрана; отдается один раз.
    static func takeInstallNotice() -> String? {
        runInstallCheck()
        guard !installNoticeTaken, let result = installResult, let message = result else { return nil }
        installNoticeTaken = true
        return message
    }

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
                 + "и в его пределах можно платить без сети. Подпись запроса подтверждается Face ID или Touch ID "
                 + "один раз: вместе с ключом платежей регистрируется ключ синхронизации, и журнал дальше "
                 + "уходит на узел без подтверждения.")
        }
    }

    private func registered(_ profile: ParticipantProfile) -> some View {
        Section("Участник") {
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
                .confirmationDialog("Удалить профиль и ключи устройства?", isPresented: $confirmReset) {
                    Button("Удалить", role: .destructive, action: reset)
                } message: {
                    Text("Участник останется на узле. Для новой регистрации нужен новый код от оператора. "
                         + "Сброс возможен только после синхронизации всех записей.")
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
                                                           syncKeys: AppKeys.syncManager,
                                                           profiles: AppProfile.store, name: name, code: code,
                                                           reserveAmount: amount)
                profile = result
                show("", failed: false)
                // Уведомления об исполнении платежей (этап E10): спросить разрешение сразу.
                AppNotifications.shared.profileReady(result)
            } catch {
                show("\(error)", failed: true)
            }
            busy = false
        }
    }

    private func reset() {
        do {
            // Записи прежнего участника после сброса уйдут от имени нового, и узел их
            // отклонит: входящие платежи и незавершенная оплата пропали бы.
            let unsynced = try AppJournal.journal().unsyncedCount()
            if let current = profile, try AppJournal.payer(for: current).pending() != nil {
                show("Сначала завершите оплату: покажите ее код получателю и нажмите «Готово»", failed: true)
                return
            }
            guard unsynced == 0 else {
                show("В журнале \(unsynced) несинхронизированных записей. Сначала выполните синхронизацию, "
                     + "иначе эти платежи не дойдут до узла", failed: true)
                return
            }
            try deleteRegistration(profiles: AppProfile.store, keys: AppKeys.manager, syncKeys: AppKeys.syncManager)
            profile = nil
            AppNotifications.shared.registrationRemoved()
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
