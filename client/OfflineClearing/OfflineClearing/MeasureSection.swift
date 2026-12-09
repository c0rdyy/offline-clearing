// Замеры этапа D2 (06_Требования_MVP.md, п. 3.4; ТЗ п. 2.4.1) в «Служебном».
// 1. Операции протокола: 20 платежей временным ключом Secure Enclave без Face ID
//    (ProtocolBenchmark), с построением изображения QR-кода через CoreImage.
// 2. Последние реальные платежи: от нажатия «Подписать» до показа QR-кода
//    (с Face ID / Touch ID) и от распознавания кода до «Платеж принят».
import SwiftUI
import ClearingProtocol
import ClientCrypto
import ClientQR

/// Длительности последних реальных операций, секунды (UserDefaults).
enum AppTimings {
    static let signKey = "timing.lastPaymentSign"
    static let acceptKey = "timing.lastPaymentAccept"

    static func save(_ seconds: Double, for key: String) {
        UserDefaults.standard.set(seconds, forKey: key)
    }

    static func load(_ key: String) -> Double? {
        UserDefaults.standard.object(forKey: key) as? Double
    }

    static func seconds(since start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}

struct MeasureSection: View {
    @State private var timings: [OperationTiming] = []
    @State private var keyKind = ""
    @State private var running = false
    @State private var error = ""

    var body: some View {
        Section {
            ForEach(timings) { t in
                row(t.title, median: t.median, max: t.max, limit: t.limit)
            }
            if !keyKind.isEmpty {
                Text("20 платежей, ключ: \(keyKind) (временный, без Face ID)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !error.isEmpty {
                Text(error).foregroundStyle(.red)
            }
            Button(running ? "Замер…" : "Выполнить замеры") { run() }
                .disabled(running)
            if let s = AppTimings.load(AppTimings.signKey) {
                LabeledContent("Последняя оплата: «Подписать» → QR-код (с Face ID)", value: format(s))
            }
            if let s = AppTimings.load(AppTimings.acceptKey) {
                LabeledContent("Последний прием: код распознан → «Платеж принят»", value: format(s))
            }
        } header: {
            Text("Замеры (ТЗ п. 2.4.1)")
        } footer: {
            Text("Требования: формирование и подписание ≤ 1 с, проверка получателем ≤ 1 с, "
                 + "полный цикл передачи по QR-коду ≤ 10 с (секундомером).")
        }
    }

    private func row(_ title: String, median: Double, max: Double, limit: Double) -> some View {
        LabeledContent {
            Text("\(format(median)) / \(format(max))")
                .monospacedDigit()
                .foregroundStyle(max <= limit ? Color.primary : Color.red)
        } label: {
            Text(title)
            Text("медиана / максимум").font(.caption)
        }
    }

    private func format(_ seconds: Double) -> String {
        seconds < 1 ? String(format: "%.1f мс", seconds * 1000) : String(format: "%.2f с", seconds)
    }

    private func run() {
        running = true
        error = ""
        Task.detached {
            let outcome: Result<([OperationTiming], String), Error> = Result {
                let key = try DeviceKeyManager.makeBenchmarkKey()
                let result = try ProtocolBenchmark.run(signer: key, iterations: 20) {
                    _ = QRImage.make($0, correction: .low)
                }
                return (result, key.kind.title)
            }
            await MainActor.run {
                running = false
                switch outcome {
                case let .success((result, kind)):
                    timings = result
                    keyKind = kind
                case let .failure(failure):
                    error = "\(failure)"
                }
            }
        }
    }
}
