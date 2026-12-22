//
//  MonitorEvaluator.swift
//  mac-ssd-monitor
//

import Foundation

nonisolated struct LogEntry: Equatable, Sendable {
    static let csvHeader = "# v1,ts,serial_hash,units_hi,units_lo,delta_gb,rate_gb_hr,elapsed_s,media_err_hi,media_err_lo,err_log_lo,crit_warn,temp_c,spare_pct,last_rate_alert_ts,last_delta_alert_ts,last_err_alert_ts"
    private static let fieldCount = 16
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
    let lastDeltaAlertTimestamp: TimeInterval?
    let lastErrorAlertTimestamp: TimeInterval?

    func toCSVLine() -> String {
        let ts = formatDouble(timestamp, precision: 3)
        let delta = deltaGB.map { formatDouble($0, precision: 4) } ?? ""
        let rate = rateGBPerHour.map { formatDouble($0, precision: 3) } ?? ""
        let elapsed = elapsedSeconds.map { formatDouble($0, precision: 1) } ?? ""
        let temp = temperatureCelsius.map(String.init) ?? ""
        let rateAlert = lastRateAlertTimestamp.map { formatDouble($0, precision: 3) } ?? ""
        let deltaAlert = lastDeltaAlertTimestamp.map { formatDouble($0, precision: 3) } ?? ""
        let errAlert = lastErrorAlertTimestamp.map { formatDouble($0, precision: 3) } ?? ""

        return [
            ts,
            serialHash,
            String(dataUnitsWritten.high),
            String(dataUnitsWritten.low),
            delta,
            rate,
            elapsed,
            String(mediaErrors.high),
            String(mediaErrors.low),
            String(errorLogEntriesLow),
            String(criticalWarning),
            temp,
            String(availableSparePercent),
            rateAlert,
            deltaAlert,
            errAlert,
        ].joined(separator: ",")
    }

    static func parseCSVLine(_ rawLine: Substring) -> LogEntry? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.hasPrefix("#") else {
            return nil
        }

        let parts = line.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == fieldCount else {
            return nil
        }

        guard
            let ts = Double(parts[0]), ts.isFinite,
            !parts[1].isEmpty,
            let unitsHi = UInt64(parts[2]),
            let unitsLo = UInt64(parts[3]),
            let mediaHi = UInt64(parts[7]),
            let mediaLo = UInt64(parts[8]),
            let errLogLo = UInt64(parts[9]),
            let critWarn = UInt8(parts[10]),
            let sparePct = UInt8(parts[12])
        else {
            return nil
        }

        guard
            let deltaGB = parseOptionalDouble(parts[4]),
            let rateGBPerHour = parseOptionalDouble(parts[5]),
            let elapsedSeconds = parseOptionalDouble(parts[6]),
            let tempC = parseOptionalInt(parts[11]),
            let lastRateAlert = parseOptionalDouble(parts[13]),
            let lastDeltaAlert = parseOptionalDouble(parts[14]),
            let lastErrAlert = parseOptionalDouble(parts[15])
        else {
            return nil
        }

        return LogEntry(
            timestamp: ts,
            serialHash: String(parts[1]),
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
            lastDeltaAlertTimestamp: lastDeltaAlert,
            lastErrorAlertTimestamp: lastErrAlert
        )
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
    case writeDelta = "ssd-write-delta"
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
}

nonisolated enum MonitorEvaluator {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    /// Delta alerts only apply when the interval is at most this many poll intervals.
    static let maxDeltaWindowMultiplier: Double = 2

    static func evaluate(
        snapshot: NVMeSnapshot,
        previous: LogEntry?,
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
        var nextDeltaAlertTS = previous?.lastDeltaAlertTimestamp
        var nextErrorAlertTS = previous?.lastErrorAlertTimestamp

        let errorCooldownReady = isCooldownExpired(
            lastAlertTimestamp: previous?.lastErrorAlertTimestamp,
            now: snapshot.timestamp,
            cooldown: normalized.alertCooldownSeconds
        )

        var hasNewMediaErrors = false
        var shouldCheckMediaThreshold = snapshot.mediaErrors > errorThreshold && errorCooldownReady
        var criticalWarningChanged = false

        if let prev = previous {
            if prev.serialHash != snapshot.serialHash {
                status = .rebaselined(.driveChanged)
                nextRateAlertTS = nil
                nextDeltaAlertTS = nil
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
                        lastDeltaAlertTS: nextDeltaAlertTS,
                        lastErrorAlertTS: nextErrorAlertTS,
                        alerts: alerts,
                        rateSuppressed: false
                    )
                }

                if elapsed <= 0 {
                    status = .clockSkew
                } else {
                    status = .normal
                    let computedDeltaGB = NVMeUnits.dataUnitsToGB(unitsDelta)
                    let computedRateGBPerHour = computedDeltaGB / (elapsed / 3600.0)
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

                    // The delta threshold is per poll interval. Across a long gap
                    // (app quit, missed polls) the delta covers hours or days of
                    // normal use, so only the rate check is meaningful there.
                    let withinDeltaWindow = elapsed <= normalized.pollIntervalSeconds * maxDeltaWindowMultiplier

                    if normalized.writeDeltaThresholdGB > 0
                        && withinDeltaWindow
                        && computedDeltaGB > normalized.writeDeltaThresholdGB
                        && isCooldownExpired(
                            lastAlertTimestamp: prev.lastDeltaAlertTimestamp,
                            now: snapshot.timestamp,
                            cooldown: normalized.alertCooldownSeconds
                        ) {
                        let body = "\(formatNumber(computedDeltaGB, decimals: 2)) GB written over \(formatDuration(elapsed)) (threshold: \(formatNumber(normalized.writeDeltaThresholdGB, decimals: 2)) GB)."
                        alerts.append(AlertEvent(kind: .writeDelta, title: "SSD Write Burst Detected", body: body))
                        nextDeltaAlertTS = snapshot.timestamp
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
            lastDeltaAlertTS: nextDeltaAlertTS,
            lastErrorAlertTS: nextErrorAlertTS,
            alerts: alerts,
            rateSuppressed: rateSuppressed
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
        lastDeltaAlertTS: TimeInterval?,
        lastErrorAlertTS: TimeInterval?,
        alerts: [AlertEvent],
        rateSuppressed: Bool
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
            lastDeltaAlertTimestamp: lastDeltaAlertTS,
            lastErrorAlertTimestamp: lastErrorAlertTS
        )
        return EvaluationResult(
            status: status,
            entry: entry,
            alerts: alerts,
            rateSuppressedForShortInterval: rateSuppressed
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
        let hours = rounded / 3600
        let minutes = (rounded % 3600) / 60
        let secs = rounded % 60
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
