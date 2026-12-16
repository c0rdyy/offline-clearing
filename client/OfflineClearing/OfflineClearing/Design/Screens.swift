// Общие экраны нового дизайна (docs/12, шаги 5–6): сканер QR-кодов на темном фоне
// (кадры «Оплата · scan», «Получение · read») и синий экран с QR-кодом
// («Оплата · code», «Получение · receive»).
import SwiftUI
import AVFoundation
import ClientQR

// MARK: - Сканер

/// Экран сканера: фон #181B27, сверху крестик и «Сканер», заголовок и подсказка,
/// камера в рамке 313 pt со скруглением 31, уголки видоискателя и бегущая линия,
/// внизу «Отмена». Нет доступа к камере, нет камеры, чужой QR-код — экраны результата.
struct ScannerScreen: View {
    @ObservedObject var scanner: QRScanner
    let title: String
    let subtitle: String
    /// Пояснение на экране «Другой QR-код».
    let wrongCodeMessage: String
    let onClose: () -> Void

    var body: some View {
        Group {
            switch scanner.state {
            case .denied:
                ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Нет доступа к камере",
                             message: Self.deniedMessage, onClose: onClose) {
                    Button("Повторить") { scanner.start() }.buttonStyle(.action())
                }
            case .noCamera:
                ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Камера не найдена",
                             message: "Подключите камеру или откройте приложение на другом устройстве.",
                             onClose: onClose) {
                    Button("Повторить") { scanner.start() }.buttonStyle(.action())
                }
            default:
                if scanner.hint != nil {
                    ResultScreen(stamp: ResultStamp(icon: .alert, tone: .error), title: "Другой QR-код",
                                 message: wrongCodeMessage, onClose: onClose) {
                        Button("Продолжить") { scanner.start() }.buttonStyle(.action())
                    }
                } else {
                    camera
                }
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    private static var deniedMessage: String {
        #if os(macOS)
        "Разрешите доступ к камере: Системные настройки → Конфиденциальность и безопасность → Камера."
        #else
        "Разрешите доступ к камере в настройках устройства."
        #endif
    }

    private var camera: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("Сканер").textStyle(Theme.navTitle).foregroundStyle(.white)
                HStack {
                    CircleIconButton(icon: .close, tint: .white, background: .white.opacity(0.15), action: onClose)
                        .accessibilityLabel("Закрыть")
                    Spacer()
                }
            }
            .frame(height: 40)
            .padding(.horizontal, Theme.screenPadding)
            .padding(.top, 8)
            Spacer(minLength: 16)
            Text(title)
                .font(Theme.font(24, .bold)).tracking(-0.6)
                .foregroundStyle(.white)
            Text(subtitle)
                .font(Theme.body).tracking(-0.35)
                .foregroundStyle(Color(hex: 0xD6DAEC))
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .padding(.top, 12)
                .padding(.horizontal, 40)
            Spacer(minLength: 24)
            ZStack {
                CameraPreview(session: scanner.session)
                    .background(Color(hex: 0x323749))
                ScanCorners()
                    .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .padding(11)
                ScanBeam(active: isScanning)
                    .padding(.horizontal, 20)
                if scanner.state == .starting || scanner.state == .idle {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: 313, height: 313)
            .clipShape(RoundedRectangle(cornerRadius: 31))
            Text(isScanning ? "Поместите код в рамку" : "Запуск камеры…")
                .font(Theme.body).tracking(-0.35)
                .foregroundStyle(.white)
                .padding(.top, 40)
            Spacer(minLength: 24)
            Button("Отмена", action: onClose)
                .font(Theme.bodyBold).tracking(-0.35)
                .foregroundStyle(.white)
                .frame(maxWidth: 520, minHeight: Theme.buttonHeight)
                .background(Color(hex: 0x303441), in: RoundedRectangle(cornerRadius: Theme.buttonRadius))
                .contentShape(RoundedRectangle(cornerRadius: Theme.buttonRadius))
                .buttonStyle(.plain)
                .padding(.horizontal, Theme.screenPadding)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0x181B27).ignoresSafeArea())
        #if os(iOS)
        .preferredColorScheme(.dark)
        #endif
    }

    private var isScanning: Bool {
        if case .scanning = scanner.state { return true }
        return false
    }
}

/// Уголки видоискателя 291 pt: длина 39, скругление 20.
private struct ScanCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let l: CGFloat = 39, r: CGFloat = 20
        var p = Path()
        let (minX, minY, maxX, maxY) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
        p.move(to: CGPoint(x: minX, y: minY + l))
        p.addLine(to: CGPoint(x: minX, y: minY + r))
        p.addQuadCurve(to: CGPoint(x: minX + r, y: minY), control: CGPoint(x: minX, y: minY))
        p.addLine(to: CGPoint(x: minX + l, y: minY))
        p.move(to: CGPoint(x: maxX - l, y: minY))
        p.addLine(to: CGPoint(x: maxX - r, y: minY))
        p.addQuadCurve(to: CGPoint(x: maxX, y: minY + r), control: CGPoint(x: maxX, y: minY))
        p.addLine(to: CGPoint(x: maxX, y: minY + l))
        p.move(to: CGPoint(x: maxX, y: maxY - l))
        p.addLine(to: CGPoint(x: maxX, y: maxY - r))
        p.addQuadCurve(to: CGPoint(x: maxX - r, y: maxY), control: CGPoint(x: maxX, y: maxY))
        p.addLine(to: CGPoint(x: maxX - l, y: maxY))
        p.move(to: CGPoint(x: minX + l, y: maxY))
        p.addLine(to: CGPoint(x: minX + r, y: maxY))
        p.addQuadCurve(to: CGPoint(x: minX, y: maxY - r), control: CGPoint(x: minX, y: maxY))
        p.addLine(to: CGPoint(x: minX, y: maxY - l))
        return p
    }
}

/// Линия сканирования #A7B8FF толщиной 2 pt ходит вверх-вниз за 1,6 с. При
/// «Уменьшении движения» стоит посередине.
private struct ScanBeam: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var down = false

    var body: some View {
        GeometryReader { geo in
            RoundedRectangle(cornerRadius: 1)
                .fill(Color(hex: 0xA7B8FF))
                .frame(height: 2)
                .offset(y: reduceMotion ? geo.size.height / 2 : (down ? geo.size.height - 40 : 40))
        }
        .opacity(active ? 1 : 0)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { down = true }
        }
    }
}

// MARK: - Синий экран с QR-кодом

/// Синий фон #3040DF с волнами сверху и снизу.
struct BlueWaves: View {
    var body: some View {
        // Волны лежат поверх цвета и не меняют размер фона; ширина волны — по ширине экрана.
        Theme.primary
            .overlay {
                GeometryReader { geo in
                    VStack(spacing: 0) {
                        Image("BlueWaveTop").resizable().scaledToFill()
                            .frame(width: geo.size.width, height: 197).clipped()
                        Spacer(minLength: 0)
                        Image("BlueWaveBottom").resizable().scaledToFill()
                            .frame(width: geo.size.width, height: 347).clipped()
                    }
                }
            }
            .clipped()
            .accessibilityHidden(true)
    }
}

/// Синий экран (#3040DF) с волнами сверху и снизу: крестик и заголовок белым,
/// содержимое по центру и белая кнопка внизу.
struct BlueCodeScreen<Content: View, Actions: View>: View {
    let title: String
    /// Правая колонка «Сведения об операции» на Mac (кадры «macOS · maccode, macreceive»).
    var details: MacDetails? = nil
    let onClose: () -> Void
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        #if os(macOS)
        MacPanelLayout(title: title, details: details, onClose: onClose) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) { content() }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 36)
                }
                .scrollBounceBehavior(.basedOnSize)
                VStack(spacing: 12) { actions() }
                    .padding(.horizontal, 36)
                    .padding(.bottom, 36)
            }
            .background { BlueWaves() }
            .clipShape(RoundedRectangle(cornerRadius: 26))
        }
        #else
        phone
        #endif
    }

    private var phone: some View {
        VStack(spacing: 0) {
            ZStack {
                Text(title).textStyle(Theme.navTitle).foregroundStyle(.white)
                HStack {
                    CircleIconButton(icon: .close, tint: .white, background: .white.opacity(0.15), action: onClose)
                        .accessibilityLabel("Закрыть")
                    Spacer()
                }
            }
            .frame(height: 40)
            .padding(.horizontal, Theme.screenPadding)
            .padding(.top, 8)
            ScrollView {
                VStack(spacing: 0) { content() }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Theme.screenPadding)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 12) { actions() }
                .frame(maxWidth: 520)
                .padding(.horizontal, Theme.screenPadding)
                .padding(.bottom, 16)
        }
        .background { BlueWaves().ignoresSafeArea() }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }
}

/// QR-код на белой подложке 287 pt со скруглением 25.
struct QRPlate: View {
    let image: CGImage?
    let label: String

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .accessibilityLabel(label)
            } else {
                Text("Не удалось построить QR-код")
                    .font(Theme.row).foregroundStyle(Theme.error)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(22)
        .frame(width: 287, height: 287)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 25))
    }
}

/// Короткий код с пробелами между символами: «B 7 D 2».
func spacedCode(_ code: String) -> String {
    code.map(String.init).joined(separator: " ")
}

// MARK: - Две колонки на Mac

/// Правая колонка экранов Mac: заголовок 22, таблица, пояснение (кадры «macOS · macpay,
/// maccode, macreceive, macprofile»).
struct MacDetails {
    var title = "Сведения об операции"
    var rows: [InfoRow]
    var hint = ""
    var closeTitle = "К кошельку"

    /// Сведения об устройстве, как в макете: участник, платформа, подтверждение.
    static func device(_ name: String, title: String = "Сведения об операции", hint: String = "",
                       closeTitle: String = "К кошельку") -> MacDetails {
        MacDetails(title: title, rows: [
            InfoRow(label: "Участник", value: name),
            InfoRow(label: "Платформа", value: "macOS"),
            InfoRow(label: "Подтверждение", value: "Touch ID"),
        ], hint: hint, closeTitle: closeTitle)
    }
}

/// Заголовок 22, таблица и пояснение правой колонки на Mac.
struct MacDetailsColumn: View {
    let details: MacDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(details.title).font(Theme.font(22, .bold)).tracking(-0.6)
                .foregroundStyle(Theme.text)
            InfoCard(rows: details.rows).padding(.top, 18)
            if !details.hint.isEmpty {
                Text(details.hint).font(Theme.font(16)).tracking(-0.35)
                    .foregroundStyle(Theme.secondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 40)
            }
        }
    }
}

/// Экран раздела на Mac: заголовок 32, слева панель 441 × 632 со скруглением 26,
/// справа колонка 396 со сведениями и кнопкой возврата.
struct MacPanelLayout<Panel: View>: View {
    let title: String
    var details: MacDetails?
    let onClose: () -> Void
    @ViewBuilder var panel: () -> Panel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(Theme.font(32, .bold)).tracking(-1.3).foregroundStyle(Theme.text)
                .padding(.top, 28)
            HStack(alignment: .top, spacing: 54) {
                panel()
                    .frame(width: 441)
                    .frame(minHeight: 520, maxHeight: 632)
                VStack(alignment: .leading, spacing: 0) {
                    if let details {
                        MacDetailsColumn(details: details).padding(.top, 64)
                    }
                    Spacer(minLength: 24)
                    Button(details?.closeTitle ?? "Закрыть", action: onClose).buttonStyle(.action(.surface))
                }
                .frame(width: 396)
                .frame(maxHeight: 632)
            }
            .padding(.top, 27)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 44)
        .padding(.bottom, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white)
    }
}
