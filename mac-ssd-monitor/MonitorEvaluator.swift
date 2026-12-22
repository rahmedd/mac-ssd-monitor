//
//  MonitorEvaluator.swift
//  mac-ssd-monitor
//

import Foundation

nonisolated struct LogEntry: Equatable, Sendable {
    /// The log's columns, in file order. Writing, reading and the header all use
    /// this list. Existing logs depend on it: don't reorder, add or remove cases
    /// without raising `formatVersion` and handling older logs.
    enum Column: String, CaseIterable {
        case timestamp = "ts"
        case serialHash = "serial_hash"
        case unitsHigh = "units_hi"
        case unitsLow = "units_lo"
        case deltaGB = "delta_gb"
        case rateGBPerHour = "rate_gb_hr"
        case elapsedSeconds = "elapsed_s"
        case mediaErrorsHigh = "media_err_hi"
        case mediaErrorsLow = "media_err_lo"
        case errorLogEntriesLow = "err_log_lo"
        case criticalWarning = "crit_warn"
        case temperatureCelsius = "temp_c"
        case availableSparePercent = "spare_pct"
        case lastRateAlert = "last_rate_alert_ts"
        case lastDailyAlert = "last_daily_alert_ts"
        case lastErrorAlert = "last_err_alert_ts"
    }

    private static let separator = ","
    private static let commentPrefix = "#"
    private static let formatVersion = "v1"

    static let csvHeader = (["\(commentPrefix) \(formatVersion)"] + Column.allCases.map(\.rawValue))
        .joined(separator: separator)

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    let timestamp: TimeInterval
    let serialHash: String
    let dataUnitsWritten: Counter128
    let deltaGB: Double?
    let rateGBPerHour: Double?
    let elapsedSeconds: TimeInterval?
    let mediaErrors: Counter128
    let errorLogEntriesLow: UInt64
    let criticalWarning: UInt8
    let temperatureCelsius: Int?
    let availableSparePercent: UInt8
    let lastRateAlertTimestamp: TimeInterval?
    let lastDailyAlertTimestamp: TimeInterval?
    let lastErrorAlertTimestamp: TimeInterval?

    func toCSVLine() -> String {
        Column.allCases.map(csvField).joined(separator: Self.separator)
    }

    private func csvField(_ column: Column) -> String {
        switch column {
        case .timestamp: return formatTimestamp(timestamp)
        case .serialHash: return serialHash
        case .unitsHigh: return String(dataUnitsWritten.high)
        case .unitsLow: return String(dataUnitsWritten.low)
        case .deltaGB: return deltaGB.map { formatDouble($0, precision: 4) } ?? ""
        case .rateGBPerHour: return rateGBPerHour.map { formatDouble($0, precision: 3) } ?? ""
        case .elapsedSeconds: return elapsedSeconds.map { formatDouble($0, precision: 1) } ?? ""
        case .mediaErrorsHigh: return String(mediaErrors.high)
        case .mediaErrorsLow: return String(mediaErrors.low)
        case .errorLogEntriesLow: return String(errorLogEntriesLow)
        case .criticalWarning: return String(criticalWarning)
        case .temperatureCelsius: return temperatureCelsius.map(String.init) ?? ""
        case .availableSparePercent: return String(availableSparePercent)
        case .lastRateAlert: return lastRateAlertTimestamp.map(formatTimestamp) ?? ""
        case .lastDailyAlert: return lastDailyAlertTimestamp.map(formatTimestamp) ?? ""
        case .lastErrorAlert: return lastErrorAlertTimestamp.map(formatTimestamp) ?? ""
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
            let unitsHi = UInt64(field(.unitsHigh)),
            let unitsLo = UInt64(field(.unitsLow)),
            let mediaHi = UInt64(field(.mediaErrorsHigh)),
            let mediaLo = UInt64(field(.mediaErrorsLow)),
            let errLogLo = UInt64(field(.errorLogEntriesLow)),
            let critWarn = UInt8(field(.criticalWarning)),
            let sparePct = UInt8(field(.availableSparePercent))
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
            let lastErrAlert = parseOptionalDouble(field(.lastErrorAlert))
        else {
            return nil
        }

        return LogEntry(
            timestamp: ts,
            serialHash: String(field(.serialHash)),
            dataUnitsWritten: Counter128(high: unitsHi, low: unitsLo),
            deltaGB: deltaGB,
            rateGBPerHour: rateGBPerHour,
            elapsedSeconds: elapsedSeconds,
            mediaErrors: Counter128(high: mediaHi, low: mediaLo),
            errorLogEntriesLow: errLogLo,
            criticalWarning: critWarn,
            temperatureCelsius: tempC,
            availableSparePercent: sparePct,
            lastRateAlertTimestamp: lastRateAlert,
            lastDailyAlertTimestamp: lastDailyAlert,
            lastErrorAlertTimestamp: lastErrAlert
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

nonisolated enum RebaselineReason: Equatable, Sendable {
    case driveChanged
    case counterReset
}

nonisolated enum EvaluationStatus: Equatable, Sendable {
    case baseline
    case normal
    case rebaselined(RebaselineReason)
    case clockSkew
}

nonisolated enum AlertKind: String, Equatable, Sendable {
    case writeRate = "ssd-write-rate"
    case dailyWrites = "ssd-daily-writes"
    case mediaErrors = "ssd-media-errors"
    case criticalWarning = "ssd-critical-warning"
}

nonisolated struct AlertEvent: Equatable, Sendable {
    let kind: AlertKind
    let title: String
    let body: String
}

nonisolated struct EvaluationResult: Equatable, Sendable {
    let status: EvaluationStatus
    let entry: LogEntry
    let alerts: [AlertEvent]
    let rateSuppressedForShortInterval: Bool
    let dailyWrites: DailyWrites?

    /// Adds the biggest writers to the rate alert, when they are known. The daily
    /// alert is left alone: the breakdown only covers the last interval.
    func namingWriters(_ breakdown: WriteBreakdown?) -> EvaluationResult {
        guard let summary = breakdown?.summary(), !summary.isEmpty else {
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
        let errorThreshold = Counter128(high: 0, low: normalized.mediaErrorThreshold)

        var status: EvaluationStatus = .baseline
        var deltaGB: Double?
        var rateGBPerHour: Double?
        var elapsedSeconds: TimeInterval?
        var rateSuppressed = false
        var alerts: [AlertEvent] = []

        var nextRateAlertTS = previous?.lastRateAlertTimestamp
        var nextDailyAlertTS = previous?.lastDailyAlertTimestamp
        var nextErrorAlertTS = previous?.lastErrorAlertTimestamp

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
        var criticalWarningChanged = false

        if let prev = previous {
            if prev.serialHash != snapshot.serialHash {
                status = .rebaselined(.driveChanged)
                nextRateAlertTS = nil
                nextDailyAlertTS = nil
                nextErrorAlertTS = nil
                criticalWarningChanged = snapshot.criticalWarning != 0
                shouldCheckMediaThreshold = snapshot.mediaErrors > errorThreshold
            } else {
                let elapsed = snapshot.timestamp - prev.timestamp
                elapsedSeconds = elapsed > 0 ? elapsed : nil
                criticalWarningChanged = snapshot.criticalWarning != prev.criticalWarning && snapshot.criticalWarning != 0

                if let mediaDelta = snapshot.mediaErrors.subtracting(prev.mediaErrors), !mediaDelta.isZero {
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
                        criticalWarningChanged: criticalWarningChanged,
                        errorCooldownReady: errorCooldownReady,
                        config: normalized,
                        alerts: &alerts,
                        nextErrorAlertTS: &nextErrorAlertTS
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
                        alerts: alerts,
                        rateSuppressed: false,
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

                    if normalized.writeRateThresholdGBPerHour > 0 && computedRateGBPerHour > normalized.writeRateThresholdGBPerHour {
                        if elapsed < normalized.minRateIntervalSeconds {
                            rateSuppressed = true
                        } else if isCooldownExpired(
                            lastAlertTimestamp: prev.lastRateAlertTimestamp,
                            now: snapshot.timestamp,
                            cooldown: normalized.alertCooldownSeconds
                        ) {
                            let body = "\(formatNumber(computedRateGBPerHour, decimals: 1)) GB/hr over \(formatDuration(elapsed)) (threshold: \(formatNumber(normalized.writeRateThresholdGBPerHour, decimals: 1)) GB/hr)."
                            alerts.append(AlertEvent(kind: .writeRate, title: "SSD Write Rate Spike", body: body))
                            nextRateAlertTS = snapshot.timestamp
                        }
                    }
                }
            }
        } else {
            status = .baseline
            criticalWarningChanged = snapshot.criticalWarning != 0
        }

        evaluateHealthAlerts(
            snapshot: snapshot,
            hasNewMediaErrors: hasNewMediaErrors,
            shouldCheckMediaThreshold: shouldCheckMediaThreshold,
            criticalWarningChanged: criticalWarningChanged,
            errorCooldownReady: errorCooldownReady,
            config: normalized,
            alerts: &alerts,
            nextErrorAlertTS: &nextErrorAlertTS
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
            alerts: alerts,
            rateSuppressed: rateSuppressed,
            dailyWrites: dailyWrites
        )
    }

    private static func evaluateHealthAlerts(
        snapshot: NVMeSnapshot,
        hasNewMediaErrors: Bool,
        shouldCheckMediaThreshold: Bool,
        criticalWarningChanged: Bool,
        errorCooldownReady: Bool,
        config: MonitorConfig,
        alerts: inout [AlertEvent],
        nextErrorAlertTS: inout TimeInterval?
    ) {
        if hasNewMediaErrors || shouldCheckMediaThreshold {
            let detail = hasNewMediaErrors ? "New NVMe media error detected" : "NVMe media error count exceeds threshold"
            let body = "\(detail): total \(snapshot.mediaErrors.displayString) (threshold: \(config.mediaErrorThreshold))."
            alerts.append(AlertEvent(kind: .mediaErrors, title: "NVMe Media Error", body: body))
            nextErrorAlertTS = snapshot.timestamp
        }

        if config.alertOnCriticalWarning
            && snapshot.criticalWarning != 0
            && (criticalWarningChanged || errorCooldownReady) {
            let hex = String(format: "0x%02x", snapshot.criticalWarning)
            let body = "Built-in NVMe drive reported critical warning flags \(hex)."
            alerts.append(AlertEvent(kind: .criticalWarning, title: "NVMe Critical Warning", body: body))
            nextErrorAlertTS = snapshot.timestamp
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
        alerts: [AlertEvent],
        rateSuppressed: Bool,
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
            errorLogEntriesLow: snapshot.errorLogEntries.low,
            criticalWarning: snapshot.criticalWarning,
            temperatureCelsius: snapshot.temperatureCelsius,
            availableSparePercent: snapshot.availableSparePercent,
            lastRateAlertTimestamp: lastRateAlertTS,
            lastDailyAlertTimestamp: lastDailyAlertTS,
            lastErrorAlertTimestamp: lastErrorAlertTS
        )
        return EvaluationResult(
            status: status,
            entry: entry,
            alerts: alerts,
            rateSuppressedForShortInterval: rateSuppressed,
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
