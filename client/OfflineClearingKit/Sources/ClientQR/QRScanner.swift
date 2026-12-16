// Сканер QR-кодов камерой (T-13, этап C6): AVFoundation дает кадры, Vision
// (VNDetectBarcodesRequest) ищет в них QR-коды, QRScanFilter оставляет коды
// программы нужного вида. Одинаково работает на iOS (задняя камера) и macOS
// (встроенная камера). Превью камеры рисует приложение по session.
// Работает только на устройстве: в Linux-тестах этот файл не собирается.
#if canImport(AVFoundation) && canImport(Vision) && canImport(Combine)
import Foundation
import Combine
import AVFoundation
import Vision
import os
import ClearingProtocol

public final class QRScanner: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    public enum State: Equatable {
        case idle
        case starting
        case scanning(camera: String)
        case denied
        case noCamera
        case found
    }

    public let session = AVCaptureSession()

    @Published public private(set) var state: State = .idle
    /// Почему последний увиденный код не подошел (или nil).
    @Published public private(set) var hint: String?
    /// Найденный код программы; после него камера останавливается.
    @Published public private(set) var result: QRContent.Scanned?
    /// Текст найденного кода (Base64URL) и время от запуска до распознавания.
    @Published public private(set) var text: String?
    @Published public private(set) var seconds: Double?

    // Все поля ниже меняются только на queue.
    private let queue = DispatchQueue(label: "ru.diplom.OfflineClearing.qrscanner")
    private var filter: QRScanFilter
    private var active = false
    private var startedAt = Date()
    private var lastHint: String?
    private static let log = Logger(subsystem: "ru.diplom.OfflineClearing", category: "QRScanner")

    public init(expected: Set<QRKind> = [.payee, .transaction]) {
        filter = QRScanFilter(expected: expected)
        super.init()
    }

    /// Запросить доступ к камере (при первом запуске) и начать сканирование.
    public func start() {
        result = nil
        text = nil
        seconds = nil
        hint = nil
        state = .starting
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted { self.run() } else { self.publish { $0.state = .denied } }
            }
        default:
            state = .denied
        }
    }

    /// Остановить камеру (уход с экрана). Найденный результат сохраняется.
    public func stop() {
        queue.async {
            self.active = false
            if self.session.isRunning { self.session.stopRunning() }
            self.publish { scanner in
                switch scanner.state {
                case .starting, .scanning: scanner.state = .idle
                default: break
                }
            }
        }
    }

    private func run() {
        queue.async {
            if self.session.inputs.isEmpty {
                guard let device = Self.camera() else {
                    self.publish { $0.state = .noCamera }
                    return
                }
                guard self.configure(device) else {
                    self.publish { $0.state = .noCamera }
                    return
                }
            }
            let name = (self.session.inputs.first as? AVCaptureDeviceInput)?.device.localizedName ?? "камера"
            self.filter.reset()
            self.lastHint = nil
            self.startedAt = Date()
            self.active = true
            if !self.session.isRunning { self.session.startRunning() }
            self.publish { $0.state = .scanning(camera: name) }
        }
    }

    /// iOS: задняя камера (ей наводятся на чужой экран). macOS: встроенная,
    /// чтобы не подхватить iPhone как камеру Continuity.
    private static func camera() -> AVCaptureDevice? {
        #if os(iOS)
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(for: .video)
        #else
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified)
            ?? AVCaptureDevice.default(for: .video)
        #endif
    }

    private func configure(_ device: AVCaptureDevice) -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        #if os(iOS)
        // По умолчанию iPhone отдает кадры 1920×1080, и распознавание каждого кадра
        // нагружает процессор так, что экран подтормаживает. Для QR-кода на экране
        // телефона в 15–30 см хватает 1280×720.
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        #endif
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return false }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { return false }
        session.addOutput(output)
        #if os(iOS)
        // Близкий экран телефона: автофокус на ближнюю зону, если камера умеет.
        if device.isAutoFocusRangeRestrictionSupported, (try? device.lockForConfiguration()) != nil {
            device.autoFocusRangeRestriction = .near
            device.unlockForConfiguration()
        }
        #endif
        return true
    }

    // Вызывается на queue для каждого кадра.
    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard active, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? VNImageRequestHandler(cvPixelBuffer: pixels, options: [:]).perform([request])
        let payloads = (request.results ?? []).compactMap(\.payloadStringValue)
        guard !payloads.isEmpty else { return }
        switch filter.check(payloads) {
        case let .accepted(scanned, text):
            active = false
            let elapsed = Date().timeIntervalSince(startedAt)
            // Камеру останавливаем не внутри обработчика кадра: stopRunning ждет
            // полной остановки сессии, а вызов из делегата кадров на macOS может
            // надолго задержать остановку. Отдельной задачей на той же очереди,
            // после возврата из обработчика; кадры до нее отбрасываются (active).
            queue.async {
                let stopping = Date()
                if self.session.isRunning { self.session.stopRunning() }
                let stopped = Date().timeIntervalSince(stopping)
                Self.log.info("Код распознан за \(elapsed, format: .fixed(precision: 2)) с, камера остановлена за \(stopped, format: .fixed(precision: 2)) с")
                self.publish {
                    $0.result = scanned
                    $0.text = text
                    $0.seconds = elapsed
                    $0.hint = nil
                    $0.state = .found
                }
            }
        case let .rejected(reason):
            // Подсказку отправляем на главный поток только при изменении, а не на каждом кадре.
            guard reason != lastHint else { return }
            lastHint = reason
            publish { $0.hint = reason }
        case .ignored:
            break
        }
    }

    private func publish(_ change: @escaping (QRScanner) -> Void) {
        DispatchQueue.main.async { change(self) }
    }
}
#endif
