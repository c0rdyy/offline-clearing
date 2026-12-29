import Foundation

/// Результат замера одной операции. Время указано в секундах.
public struct OperationTiming: Sendable, Identifiable {
    public let id = UUID()
    public let title: String
    public let samples: [Double]
    /// Наибольшее допустимое время.
    public let limit: Double

    public init(title: String, samples: [Double], limit: Double) {
        self.title = title
        self.samples = samples
        self.limit = limit
    }

    public var median: Double {
        let sorted = samples.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }

    public var max: Double { samples.max() ?? 0 }
    public var passed: Bool { !samples.isEmpty && max <= limit }
}

/// Замеры скорости операций протокола на устройстве.
public enum ProtocolBenchmark {
    /// Создает `iterations` пробных платежей и проверяет каждый так же, как получатель.
    ///
    /// - Parameters:
    ///   - signer: ключ, которым подписываются платежи. Чтобы не измерять время реакции
    ///     человека, он не должен запрашивать Face ID.
    ///   - iterations: число платежей.
    ///   - render: построение изображения QR-кода, измеряется отдельно.
    public static func run(signer: TransactionSigner, iterations: Int = 20,
                           render: ((String) -> Void)? = nil) throws -> [OperationTiming] {
        let node = SoftwareSigner()
        let payerId = UUID(), payeeId = UUID()
        let now = Int64(Date().timeIntervalSince1970)
        var cert = Certificate(serial: 1, participantId: payerId, publicKey: signer.publicKey,
                               spendCap: Int64(iterations) * 100, validFrom: now - 60, validUntil: now + 86_400)
        cert.signature = ProtocolCrypto.normalizeLowS(try node.sign(try cert.body()))

        var sign: [Double] = [], qrImage: [Double] = [], verify: [Double] = []
        var last: Transaction?
        for _ in 0..<iterations {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let tx = try createPayment(signer: signer, certificate: cert, lastTransaction: last,
                                       payeeId: payeeId, amount: 100, now: now)
            let qr = try TransactionCode(transaction: tx, certificate: cert).toQR()
            let t1 = DispatchTime.now().uptimeNanoseconds
            render?(qr)
            let t2 = DispatchTime.now().uptimeNanoseconds
            _ = try verifyIncoming(qr: qr, nodePublicKey: node.publicKey, ownId: payeeId, now: now,
                                   journal: ReceiverJournal())
            let t3 = DispatchTime.now().uptimeNanoseconds
            sign.append(Double(t1 - t0) / 1e9)
            qrImage.append(Double(t2 - t1) / 1e9)
            verify.append(Double(t3 - t2) / 1e9)
            last = tx
        }
        var result = [OperationTiming(title: "Формирование и подписание транзакции", samples: sign, limit: 1)]
        if render != nil {
            result.append(OperationTiming(title: "Построение изображения QR-кода", samples: qrImage, limit: 1))
        }
        result.append(OperationTiming(title: "Проверка транзакции получателем (9 проверок)", samples: verify, limit: 1))
        return result
    }
}
