//
//  MonitorState.swift
//  mac-ssd-monitor
//

import Foundation

/// Everything the panel and Settings show. The monitor sends a copy to the panel
/// process whenever it changes.
nonisolated struct MonitorState: Codable, Equatable, Sendable {
    var config: MonitorConfig
    var latestSnapshot: NVMeSnapshot?
    var latestEvaluation: EvaluationResult?
    var writeReport: WriteReport?
    var lastError: String?
    var logMetadata: LogStorageMetadata
    var notificationState: NotificationPermissionState = .unknown
    var launchAtLoginEnabled = false
    var launchAtLoginNeedsApproval = false
    var isChecking = false
    var statusBannerMessage: String?

    var hasActiveAlertOrError: Bool {
        if lastError != nil || activeHealthIssue != nil || activeWriteIssue != nil {
            return true
        }
        guard let eval = latestEvaluation else {
            return false
        }
        return !eval.alerts.isEmpty
    }

    /// A drive health problem that is still present in the latest reading,
    /// whether or not a notification fired for it on this poll (cooldowns can
    /// hold back repeat notifications while the condition persists).
    var activeHealthIssue: String? {
        guard let snapshot = latestSnapshot else {
            return nil
        }
        if snapshot.criticalWarning != 0 {
            return "Critical Warning Active"
        }
        if snapshot.mediaErrors > config.mediaErrorThreshold {
            return "Media Errors Above Threshold"
        }
        return nil
    }

    /// Writes that are still over a threshold, whether or not a notification
    /// fired for them on this poll.
    var activeWriteIssue: String? {
        guard let evaluation = latestEvaluation else {
            return nil
        }
        if config.writeRateThresholdGBPerHour > 0,
            let rate = evaluation.sustainedRateGBPerHour, rate > config.writeRateThresholdGBPerHour {
            return "Write Rate Above Threshold"
        }
        if config.dailyWriteThresholdGB > 0,
            let daily = evaluation.dailyWrites, daily.gigabytes > config.dailyWriteThresholdGB {
            return "24-Hour Writes Above Threshold"
        }
        return nil
    }

    var menuBarSymbolName: String {
        hasActiveAlertOrError ? "exclamationmark.triangle.fill" : "internaldrive"
    }
}
