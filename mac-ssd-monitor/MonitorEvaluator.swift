//
//  MonitorEvaluator.swift
//  mac-ssd-monitor
//

import Foundation

nonisolated struct LogEntry: Codable, Equatable, Sendable {
    /// The log's columns, in file order. Writing, reading and the header all use
    /// this list. Raise `formatVersion` when changing it. Older logs are not
    /// supported; check that their lines fail to parse instead of being misread.
    enum Column: String, CaseIterable {
        case timestamp = "ts"
        case serialHash = "serial_hash"
        case dataUnits = "units"
        case deltaGB = "delta_gb"
        case rateGBPerHour = "rate_gb_hr"
        case elapsedSeconds = "elapsed_s"
        case mediaErrors = "media_err"
        case errorLogEntries = "err_log"
        case criticalWarning = "crit_warn"
        case temperatureCelsius = "temp_c"
        case availableSparePercent = "spare_pct"
        case lastRateAlert = "last_rate_alert_ts"
        case lastDailyAlert = "last_daily_alert_ts"
        case lastErrorAlert = "last_err_alert_ts"
        case lastCriticalAlert = "last_crit_alert_ts"
        case alertedWarningFlags = "alerted_crit_warn"
    }

    private static let separator = ","
    private static let commentPrefix = "#"
    private static let formatVersion = "v2"

    static let csvHeader = (["\(commentPrefix) \(formatVersion)"] + Column.allCases.map(\.rawValue))
        .joined(separator: separator)

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    let timestamp: TimeInterval
    let serialHash: String
    let dataUnitsWritten: UInt64
    let deltaGB: Double?
    let rateGBPerHour: Double?
    let elapsedSeconds: TimeInterval?
    let mediaErrors: UInt64
    let errorLogEntries: UInt64
    let criticalWarning: UInt8
    let temperatureCelsius: Int?
    let availableSparePercent: UInt8
    var lastRateAlertTimestamp: TimeInterval?
    var lastDailyAlertTimestamp: TimeInterval?
    /// Last media error alert.
    var lastErrorAlertTimestamp: TimeInterval?
    var lastCriticalAlertTimestamp: TimeInterval? = nil
    /// Critical warning flags alerted since the last reminder was due.
    var alertedWarningFlags: UInt8 = 0

    /// Forgets an alert that wasn't delivered, so the next check tries again.
    mutating func clearAlert(_ kind: AlertKind) {
        switch kind {
        case .writeRate: lastRateAlertTimestamp = nil
        case .dailyWrites: lastDailyAlertTimestamp = nil
        case .mediaErrors: lastErrorAlertTimestamp = nil
        case .criticalWarning: lastCriticalAlertTimestamp = nil
        }
    }

    func toCSVLine() -> String {
        Column.allCases.map(csvField).joined(separator: Self.separator)
    }

    private func csvField(_ column: Column) -> String {
        switch column {
        case .timestamp: return formatTimestamp(timestamp)
        case .serialHash: return serialHash
        case .dataUnits: return String(dataUnitsWritten)
        case .deltaGB: return deltaGB.map { formatDouble($0, precision: 4) } ?? ""
        case .rateGBPerHour: return rateGBPerHour.map { formatDouble($0, precision: 3) } ?? ""
        case .elapsedSeconds: return elapsedSeconds.map { formatDouble($0, precision: 1) } ?? ""
        case .mediaErrors: return String(mediaErrors)
        case .errorLogEntries: return String(errorLogEntries)
        case .criticalWarning: return String(criticalWarning)
        case .temperatureCelsius: return temperatureCelsius.map(String.init) ?? ""
        case .availableSparePercent: return String(availableSparePercent)
        case .lastRateAlert: return lastRateAlertTimestamp.map(formatTimestamp) ?? ""
        case .lastDailyAlert: return lastDailyAlertTimestamp.map(formatTimestamp) ?? ""
        case .lastErrorAlert: return lastErrorAlertTimestamp.map(formatTimestamp) ?? ""
        case .lastCriticalAlert: return lastCriticalAlertTimestamp.map(formatTimestamp) ?? ""
        case .alertedWarningFlags: return String(alertedWarningFlags)
        }
    }

    static func parseCSVLine(_ rawLine: Substring) -> LogEntry? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.hasPrefix(commentPrefix) else {
            return nil
        }

        let parts = line.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == Column.allCases.count else {
            return nil
        }
        let fields = Dictionary(uniqueKeysWithValues: zip(Column.allCases, parts))
        func field(_ column: Column) -> Substring { fields[column] ?? "" }

        guard
            let ts = Double(field(.timestamp)), ts.isFinite,
            !field(.serialHash).isEmpty,
            let dataUnits = UInt64(field(.dataUnits)),
            let mediaErrors = UInt64(field(.mediaErrors)),
            let errorLogEntries = UInt64(field(.errorLogEntries)),
            let critWarn = UInt8(field(.criticalWarning)),
            let sparePct = UInt8(field(.availableSparePercent)),
            let alertedFlags = UInt8(field(.alertedWarningFlags))
        else {
            return nil
        }

        guard
            let deltaGB = parseOptionalDouble(field(.deltaGB)),
            let rateGBPerHour = parseOptionalDouble(field(.rateGBPerHour)),
            let elapsedSeconds = parseOptionalDouble(field(.elapsedSeconds)),
            let tempC = parseOptionalInt(field(.temperatureCelsius)),
            let lastRateAlert = parseOptionalDouble(field(.lastRateAlert)),
            let lastDailyAlert = parseOptionalDouble(field(.lastDailyAlert)),
            let lastErrAlert = parseOptionalDouble(field(.lastErrorAlert)),
            let lastCritAlert = parseOptionalDouble(field(.lastCriticalAlert))
        else {
            return nil
        }

        return LogEntry(
            timestamp: ts,
            serialHash: String(field(.serialHash)),
            dataUnitsWritten: dataUnits,
            deltaGB: deltaGB,
            rateGBPerHour: rateGBPerHour,
            elapsedSeconds: elapsedSeconds,
            mediaErrors: mediaErrors,
            errorLogEntries: errorLogEntries,
            criticalWarning: critWarn,
            temperatureCelsius: tempC,
            availableSparePercent: sparePct,
            lastRateAlertTimestamp: lastRateAlert,
            lastDailyAlertTimestamp: lastDailyAlert,
            lastErrorAlertTimestamp: lastErrAlert,
            lastCriticalAlertTimestamp: lastCritAlert,
            alertedWarningFlags: alertedFlags
        )
    }

    private func formatTimestamp(_ value: TimeInterval) -> String {
        formatDouble(value, precision: 3)
    }

    private func formatDouble(_ value: Double, precision: Int) -> String {
        String(format: "%.\(precision)f", locale: Self.posixLocale, value)
    }

    private static func parseOptionalDouble(_ field: Substring) -> Double?? {
        if field.isEmpty { return .some(nil) }
        guard let value = Double(field), value.isFinite else { return nil }
        return .some(value)
    }

    private static func parseOptionalInt(_ field: Substring) -> Int?? {
        if field.isEmpty { return .some(nil) }
        guard let value = Int(field) else { return nil }
        return .some(value)
    }
}

nonisolated enum RebaselineReason: Codable, Equatable, Sendable {
    case driveChanged
    case counterReset
}

nonisolated enum EvaluationStatus: Codable, Equatable, Sendable {
    case baseline
    case normal
    case rebaselined(RebaselineReason)
    case clockSkew
}

nonisolated enum AlertKind: String, Codable, Equatable, Sendable {
    case writeRate = "ssd-write-rate"
    case dailyWrites = "ssd-daily-writes"
    case mediaErrors = "ssd-media-errors"
    case criticalWarning = "ssd-critical-warning"
}

nonisolated struct AlertEvent: Codable, Equatable, Sendable {
    let kind: AlertKind
    let title: String
    let body: String
}

nonisolated struct EvaluationResult: Codable, Equatable, Sendable {
    let status: EvaluationStatus
    let entry: LogEntry
    let alerts: [AlertEvent]
    let rateSuppressedForShortInterval: Bool
    /// Write rate over at least the minimum interval, which is what the rate
    /// alert uses. `nil` if no reading is old enough yet.
    let sustainedRateGBPerHour: Double?
    let dailyWrites: DailyWrites?

    /// Adds the biggest writers to the rate alert, when they are known. The daily
    /// alert is left alone: the breakdown only covers the last interval.
    func namingWriters(_ breakdown: WriteBreakdown?) -> EvaluationResult {
        // Most checks have no alert to add to. Formatting sizes loads about 1 MB of
        // system data that stays in memory, so do it only when needed.
        guard alerts.contains(where: { $0.kind == .writeRate }),
            let summary = breakdown?.summary(), !summary.isEmpty else {
            return self
        }
        return EvaluationResult(
            status: status,
            entry: entry,
            alerts: alerts.map { alert in
                switch alert.kind {
                case .writeRate:
                    return AlertEvent(kind: alert.kind, title: alert.title, body: "\(alert.body) Top writers: \(summary).")
                case .dailyWrites, .mediaErrors, .criticalWarning:
                    return alert
                }
            },
            rateSuppressedForShortInterval: rateSuppressedForShortInterval,
            sustainedRateGBPerHour: sustainedRateGBPerHour,
            dailyWrites: dailyWrites
        )
    }
}

nonisolated enum MonitorEvaluator {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    /// Repeats for a problem that is still present. Media errors never clear, so
    /// a short cooldown would nag forever. New problems always alert at once.
    static let healthReminderSeconds = TimeUnits.day

    static func evaluate(
        snapshot: NVMeSnapshot,
        previous: LogEntry?,
        history: [LogEntry] = [],
        config: MonitorConfig
    ) -> EvaluationResult {
        let normalized = config.clamped()
        let errorThreshold = normalized.mediaErrorThreshold

        var status: EvaluationStatus = .baseline
        var deltaGB: Double?
        var rateGBPerHour: Double?
        var elapsedSeconds: TimeInterval?
        var rateSuppressed = false
        var sustainedRate: Double?
        var alerts: [AlertEvent] = []

        var nextRateAlertTS = previous?.lastRateAlertTimestamp
        var nextDailyAlertTS = previous?.lastDailyAlertTimestamp
        var nextErrorAlertTS = previous?.lastErrorAlertTimestamp
        var nextCriticalAlertTS = previous?.lastCriticalAlertTimestamp

        // Only flags missing from this set alert. It empties when a reminder is
        // due, so lasting warnings repeat daily and flickering ones don't nag.
        var alertedFlags = previous?.alertedWarningFlags ?? 0
        if isCooldownExpired(
            lastAlertTimestamp: previous?.lastCriticalAlertTimestamp,
            now: snapshot.timestamp,
            cooldown: healthReminderSeconds
        ) {
            alertedFlags = 0
        }

        let errorCooldownReady = isCooldownExpired(
            lastAlertTimestamp: previous?.lastErrorAlertTimestamp,
            now: snapshot.timestamp,
            cooldown: healthReminderSeconds
        )

        let dailyWrites = DailyWrites(snapshot: snapshot, history: history)
        if let dailyWrites,
            normalized.dailyWriteThresholdGB > 0,
            dailyWrites.gigabytes > normalized.dailyWriteThresholdGB,
            isCooldownExpired(
                lastAlertTimestamp: previous?.lastDailyAlertTimestamp,
                now: snapshot.timestamp,
                cooldown: DailyWrites.windowSeconds
            ) {
            let body = "\(formatNumber(dailyWrites.gigabytes, decimals: 0)) GB written in the last \(formatDuration(dailyWrites.coveredSeconds)) (threshold: \(formatNumber(normalized.dailyWriteThresholdGB, decimals: 0)) GB per 24 hours)."
            alerts.append(AlertEvent(kind: .dailyWrites, title: "High Daily SSD Writes", body: body))
            nextDailyAlertTS = snapshot.timestamp
        }

        var hasNewMediaErrors = false
        var shouldCheckMediaThreshold = snapshot.mediaErrors > errorThreshold && errorCooldownReady

        if let prev = previous {
            if prev.serialHash != snapshot.serialHash {
                status = .rebaselined(.driveChanged)
                nextRateAlertTS = nil
                nextDailyAlertTS = nil
                nextErrorAlertTS = nil
                nextCriticalAlertTS = nil
                alertedFlags = 0
                shouldCheckMediaThreshold = snapshot.mediaErrors > errorThreshold
            } else {
                let elapsed = snapshot.timestamp - prev.timestamp
                elapsedSeconds = elapsed > 0 ? elapsed : nil

                if snapshot.mediaErrors > prev.mediaErrors {
                    hasNewMediaErrors = true
                } else if snapshot.mediaErrors < prev.mediaErrors {
                    // Counter reset on media errors; don't fabricate a delta.
                    hasNewMediaErrors = false
                    shouldCheckMediaThreshold = snapshot.mediaErrors > errorThreshold && errorCooldownReady
                }

                guard let unitsDelta = snapshot.dataUnitsWritten.subtracting(prev.dataUnitsWritten) else {
                    status = .rebaselined(.counterReset)
                    evaluateHealthAlerts(
                        snapshot: snapshot,
                        hasNewMediaErrors: hasNewMediaErrors,
                        shouldCheckMediaThreshold: shouldCheckMediaThreshold,
                        config: normalized,
                        alerts: &alerts,
                        nextErrorAlertTS: &nextErrorAlertTS,
                        nextCriticalAlertTS: &nextCriticalAlertTS,
                        alertedFlags: &alertedFlags
                    )
                    return makeResult(
                        status: status,
                        snapshot: snapshot,
                        deltaGB: nil,
                        rateGBPerHour: nil,
                        elapsedSeconds: elapsedSeconds,
                        lastRateAlertTS: nextRateAlertTS,
                        lastDailyAlertTS: nextDailyAlertTS,
                        lastErrorAlertTS: nextErrorAlertTS,
                        lastCriticalAlertTS: nextCriticalAlertTS,
                        alertedFlags: alertedFlags,
                        alerts: alerts,
                        rateSuppressed: false,
                        sustainedRate: nil,
                        dailyWrites: dailyWrites
                    )
                }

                if elapsed <= 0 {
                    status = .clockSkew
                } else {
                    status = .normal
                    let computedDeltaGB = NVMeUnits.dataUnitsToGB(unitsDelta)
                    let computedRateGBPerHour = computedDeltaGB / (elapsed / TimeUnits.hour)
                    deltaGB = computedDeltaGB
                    rateGBPerHour = computedRateGBPerHour

                    // When checks are closer together than the minimum interval,
                    // measure from an older reading instead of the last one.
                    let start = elapsed >= normalized.minRateIntervalSeconds
                        ? prev
                        : newestComparableEntry(in: history, before: snapshot, minAge: normalized.minRateIntervalSeconds)
                    let threshold = normalized.writeRateThresholdGBPerHour
                    if let start, let written = snapshot.dataUnitsWritten.subtracting(start.dataUnitsWritten) {
                        let period = snapshot.timestamp - start.timestamp
                        let rate = NVMeUnits.dataUnitsToGB(written) / (period / TimeUnits.hour)
                        sustainedRate = rate
                        if threshold > 0, rate > threshold, isCooldownExpired(
                            lastAlertTimestamp: prev.lastRateAlertTimestamp,
                            now: snapshot.timestamp,
                            cooldown: normalized.alertCooldownSeconds
                        ) {
                            let body = "\(formatNumber(rate, decimals: 1)) GB/hr over \(formatDuration(period)) (threshold: \(formatNumber(threshold, decimals: 1)) GB/hr)."
                            alerts.append(AlertEvent(kind: .writeRate, title: "SSD Write Rate Spike", body: body))
                            nextRateAlertTS = snapshot.timestamp
                        }
                    } else if threshold > 0, computedRateGBPerHour > threshold {
                        rateSuppressed = true
                    }
                }
            }
        } else {
            status = .baseline
        }

        evaluateHealthAlerts(
            snapshot: snapshot,
            hasNewMediaErrors: hasNewMediaErrors,
            shouldCheckMediaThreshold: shouldCheckMediaThreshold,
            config: normalized,
            alerts: &alerts,
            nextErrorAlertTS: &nextErrorAlertTS,
            nextCriticalAlertTS: &nextCriticalAlertTS,
            alertedFlags: &alertedFlags
        )

        return makeResult(
            status: status,
            snapshot: snapshot,
            deltaGB: deltaGB,
            rateGBPerHour: rateGBPerHour,
            elapsedSeconds: elapsedSeconds,
            lastRateAlertTS: nextRateAlertTS,
            lastDailyAlertTS: nextDailyAlertTS,
            lastErrorAlertTS: nextErrorAlertTS,
            lastCriticalAlertTS: nextCriticalAlertTS,
            alertedFlags: alertedFlags,
            alerts: alerts,
            rateSuppressed: rateSuppressed,
            sustainedRate: sustainedRate,
            dailyWrites: dailyWrites
        )
    }

    /// The newest entry at least `minAge` old. Stops at a drive swap or counter
    /// reset, because readings on either side of one can't be compared.
    private static func newestComparableEntry(
        in history: [LogEntry],
        before snapshot: NVMeSnapshot,
        minAge: TimeInterval
    ) -> LogEntry? {
        var laterUnits = snapshot.dataUnitsWritten
        for entry in history.reversed() {
            guard entry.serialHash == snapshot.serialHash, entry.dataUnitsWritten <= laterUnits else { return nil }
            if snapshot.timestamp - entry.timestamp >= minAge { return entry }
            laterUnits = entry.dataUnitsWritten
        }
        return nil
    }

    private static func evaluateHealthAlerts(
        snapshot: NVMeSnapshot,
        hasNewMediaErrors: Bool,
        shouldCheckMediaThreshold: Bool,
        config: MonitorConfig,
        alerts: inout [AlertEvent],
        nextErrorAlertTS: inout TimeInterval?,
        nextCriticalAlertTS: inout TimeInterval?,
        alertedFlags: inout UInt8
    ) {
        if hasNewMediaErrors || shouldCheckMediaThreshold {
            let detail = hasNewMediaErrors ? "New NVMe media error detected" : "NVMe media error count exceeds threshold"
            let body = "\(detail): total \(snapshot.mediaErrors) (threshold: \(config.mediaErrorThreshold))."
            alerts.append(AlertEvent(kind: .mediaErrors, title: "NVMe Media Error", body: body))
            nextErrorAlertTS = snapshot.timestamp
        }

        if config.alertOnCriticalWarning && snapshot.criticalWarning & ~alertedFlags != 0 {
            let hex = String(format: "0x%02x", snapshot.criticalWarning)
            let body = "Built-in NVMe drive reported critical warning flags \(hex)."
            alerts.append(AlertEvent(kind: .criticalWarning, title: "NVMe Critical Warning", body: body))
            nextCriticalAlertTS = snapshot.timestamp
            alertedFlags |= snapshot.criticalWarning
        }
    }

    private static func makeResult(
        status: EvaluationStatus,
        snapshot: NVMeSnapshot,
        deltaGB: Double?,
        rateGBPerHour: Double?,
        elapsedSeconds: TimeInterval?,
        lastRateAlertTS: TimeInterval?,
        lastDailyAlertTS: TimeInterval?,
        lastErrorAlertTS: TimeInterval?,
        lastCriticalAlertTS: TimeInterval?,
        alertedFlags: UInt8,
        alerts: [AlertEvent],
        rateSuppressed: Bool,
        sustainedRate: Double?,
        dailyWrites: DailyWrites?
    ) -> EvaluationResult {
        let entry = LogEntry(
            timestamp: snapshot.timestamp,
            serialHash: snapshot.serialHash,
            dataUnitsWritten: snapshot.dataUnitsWritten,
            deltaGB: deltaGB,
            rateGBPerHour: rateGBPerHour,
            elapsedSeconds: elapsedSeconds,
            mediaErrors: snapshot.mediaErrors,
            errorLogEntries: snapshot.errorLogEntries,
            criticalWarning: snapshot.criticalWarning,
            temperatureCelsius: snapshot.temperatureCelsius,
            availableSparePercent: snapshot.availableSparePercent,
            lastRateAlertTimestamp: lastRateAlertTS,
            lastDailyAlertTimestamp: lastDailyAlertTS,
            lastErrorAlertTimestamp: lastErrorAlertTS,
            lastCriticalAlertTimestamp: lastCriticalAlertTS,
            alertedWarningFlags: alertedFlags
        )
        return EvaluationResult(
            status: status,
            entry: entry,
            alerts: alerts,
            rateSuppressedForShortInterval: rateSuppressed,
            sustainedRateGBPerHour: sustainedRate,
            dailyWrites: dailyWrites
        )
    }

    private static func isCooldownExpired(
        lastAlertTimestamp: TimeInterval?,
        now: TimeInterval,
        cooldown: TimeInterval
    ) -> Bool {
        guard let last = lastAlertTimestamp else {
            return true
        }
        if now < last {
            return true
        }
        return (now - last) >= cooldown
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let rounded = max(0, Int(seconds.rounded()))
        let secondsPerHour = Int(TimeUnits.hour)
        let secondsPerMinute = Int(TimeUnits.minute)
        let hours = rounded / secondsPerHour
        let minutes = (rounded % secondsPerHour) / secondsPerMinute
        let secs = rounded % secondsPerMinute
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        if minutes > 0 {
            return "\(minutes)m \(secs)s"
        }
        return "\(secs)s"
    }

    private static func formatNumber(_ value: Double, decimals: Int) -> String {
        String(format: "%.\(decimals)f", locale: posixLocale, value)
    }
}
