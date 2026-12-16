// Экран «Регистрация» (US-1, этап C4; новый дизайн — docs/12, шаг 4, кадры
// «Кошелёк · reg» и «Кошелёк · regfail»). Адрес узла, имя, одноразовый код оператора
// и резерв. Подпись запроса подтверждает системный запрос Face ID или Touch ID
// (экран-имитация «Подтверждение» из макета не нужен: его рисует система).
// Неверный или просроченный код — экран «Код не подходит».
import SwiftUI
import ClearingProtocol
import ClientNetwork

struct RegistrationView: View {
    @Binding var profile: ParticipantProfile?

    @AppStorage("nodeAddress") private var nodeAddress = AppProfile.defaultNodeAddress
    @State private var name = ""
    @State private var code = ""
    @State private var reserve = ""
    @State private var busy = false
    @State private var hint = ""
    @State private var failure: Failure?
    @State private var showService = false

    /// Ошибка регистрации на отдельном экране результата.
    struct Failure: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    var body: some View {
        Group {
            if let failure {
                ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: failure.title,
                             message: failure.message, onClose: { self.failure = nil }) {
                    Button("К регистрации") { self.failure = nil }.buttonStyle(.action())
                }
                .transition(.opacity)
            } else {
                form
            }
        }
        .animation(Theme.pushTransition, value: failure?.id)
        .navigationDestination(isPresented: $showService) {
            ServiceView(profile: $profile)
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    AppIcon(icon: .wallet, size: 29)
                        .foregroundStyle(Theme.primary)
                        .frame(width: 56, height: 56)
                        .background(Theme.primarySoft, in: RoundedRectangle(cornerRadius: 20))
                    Spacer()
                    // Проверки сканера и ключа до регистрации («Служебное»).
                    CircleIconButton(icon: .service) { showService = true }
                        .accessibilityLabel("Служебное")
                }
                .padding(.top, 24)
                Text("Регистрация")
                    .textStyle(Theme.screenTitle).foregroundStyle(Theme.text)
                    .padding(.top, 28)
                Text("Для первого подключения нужны сеть и одноразовый код от оператора.")
                    .font(Theme.row).tracking(-0.33).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
                VStack(spacing: 23) {
                    FormField(title: "Адрес узла") {
                        TextField("clearing.local", text: $nodeAddress)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                    }
                    FormField(title: "Ваше имя") {
                        TextField("Имя для получения платежей", text: $name)
                            #if os(iOS)
                            .textContentType(.name)
                            #endif
                    }
                    FormField(title: "Код регистрации") {
                        TextField("8 символов от оператора", text: $code)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.characters)
                            #endif
                    }
                    FormField(title: "Резерв для оплаты без сети") {
                        TextField("Сумма, ₽", text: $reserve)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                    }
                }
                .padding(.top, 30)
                NoticeCard(icon: .lock,
                           text: "Резерв переводится с вашего счёта. Пополнить его можно в профиле.",
                           tone: .accent)
                    .padding(.top, 23)
                if !hint.isEmpty {
                    Text(hint).font(Theme.caption).foregroundStyle(Theme.error)
                        .padding(.top, 12)
                }
            }
            .padding(.horizontal, Theme.screenPadding)
            .padding(.bottom, 24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.white)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BottomActions {
                Button(action: register) {
                    if busy {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small).tint(.white)
                            Text("Связь с узлом…")
                        }
                    } else {
                        ActionLabel("Зарегистрироваться", icon: .faceid)
                    }
                }
                .buttonStyle(.action())
                .disabled(busy)
                .frame(maxWidth: 520)
            }
        }
    }

    private func register() {
        hint = ""
        guard let url = NodeClient.url(from: nodeAddress) else {
            hint = "Введите адрес узла"
            return
        }
        guard let amount = Money.parseRubles(reserve) else {
            hint = "Введите сумму резерва в рублях, например 1500"
            return
        }
        busy = true
        let name = name, code = code
        Task {
            do {
                let result = try await registerParticipant(client: NodeClient(baseURL: url), keys: AppKeys.manager,
                                                           syncKeys: AppKeys.syncManager,
                                                           profiles: AppProfile.store, name: name, code: code,
                                                           reserveAmount: amount)
                profile = result
                // Уведомления об исполнении платежей (этап E10): спросить разрешение сразу.
                AppNotifications.shared.profileReady(result)
            } catch {
                show(error)
            }
            busy = false
        }
    }

    /// Неверный или просроченный код от узла — экран «Код не подходит»; ошибки полей —
    /// подсказка под формой; остальное (нет связи, отмена Face ID) — экран с текстом ошибки.
    private func show(_ error: Error) {
        if let error = error as? RegistrationError {
            hint = error.description
            return
        }
        if let error = error as? NodeClientError, let code = error.code,
           code == "invalid_code" || code == "code_expired" {
            failure = Failure(title: "Код не подходит",
                              message: "Проверьте код или запросите новый у оператора. Код действует 24 часа.")
            return
        }
        if let error = error as? NodeClientError, error.code == "insufficient_funds" {
            failure = Failure(title: "Недостаточно средств",
                              message: "\(error.description). Уменьшите резерв или пополните счёт у оператора.")
            return
        }
        failure = Failure(title: "Не удалось зарегистрироваться", message: "\(error)")
    }
}
