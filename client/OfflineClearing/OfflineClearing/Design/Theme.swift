// Основа нового дизайна (docs/12_Новый_дизайн.md, шаг 1): цвета, шрифт Inter,
// размеры и длительности переходов из макета Figma «Offline Clearing / Интерфейс»,
// кадр «00 / Палитра и компоненты». Макет светлый; темная тема не рисовалась.
import SwiftUI
import CoreText

enum Theme {
    // MARK: Цвета палитры

    /// Основной #3040DF: кнопки действий, ссылки, выбранная вкладка.
    static let primary = Color(hex: 0x3040DF)
    /// Текст #13151F; им же залита кнопка «Оплатить».
    static let text = Color(hex: 0x13151F)
    /// Подписи #63697C.
    static let secondary = Color(hex: 0x63697C)
    /// Поверхность #F4F5F9: карточки, круглые кнопки, фон строк-иконок.
    static let surface = Color(hex: 0xF4F5F9)
    /// «В очереди» #935400: запись на устройстве.
    static let queued = Color(hex: 0x935400)
    /// «Исполнено» #087751: исполненные записи, поступления, успех.
    static let done = Color(hex: 0x087751)
    /// «Ошибка» #AF3527.
    static let error = Color(hex: 0xAF3527)

    // MARK: Производные цвета из кадров

    /// Светлый основной #E9EBFF: кнопка «Получить», капсула «На сервере».
    static let primarySoft = Color(hex: 0xE9EBFF)
    /// Текст на светлом основном #26276D (кнопка «Получить»).
    static let onPrimarySoft = Color(hex: 0x26276D)
    /// Фон аватара с инициалами #DFDFFF и его текст #2F3061.
    static let avatar = Color(hex: 0xDFDFFF)
    static let onAvatar = Color(hex: 0x2F3061)
    /// Светлый «Исполнено» #E1F7ED: поступления, «штамп» успеха, плашка проверки.
    static let doneSoft = Color(hex: 0xE1F7ED)
    /// Светлый «В очереди» #FFF1D8: капсула «На устройстве».
    static let queuedSoft = Color(hex: 0xFFF1D8)
    /// Светлый «Ошибка» #FEEFEA: штамп ошибки и кнопка «Сбросить регистрацию».
    static let errorSoft = Color(hex: 0xFEEFEA)
    /// Выбранный пункт боковой панели Mac #E1E5FF.
    static let sidebarSelection = Color(hex: 0xE1E5FF)
    /// Линии и рамки #E6E9F1.
    static let line = Color(hex: 0xE6E9F1)

    // MARK: Размеры

    /// Поля экрана по краям (20 pt в кадрах iPhone).
    static let screenPadding: CGFloat = 20

    // MARK: Сетка Mac (кадры раздела «06 macOS»)

    /// Поле страницы: 20 на iPhone; на Mac 46 от боковой панели, как в кадрах (x 300 при панели 254).
    #if os(macOS)
    static let pagePadding: CGFloat = 46
    #else
    static let pagePadding: CGFloat = 20
    #endif
    /// Отступ шапки экрана сверху: 8 на iPhone, 28 на Mac.
    #if os(macOS)
    static let headerTop: CGFloat = 28
    #else
    static let headerTop: CGFloat = 8
    #endif
    /// Колонки Mac: левая 441, промежуток 54, правая 396, вместе 891.
    static let macColumn: CGFloat = 441
    static let macGap: CGFloat = 54
    static let macSide: CGFloat = 396
    static let macWidth: CGFloat = 891
    /// От шапки до содержимого на Mac (в кадрах от заголовка до карточки остатка около 40).
    static let macTitleGap: CGFloat = 36
    /// Высота страницы Mac: шапка, отступ и панель 632 из кадров.
    static let macPageHeight: CGFloat = headerTop + 40 + macTitleGap + 632

    /// Отступ первого блока под шапкой: на iPhone свой в каждом кадре, на Mac один для всех.
    static func pageTop(_ phone: CGFloat) -> CGFloat {
        #if os(macOS)
        return macTitleGap
        #else
        return phone
        #endif
    }
    /// Высота и скругление кнопок действий (56 / 16).
    static let buttonHeight: CGFloat = 56
    static let buttonRadius: CGFloat = 16
    /// Скругление карточек-таблиц (18) и синей карточки остатка (24).
    static let cardRadius: CGFloat = 18
    static let balanceRadius: CGFloat = 24

    // MARK: Переходы (подпись в кадре палитры)

    static let tabTransition = Animation.easeInOut(duration: 0.16)
    static let pushTransition = Animation.easeInOut(duration: 0.28)
    static let confirmTransition = Animation.easeInOut(duration: 0.32)
}

// MARK: - Шрифт

extension Theme {
    /// Начертания Inter, которые есть в макете (Regular и Bold) и запасные.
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

    /// Inter нужного кегля. Если файлов Inter нет в приложении (папка Design/Fonts),
    /// берется системный шрифт того же кегля и насыщенности, так что сборка
    /// и экраны работают и без файлов шрифта.
    static func font(_ size: CGFloat, _ weight: Weight = .regular,
                     relativeTo style: Font.TextStyle = .body) -> Font {
        if FontRegistry.available.contains(weight.fileName) {
            return .custom(weight.fileName, size: size, relativeTo: style)
        }
        return .system(size: size, weight: weight.system)
    }

    // Стили текста из макета (кегль, насыщенность, трекинг).
    /// Крупная сумма на карточке остатка: 46, Bold, −1,84.
    static let amountHero = (font: font(46, .bold, relativeTo: .largeTitle), tracking: CGFloat(-1.84))
    /// Сумма на экранах результата: 40, Bold, −1,6.
    static let amountLarge = (font: font(40, .bold, relativeTo: .largeTitle), tracking: CGFloat(-1.6))
    /// Заголовок вкладки («Журнал», «Профиль»): 31, Bold, −1,24.
    static let screenTitle = (font: font(31, .bold, relativeTo: .largeTitle), tracking: CGFloat(-1.24))
    /// Заголовок экрана результата («Платеж принят»): 29, Bold, −1,16.
    static let resultTitle = (font: font(29, .bold, relativeTo: .title), tracking: CGFloat(-1.16))
    /// Заголовок раздела («Журнал» на главном): 23, Bold.
    static let sectionTitle = (font: font(23, .bold, relativeTo: .title2), tracking: CGFloat(-0.51))
    /// Заголовок в шапке вложенного экрана: 18, Bold.
    static let navTitle = (font: font(18, .bold, relativeTo: .headline), tracking: CGFloat(-0.4))
    /// Основной текст и подписи кнопок: 16.
    static let body = font(16)
    static let bodyBold = font(16, .bold)
    /// Строки таблиц: 15.
    static let row = font(15)
    static let rowBold = font(15, .bold, relativeTo: .subheadline)
    /// Подписи: 13 и 14; капсулы статусов и вкладки: 12.
    static let caption = font(13, relativeTo: .caption)
    static let captionBold = font(13, .bold, relativeTo: .caption)
    static let footnote = font(14, relativeTo: .footnote)
    static let small = font(12, relativeTo: .caption2)
    static let smallBold = font(12, .bold, relativeTo: .caption2)
    /// Сумма в строке журнала: 17, Bold.
    static let amountRow = font(17, .bold, relativeTo: .headline)
}

/// Регистрирует файлы Inter из пакета приложения один раз при запуске.
/// Регистрация из кода работает и на iOS, и на macOS без ключей в Info.plist.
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
    /// Текст в стиле макета: шрифт и трекинг одной строкой.
    func textStyle(_ style: (font: Font, tracking: CGFloat)) -> some View {
        font(style.font).tracking(style.tracking)
    }
}

extension Color {
    /// Цвет из шестнадцатеричного значения макета, например 0x3040DF.
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}
