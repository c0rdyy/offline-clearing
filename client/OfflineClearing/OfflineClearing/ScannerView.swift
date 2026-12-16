// Камера со сканированием QR-кодов (этап C6). Используется на экранах оплаты (C7,
// код получателя) и приема (C8, код платежа); пока открывается из «Проверки сканера».
import SwiftUI
import AVFoundation
import ClientQR

extension QRScanner {
    /// Запустить камеру, когда закончится переход на экран. Запуск камеры во время
    /// анимации перехода на iPhone дает рывки и подвисание. Если экран успели закрыть
    /// (задача .task отменена), камера не запускается.
    @MainActor func startAfterTransition() async {
        #if os(iOS)
        try? await Task.sleep(for: .milliseconds(350))
        #endif
        guard !Task.isCancelled else { return }
        start()
    }
}

struct ScannerView: View {
    @ObservedObject var scanner: QRScanner

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                CameraPreview(session: scanner.session)
                    .background(Color.black)
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(.white.opacity(0.8), lineWidth: 3)
                    .frame(width: 220, height: 220)
                    .opacity(isScanning ? 1 : 0)
            }
            .frame(maxWidth: .infinity, minHeight: 300, maxHeight: 420)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            Text(status)
                .font(.callout)
                .foregroundStyle(statusIsError ? Color.red : Color.secondary)
                .multilineTextAlignment(.center)
            if let hint = scanner.hint, isScanning {
                Label(hint, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var isScanning: Bool {
        if case .scanning = scanner.state { return true }
        return false
    }

    private var statusIsError: Bool {
        scanner.state == .denied || scanner.state == .noCamera
    }

    private var status: String {
        switch scanner.state {
        case .idle: return "Камера выключена"
        case .starting: return "Запуск камеры…"
        case let .scanning(camera): return "\(camera): наведите камеру на QR-код"
        case .denied: return "Нет доступа к камере. Разрешите его в Настройках (на Mac: Системные настройки → Конфиденциальность и безопасность → Камера)."
        case .noCamera: return "Камера не найдена"
        case .found: return "Код прочитан"
        }
    }
}

#if os(iOS)
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}
#else
struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
#endif
