// Генерация QR-кодов (CoreImage) и чтение QR-кода с готовой картинки (T-13, этап C5).
// Содержимое кода — текст Base64URL без '=' из ClearingProtocol (PayeeCode, TransactionCode).
// Камера и распознавание в реальном времени (AVFoundation + Vision) — QRScanner.swift, этап C6.
import Foundation
import ClearingProtocol
#if canImport(CoreImage)
import CoreImage
import CoreImage.CIFilterBuiltins
#endif

public enum QRCorrection: String, Sendable {
    /// ~15 % избыточности: для кода получателя (около 70 символов).
    case medium = "M"
    /// ~7 %: для кода транзакции (470 символов), чтобы модули были крупнее.
    case low = "L"
}

/// Вид кода программы по первому байту (docs/02_Протокол.md, раздел 6).
public enum QRKind: Hashable, Sendable {
    case payee
    case transaction
}

public enum QRContent {
    /// Текст QR-кода получателя: тип 0x01 ‖ payee_id ‖ имя, Base64URL.
    public static func payee(id: UUID, name: String) throws -> String {
        try PayeeCode(payeeId: id, name: name).toQR()
    }

    /// Разобрать текст отсканированного кода: получатель или транзакция.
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

    /// Вид кода определяется первым байтом (0x01 получатель, 0x02 транзакция).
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
public enum QRImage {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    /// Черно-белая картинка QR-кода, один модуль — scale точек, без полей.
    /// Показывайте с .interpolation(.none) на белом фоне с отступом.
    public static func make(_ text: String, correction: QRCorrection = .medium, scale: CGFloat = 10) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = correction.rawValue
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else {
            return nil
        }
        return context.createCGImage(output, from: output.extent)
    }

    /// Прочитать QR-коды с картинки (CIDetector). Для самопроверки и тестов:
    /// в приложении коды читает камера (этап C6).
    public static func read(_ image: CGImage) -> [String] {
        // Детектору нужны поля вокруг кода: кладем картинку на белый фон с отступом.
        let margin: CGFloat = 40
        let source = CIImage(cgImage: image)
        let background = CIImage(color: .white).cropped(to: source.extent.insetBy(dx: -margin, dy: -margin))
        let padded = source.composited(over: background)
        // Детектор создается долго (сотни миллисекунд), поэтому один на все вызовы;
        // features(in:) не рассчитан на одновременные вызовы — по одному под замком.
        detectorLock.lock()
        defer { detectorLock.unlock() }
        return (detector?.features(in: padded) ?? []).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    private static let detectorLock = NSLock()
    private static let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                             options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])

    /// То же, что make, но не на главном потоке: первый вызов поднимает CIContext,
    /// и экран с кодом не должен ждать этого во время перехода.
    public static func makeInBackground(_ text: String, correction: QRCorrection = .medium,
                                        scale: CGFloat = 10) async -> CGImage? {
        await Task.detached(priority: .userInitiated) { make(text, correction: correction, scale: scale) }.value
    }
}
#endif
