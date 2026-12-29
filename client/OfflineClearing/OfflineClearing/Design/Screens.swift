// Общие экраны: сканер QR-кодов, синий экран с QR-кодом, раскладка в две колонки для Mac.
import SwiftUI
import AVFoundation
import ClientQR

// MARK: - Сканер

/// Экран сканера QR-кодов.
///
/// Если нет доступа к камере, нет самой камеры или прочитан чужой QR-код, вместо камеры
/// показывается экран с объяснением.
struct ScannerScreen: View {
    @ObservedObject var scanner: QRScanner
    let title: String
    let subtitle: String
    /// Пояснение для случая, когда прочитан QR-код другого вида.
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
                    #if os(macOS)
                    macCamera
                    #else
                    camera
                    #endif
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

    /// Сканер на Mac: слева панель с камерой, справа подсказка.
    private var macCamera: some View {
        MacPanelLayout(title: title, details: .hint("Как сканировать", subtitle), onClose: onClose) {
            VStack(spacing: 0) {
                Text("Камера Mac")
                    .font(Theme.font(22, .bold)).tracking(-0.5)
                    .foregroundStyle(.white)
                    .padding(.top, 72)
                ZStack {
                    CameraPreview(session: scanner.session)
                        .background(Color(hex: 0x323749))
                    ScanCorners()
                        .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .padding(10)
                    ScanBeam(active: isScanning)
                        .padding(.horizontal, 18)
                    if scanner.state == .starting || scanner.state == .idle {
                        ProgressView().tint(.white)
                    }
                }
                .frame(width: 279, height: 279)
                .clipShape(RoundedRectangle(cornerRadius: 25))
                .padding(.top, 36)
                Text(isScanning ? "Поместите код в рамку" : "Запуск камеры…")
                    .font(Theme.body).tracking(-0.35)
                    .foregroundStyle(Color(hex: 0xD6DAEC))
                    .padding(.top, 28)
                Spacer(minLength: 24)
            }
            .frame(maxWidth: .infinity)
            .background(Color(hex: 0x181B27), in: RoundedRectangle(cornerRadius: 26))
        }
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
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, Theme.headerTop)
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
                .padding(.horizontal, Theme.pagePadding)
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

/// Уголки рамки видоискателя.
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

/// Линия, которая движется по рамке во время сканирования.
///
/// Если в системе включено «Уменьшение движения», линия стоит на месте.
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

/// Синий фон с волнами сверху и снизу.
struct BlueWaves: View {
    var body: some View {
        // Волны лежат поверх цвета, поэтому не влияют на размер фона.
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

/// Синий экран для показа QR-кода: заголовок, содержимое и кнопки внизу.
struct BlueCodeScreen<Content: View, Actions: View>: View {
    let title: String
    /// Сведения для правой колонки на Mac.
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
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, 8)
            ScrollView {
                VStack(spacing: 0) { content() }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Theme.pagePadding)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 12) { actions() }
                .frame(maxWidth: 520)
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 16)
        }
        .background { BlueWaves().ignoresSafeArea() }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }
}

/// QR-код на белой подложке.
struct QRPlate: View {
    let image: CGImage?
    /// Код построить не удалось. Пока картинки нет и ошибки нет, виден индикатор загрузки.
    var failed = false
    let label: String

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .accessibilityLabel(label)
            } else if !failed {
                ProgressView()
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

/// Короткий код с пробелами между символами, чтобы его было удобно сверять вслух.
func spacedCode(_ code: String) -> String {
    code.map(String.init).joined(separator: " ")
}

// MARK: - Две колонки на Mac

/// Содержимое правой колонки на Mac: заголовок, таблица и пояснение.
struct MacDetails {
    var title = "Сведения об операции"
    var rows: [InfoRow]
    var hint = ""

    /// Колонка только с пояснением, без таблицы.
    static func hint(_ title: String, _ text: String) -> MacDetails {
        MacDetails(title: title, rows: [], hint: text)
    }
}

/// Правая колонка экрана на Mac.
struct MacDetailsColumn: View {
    let details: MacDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(details.title).font(Theme.font(22, .bold)).tracking(-0.6)
                .foregroundStyle(Theme.text)
            if !details.rows.isEmpty {
                InfoCard(rows: details.rows).padding(.top, 18)
            }
            if !details.hint.isEmpty {
                Text(details.hint).font(Theme.font(16)).tracking(-0.35)
                    .foregroundStyle(Theme.secondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, details.rows.isEmpty ? 12 : 40)
            }
        }
    }
}

/// Экран на Mac: слева панель с основным содержимым, справа колонка со сведениями.
struct MacPanelLayout<Panel: View>: View {
    let title: String
    var details: MacDetails?
    var leading: Icon = .back
    let onClose: (() -> Void)?
    @ViewBuilder var panel: () -> Panel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MacPageTitle(title: title, leading: leading, onBack: onClose)
                .padding(.top, Theme.headerTop)
            HStack(alignment: .top, spacing: Theme.macGap) {
                panel()
                    .frame(width: Theme.macColumn)
                    .frame(minHeight: 520, maxHeight: 632)
                if let details {
                    MacDetailsColumn(details: details)
                        .frame(width: Theme.macSide, alignment: .leading)
                }
            }
            .padding(.top, Theme.macTitleGap)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.pagePadding)
        .padding(.bottom, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white)
    }
}
