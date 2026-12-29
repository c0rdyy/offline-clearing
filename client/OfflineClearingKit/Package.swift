// swift-tools-version:5.9
// На iOS и macOS внешних зависимостей нет, используется CryptoKit. На Linux вместо него
// подключается swift-crypto с тем же интерфейсом: он нужен, чтобы запускать тесты без Mac.
import PackageDescription

var dependencies: [Package.Dependency] = []
var protocolDependencies: [Target.Dependency] = []
#if os(Linux)
dependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"))
protocolDependencies.append(.product(name: "Crypto", package: "swift-crypto"))
#endif

let package = Package(
    name: "OfflineClearingKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ClearingProtocol", targets: ["ClearingProtocol"]),
        .library(name: "ClientCrypto", targets: ["ClientCrypto"]),
        .library(name: "ClientJournal", targets: ["ClientJournal"]),
        .library(name: "ClientNetwork", targets: ["ClientNetwork"]),
        .library(name: "ClientQR", targets: ["ClientQR"]),
    ],
    dependencies: dependencies,
    targets: [
        .target(name: "ClearingProtocol", dependencies: protocolDependencies),
        .target(name: "ClientCrypto", dependencies: ["ClearingProtocol"] + protocolDependencies),
        .target(name: "ClientJournal", dependencies: ["ClearingProtocol"]),
        .target(name: "ClientNetwork", dependencies: ["ClearingProtocol", "ClientCrypto", "ClientJournal"]),
        .target(name: "ClientQR", dependencies: ["ClearingProtocol"]),
        .testTarget(name: "ClearingProtocolTests", dependencies: ["ClearingProtocol"]),
        .testTarget(name: "ClientCryptoTests", dependencies: ["ClientCrypto", "ClearingProtocol"]),
        .testTarget(name: "ClientJournalTests", dependencies: ["ClientJournal", "ClearingProtocol"]),
        .testTarget(name: "ClientQRTests", dependencies: ["ClientQR", "ClearingProtocol"]),
        .testTarget(name: "ClientNetworkTests", dependencies: ["ClientNetwork", "ClientCrypto", "ClientJournal", "ClearingProtocol"]),
    ]
)
