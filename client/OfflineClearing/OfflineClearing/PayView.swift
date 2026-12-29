import SwiftUI
import os
import LocalAuthentication
import Security
import ClearingProtocol
import ClientCrypto
import ClientJournal
import ClientNetwork
import ClientQR

/// Оплата без сети: сканирование кода получателя, ввод суммы, подпись и показ QR-кода платежа.
///
/// Код показывается только после записи платежа в журнал. Если есть незавершенная оплата,
/// экран сразу открывает ее код.
struct PayView: View {
    let profile: ParticipantProfile

    /// Шаг оплаты.
    private enum Step: Equatable {
        case scan
        case amount(PayeeCode)
        case code(OutgoingPayment)
        /// Подписать не удалось. Платеж не создан, остаток прежний.
        case failed(PayeeCode, title: String, message: String)
    }

    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @FocusState private var amountFocused: Bool
    #endif
    @StateObject private var scanner = QRScanner(expected: [.payee])
    @State private var step = Step.scan
    @State private var amountText = ""
    @State private var available: Int64?
    /// Причина отказа, известная до подписи: истек сертификат или получатель совпадает
    /// с плательщиком.
    @State private var message = ""
    @State private var busy = false
    @State private var loaded = false
    private static let log = Logger(subsystem: "ru.diplom.OfflineClearing", category: "PayView")

    var body: some View {
        Group {
            switch step {
            case .scan:
                ScannerScreen(scanner: scanner, title: "Код получателя",
                              subtitle: "Попросите получателя открыть «Получить» и показать QR-код.",
                              wrongCodeMessage: "Нужен код из раздела «Получить» на устройстве получателя.",
                              onClose: { dismiss() })
            case let .amount(payee):
                amountStep(payee)
            case let .code(payment):
                PaymentCodeView(payment: payment, onClose: { dismiss() }) { finish(payment) }
            case let .failed(payee, title, message):
                ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: title, message: message,
                             onClose: { dismiss() }) {
                    Button("Вернуться к сумме") { show(.amount(payee)) }.buttonStyle(.action())
                }
            }
        }
        .animation(Theme.pushTransition, value: stepKey)
        // Короткая вибрация, когда код получателя распознан.
        .sensoryFeedback(.impact(weight: .light), trigger: scanner.result)
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .task {
            if load() { await scanner.startAfterTransition() }
        }
        .onDisappear {
            scanner.stop()
            // Подписанный платеж сразу отправляется на узел, если есть сеть.
            AppSyncController.shared.entriesChanged()
        }
        .onChange(of: scanner.result) { _, result in
            if case let .payee(code)? = result {
                Self.log.info("Код получателя распознан, показан ввод суммы")
                amountText = ""
                show(.amount(code))
            }
        }
    }

    private var stepKey: Int {
        switch step {
        case .scan: return 0
        case .amount: return 1
        case .code: return 2
        case .failed: return 3
        }
    }

    // MARK: Сумма

    @ViewBuilder
    private func amountStep(_ payee: PayeeCode) -> some View {
        #if os(macOS)
        MacPanelLayout(title: "Сумма оплаты",
                       details: .hint("Как оплатить", "Сверьте имя и код с получателем, введите сумму и подтвердите её Touch ID."),
                       onClose: { dismiss() }) {
            VStack(spacing: 0) {
                InitialsAvatar(name: payee.name, size: 59).padding(.top, 50)
                Text(payee.name)
                    .font(Theme.font(25, .bold)).tracking(-0.6)
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.center)
                    .padding(.top, 22)
                Text(spacedCode(payee.shortCode))
                    .font(Theme.font(32, .bold)).monospacedDigit()
                    .foregroundStyle(Theme.primary)
                    .padding(.top, 10)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    TextField("0", text: Binding(get: { amountText },
                                                 set: { amountText = Self.sanitizedAmount($0) }))
                        .textFieldStyle(.plain)
                        .font(Theme.font(48, .bold)).monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(problem != nil ? Theme.error : Theme.text)
                        .frame(maxWidth: 250)
                        .focused($amountFocused)
                        .onSubmit { sign(payee) }
                    Text("₽").font(Theme.font(48, .bold))
                        .foregroundStyle(amountText.isEmpty ? Theme.line : Theme.text)
                }
                .padding(.top, 50)
                .onAppear { amountFocused = true }
                Text(problem ?? (amountText.isEmpty ? "Введите сумму" : availableLine))
                    .font(Theme.row).tracking(-0.33)
                    .foregroundStyle(problem != nil ? Theme.error : Theme.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                Spacer(minLength: 16)
                Button {
                    sign(payee)
                } label: {
                    if busy {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small).tint(.white)
                            Text("Подпись…")
                        }
                    } else {
                        ActionLabel("Подписать с Touch ID", icon: .faceid)
                    }
                }
                .buttonStyle(.action())
                .disabled(busy || amount == nil || problem != nil)
                .padding(.bottom, 36)
            }
            .padding(.horizontal, 36)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 26))
        }
        #else
        phoneAmountStep(payee)
        #endif
    }

    private func phoneAmountStep(_ payee: PayeeCode) -> some View {
        VStack(spacing: 0) {
            NavHeader(title: "Оплата") {
                amountText = ""
                show(.scan)
                scanner.start()
            }
            ScrollView {
                VStack(spacing: 0) {
                    InitialsAvatar(name: payee.name, size: 59)
                        .padding(.top, 24)
                    Text(payee.name)
                        .font(Theme.font(22, .bold)).tracking(-0.5)
                        .foregroundStyle(Theme.text)
                        .multilineTextAlignment(.center)
                        .padding(.top, 18)
                    Text(spacedCode(payee.shortCode))
                        .font(Theme.font(29, .bold)).monospacedDigit()
                        .foregroundStyle(Theme.primary)
                        .padding(.top, 8)
                        .accessibilityLabel("Короткий код \(spacedCode(payee.shortCode))")
                    Text("Сверьте имя и код с получателем")
                        .font(Theme.footnote).foregroundStyle(Theme.secondary)
                        .padding(.top, 6)
                    Text(amountDisplay)
                        .font(Theme.font(52, .bold)).tracking(-2).monospacedDigit()
                        .foregroundStyle(problem != nil ? Theme.error : (amountText.isEmpty ? Theme.line : Theme.text))
                        .lineLimit(1).minimumScaleFactor(0.5)
                        .padding(.top, 36)
                        .contentTransition(.numericText())
                    Text(problem ?? availableLine)
                        .font(Theme.row).tracking(-0.33)
                        .foregroundStyle(problem != nil ? Theme.error : Theme.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 10)
                    AmountKeypad(text: $amountText) { sign(payee) }
                        .padding(.top, 34)
                        .frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Theme.pagePadding)
            }
            .scrollBounceBehavior(.basedOnSize)
            Button {
                sign(payee)
            } label: {
                if busy {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small).tint(.white)
                        Text("Подпись…")
                    }
                } else {
                    ActionLabel("Подписать", icon: .faceid)
                }
            }
            .buttonStyle(.action())
            .disabled(busy || amount == nil || problem != nil)
            .frame(maxWidth: 520)
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, 16)
        }
        .background(Color.white)
    }

    private var amount: Int64? { Money.parseRubles(amountText) }

    /// Приводит введенный текст к допустимой сумме.
    ///
    /// Остаются цифры и одна запятая, точка заменяется запятой. Допускается не больше 7 цифр
    /// рублей и 2 цифр копеек, лишние нули в начале убираются.
    static func sanitizedAmount(_ raw: String) -> String {
        var rubles = ""
        var kopecks: String?
        for c in raw {
            if c == "," || c == "." {
                if kopecks == nil { kopecks = "" }
            } else if c.isASCII, c.isNumber {
                if kopecks != nil {
                    if kopecks!.count < 2 { kopecks!.append(c) }
                } else if rubles.count < 7 {
                    rubles.append(c)
                }
            }
        }
        while rubles.count > 1, rubles.first == "0" { rubles.removeFirst() }
        guard let kopecks else { return rubles }
        return (rubles.isEmpty ? "0" : rubles) + "," + kopecks
    }

    /// Введенная сумма в рублях с разделением разрядов.
    private var amountDisplay: String {
        guard !amountText.isEmpty else { return "0 ₽" }
        let parts = amountText.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        var rubles = String(parts[0].isEmpty ? "0" : parts[0])
        var groups: [String] = []
        while rubles.count > 3 {
            groups.insert(String(rubles.suffix(3)), at: 0)
            rubles.removeLast(3)
        }
        groups.insert(rubles, at: 0)
        var text = groups.joined(separator: "\u{202F}")
        if parts.count == 2 { text += "," + parts[1] }
        return text + " ₽"
    }

    private var availableLine: String {
        guard let available else { return "" }
        return "Доступно без сети \(Money.format(available))"
    }

    /// Причина, по которой сейчас нельзя подписать платеж.
    private var problem: String? {
        if !message.isEmpty { return message }
        if let amount, let available, amount > available {
            return "Сумма выше лимита на \(Money.format(amount - available))"
        }
        return nil
    }

    // MARK: Действия

    /// Читает остаток и незавершенную оплату.
    ///
    /// Возвращает `true`, если нужно включить камеру: экран открыт впервые и незавершенной
    /// оплаты нет.
    private func load() -> Bool {
        guard !loaded else { return false }
        loaded = true
        do {
            let payer = try AppJournal.payer(for: profile)
            available = try payer.available()
            if let pending = try payer.pending() {
                step = .code(pending)
                return false
            }
        } catch {
            Self.log.error("Сводка оплаты не прочитана: \(String(describing: error), privacy: .public)")
        }
        return true
    }

    private func show(_ next: Step) {
        message = ""
        step = next
    }

    private func sign(_ payee: PayeeCode) {
        guard !busy, problem == nil else { return }
        guard let amount else { return }
        let payer: Payer
        let key: Unchecked<DeviceKey>
        let last: ClearingProtocol.Transaction?
        let now = AppJournal.now
        do {
            payer = try AppJournal.payer(for: profile)
            if let pending = try payer.pending() {
                show(.code(pending))
                return
            }
            // Остаток и срок сертификата проверяются до запроса Face ID.
            try payer.check(payeeId: payee.payeeId, amount: amount, now: now)
            last = try payer.lastOwnTransaction()
            guard let loaded = try AppKeys.manager.load() else {
                message = "Ключ устройства не найден, зарегистрируйтесь заново"
                return
            }
            key = Unchecked(loaded)
        } catch let error as PaymentError {
            message = error.message
            return
        } catch {
            message = "\(error)"
            return
        }

        busy = true
        message = ""
        let started = ContinuousClock.now  // для экрана замеров
        let certificate = payer.certificate
        let box = Unchecked(payer)
        // Подпись ждет Face ID или Touch ID, поэтому выполняется не на главном потоке.
        // Журнал читается и пишется только на главном, до показа кода.
        Task.detached {
            let signed: Result<ClearingProtocol.Transaction, Error>
            do {
                signed = .success(try createPayment(signer: key.value, certificate: certificate, lastTransaction: last,
                                                    payeeId: payee.payeeId, amount: amount, now: now))
            } catch {
                signed = .failure(error)
            }
            await MainActor.run {
                defer { busy = false }
                do {
                    let tx = try signed.get()
                    let payment = try box.value.record(tx, payeeName: payee.name, now: now)
                    available = try? box.value.available()
                    AppJournal.notifyChanged()
                    show(.code(payment))
                    AppTimings.save(AppTimings.seconds(since: started), for: AppTimings.signKey)
                } catch let error as PaymentError {
                    message = error.message
                } catch {
                    if Self.isCancelled(error) {
                        show(.failed(payee, title: "Подпись отменена",
                                     message: "Платёж не создан.\nОстаток лимита не изменился."))
                    } else {
                        show(.failed(payee, title: "Подпись не выполнена",
                                     message: "Платёж не создан, остаток лимита не изменился. \(error)"))
                    }
                }
            }
        }
    }

    /// Отменил ли пользователь подтверждение Face ID или Touch ID, либо его прервала система.
    private static func isCancelled(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let ns = current {
            if ns.domain == LAErrorDomain,
               [LAError.userCancel.rawValue, LAError.systemCancel.rawValue, LAError.appCancel.rawValue,
                LAError.userFallback.rawValue].contains(ns.code) {
                return true
            }
            if ns.domain == NSOSStatusErrorDomain, ns.code == Int(errSecUserCanceled) { return true }
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private func finish(_ payment: OutgoingPayment) {
        if let payer = try? AppJournal.payer(for: profile) { payer.confirm(payment) }
        AppJournal.notifyChanged()
        dismiss()
    }
}

/// Цифровая клавиатура для суммы. На Mac сумму можно вводить и с обычной клавиатуры.
private struct AmountKeypad: View {
    @Binding var text: String
    /// Показывать ли кнопки с цифрами.
    var showsKeys = true
    var submit: () -> Void
    @FocusState private var focused: Bool

    private let rows: [[String]] = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], [",", "0", "⌫"]]

    var body: some View {
        VStack(spacing: 0) {
            if showsKeys { keys }
        }
        .frame(minWidth: 1, minHeight: 1)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress { press in
            if press.key == .delete { self.press("⌫"); return .handled }
            if press.key == .return { submit(); return .handled }
            let c = press.characters
            if c.count == 1, "0123456789".contains(c) { self.press(c); return .handled }
            if c == "," || c == "." { self.press(","); return .handled }
            return .ignored
        }
    }

    private var keys: some View {
        VStack(spacing: 0) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(row, id: \.self) { key in
                        Button {
                            press(key)
                        } label: {
                            Group {
                                if key == "⌫" {
                                    AppIcon(icon: .backspace, size: 25)
                                } else {
                                    Text(key).font(Theme.font(29)).monospacedDigit()
                                }
                            }
                            .foregroundStyle(Theme.text)
                            .frame(maxWidth: .infinity, minHeight: 68)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyStyle())
                        .accessibilityLabel(key == "⌫" ? "Стереть" : key == "," ? "Запятая" : key)
                    }
                }
            }
        }
    }

    /// Добавляет цифру, запятую или удаляет последний символ.
    private func press(_ key: String) {
        switch key {
        case "⌫":
            if !text.isEmpty { text.removeLast() }
        case ",":
            if !text.contains(",") { text = (text.isEmpty ? "0" : text) + "," }
        default:
            if let comma = text.firstIndex(of: ",") {
                if text[text.index(after: comma)...].count < 2 { text += key }
            } else if text == "0" {
                text = key
            } else if text.count < 7 {
                text += key
            }
        }
    }

    private struct KeyStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .background(configuration.isPressed ? Theme.surface : .clear,
                            in: RoundedRectangle(cornerRadius: 16))
        }
    }
}

/// Передает в фоновую задачу объект, который не помечен как `Sendable`.
///
/// Это безопасно: в фоне ключ только подписывает, а плательщик снова используется
/// уже на главном потоке.
private struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
