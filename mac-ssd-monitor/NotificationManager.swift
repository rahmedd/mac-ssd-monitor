//
//  NotificationManager.swift
//  mac-ssd-monitor
//

import AppKit
import Foundation
import UserNotifications

nonisolated enum NotificationPermissionState: Codable, Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case provisional
    case unknown

    var displayLabel: String {
        switch self {
        case .notDetermined: return "Not Enabled"
        case .authorized: return "Enabled"
        case .denied: return "Denied in System Settings"
        case .provisional: return "Provisional"
        case .unknown: return "Unknown"
        }
    }
}

protocol AlertDelivering: Sendable {
    func permissionState() async -> NotificationPermissionState
    func requestPermission() async -> Bool
    /// Returns whether the alert was delivered.
    func send(alert: AlertEvent) async -> Bool
    func sendTestNotification() async throws
}

/// Shows banners even while the app is frontmost (popover or Settings open).
/// Without a `willPresent` delegate, macOS drops notifications for the active app.
nonisolated final class ForegroundNotificationPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

nonisolated final class UNNotificationSender: AlertDelivering {
    /// `UNUserNotificationCenter.delegate` is weak, so keep the presenter alive here.
    private static let foregroundPresenter = ForegroundNotificationPresenter()

    static func installForegroundPresentation() {
        UNUserNotificationCenter.current().delegate = foregroundPresenter
    }

    private var center: UNUserNotificationCenter {
        UNUserNotificationCenter.current()
    }

    func permissionState() async -> NotificationPermissionState {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .authorized: return .authorized
        case .denied: return .denied
        case .provisional: return .provisional
        case .ephemeral: return .authorized
        @unknown default: return .unknown
        }
    }

    func requestPermission() async -> Bool {
        do {
            return try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            return false
        }
    }

    func send(alert: AlertEvent) async -> Bool {
        let status = await permissionState()
        guard status == .authorized || status == .provisional else {
            return false
        }

        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: alert.kind.rawValue,
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
            return true
        } catch {
            return false
        }
    }

    func sendTestNotification() async throws {
        var status = await permissionState()
        if status == .notDetermined {
            _ = await requestPermission()
            status = await permissionState()
        }
        guard status == .authorized || status == .provisional else {
            throw NSError(
                domain: "SSDMonitorNotifications",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Notifications are disabled. Enable them in System Settings."]
            )
        }

        let content = UNMutableNotificationContent()
        content.title = "SSD Monitor Test Alert"
        content.body = "Notifications are configured and working for your built-in NVMe drive."
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "ssd-monitor-test",
            content: content,
            trigger: nil
        )
        try await center.add(request)
    }

    @MainActor
    static func openSystemNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
