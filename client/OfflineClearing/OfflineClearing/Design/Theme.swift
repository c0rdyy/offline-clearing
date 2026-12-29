import SwiftUI
import CoreText

/// Оформление приложения: цвета, шрифты, размеры и анимации переходов.
///
/// Тема только светлая.
enum Theme {
    // MARK: Цвета палитры

    /// Основной цвет: кнопки действий, ссылки, выбранная вкладка.
    static let primary = Color(hex: 0x3040DF)
    /// Основной текст и фон темной кнопки.
    static let text = Color(hex: 0x13151F)
    /// Второстепенный текст и подписи.
    static let secondary = Color(hex: 0x63697C)
    /// Фон карточек, круглых кнопок и значков.
    static let surface = Color(hex: 0xF4F5F9)
    /// Запись еще не отправлена на узел.
    static let queued = Color(hex: 0x935400)
    /// Исполненная запись, поступление, успешный результат.
    static let done = Color(hex: 0x087751)
    /// Ошибка.
    static let error = Color(hex: 0xAF3527)

    // MARK: Дополнительные цвета

    /// Светлый вариант основного цвета: кнопка «Получить», статус «На сервере».
    static let primarySoft = Color(hex: 0xE9EBFF)
    /// Текст на светлом варианте основного цвета.
    static let onPrimarySoft = Color(hex: 0x26276D)
    /// Фон и текст круга с инициалами.
    static let avatar = Color(hex: 0xDFDFFF)
    static let onAvatar = Color(hex: 0x2F3061)
    /// Светлый фон для успешного результата и поступлений.
    static let doneSoft = Color(hex: 0xE1F7ED)
    /// Светлый фон для статуса «На устройстве».
    static let queuedSoft = Color(hex: 0xFFF1D8)
    /// Светлый фон для ошибок и опасных действий.
    static let errorSoft = Color(hex: 0xFEEFEA)
    /// Выбранный пункт боковой панели на Mac.
    static let sidebarSelection = Color(hex: 0xE1E5FF)
    /// Линии и рамки.
    static let line = Color(hex: 0xE6E9F1)

    // MARK: Размеры

    /// Отступ содержимого от краев экрана.
    static let screenPadding: CGFloat = 20

    // MARK: Сетка Mac

    /// Отступ страницы от края экрана или от боковой панели на Mac.
    #if os(macOS)
    static let pagePadding: CGFloat = 46
    #else
    static let pagePadding: CGFloat = 20
    #endif
    /// Отступ шапки от верхнего края.
    #if os(macOS)
    static let headerTop: CGFloat = 28
    #else
    static let headerTop: CGFloat = 8
    #endif
    /// Ширина левой колонки, промежутка, правой колонки и всей страницы.
    static let macColumn: CGFloat = 441
    static let macGap: CGFloat = 54
    static let macSide: CGFloat = 396
    static let macWidth: CGFloat = 891
    /// Расстояние от шапки до содержимого.
    static let macTitleGap: CGFloat = 36
    /// Высота страницы вместе с шапкой.
    static let macPageHeight: CGFloat = headerTop + 40 + macTitleGap + 632

    /// Отступ первого блока под шапкой. На iPhone его задает экран, на Mac он общий.
    static func pageTop(_ phone: CGFloat) -> CGFloat {
        #if os(macOS)
        return macTitleGap
        #else
        return phone
        #endif
    }
    /// Высота и скругление кнопок действий.
    static let buttonHeight: CGFloat = 56
    static let buttonRadius: CGFloat = 16
    /// Скругление обычных карточек и карточки остатка.
    static let cardRadius: CGFloat = 18
    static let balanceRadius: CGFloat = 24

    // MARK: Переходы

    static let tabTransition = Animation.easeInOut(duration: 0.16)
    static let pushTransition = Animation.easeInOut(duration: 0.28)
    static let confirmTransition = Animation.easeInOut(duration: 0.32)
}

// MARK: - Шрифт

extension Theme {
    /// Начертания шрифта Inter и соответствующие им системные.
    enum Weight {
        case regular, medium, semibold, bold

        var fileName: String {
            switch self {
            case .regular: return "Inter-Regular"
            case .medium: return "Inter-Medium"
            case .semibold: return "Inter-SemiBold"
            case .bold: return "Inter-Bold"
            }
        }

        var system: Font.Weight {
            switch self {
            case .regular: return .regular
            case .medium: return .medium
            case .semibold: return .semibold
            case .bold: return .bold
            }
        }
    }

    /// Возвращает шрифт Inter нужного размера и начертания.
    ///
    /// Если файлов Inter нет в сборке, используется системный шрифт того же размера.
    static func font(_ size: CGFloat, _ weight: Weight = .regular,
                     relativeTo style: Font.TextStyle = .body) -> Font {
        if FontRegistry.available.contains(weight.fileName) {
            return .custom(weight.fileName, size: size, relativeTo: style)
        }
        return .system(size: size, weight: weight.system)
    }

    // MARK: Стили текста

    /// Сумма на карточке остатка.
    static let amountHero = (font: font(46, .bold, relativeTo: .largeTitle), tracking: CGFloat(-1.84))
    /// Сумма на экране результата.
    static let amountLarge = (font: font(40, .bold, relativeTo: .largeTitle), tracking: CGFloat(-1.6))
    /// Заголовок вкладки.
    static let screenTitle = (font: font(31, .bold, relativeTo: .largeTitle), tracking: CGFloat(-1.24))
    /// Заголовок экрана результата.
    static let resultTitle = (font: font(29, .bold, relativeTo: .title), tracking: CGFloat(-1.16))
    /// Заголовок раздела внутри экрана.
    static let sectionTitle = (font: font(23, .bold, relativeTo: .title2), tracking: CGFloat(-0.51))
    /// Заголовок в шапке вложенного экрана.
    static let navTitle = (font: font(18, .bold, relativeTo: .headline), tracking: CGFloat(-0.4))
    /// Основной текст и подписи кнопок.
    static let body = font(16)
    static let bodyBold = font(16, .bold)
    /// Строки таблиц.
    static let row = font(15)
    static let rowBold = font(15, .bold, relativeTo: .subheadline)
    /// Мелкие подписи, статусы и названия вкладок.
    static let caption = font(13, relativeTo: .caption)
    static let captionBold = font(13, .bold, relativeTo: .caption)
    static let footnote = font(14, relativeTo: .footnote)
    static let small = font(12, relativeTo: .caption2)
    static let smallBold = font(12, .bold, relativeTo: .caption2)
    /// Сумма в строке журнала.
    static let amountRow = font(17, .bold, relativeTo: .headline)
}

/// Регистрирует файлы шрифта Inter один раз при запуске.
///
/// Регистрация из кода одинаково работает на iOS и macOS и не требует настроек в Info.plist.
enum FontRegistry {
    static let available: Set<String> = {
        var found: Set<String> = []
        for weight in [Theme.Weight.regular, .medium, .semibold, .bold] {
            let name = weight.fileName
            let url = Bundle.main.url(forResource: name, withExtension: "ttf")
                ?? Bundle.main.url(forResource: name, withExtension: "otf")
            guard let url else { continue }
            var error: Unmanaged<CFError>?
            if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
                found.insert(name)
            } else if let error = error?.takeRetainedValue(),
                      CFErrorGetCode(error) == CTFontManagerError.alreadyRegistered.rawValue {
                found.insert(name)
            }
        }
        return found
    }()
}

extension View {
    /// Применяет стиль текста: шрифт и межбуквенное расстояние.
    func textStyle(_ style: (font: Font, tracking: CGFloat)) -> some View {
        font(style.font).tracking(style.tracking)
    }
}

extension Color {
    /// Создает цвет из числа, например `0x3040DF`.
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}
