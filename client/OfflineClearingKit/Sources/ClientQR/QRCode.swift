// Построение QR-кодов и чтение их с готовой картинки. Чтением с камеры занимается QRScanner.
import Foundation
import ClearingProtocol
#if canImport(CoreImage)
import CoreImage
import CoreImage.CIFilterBuiltins
#endif

/// Уровень коррекции ошибок QR-кода.
public enum QRCorrection: String, Sendable {
    /// Около 15 % избыточности. Подходит для короткого кода получателя.
    case medium = "M"
    /// Около 7 % избыточности. Код платежа длинный, и так его модули получаются крупнее.
    case low = "L"
}

/// Вид QR-кода программы.
public enum QRKind: Hashable, Sendable {
    case payee
    case transaction
}

/// Содержимое QR-кодов программы.
public enum QRContent {
    /// Возвращает текст QR-кода получателя.
    public static func payee(id: UUID, name: String) throws -> String {
        try PayeeCode(payeeId: id, name: name).toQR()
    }

    /// Прочитанный код: получатель или платеж.
    public enum Scanned: Equatable {
        case payee(PayeeCode)
        case transaction(TransactionCode)

        public var kind: QRKind {
            switch self {
            case .payee: return .payee
            case .transaction: return .transaction
            }
        }
    }

    /// Разбирает текст отсканированного кода. Вид определяется по первому байту.
    public static func parse(_ text: String) throws -> Scanned {
        let bytes = try Base64URL.decode(text)
        switch bytes.first {
        case QRType.payee?: return .payee(try PayeeCode(bytes: bytes))
        case QRType.transaction?: return .transaction(try TransactionCode(bytes: bytes))
        default: throw FormatError("неизвестный вид QR-кода")
        }
    }
}

#if canImport(CoreImage)
/// Изображения QR-кодов.
public enum QRImage {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    /// Строит черно-белую картинку без полей. Модуль занимает `scale` точек.
    ///
    /// Показывать ее нужно на белом фоне с отступом и без сглаживания.
    public static func make(_ text: String, correction: QRCorrection = .medium, scale: CGFloat = 10) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = correction.rawValue
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else {
            return nil
        }
        return context.createCGImage(output, from: output.extent)
    }

    /// Читает QR-коды с картинки. Нужен для самопроверки и тестов.
    public static func read(_ image: CGImage) -> [String] {
        // Детектору нужны поля вокруг кода, поэтому картинка кладется на белый фон.
        let margin: CGFloat = 40
        let source = CIImage(cgImage: image)
        let background = CIImage(color: .white).cropped(to: source.extent.insetBy(dx: -margin, dy: -margin))
        let padded = source.composited(over: background)
        // Детектор создается долго, поэтому он один на все вызовы. Одновременно вызывать его
        // нельзя, поэтому доступ защищен блокировкой.
        detectorLock.lock()
        defer { detectorLock.unlock() }
        return (detector?.features(in: padded) ?? []).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    private static let detectorLock = NSLock()
    private static let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                             options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])

    /// Строит картинку не на главном потоке.
    ///
    /// Первый вызов создает `CIContext`, это заметно тормозило бы открытие экрана.
    public static func makeInBackground(_ text: String, correction: QRCorrection = .medium,
                                        scale: CGFloat = 10) async -> CGImage? {
        await Task.detached(priority: .userInitiated) { make(text, correction: correction, scale: scale) }.value
    }
}
#endif
