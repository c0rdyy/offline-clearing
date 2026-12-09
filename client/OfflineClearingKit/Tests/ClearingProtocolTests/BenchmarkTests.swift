// Замеры этапа D2: тот же код, что выполняет приложение в «Служебном» → «Замеры».
// На Mac: swift test --filter BenchmarkTests (вывод с временами в журнале теста).
import Foundation
import XCTest
@testable import ClearingProtocol

final class BenchmarkTests: XCTestCase {
    func testBenchmarkMeetsRequirements() throws {
        var rendered = 0
        let timings = try ProtocolBenchmark.run(signer: SoftwareSigner(), iterations: 30) { _ in rendered += 1 }
        XCTAssertEqual(rendered, 30)
        XCTAssertEqual(timings.map(\.title), ["Формирование и подписание транзакции", "Построение изображения QR-кода",
                                              "Проверка транзакции получателем (9 проверок)"])
        for t in timings {
            XCTAssertEqual(t.samples.count, 30)
            XCTAssertTrue(t.passed, "\(t.title): максимум \(t.max) с")
            print(String(format: "%@: медиана %.2f мс, максимум %.2f мс", t.title, t.median * 1000, t.max * 1000))
        }
    }

    func testWithoutRenderHasTwoOperations() throws {
        XCTAssertEqual(try ProtocolBenchmark.run(signer: SoftwareSigner(), iterations: 2).count, 2)
    }

    func testMedianAndLimit() {
        let t = OperationTiming(title: "x", samples: [0.3, 0.1, 0.2, 2], limit: 1)
        XCTAssertEqual(t.median, 0.25, accuracy: 1e-9)
        XCTAssertEqual(t.max, 2)
        XCTAssertFalse(t.passed)
        XCTAssertFalse(OperationTiming(title: "x", samples: [], limit: 1).passed)
    }
}
