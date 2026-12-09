// Загрузка общих тестовых векторов из test-vectors/ в корне репозитория.
import Foundation
import XCTest
@testable import ClearingProtocol

typealias JSON = [String: Any]

enum Vectors {
    /// Папка test-vectors: из переменной OC_TEST_VECTORS или относительно этого файла.
    static let directory: URL = {
        if let path = ProcessInfo.processInfo.environment["OC_TEST_VECTORS"] {
            return URL(fileURLWithPath: path)
        }
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }  // …/client/OfflineClearingKit/Tests/ClearingProtocolTests/
        return url.appendingPathComponent("test-vectors")
    }()

    static func load(_ name: String) throws -> JSON {
        let data = try Data(contentsOf: directory.appendingPathComponent(name))
        let json = try JSONSerialization.jsonObject(with: data) as? JSON
        XCTAssertEqual(json?["format_version"] as? Int, 1, name)
        return try XCTUnwrap(json, name)
    }
}

func hex(_ value: Any?, file: StaticString = #filePath, line: UInt = #line) -> Data {
    guard let text = value as? String, let data = Data(hex: text) else {
        XCTFail("ожидалась hex-строка, получено \(String(describing: value))", file: file, line: line)
        return Data()
    }
    return data
}

func uuid(_ value: Any?) -> UUID { UUID(uuidString: value as! String)! }

func int64(_ value: Any?) -> Int64 { Int64(value as! Int) }

extension JSON {
    func dict(_ key: String) -> JSON { self[key] as! JSON }
    func list(_ key: String) -> [JSON] { self[key] as! [JSON] }
}
