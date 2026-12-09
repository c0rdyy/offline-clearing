// Пополнение резерва (US-7, этап C11): узел переводит сумму со свободного счета в
// резерв и выдает сертификат с увеличенным spend_cap. Клиент проверяет сертификат
// (подпись узла, свой участник и ключ, предел вырос на сумму) и сохраняет его в профиле.
import Foundation
import ClearingProtocol

public struct TopUpResult: Equatable, Sendable {
    public var profile: ParticipantProfile
    public var certificate: Certificate
    public var balance: Int64
    public var reserved: Int64
}

public enum TopUpError: Error, Equatable, CustomStringConvertible {
    case invalidAmount

    public var description: String {
        switch self {
        case .invalidAmount: return "Введите сумму пополнения больше нуля"
        }
    }
}

public func topUpReserve(client: NodeClient, profiles: ProfileStore, profile: ParticipantProfile,
                         signer: TransactionSigner, amount: Int64) async throws -> TopUpResult {
    guard amount > 0 else { throw TopUpError.invalidAmount }
    let before = try profile.parsedCertificate()
    let response = try await client.topUp(participantId: profile.participantId, amount: amount, signer: signer)
    let cert = try Certificate(bytes: response.certificate.certificate)
    guard cert.signatureValid(nodePublicKey: profile.nodePublicKey) else {
        throw NodeClientError.invalidResponse("сертификат не подписан ключом узла")
    }
    guard cert.participantId == profile.participantId, cert.publicKey == signer.publicKey else {
        throw NodeClientError.invalidResponse("сертификат выдан не этому устройству")
    }
    let (expected, overflow) = before.spendCap.addingReportingOverflow(amount)
    guard !overflow, cert.spendCap >= expected else {
        throw NodeClientError.invalidResponse("предел в сертификате не вырос на сумму пополнения")
    }
    var updated = try profiles.load() ?? profile
    updated.certificate = response.certificate.certificate
    try profiles.save(updated)
    return TopUpResult(profile: updated, certificate: cert, balance: response.balance, reserved: response.reserved)
}
