//
//  MonitorConfig.swift
//  mac-ssd-monitor
//

import Foundation

nonisolated struct MonitorConfig: Equatable, Sendable {
    var pollIntervalSeconds: TimeInterval = 300
    var writeRateThresholdGBPerHour: Double = 25.0
    var writeDeltaThresholdGB: Double = 5.0
    var minRateIntervalSeconds: TimeInterval = 60
    var mediaErrorThreshold: UInt64 = 0
    var alertOnCriticalWarning: Bool = true
    var alertCooldownSeconds: TimeInterval = 1800
    var maxLogSizeMB: Double = 5.0

    static let `default` = MonitorConfig()

    var maxLogSizeBytes: Int {
        max(1, Int(maxLogSizeMB * 1_048_576.0))
    }

    func clamped() -> MonitorConfig {
        let defaults = MonitorConfig.default
        var copy = self
        copy.pollIntervalSeconds = Self.clamp(pollIntervalSeconds, 10, 86_400, fallback: defaults.pollIntervalSeconds)
        copy.writeRateThresholdGBPerHour = Self.clamp(writeRateThresholdGBPerHour, 0, 100_000, fallback: defaults.writeRateThresholdGBPerHour)
        copy.writeDeltaThresholdGB = Self.clamp(writeDeltaThresholdGB, 0, 100_000, fallback: defaults.writeDeltaThresholdGB)
        copy.minRateIntervalSeconds = Self.clamp(minRateIntervalSeconds, 0, 3_600, fallback: defaults.minRateIntervalSeconds)
        copy.alertCooldownSeconds = Self.clamp(alertCooldownSeconds, 0, 86_400, fallback: defaults.alertCooldownSeconds)
        copy.maxLogSizeMB = Self.clamp(maxLogSizeMB, 1, 100, fallback: defaults.maxLogSizeMB)
        return copy
    }

    /// `min(max(x, lo), hi)` passes NaN through, so non-finite input falls back
    /// to the default before clamping.
    private static func clamp(_ value: Double, _ lower: Double, _ upper: Double, fallback: Double) -> Double {
        guard !value.isNaN else { return fallback }
        return min(max(value, lower), upper)
    }
}

/// Reads configuration once at startup and writes to `UserDefaults` ONLY when
/// the user explicitly changes settings in the GUI (never during polling).
nonisolated struct ConfigStore: Sendable {
    private enum Keys {
        static let pollIntervalSeconds = "pollIntervalSeconds"
        static let writeRateThresholdGBPerHour = "writeRateThresholdGBPerHour"
        static let writeDeltaThresholdGB = "writeDeltaThresholdGB"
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
        if store.object(forKey: Keys.writeDeltaThresholdGB) != nil {
            config.writeDeltaThresholdGB = store.double(forKey: Keys.writeDeltaThresholdGB)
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
        store.set(normalized.writeDeltaThresholdGB, forKey: Keys.writeDeltaThresholdGB)
        store.set(normalized.minRateIntervalSeconds, forKey: Keys.minRateIntervalSeconds)
        store.set(NSNumber(value: normalized.mediaErrorThreshold), forKey: Keys.mediaErrorThreshold)
        store.set(normalized.alertOnCriticalWarning, forKey: Keys.alertOnCriticalWarning)
        store.set(normalized.alertCooldownSeconds, forKey: Keys.alertCooldownSeconds)
        store.set(normalized.maxLogSizeMB, forKey: Keys.maxLogSizeMB)
    }
}
