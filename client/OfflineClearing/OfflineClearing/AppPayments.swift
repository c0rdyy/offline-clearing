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

    /// Открытый журнал. Неудачное открытие не запоминается: при запуске в фоне на
    /// заблокированном iPhone файл журнала недоступен (класс защиты complete, этап E9),
    /// а после разблокировки журнал должен открыться в том же процессе.
    private static var opened: Journal?

    static func journal() throws -> Journal {
        if let opened { return opened }
        let journal = Journal(storage: try SwiftDataJournalStorage())
        opened = journal
        return journal
    }

    static let payerState = UserDefaultsPayerStateStore()

    static func payer(for profile: ParticipantProfile) throws -> Payer {
        Payer(journal: try journal(), certificate: try profile.parsedCertificate(), state: payerState)
    }

    static func receiver(for profile: ParticipantProfile) throws -> Receiver {
        Receiver(journal: try journal(), ownId: profile.participantId, nodePublicKey: profile.nodePublicKey)
    }

    static let syncState = UserDefaultsSyncStateStore()

    /// Время последней синхронизации с узлом (записывает Synchronizer).
    static var lastSyncAt: Int64? { syncState.load().lastSyncAt }

    /// Время устройства в секундах Unix: оплата идет без сети, по часам устройства.
    static var now: Int64 { Int64(Date().timeIntervalSince1970) }
}
