import Foundation
import Observation
import SwiftUI
#if os(macOS)
import AppKit
#endif
import UserNotifications
import ClearingProtocol
import ClientJournal
import ClientNetwork

/// Уведомления об исполнении платежей, приостановке участника, ошибках синхронизации
/// и окончании сертификата.
///
/// Тексты составляет `Notices`, здесь только показ. Push-уведомлений нет: об исполнении
/// приложение узнает при первой синхронизации после клиринга.
@MainActor
@Observable
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AppNotifications()

    /// Уведомление, которое сейчас показано баннером внутри приложения.
    private(set) var banner: Notice?

    /// Находится ли приложение на переднем плане.
    @ObservationIgnored var appActive = false
    @ObservationIgnored private var bannerTask: Task<Void, Never>?

    /// Ключ настроек: срок сертификата, для которого уже назначено предупреждение.
    private static let warningKey = "certificate-warning-valid-until"

    private override init() {}

    /// Назначает делегата центра уведомлений. Вызывается при запуске, до первого уведомления.
    func start() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// Запрашивает разрешение на уведомления и назначает предупреждение о сроке сертификата.
    ///
    /// Вызывается, когда участник зарегистрирован и автосинхронизация включена. Система
    /// спрашивает разрешение один раз и запоминает ответ.
    func profileReady(_ profile: ParticipantProfile) {
        if let certificate = try? profile.parsedCertificate() {
            scheduleCertificateWarning(certificate)
        }
        Task {
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    /// Показывает уведомление: баннером, если приложение на экране, иначе через систему.
    func deliver(_ notice: Notice) {
        if onScreen {
            // Об ошибках на главном экране уже сообщает красная плашка.
            guard notice.kind == .cleared else { return }
            show(notice)
        } else {
            post(notice, at: nil)
        }
    }

    /// Назначает предупреждение за сутки до окончания сертификата.
    ///
    /// Система покажет его, даже если приложение закрыто. Новый сертификат заменяет
    /// прежнее предупреждение.
    func scheduleCertificateWarning(_ certificate: Certificate) {
        let validUntil = certificate.validUntil
        let defaults = UserDefaults.standard
        let scheduledFor = (defaults.object(forKey: Self.warningKey) as? NSNumber)?.int64Value
        guard let warning = Notices.certificateExpiring(validFrom: certificate.validFrom, validUntil: validUntil,
                                                        now: AppJournal.now, scheduledFor: scheduledFor)
        else { return }
        // Срок сертификата проверяется по часам устройства, поэтому предупреждение назначается
        // на дату, а не через интервал.
        let fireAt = warning.fireAt > AppJournal.now
            ? Date(timeIntervalSince1970: TimeInterval(warning.fireAt)) : nil
        post(warning.notice, at: fireAt)
        defaults.set(NSNumber(value: validUntil), forKey: Self.warningKey)
    }

    /// Отменяет предупреждение о сертификате после сброса регистрации.
    func registrationRemoved() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: [Notice.Kind.certificateExpiring.rawValue])
        UserDefaults.standard.removeObject(forKey: Self.warningKey)
    }

    func dismissBanner() {
        bannerTask?.cancel()
        withAnimation { banner = nil }
    }

    // MARK: Показ

    /// На macOS окно остается активным для SwiftUI, даже когда пользователь работает в другой
    /// программе, поэтому дополнительно проверяется активность самого приложения.
    private var onScreen: Bool {
        #if os(macOS)
        return appActive && NSApplication.shared.isActive
        #else
        return appActive
        #endif
    }

    private func show(_ notice: Notice) {
        withAnimation { banner = notice }
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation { self?.banner = nil }
        }
    }

    /// Отправляет системное уведомление. Если `fireAt` не задан, оно показывается сразу.
    private func post(_ notice: Notice, at fireAt: Date?) {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        let trigger = fireAt.map { date in
            UNCalendarNotificationTrigger(
                dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second],
                                                              from: date),
                repeats: false)
        }
        let request = UNNotificationRequest(identifier: notice.identifier, content: content, trigger: trigger)
        // Без разрешения система не покажет уведомление. На синхронизацию это не влияет.
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Показывает баннером системы уведомление, которое пришло при открытом приложении.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
