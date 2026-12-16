// Общие компоненты нового дизайна (docs/12_Новый_дизайн.md, шаг 1). Все размеры
// и цвета из кадров Figma; значки — SF Symbols, ближайшие к значкам макета
// (файлы значков из Figma в эту сборку не выгружались).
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

    var background: Color {
        switch self {
        case .primary: return Theme.primary
        case .dark: return Theme.text
        case .soft, .softAccent: return Theme.primarySoft
        case .outline: return .white
        }
    }

    var foreground: Color {
        switch self {
        case .primary, .dark: return .white
        case .soft: return Theme.onPrimarySoft
        case .softAccent: return Theme.primary
        case .outline: return Theme.text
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
            configuration.label
                .labelStyle(ActionLabelStyle())
                .font(Theme.bodyBold)
                .tracking(-0.35)
                .foregroundStyle(kind.foreground)
                .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
                .background(kind.background, in: RoundedRectangle(cornerRadius: Theme.buttonRadius))
                .overlay {
                    if kind == .outline {
                        RoundedRectangle(cornerRadius: Theme.buttonRadius).strokeBorder(Theme.line)
                    }
                }
                .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.4)
                .contentShape(RoundedRectangle(cornerRadius: Theme.buttonRadius))
        }
    }
}

/// Значок 21 pt и подпись через 11 pt, как в кнопках макета.
private struct ActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 11) {
            configuration.icon.font(.system(size: 19, weight: .semibold))
            configuration.title
        }
    }
}

extension ButtonStyle where Self == ActionButtonStyle {
    static func action(_ kind: ActionKind = .primary) -> ActionButtonStyle { ActionButtonStyle(kind: kind) }
}

/// Значки кнопок и строк макета через SF Symbols.
enum Icon {
    static let pay = "arrow.up.right"           // «up»: Оплатить, исходящая запись
    static let receive = "arrow.down.left"      // «down»: Получить, входящая запись
    static let sign = "faceid"                  // «face»: Подписать, Зарегистрироваться
    static let scan = "viewfinder"              // «scan»: Сканировать оплату
    static let qr = "qrcode"                    // «qr»: Показать код
    static let sync = "arrow.triangle.2.circlepath"
    static let next = "chevron.right"
    static let back = "chevron.left"
    static let close = "xmark"
    static let shield = "checkmark.shield"
    static let offline = "wifi.slash"
    static let online = "wifi"
    static let wallet = "wallet.bifold"
    static let journal = "clock"
    static let profile = "person"
    static let service = "slider.horizontal.3"
    static let check = "checkmark"
    static let alert = "exclamationmark"
    static let plus = "plus"
    static let lock = "lock"
}

// MARK: - Круглые кнопки и шапка вложенного экрана

/// Круглая кнопка 40 pt на поверхности (#F4F5F9): «Назад», «Закрыть», «Служебное».
struct CircleIconButton: View {
    let systemImage: String
    var tint: Color = Theme.text
    var background: Color = Theme.surface
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .background(background, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

/// Шапка вложенного экрана: круглая кнопка слева и заголовок по центру (18, Bold).
struct NavHeader<Trailing: View>: View {
    var title: String = ""
    var leading: String = Icon.back
    let onLeading: () -> Void
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        ZStack {
            Text(title)
                .textStyle(Theme.navTitle)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .padding(.horizontal, 52)
            HStack {
                CircleIconButton(systemImage: leading, action: onLeading)
                Spacer()
                trailing()
            }
        }
        .frame(height: 40)
        .padding(.horizontal, Theme.screenPadding)
        .padding(.top, 8)
    }
}

extension NavHeader where Trailing == EmptyView {
    init(title: String = "", leading: String = Icon.back, onLeading: @escaping () -> Void) {
        self.init(title: title, leading: leading, onLeading: onLeading) { EmptyView() }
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

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider().overlay(Theme.line) }
                rowView(row)
            }
        }
        .padding(.horizontal, 16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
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
        Image(systemName: incoming ? Icon.receive : Icon.pay)
            .font(.system(size: 17, weight: .semibold))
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
    enum Tone { case neutral, success, error }

    let systemImage: String
    let text: String
    var tone: Tone = .neutral

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 19, weight: .medium))
                .frame(width: 22)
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
        }
    }

    private var background: Color {
        switch tone {
        case .neutral: return Theme.surface
        case .success: return Theme.doneSoft
        case .error: return Theme.errorSoft
        }
    }
}

// MARK: - Экран результата

/// «Штамп» 91 pt со значком 45 pt: успех (зеленый), ошибка (красный),
/// нейтральный (поверхность, например «Записей пока нет»).
struct ResultStamp: View {
    enum Tone { case success, error, neutral }

    let systemImage: String
    var tone: Tone = .success

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 38, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(width: 91, height: 91)
            .background(background, in: Circle())
    }

    private var foreground: Color {
        switch tone {
        case .success: return Theme.done
        case .error: return Theme.error
        case .neutral: return Theme.text
        }
    }

    private var background: Color {
        switch tone {
        case .success: return Theme.doneSoft
        case .error: return Theme.errorSoft
        case .neutral: return Theme.surface
        }
    }
}

/// Экран результата из макета: крестик сверху, штамп, заголовок 29, пояснение,
/// необязательное содержимое (сумма, таблица) и кнопки внизу.
struct ResultScreen<Content: View, Actions: View>: View {
    let stamp: ResultStamp
    let title: String
    let message: String
    var onClose: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(spacing: 0) {
            if let onClose {
                HStack {
                    CircleIconButton(systemImage: Icon.close, action: onClose)
                    Spacer()
                }
                .padding(.horizontal, Theme.screenPadding)
                .padding(.top, 8)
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
                .padding(.horizontal, Theme.screenPadding)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 12) { actions() }
                .padding(.horizontal, Theme.screenPadding)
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

/// Синяя карточка «Доступно без сети» с волнистым узором справа (353×195, радиус 24).
struct BalanceCard: View {
    let available: String
    let caption: String
    let validUntil: String
    var expired = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Доступно без сети").font(Theme.body).tracking(-0.35)
            Text(available)
                .textStyle(Theme.amountHero)
                .lineLimit(1).minimumScaleFactor(0.6)
                .padding(.top, 6)
            Text(caption).font(Theme.font(15)).tracking(-0.33).opacity(0.9)
            Spacer(minLength: 16)
            Label(validUntil, systemImage: expired ? "exclamationmark.shield" : Icon.shield)
                .font(Theme.captionBold).tracking(-0.29)
                .labelStyle(SmallIconLabelStyle())
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 21)
        .padding(.top, 23)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity, minHeight: 195, alignment: .leading)
        .background {
            ZStack {
                expired ? Theme.secondary : Theme.primary
                WavePattern().stroke(.white.opacity(0.35), lineWidth: 0.6)
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.balanceRadius))
        }
    }
}

private struct SmallIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon.font(.system(size: 14, weight: .semibold))
            configuration.title
        }
    }
}

/// Узор из тонких волн в правой части карточки. Нарисован кодом по виду
/// узора «wavebank353» из макета; это приближение, а не сам вектор из Figma.
struct WavePattern: Shape {
    var lines = 28

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let startX = rect.minX + rect.width * 0.38
        for i in 0..<lines {
            let t = CGFloat(i) / CGFloat(lines - 1)
            let baseY = rect.maxY + rect.height * 0.15 - t * rect.height * 0.9
            let amplitude = rect.height * (0.18 + 0.22 * t)
            path.move(to: CGPoint(x: startX, y: rect.maxY + 4))
            path.addCurve(
                to: CGPoint(x: rect.maxX + 10, y: baseY - amplitude * 0.6),
                control1: CGPoint(x: startX + rect.width * 0.22, y: baseY - amplitude * (1.6 - t)),
                control2: CGPoint(x: startX + rect.width * 0.38, y: baseY + amplitude * (0.9 + t))
            )
        }
        return path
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
                    Button {} label: { Label("Оплатить", systemImage: Icon.pay) }.buttonStyle(.action(.dark))
                    Button {} label: { Label("Получить", systemImage: Icon.receive) }.buttonStyle(.action(.soft))
                }
                Button {} label: { Label("Подписать", systemImage: Icon.sign) }.buttonStyle(.action())
                Button {} label: { Label("Сканировать оплату", systemImage: Icon.scan) }.buttonStyle(.action(.outline))
                Button {} label: { Label("Показать код", systemImage: Icon.qr) }.buttonStyle(.action())

                VStack(spacing: 0) {
                    JournalRowView(title: "Оплата B7D2", subtitle: "09:42  ·  № 3", amount: -120_000,
                                   incoming: false, status: .unsynced)
                    Divider().overlay(Theme.line).padding(.leading, 52)
                    JournalRowView(title: "От CA31", subtitle: "08:54  ·  № 4", amount: 80_000,
                                   incoming: true, status: .synced)
                    Divider().overlay(Theme.line).padding(.leading, 52)
                    JournalRowView(title: "От 83A9", subtitle: "19:20  ·  № 9", amount: 65_000,
                                   incoming: true, status: .cleared)
                }
                NoticeCard(systemImage: Icon.shield, text: "Целостность журнала проверена.\nВсе 5 записей связаны.",
                           tone: .success)
                InfoCard(rows: [
                    InfoRow(label: "Плательщик", value: "A013"),
                    InfoRow(label: "Номер платежа", value: "№ 3"),
                    InfoRow(label: "Открытый ключ", value: "Подробнее  ›", action: {}),
                ])
                HStack(spacing: 16) {
                    ResultStamp(systemImage: Icon.check, tone: .success)
                    ResultStamp(systemImage: Icon.alert, tone: .error)
                    ResultStamp(systemImage: Icon.journal, tone: .neutral)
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
    ResultScreen(stamp: ResultStamp(systemImage: Icon.check), title: "Платёж принят",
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
