// Уведомления (docs/10, п. 5, В6; этап E10). Тексты составляет ClientJournal (Notices),
// здесь — показ: системное уведомление, когда приложение в фоне, и баннер внутри
// приложения, когда оно на экране. Push-уведомлений (APNs) нет: уведомление об исполнении
// приходит после первой синхронизации, которая случилась после клиринга.
//
// Разрешение запрашивается после регистрации, у уже зарегистрированных — при включении
// автосинхронизации или при первом запуске с включенной автосинхронизацией.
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

@MainActor
@Observable
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AppNotifications()

    /// Баннер внутри приложения (уведомление об исполнении, пока приложение на экране).
    private(set) var banner: Notice?

    /// Приложение на экране (scenePhase == .active).
    @ObservationIgnored var appActive = false
    @ObservationIgnored private var bannerTask: Task<Void, Never>?

    /// На какой срок сертификата назначено предупреждение «истекает в течение суток».
    private static let warningKey = "certificate-warning-valid-until"

    private override init() {}

    /// До первого показа: делегат решает, показывать ли уведомление поверх открытого приложения.
    func start() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// Участник зарегистрирован и автосинхронизация включена: спросить разрешение (один раз,
    /// дальше система ответ запоминает) и назначить предупреждение о сроке сертификата.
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

    /// Показать уведомление: на экране — баннером в приложении, иначе — системным.
    func deliver(_ notice: Notice) {
        if onScreen {
            // Об ошибках, которые требуют человека, на главном экране уже красный баннер.
            guard notice.kind == .cleared else { return }
            show(notice)
        } else {
            post(notice, at: nil)
        }
    }

    /// Сертификат получен или обновлен: предупредить за сутки до конца срока. Система покажет
    /// предупреждение, даже если приложение не запущено; новый сертификат его заменяет.
    func scheduleCertificateWarning(_ certificate: Certificate) {
        let validUntil = certificate.validUntil
        let defaults = UserDefaults.standard
        let scheduledFor = (defaults.object(forKey: Self.warningKey) as? NSNumber)?.int64Value
        guard let warning = Notices.certificateExpiring(validFrom: certificate.validFrom, validUntil: validUntil,
                                                        now: AppJournal.now, scheduledFor: scheduledFor)
        else { return }
        // Срок сертификата считается по часам устройства, поэтому и предупреждение — на время
        // по календарю, а не через интервал.
        let fireAt = warning.fireAt > AppJournal.now
            ? Date(timeIntervalSince1970: TimeInterval(warning.fireAt)) : nil
        post(warning.notice, at: fireAt)
        defaults.set(NSNumber(value: validUntil), forKey: Self.warningKey)
    }

    /// Регистрация сброшена: предупреждение о сертификате прежнего участника не нужно.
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

    /// На macOS окно остается «активным» для SwiftUI, даже когда пользователь в другом
    /// приложении, поэтому проверяется и активность самого приложения.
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

    /// fireAt nil — показать сразу.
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
        // Без разрешения система уведомление не покажет; синхронизация от этого не зависит.
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Уведомление пришло, пока приложение на экране (например, назначенное предупреждение
    /// о сертификате): показать его как обычно, баннером системы.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
