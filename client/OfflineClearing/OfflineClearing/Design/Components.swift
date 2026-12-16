// Общие компоненты нового дизайна (docs/12_Новый_дизайн.md, шаг 1). Размеры,
// цвета, значки (Assets/Icons) и узор карточки взяты из экспорта макета Figma.
import SwiftUI
import ClearingProtocol
import ClientJournal

// MARK: - Кнопки действий

/// Вид кнопки действия из кадра палитры «Действия».
enum ActionKind {
    /// Синяя (#3040DF), белый текст: «Подписать», «Показать код», «Готово».
    case primary
    /// Темная (#13151F), белый текст: «Оплатить».
    case dark
    /// Светло-синяя (#E9EBFF), текст #26276D: «Получить».
    case soft
    /// Светло-синяя, синий текст: вторая кнопка на экранах результата («Сканировать еще»).
    case softAccent
    /// Белая с рамкой #E6E9F1: «Сканировать оплату», «Отмена».
    case outline
    /// Светло-красная (#FEEFEA), красный текст: «Сбросить регистрацию».
    case danger
    /// Белая без рамки, темный текст: кнопка на синем экране («Получатель принял»).
    case light
    /// Серая (#F4F5F9), темный текст: «К кошельку» в правой колонке на Mac.
    case surface

    var background: Color {
        switch self {
        case .primary: return Theme.primary
        case .dark: return Theme.text
        case .soft, .softAccent: return Theme.primarySoft
        case .outline, .light: return .white
        case .danger: return Theme.errorSoft
        case .surface: return Theme.surface
        }
    }

    var foreground: Color {
        switch self {
        case .primary, .dark: return .white
        case .soft: return Theme.onPrimarySoft
        case .softAccent: return Theme.primary
        case .outline, .light, .surface: return Theme.text
        case .danger: return Theme.error
        }
    }
}

/// Кнопка действия 56 pt со скруглением 16 и необязательным значком слева.
struct ActionButtonStyle: ButtonStyle {
    var kind: ActionKind = .primary

    func makeBody(configuration: Configuration) -> some View {
        ActionButtonBody(kind: kind, configuration: configuration)
    }

    private struct ActionButtonBody: View {
        let kind: ActionKind
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            // Недоступная кнопка в макете серая: фон #E6E9F1, текст #63697C («Оплатить»
            // при истекшем сертификате).
            configuration.label
                .labelStyle(ActionLabelStyle())
                .font(Theme.bodyBold)
                .tracking(-0.35)
                .foregroundStyle(isEnabled ? kind.foreground : Theme.secondary)
                .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
                .background(isEnabled ? kind.background : Theme.line,
                            in: RoundedRectangle(cornerRadius: Theme.buttonRadius))
                .overlay {
                    if kind == .outline && isEnabled {
                        RoundedRectangle(cornerRadius: Theme.buttonRadius).strokeBorder(Theme.line)
                    }
                }
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .contentShape(RoundedRectangle(cornerRadius: Theme.buttonRadius))
        }
    }
}

/// Значок 21 pt и подпись через 11 pt, как в кнопках макета.
private struct ActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 11) {
            configuration.icon
            configuration.title
        }
    }
}

extension ButtonStyle where Self == ActionButtonStyle {
    static func action(_ kind: ActionKind = .primary) -> ActionButtonStyle { ActionButtonStyle(kind: kind) }
}

/// Значки макета: 20 линейных значков 24×24 с толщиной линии 1,85
/// (Assets.xcassets/Icons, режим template, цвет задается foregroundStyle).
enum Icon: String, CaseIterable {
    case pay, receive, faceid, scan, qr, sync, chevron, back, close, shield, offline
    case wallet, clock, profile, service, check, alert, plus, lock, backspace

    var image: Image { Image("icon-" + rawValue) }
}

/// Значок нужного размера: в макете 16–23 pt в строках и кнопках, 45 pt на штампе.
struct AppIcon: View {
    let icon: Icon
    var size: CGFloat = 21

    var body: some View {
        icon.image
            .renderingMode(.template)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Подпись кнопки действия со значком 21 pt.
struct ActionLabel: View {
    let title: String
    let icon: Icon

    init(_ title: String, icon: Icon) {
        self.title = title
        self.icon = icon
    }

    var body: some View {
        Label { Text(title) } icon: { AppIcon(icon: icon, size: 21) }
    }
}

// MARK: - Круглые кнопки и шапка вложенного экрана

/// Круглая кнопка 40 pt на поверхности (#F4F5F9): «Назад», «Закрыть», «Служебное».
struct CircleIconButton: View {
    let icon: Icon
    var tint: Color = Theme.text
    var background: Color = Theme.surface
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            AppIcon(icon: icon, size: 22)
                .foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .background(background, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

/// Шапка вложенного экрана. На iPhone круглая кнопка слева и заголовок по центру (18, Bold).
/// На Mac та же шапка, что у разделов: кнопка «назад» и заголовок 32 у левого края,
/// на одном месте на всех экранах. Без onLeading кнопки нет (раздел боковой панели).
struct NavHeader<Trailing: View>: View {
    var title: String = ""
    var leading: Icon = .back
    let onLeading: (() -> Void)?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        #if os(macOS)
        HStack(spacing: 0) {
            MacPageTitle(title: title, leading: leading, onBack: onLeading)
            Spacer(minLength: 16)
            trailing()
        }
        .padding(.horizontal, Theme.pagePadding)
        .padding(.top, Theme.headerTop)
        #else
        ZStack {
            Text(title)
                .textStyle(Theme.navTitle)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .padding(.horizontal, 52)
            HStack {
                if let onLeading {
                    CircleIconButton(icon: leading, action: onLeading)
                }
                Spacer()
                trailing()
            }
        }
        .frame(height: 40)
        .padding(.horizontal, Theme.pagePadding)
        .padding(.top, Theme.headerTop)
        #endif
    }
}

extension NavHeader where Trailing == EmptyView {
    init(title: String = "", leading: Icon = .back, onLeading: (() -> Void)?) {
        self.init(title: title, leading: leading, onLeading: onLeading) { EmptyView() }
    }
}

/// Заголовок экрана на Mac (кадры «06 macOS»): 32 Bold у левого края, перед ним при
/// необходимости круглая кнопка «назад». Высота 40 у всех экранов, чтобы содержимое
/// начиналось на одной высоте.
struct MacPageTitle: View {
    let title: String
    var leading: Icon = .back
    var onBack: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 16) {
            if let onBack {
                // Esc — то же, что кнопка «назад» или крестик.
                CircleIconButton(icon: leading, action: onBack)
                    .accessibilityLabel(leading == .close ? "Закрыть" : "Назад")
                    .keyboardShortcut(.cancelAction)
                    .help(leading == .close ? "Закрыть (Esc)" : "Назад (Esc)")
            }
            Text(title)
                .font(Theme.font(32, .bold)).tracking(-1.3)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
        }
        .frame(height: 40)
    }
}

extension View {
    /// Ширина вложенного экрана. iPhone и iPad: колонка до 640 по центру.
    /// Mac: левая колонка сетки (441) у левого края, вровень с разделами, и не выше
    /// панели из кадров: кнопки остаются под содержимым, а не уходят к низу большого окна.
    func pageFrame() -> some View {
        #if os(macOS)
        return frame(maxWidth: Theme.macColumn + 2 * Theme.pagePadding, maxHeight: Theme.macPageHeight,
                     alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #else
        return frame(maxWidth: 640).frame(maxWidth: .infinity)
        #endif
    }

    /// Ширина кнопок внизу экрана: до 520 на iPhone и iPad, на всю колонку на Mac.
    func actionsFrame() -> some View {
        #if os(macOS)
        return frame(maxWidth: .infinity)
        #else
        return frame(maxWidth: 520)
        #endif
    }
}

// MARK: - Аватар

/// Круг с инициалами: 42 pt в шапке, 62 pt в профиле.
struct InitialsAvatar: View {
    let name: String
    var size: CGFloat = 42

    var body: some View {
        Text(Self.initials(name))
            .font(Theme.font(size * 15 / 42, .bold))
            .foregroundStyle(Theme.onAvatar)
            .frame(width: size, height: size)
            .background(Theme.avatar, in: Circle())
    }

    /// «Анна Орлова» → «АО», «Илья» → «ИЛ».
    static func initials(_ name: String) -> String {
        let words = name.split(separator: " ").filter { !$0.isEmpty }
        if words.count >= 2 { return words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased() }
        return String(name.prefix(2)).uppercased()
    }
}

// MARK: - Карточка-таблица

/// Строка таблицы: подпись слева (#63697C), значение справа (Bold).
struct InfoRow: Identifiable {
    let id = UUID()
    let label: String
    let value: String
    var valueColor: Color = Theme.text
    var action: (() -> Void)? = nil
}

/// Таблица на поверхности со скруглением 18 и линиями между строками (как
/// «Плательщик / Номер платежа / Принят» и карточки профиля).
struct InfoCard: View {
    let rows: [InfoRow]
    /// Фон карточки: #F4F5F9, на серой панели Mac белый (см. ResultScreen).
    @Environment(\.infoCardBackground) private var background

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider().overlay(Theme.line) }
                rowView(row)
            }
        }
        .padding(.horizontal, 16)
        .background(background, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
    }

    @ViewBuilder private func rowView(_ row: InfoRow) -> some View {
        let content = HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(row.label).font(Theme.row).foregroundStyle(Theme.secondary)
            Spacer(minLength: 8)
            Text(row.value)
                .font(Theme.rowBold)
                .foregroundStyle(row.action == nil ? row.valueColor : Theme.primary)
                .multilineTextAlignment(.trailing)
        }
        .tracking(-0.33)
        .padding(.vertical, 15)
        if let action = row.action {
            Button(action: action) { content.contentShape(Rectangle()) }.buttonStyle(.plain)
        } else {
            content
        }
    }
}

// MARK: - Статусы записей

/// Капсула статуса записи журнала: точка 6 pt и подпись 12 pt.
struct StatusPill: View {
    let status: JournalStatus

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Self.color(status)).frame(width: 6, height: 6)
            Text(Self.title(status)).font(Theme.small).tracking(-0.26)
        }
        .foregroundStyle(Self.color(status))
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Self.background(status), in: RoundedRectangle(cornerRadius: 9))
    }

    /// Подписи статусов из макета.
    static func title(_ status: JournalStatus) -> String {
        switch status {
        case .unsynced: return "На устройстве"
        case .synced: return "На сервере"
        case .cleared: return "Исполнена"
        }
    }

    static func color(_ status: JournalStatus) -> Color {
        switch status {
        case .unsynced: return Theme.queued
        case .synced: return Theme.primary
        case .cleared: return Theme.done
        }
    }

    static func background(_ status: JournalStatus) -> Color {
        switch status {
        case .unsynced: return Theme.queuedSoft
        case .synced: return Theme.primarySoft
        case .cleared: return Theme.doneSoft
        }
    }
}

// MARK: - Строка журнала

/// Круг 40 pt со стрелкой: исходящая на поверхности, входящая на зеленом.
struct DirectionIcon: View {
    let incoming: Bool

    var body: some View {
        AppIcon(icon: incoming ? .receive : .pay, size: 20)
            .foregroundStyle(incoming ? Theme.done : Theme.text)
            .frame(width: 40, height: 40)
            .background(incoming ? Theme.doneSoft : Theme.surface, in: Circle())
    }
}

/// Строка записи: значок, «Оплата B7D2» / «От CA31», подпись, сумма и статус.
struct JournalRowView: View {
    let title: String
    let subtitle: String
    /// Сумма в копейках со знаком: минус для оплаты, плюс для поступления.
    let amount: Int64
    let incoming: Bool
    var status: JournalStatus? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            DirectionIcon(incoming: incoming)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(Theme.bodyBold).tracking(-0.35).foregroundStyle(Theme.text)
                Text(subtitle).font(Theme.caption).tracking(-0.29).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                Text(Self.signed(amount))
                    .font(Theme.amountRow).tracking(-0.37)
                    .foregroundStyle(incoming ? Theme.done : Theme.text)
                if let status { StatusPill(status: status) }
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    /// «+800 ₽» и «−1 500 ₽» с узким неразрывным пробелом между разрядами.
    static func signed(_ amount: Int64) -> String {
        amount > 0 ? "+" + Money.format(amount) : Money.format(amount)
    }
}

// MARK: - Плашки

/// Плашка с значком и текстом: зеленая «Целостность журнала проверена»,
/// серая «Резерв переводится с вашего счета», красная для ошибок.
struct NoticeCard: View {
    enum Tone { case neutral, success, error, accent }

    let icon: Icon
    let text: String
    var tone: Tone = .neutral

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            AppIcon(icon: icon, size: 22)
            Text(text)
                .font(Theme.footnote).tracking(-0.31)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 17)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
        .background(background, in: RoundedRectangle(cornerRadius: 16))
    }

    private var foreground: Color {
        switch tone {
        case .neutral: return Theme.secondary
        case .success: return Theme.done
        case .error: return Theme.error
        case .accent: return Theme.primary
        }
    }

    private var background: Color {
        switch tone {
        case .neutral: return Theme.surface
        case .success: return Theme.doneSoft
        case .error: return Theme.errorSoft
        case .accent: return Theme.primarySoft
        }
    }
}

// MARK: - Поля ввода

/// Поле формы из макета: подпись 14 pt над полем 52 pt на поверхности, текст 17 pt.
struct FormField<Field: View>: View {
    let title: String
    @ViewBuilder var field: () -> Field

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Theme.footnote).tracking(-0.31).foregroundStyle(Theme.secondary)
            field()
                .textFieldStyle(.plain)
                .font(Theme.font(17)).tracking(-0.37)
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 16)
                .frame(minHeight: 52)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        }
    }
}

/// Кнопки внизу экрана над полосой жестов, как в макете (отступ 20 pt).
struct BottomActions<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 12) { content() }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .background(Color.white)
    }
}

// MARK: - Экран результата

/// «Штамп» 91 pt со значком 45 pt: успех (зеленый), ошибка (красный),
/// нейтральный (поверхность), синий («Синхронизация»).
struct ResultStamp: View {
    enum Tone { case success, error, neutral, accent }

    let icon: Icon
    var tone: Tone = .success

    var body: some View {
        AppIcon(icon: icon, size: 45)
            .foregroundStyle(foreground)
            .frame(width: 91, height: 91)
            .background(background, in: Circle())
    }

    private var foreground: Color {
        switch tone {
        case .success: return Theme.done
        case .error: return Theme.error
        case .neutral: return Theme.text
        case .accent: return Theme.primary
        }
    }

    private var background: Color {
        switch tone {
        case .success: return Theme.doneSoft
        case .error: return Theme.errorSoft
        case .neutral: return Theme.surface
        case .accent: return Theme.primarySoft
        }
    }
}

private struct InfoCardBackgroundKey: EnvironmentKey {
    static let defaultValue = Theme.surface
}

extension EnvironmentValues {
    var infoCardBackground: Color {
        get { self[InfoCardBackgroundKey.self] }
        set { self[InfoCardBackgroundKey.self] = newValue }
    }
}

/// Экран результата из макета: крестик сверху, штамп, заголовок 29, пояснение,
/// необязательное содержимое (сумма, таблица) и кнопки внизу. На Mac (кадры
/// «macaccepted, macreceipt»): заголовок 32 в шапке, остальное в серой панели 441.
struct ResultScreen<Content: View, Actions: View>: View {
    let stamp: ResultStamp
    let title: String
    let message: String
    var onClose: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        #if os(macOS)
        MacPanelLayout(title: title, leading: .close, onClose: onClose) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        stamp.padding(.top, 60)
                        Text(message)
                            .font(Theme.row).tracking(-0.33)
                            .foregroundStyle(Theme.secondary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 28)
                        content()
                            .environment(\.infoCardBackground, Color.white)
                            .padding(.top, 28)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 36)
                }
                .scrollBounceBehavior(.basedOnSize)
                VStack(spacing: 12) { actions() }
                    .padding(.horizontal, 36)
                    .padding(.top, 12)
                    .padding(.bottom, 36)
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 26))
        }
        #else
        phone
        #endif
    }

    private var phone: some View {
        VStack(spacing: 0) {
            if let onClose {
                HStack {
                    CircleIconButton(icon: .close, action: onClose)
                    Spacer()
                }
                .padding(.horizontal, Theme.pagePadding)
                .padding(.top, Theme.headerTop)
            }
            ScrollView {
                VStack(spacing: 0) {
                    stamp.padding(.top, 74)
                    Text(title)
                        .textStyle(Theme.resultTitle)
                        .foregroundStyle(Theme.text)
                        .multilineTextAlignment(.center)
                        .padding(.top, 35)
                    Text(message)
                        .font(Theme.row).tracking(-0.33)
                        .foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .padding(.top, 20)
                    content()
                        .padding(.top, 32)
                }
                .padding(.horizontal, Theme.pagePadding)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 12) { actions() }
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 16)
        }
        .background(Color.white)
    }
}

extension ResultScreen where Content == EmptyView {
    init(stamp: ResultStamp, title: String, message: String, onClose: (() -> Void)? = nil,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.init(stamp: stamp, title: title, message: message, onClose: onClose,
                  content: { EmptyView() }, actions: actions)
    }
}

// MARK: - Карточка остатка

/// Синяя карточка «Доступно без сети» с узором из макета (353×195, радиус 24).
struct BalanceCard: View {
    let available: String
    /// «из 10 000 ₽» или «Сертификат истёк».
    let caption: String
    /// «До 23 дек., 09:00» или «Обновите сертификат».
    let validUntil: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Доступно без сети").font(Theme.body).tracking(-0.35)
            Text(available)
                .textStyle(Theme.amountHero)
                .lineLimit(1).minimumScaleFactor(0.6)
                .padding(.top, 6)
            Text(caption).font(Theme.font(15)).tracking(-0.33)
            Spacer(minLength: 16)
            HStack(spacing: 7) {
                AppIcon(icon: .shield, size: 17)
                Text(validUntil).font(Theme.captionBold).tracking(-0.29)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 21)
        .padding(.top, 23)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity, minHeight: 195, alignment: .leading)
        .background { WaveCardBackground() }
    }
}

/// Синий фон карточки с узором. Узор растягивается по карточке и обрезается по ее
/// краям: картинка лежит поверх цвета, поэтому не меняет размер карточки.
struct WaveCardBackground: View {
    var body: some View {
        Theme.primary
            .overlay {
                Image("BalanceWave").resizable().scaledToFill().accessibilityHidden(true)
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.balanceRadius))
    }
}

// MARK: - Предпросмотр компонентов

/// Сводка компонентов в виде кадра «00 / Палитра и компоненты» для проверки в Xcode.
struct DesignSystemPreview: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Цвет и типографика").textStyle(Theme.sectionTitle)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 90))], spacing: 12) {
                    swatch("Основной", Theme.primary)
                    swatch("Текст", Theme.text)
                    swatch("Подписи", Theme.secondary)
                    swatch("Поверхность", Theme.surface)
                    swatch("В очереди", Theme.queued)
                    swatch("Исполнено", Theme.done)
                    swatch("Ошибка", Theme.error)
                }
                Text(FontRegistry.available.isEmpty ? "Inter не найден, системный шрифт" : "Inter подключен")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
                Text("7 500 ₽").textStyle(Theme.amountHero)

                BalanceCard(available: "7 500 ₽", caption: "из 10 000 ₽", validUntil: "До 23 дек., 09:00")
                HStack(spacing: 11) {
                    Button {} label: { ActionLabel("Оплатить", icon: .pay) }.buttonStyle(.action(.dark))
                    Button {} label: { ActionLabel("Получить", icon: .receive) }.buttonStyle(.action(.soft))
                }
                Button {} label: { ActionLabel("Подписать", icon: .faceid) }.buttonStyle(.action())
                Button {} label: { ActionLabel("Сканировать оплату", icon: .scan) }.buttonStyle(.action(.outline))
                Button {} label: { ActionLabel("Показать код", icon: .qr) }.buttonStyle(.action())

                VStack(spacing: 0) {
                    JournalRowView(title: "Оплата B7D2", subtitle: "09:42", amount: -120_000,
                                   incoming: false, status: .unsynced)
                    Divider().overlay(Theme.line).padding(.leading, 52)
                    JournalRowView(title: "От CA31", subtitle: "08:54", amount: 80_000,
                                   incoming: true, status: .synced)
                    Divider().overlay(Theme.line).padding(.leading, 52)
                    JournalRowView(title: "От 83A9", subtitle: "19:20", amount: 65_000,
                                   incoming: true, status: .cleared)
                }
                NoticeCard(icon: .shield, text: "Целостность журнала проверена.\nВсе 5 записей связаны.",
                           tone: .success)
                InfoCard(rows: [
                    InfoRow(label: "Плательщик", value: "A013"),
                    InfoRow(label: "Номер платежа", value: "№ 3"),
                    InfoRow(label: "Открытый ключ", value: "Подробнее  ›", action: {}),
                ])
                HStack(spacing: 16) {
                    ResultStamp(icon: .check, tone: .success)
                    ResultStamp(icon: .alert, tone: .error)
                    ResultStamp(icon: .clock, tone: .neutral)
                }
            }
            .padding(Theme.screenPadding)
        }
        .background(Color.white)
        .foregroundStyle(Theme.text)
    }

    private func swatch(_ name: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: 12).fill(color).frame(height: 44)
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
            Text(name).font(Theme.captionBold)
        }
    }
}

#Preview("Компоненты") { DesignSystemPreview() }

#Preview("Экран результата") {
    ResultScreen(stamp: ResultStamp(icon: .check), title: "Платёж принят",
                 message: "Запись сохранена на устройстве.\nДеньги поступят после клиринга.",
                 onClose: {}) {
        VStack(spacing: 20) {
            Text("+1 200 ₽").textStyle(Theme.amountLarge)
            InfoCard(rows: [
                InfoRow(label: "Плательщик", value: "A013"),
                InfoRow(label: "Номер платежа", value: "№ 3"),
                InfoRow(label: "Принят", value: "Сегодня, 09:42"),
            ])
        }
    } actions: {
        Button("Сканировать ещё") {}.buttonStyle(.action(.softAccent))
        Button("Готово") {}.buttonStyle(.action())
    }
}

extension JournalRowView {
    /// Строка по записи журнала: «Оплата B7D2» со знаком минус или «От CA31» с плюсом.
    init(item: JournalItem, subtitle: String, showStatus: Bool = true) {
        let incoming = item.direction == .incoming
        self.init(title: incoming ? "От \(item.counterparty)" : "Оплата \(item.counterparty)",
                  subtitle: subtitle,
                  amount: incoming ? item.amount : -item.amount,
                  incoming: incoming,
                  status: showStatus ? item.status : nil)
    }
}
