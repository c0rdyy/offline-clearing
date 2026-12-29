#if canImport(AVFoundation) && canImport(Vision) && canImport(Combine)
import Foundation
import Combine
import AVFoundation
import Vision
import os
import ClearingProtocol

/// Сканер QR-кодов: получает кадры с камеры и ищет в них коды программы нужного вида.
///
/// После успешного чтения камера останавливается. Изображение камеры приложение показывает
/// по `session`.
public final class QRScanner: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    /// Состояние камеры и поиска кода.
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
    /// Почему последний увиденный код не подошел.
    @Published public private(set) var hint: String?
    /// Найденный код. После него камера останавливается.
    @Published public private(set) var result: QRContent.Scanned?
    /// Текст найденного кода и время поиска в секундах.
    @Published public private(set) var text: String?
    @Published public private(set) var seconds: Double?

    // Поля ниже изменяются только на этой очереди.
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

    /// Запрашивает доступ к камере, если его еще нет, и начинает сканирование.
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

    /// Останавливает камеру. Найденный результат сохраняется.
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

    /// Выбирает камеру: заднюю на iOS, встроенную на macOS.
    ///
    /// Встроенная камера задана явно, чтобы Mac не подключил iPhone через Continuity.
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
        // Кадры 1920×1080 заметно нагружают процессор, и интерфейс начинает тормозить.
        // Чтобы прочитать код с экрана телефона, хватает 1280×720.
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
        // Код показывают на близком расстоянии, поэтому ограничиваем автофокус ближней зоной.
        if device.isAutoFocusRangeRestrictionSupported, (try? device.lockForConfiguration()) != nil {
            device.autoFocusRangeRestriction = .near
            device.unlockForConfiguration()
        }
        #endif
        return true
    }

    /// Обрабатывает кадр с камеры. Система вызывает метод на очереди `queue`.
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
            // stopRunning ждет полной остановки сессии. Если вызвать его прямо из обработчика
            // кадра, на macOS она может надолго задержаться, поэтому остановка идет отдельной
            // задачей на той же очереди.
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
            // Подсказка обновляется только при изменении, а не на каждом кадре.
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
