// Общие журнал и плательщик приложения (этап C7). Один журнал на все экраны:
// SwiftData-хранилище открывается один раз и используется с главного потока.
import Foundation
import ClearingProtocol
import ClientJournal
import ClientNetwork

extension Notification.Name {
    /// Журнал изменился (оплата, прием): главный экран пересчитывает сводку.
    static let journalChanged = Notification.Name("ru.diplom.OfflineClearing.journalChanged")
}

enum AppJournal {
    static func notifyChanged() {
        NotificationCenter.default.post(name: .journalChanged, object: nil)
    }

    static let shared: Result<Journal, Error> = Result {
        Journal(storage: try SwiftDataJournalStorage())
    }

    static func journal() throws -> Journal { try shared.get() }

    static let payerState = UserDefaultsPayerStateStore()

    static func payer(for profile: ParticipantProfile) throws -> Payer {
        Payer(journal: try journal(), certificate: try profile.parsedCertificate(), state: payerState)
    }

    static func receiver(for profile: ParticipantProfile) throws -> Receiver {
        Receiver(journal: try journal(), ownId: profile.participantId, nodePublicKey: profile.nodePublicKey)
    }

    /// Время последней синхронизации с узлом; записывает синхронизация (C10).
    static var lastSyncAt: Int64? {
        get {
            let value = UserDefaults.standard.object(forKey: "lastSyncAt") as? NSNumber
            return value?.int64Value
        }
        set { UserDefaults.standard.set(newValue.map { NSNumber(value: $0) }, forKey: "lastSyncAt") }
    }

    /// Время устройства в секундах Unix: оплата идет без сети, по часам устройства.
    static var now: Int64 { Int64(Date().timeIntervalSince1970) }
}
