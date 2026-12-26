//
//  MonitorConfig.swift
//  mac-ssd-monitor
//

import Foundation

nonisolated struct MonitorConfig: Codable, Equatable, Sendable {
    var pollIntervalSeconds: TimeInterval = 5 * TimeUnits.minute
    var writeRateThresholdGBPerHour: Double = 50.0
    var dailyWriteThresholdGB: Double = 150.0
    var minRateIntervalSeconds: TimeInterval = TimeUnits.minute
    var mediaErrorThreshold: UInt64 = 0
    var alertOnCriticalWarning: Bool = true
    var alertCooldownSeconds: TimeInterval = 30 * TimeUnits.minute
    var maxLogSizeMB: Double = 5.0

    static let `default` = MonitorConfig()

    /// Accepted range for each setting; anything outside is clamped.
    enum Limits {
        static let pollIntervalSeconds: ClosedRange<Double> = 10...TimeUnits.day
        static let writeRateThresholdGBPerHour: ClosedRange<Double> = 0...100_000
        static let dailyWriteThresholdGB: ClosedRange<Double> = 0...100_000
        static let minRateIntervalSeconds: ClosedRange<Double> = 0...TimeUnits.hour
        static let alertCooldownSeconds: ClosedRange<Double> = 0...TimeUnits.day
        static let maxLogSizeMB: ClosedRange<Double> = 1...100
    }

    private static let bytesPerMB = 1_048_576.0

    /// Settings shows the cooldown in minutes.
    var alertCooldownMinutes: Double {
        get { alertCooldownSeconds / TimeUnits.minute }
        set { alertCooldownSeconds = newValue * TimeUnits.minute }
    }

    var maxLogSizeBytes: Int {
        max(1, Int(maxLogSizeMB * Self.bytesPerMB))
    }

    func clamped() -> MonitorConfig {
        let defaults = MonitorConfig.default
        var copy = self
        copy.pollIntervalSeconds = Self.clamp(pollIntervalSeconds, to: Limits.pollIntervalSeconds, fallback: defaults.pollIntervalSeconds)
        copy.writeRateThresholdGBPerHour = Self.clamp(writeRateThresholdGBPerHour, to: Limits.writeRateThresholdGBPerHour, fallback: defaults.writeRateThresholdGBPerHour)
        copy.dailyWriteThresholdGB = Self.clamp(dailyWriteThresholdGB, to: Limits.dailyWriteThresholdGB, fallback: defaults.dailyWriteThresholdGB)
        copy.minRateIntervalSeconds = Self.clamp(minRateIntervalSeconds, to: Limits.minRateIntervalSeconds, fallback: defaults.minRateIntervalSeconds)
        copy.alertCooldownSeconds = Self.clamp(alertCooldownSeconds, to: Limits.alertCooldownSeconds, fallback: defaults.alertCooldownSeconds)
        copy.maxLogSizeMB = Self.clamp(maxLogSizeMB, to: Limits.maxLogSizeMB, fallback: defaults.maxLogSizeMB)
        return copy
    }

    /// `min(max(x, lo), hi)` passes NaN through, so non-finite input falls back
    /// to the default before clamping.
    private static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        guard !value.isNaN else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Reads configuration once at startup and writes to `UserDefaults` ONLY when
/// the user explicitly changes settings in the GUI (never during polling).
nonisolated struct ConfigStore: Sendable {
    private enum Keys {
        static let pollIntervalSeconds = "pollIntervalSeconds"
        static let writeRateThresholdGBPerHour = "writeRateThresholdGBPerHour"
        static let dailyWriteThresholdGB = "dailyWriteThresholdGB"
        static let minRateIntervalSeconds = "minRateIntervalSeconds"
        static let mediaErrorThreshold = "mediaErrorThreshold"
        static let alertOnCriticalWarning = "alertOnCriticalWarning"
        static let alertCooldownSeconds = "alertCooldownSeconds"
        static let maxLogSizeMB = "maxLogSizeMB"
    }

    private let suiteName: String?

    init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private func defaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    func load() -> MonitorConfig {
        let store = defaults()
        var config = MonitorConfig.default

        if store.object(forKey: Keys.pollIntervalSeconds) != nil {
            config.pollIntervalSeconds = store.double(forKey: Keys.pollIntervalSeconds)
        }
        if store.object(forKey: Keys.writeRateThresholdGBPerHour) != nil {
            config.writeRateThresholdGBPerHour = store.double(forKey: Keys.writeRateThresholdGBPerHour)
        }
        if store.object(forKey: Keys.dailyWriteThresholdGB) != nil {
            config.dailyWriteThresholdGB = store.double(forKey: Keys.dailyWriteThresholdGB)
        }
        if store.object(forKey: Keys.minRateIntervalSeconds) != nil {
            config.minRateIntervalSeconds = store.double(forKey: Keys.minRateIntervalSeconds)
        }
        if let storedMediaErrors = store.object(forKey: Keys.mediaErrorThreshold) as? NSNumber {
            config.mediaErrorThreshold = storedMediaErrors.uint64Value
        }
        if store.object(forKey: Keys.alertOnCriticalWarning) != nil {
            config.alertOnCriticalWarning = store.bool(forKey: Keys.alertOnCriticalWarning)
        }
        if store.object(forKey: Keys.alertCooldownSeconds) != nil {
            config.alertCooldownSeconds = store.double(forKey: Keys.alertCooldownSeconds)
        }
        if store.object(forKey: Keys.maxLogSizeMB) != nil {
            config.maxLogSizeMB = store.double(forKey: Keys.maxLogSizeMB)
        }

        return config.clamped()
    }

    func save(_ config: MonitorConfig) {
        let normalized = config.clamped()
        let store = defaults()
        store.set(normalized.pollIntervalSeconds, forKey: Keys.pollIntervalSeconds)
        store.set(normalized.writeRateThresholdGBPerHour, forKey: Keys.writeRateThresholdGBPerHour)
        store.set(normalized.dailyWriteThresholdGB, forKey: Keys.dailyWriteThresholdGB)
        store.set(normalized.minRateIntervalSeconds, forKey: Keys.minRateIntervalSeconds)
        store.set(NSNumber(value: normalized.mediaErrorThreshold), forKey: Keys.mediaErrorThreshold)
        store.set(normalized.alertOnCriticalWarning, forKey: Keys.alertOnCriticalWarning)
        store.set(normalized.alertCooldownSeconds, forKey: Keys.alertCooldownSeconds)
        store.set(normalized.maxLogSizeMB, forKey: Keys.maxLogSizeMB)
    }
}
