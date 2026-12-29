import Foundation
import ClearingProtocol
import ClientJournal
import ClientNetwork

extension Notification.Name {
    /// Журнал изменился: экраны должны перечитать остаток и записи.
    static let journalChanged = Notification.Name("ru.diplom.OfflineClearing.journalChanged")
}

/// Общие для всех экранов журнал, плательщик и получатель.
///
/// Хранилище открывается один раз и используется с главного потока.
enum AppJournal {
    static func notifyChanged() {
        NotificationCenter.default.post(name: .journalChanged, object: nil)
    }

    /// Открытый журнал.
    ///
    /// Неудачная попытка не запоминается. Пока iPhone заблокирован, файл журнала недоступен,
    /// но после разблокировки журнал должен открыться без перезапуска приложения.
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

    /// Время последней успешной синхронизации с узлом.
    static var lastSyncAt: Int64? { syncState.load().lastSyncAt }

    /// Номера записей, которые отклонил узел.
    static var rejectedIndexes: Set<Int64> { syncState.load().rejectedIndexes ?? [] }

    /// Текущее время устройства в секундах Unix. Оплата идет без сети, другого времени нет.
    static var now: Int64 { Int64(Date().timeIntervalSince1970) }
}
