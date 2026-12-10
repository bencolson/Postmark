import Foundation
import UserNotifications

/// Delivers macOS Notification Center alerts for Postmark errors only.
/// Sets itself as `UNUserNotificationCenterDelegate` so error banners still
/// appear when Postmark is frontmost, and clicking an alert opens Activity.
@MainActor
final class Notifier: NSObject {
    static let shared = Notifier()

    private var quietHours: QuietHours?
    private var delegateInstalled = false

    /// Called when the user clicks a Postmark notification in Notification Center.
    var onOpenActivity: (() -> Void)?

    private override init() {
        super.init()
    }

    func setQuietHours(_ qh: QuietHours?) {
        quietHours = qh
    }

    /// True when quiet hours are active right now.
    func isQuietNow() -> Bool {
        quietHours?.isActive() ?? false
    }

    func requestAuthorizationIfNeeded() async {
        installDelegateIfNeeded()
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined:
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                if !granted {
                    ActivityLog.shared.record(
                        "Notifications not granted — enable Postmark in System Settings → Notifications for error alerts",
                        kind: .app,
                        level: .debug
                    )
                }
            } catch {
                ActivityLog.shared.record(
                    "Notification authorization failed: \(error.localizedDescription)",
                    kind: .app,
                    level: .debug
                )
            }
        case .denied:
            ActivityLog.shared.record(
                "Notifications denied in System Settings — error banners will not appear",
                kind: .app,
                level: .debug
            )
        default:
            break
        }
    }

    /// Post a macOS Notification Center alert for one or more error messages.
    func postErrors(_ errors: [String], title: String? = nil) {
        let nonEmpty = errors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }

        let alertTitle = title ?? (
            nonEmpty.count == 1
                ? "Postmark Error"
                : "Postmark: \(nonEmpty.count) Errors"
        )
        let body = nonEmpty.prefix(3).joined(separator: "\n")

        Task { @MainActor in
            await deliver(title: alertTitle, body: body)
        }
    }

    // MARK: - Delivery

    private func installDelegateIfNeeded() {
        guard !delegateInstalled else { return }
        UNUserNotificationCenter.current().delegate = self
        delegateInstalled = true
    }

    private func deliver(title: String, body: String) async {
        installDelegateIfNeeded()
        let center = UNUserNotificationCenter.current()
        var status = await center.notificationSettings().authorizationStatus

        if status == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            status = await center.notificationSettings().authorizationStatus
        }

        guard status == .authorized || status == .provisional else {
            return
        }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
        } catch {
            ActivityLog.shared.record(
                "Failed to deliver notification: \(error.localizedDescription)",
                kind: .app,
                level: .debug
            )
        }
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension Notifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run {
            self.onOpenActivity?()
        }
    }
}

/// The notification surface triage needs, so tests can capture alerts instead
/// of touching UNUserNotificationCenter (which requires an app bundle).
@MainActor
protocol TriageNotifying: AnyObject {
    func setQuietHours(_ qh: QuietHours?)
    func postErrors(_ errors: [String], title: String?)
}

extension Notifier: TriageNotifying {}
