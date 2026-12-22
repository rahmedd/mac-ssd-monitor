//
//  mac_ssd_monitorTests.swift
//  mac-ssd-monitorTests
//

import Darwin
import Foundation
import Testing
@testable import mac_ssd_monitor

private func makeSnapshot(
    timestamp: TimeInterval,
    unitsWritten: Counter128,
    serial: String = "00d309d93c7ba02e",
    mediaErrors: Counter128 = .zero,
    errorLogEntries: Counter128 = .zero,
    criticalWarning: UInt8 = 0,
    temperatureKelvin: UInt16 = 306,
    sparePercent: UInt8 = 100
) -> NVMeSnapshot {
    NVMeSnapshot(
        timestamp: timestamp,
        model: "APPLE SSD AP1024Z",
        serialHash: NVMeSnapshot.hashSerial(serial),
        dataUnitsWritten: unitsWritten,
        mediaErrors: mediaErrors,
        errorLogEntries: errorLogEntries,
        criticalWarning: criticalWarning,
        temperatureKelvin: temperatureKelvin,
        availableSparePercent: sparePercent,
        availableSpareThresholdPercent: 99,
        percentageUsed: 1,
        powerOnHours: Counter128(high: 0, low: 10)
    )
}

private func units(forGB gb: Double) -> UInt64 {
    UInt64((gb * NVMeUnits.bytesPerDecimalGB / NVMeUnits.bytesPerDataUnit).rounded())
}

private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mac-ssd-monitor-tests-\(UUID().uuidString).noindex", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private final class FakeNVMeReader: NVMeReading, @unchecked Sendable {
    var nextSnapshot: NVMeSnapshot

    init(snapshot: NVMeSnapshot) {
        self.nextSnapshot = snapshot
    }

    func read(at timestamp: TimeInterval) throws -> NVMeSnapshot {
        NVMeSnapshot(
            timestamp: timestamp,
            model: nextSnapshot.model,
            serialHash: nextSnapshot.serialHash,
            dataUnitsWritten: nextSnapshot.dataUnitsWritten,
            mediaErrors: nextSnapshot.mediaErrors,
            errorLogEntries: nextSnapshot.errorLogEntries,
            criticalWarning: nextSnapshot.criticalWarning,
            temperatureKelvin: nextSnapshot.temperatureKelvin,
            availableSparePercent: nextSnapshot.availableSparePercent,
            availableSpareThresholdPercent: nextSnapshot.availableSpareThresholdPercent,
            percentageUsed: nextSnapshot.percentageUsed,
            powerOnHours: nextSnapshot.powerOnHours
        )
    }
}

private final class FakeNotifier: AlertDelivering, @unchecked Sendable {
    var sentAlerts: [AlertEvent] = []

    func permissionState() async -> NotificationPermissionState { .authorized }
    func requestPermission() async -> Bool { true }
    func send(alert: AlertEvent) async { sentAlerts.append(alert) }
    func sendTestNotification() async throws {}
}

private final class FakeClock: @unchecked Sendable {
    var now: TimeInterval

    init(_ initial: TimeInterval) {
        self.now = initial
    }
}

struct mac_ssd_monitorTests {

    @Test func counter128ExactSubtractionAcross64BitBoundary() {
        let prev = Counter128(high: 1, low: UInt64.max - 5)
        let curr = Counter128(high: 2, low: 4)
        let diff = curr.subtracting(prev)
        #expect(diff == Counter128(high: 0, low: 10))
        #expect(prev.subtracting(curr) == nil)
    }

    @Test func largeLifetimeOffsetPreservesExactSmallDelta() {
        // 100 TB baseline + 1 MB (approx 2 units = 1.024 MB)
        let baseUnits = units(forGB: 100_000)
        let deltaUnits: UInt64 = 2
        let prevSnap = makeSnapshot(timestamp: 1_000, unitsWritten: Counter128(high: 0, low: baseUnits))
        let prevResult = MonitorEvaluator.evaluate(snapshot: prevSnap, previous: nil, config: .default)

        let currSnap = makeSnapshot(timestamp: 1_300, unitsWritten: Counter128(high: 0, low: baseUnits + deltaUnits))
        let result = MonitorEvaluator.evaluate(snapshot: currSnap, previous: prevResult.entry, config: .default)

        #expect(result.status == .normal)
        #expect(result.entry.deltaGB != nil)
        #expect(abs((result.entry.deltaGB ?? 0) - 0.001024) < 1e-9)
        #expect(result.alerts.isEmpty)
    }

    @Test func sleepGapUsesWallClockAndAvoidsFalseRateSpike() {
        let baseUnits = units(forGB: 500)
        let prev = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 10_000, unitsWritten: Counter128(high: 0, low: baseUnits)),
            previous: nil,
            config: .default
        ).entry

        // 8 hours sleep elapsed, 2 GB written -> 0.25 GB/hr
        let afterSleep = makeSnapshot(
            timestamp: 10_000 + 8 * 3600,
            unitsWritten: Counter128(high: 0, low: baseUnits + units(forGB: 2))
        )
        var config = MonitorConfig.default
        config.writeRateThresholdGBPerHour = 10.0
        config.writeDeltaThresholdGB = 5.0

        let result = MonitorEvaluator.evaluate(snapshot: afterSleep, previous: prev, config: config)
        #expect(result.status == .normal)
        #expect(abs((result.entry.rateGBPerHour ?? 0) - 0.25) < 0.01)
        #expect(result.alerts.isEmpty)
    }

    @Test func shortIntervalSuppressesRateAlertButAllowsDeltaAlert() {
        let baseUnits = units(forGB: 100)
        let prev = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 20_000, unitsWritten: Counter128(high: 0, low: baseUnits)),
            previous: nil,
            config: .default
        ).entry

        var config = MonitorConfig.default
        config.minRateIntervalSeconds = 60
        config.writeRateThresholdGBPerHour = 25
        config.writeDeltaThresholdGB = 5

        // Only 10 seconds elapsed with 0.5 GB written: rate = 180 GB/hr (suppressed), delta = 0.5 GB (below 5 GB)
        let shortSmall = makeSnapshot(
            timestamp: 20_010,
            unitsWritten: Counter128(high: 0, low: baseUnits + units(forGB: 0.5))
        )
        let smallResult = MonitorEvaluator.evaluate(snapshot: shortSmall, previous: prev, config: config)
        #expect(smallResult.rateSuppressedForShortInterval == true)
        #expect(smallResult.alerts.isEmpty)

        // Only 10 seconds elapsed with 10 GB written: rate suppressed, delta alert STILL fires.
        let shortBurst = makeSnapshot(
            timestamp: 20_010,
            unitsWritten: Counter128(high: 0, low: baseUnits + units(forGB: 10))
        )
        let burstResult = MonitorEvaluator.evaluate(snapshot: shortBurst, previous: prev, config: config)
        #expect(burstResult.rateSuppressedForShortInterval == true)
        #expect(burstResult.alerts.map(\.kind) == [.writeDelta])
    }

    @Test func longGapAfterDowntimeSkipsDeltaAlert() {
        let baseUnits = units(forGB: 500)
        let prev = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 50_000, unitsWritten: Counter128(high: 0, low: baseUnits)),
            previous: nil,
            config: .default
        ).entry

        // App quit for 72 hours while 40 GB were written in normal use.
        let afterDowntime = makeSnapshot(
            timestamp: 50_000 + 72 * 3600,
            unitsWritten: Counter128(high: 0, low: baseUnits + units(forGB: 40))
        )
        let result = MonitorEvaluator.evaluate(snapshot: afterDowntime, previous: prev, config: .default)
        #expect(result.status == .normal)
        #expect(abs((result.entry.deltaGB ?? 0) - 40) < 0.01)
        #expect(result.alerts.isEmpty)
    }

    @Test func clampedReplacesNaNWithDefaults() {
        var config = MonitorConfig.default
        config.maxLogSizeMB = .nan
        config.pollIntervalSeconds = .nan
        config.writeDeltaThresholdGB = .nan
        let clamped = config.clamped()
        #expect(clamped.maxLogSizeMB == MonitorConfig.default.maxLogSizeMB)
        #expect(clamped.pollIntervalSeconds == MonitorConfig.default.pollIntervalSeconds)
        #expect(clamped.writeDeltaThresholdGB == MonitorConfig.default.writeDeltaThresholdGB)
        #expect(clamped.maxLogSizeBytes == 5 * 1_048_576)
    }

    @Test @MainActor func controllerDeliversAlertsWhenLogAppendFails() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Point the logger at a path that is a regular file, so append always fails.
        let blocker = dir.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocker)

        let suiteName = "raed.mac-ssd-monitor.tests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let reader = FakeNVMeReader(snapshot: makeSnapshot(
            timestamp: 1000,
            unitsWritten: Counter128(high: 0, low: 100),
            criticalWarning: 0x04
        ))
        let notifier = FakeNotifier()
        let controller = SSDMonitorController(
            reader: reader,
            logger: AppendOnlyLogger(directoryURL: blocker),
            notifier: notifier,
            configStore: ConfigStore(suiteName: suiteName),
            nowProvider: { 1000 }
        )

        await controller.checkNow()
        #expect(notifier.sentAlerts.map(\.kind) == [.criticalWarning])
        #expect(controller.lastError != nil)
        #expect(controller.latestSnapshot != nil)
        #expect(controller.activeHealthIssue != nil)
    }

    @Test func counterResetDriveChangeAndClockSkewRebaselineCleanly() {
        var config = MonitorConfig.default
        config.writeRateThresholdGBPerHour = 1
        config.writeDeltaThresholdGB = 1

        let prev = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 30_000, unitsWritten: Counter128(high: 0, low: units(forGB: 1000))),
            previous: nil,
            config: config
        ).entry

        // Counter reset
        let reset = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 30_300, unitsWritten: Counter128(high: 0, low: units(forGB: 50))),
            previous: prev,
            config: config
        )
        #expect(reset.status == .rebaselined(.counterReset))
        #expect(reset.entry.deltaGB == nil)
        #expect(reset.alerts.isEmpty)

        // Drive change clears prior alert cooldown timestamps
        let priorWithAlert = LogEntry(
            timestamp: prev.timestamp,
            serialHash: prev.serialHash,
            dataUnitsWritten: prev.dataUnitsWritten,
            deltaGB: nil,
            rateGBPerHour: nil,
            elapsedSeconds: nil,
            mediaErrors: .zero,
            errorLogEntriesLow: 0,
            criticalWarning: 0,
            temperatureCelsius: 33,
            availableSparePercent: 100,
            lastRateAlertTimestamp: 29_900,
            lastDeltaAlertTimestamp: 29_900,
            lastErrorAlertTimestamp: 29_900
        )
        let swapped = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 30_300, unitsWritten: Counter128(high: 0, low: 50), serial: "different-drive"),
            previous: priorWithAlert,
            config: config
        )
        #expect(swapped.status == .rebaselined(.driveChanged))
        #expect(swapped.entry.lastRateAlertTimestamp == nil)
        #expect(swapped.entry.lastDeltaAlertTimestamp == nil)
        #expect(swapped.entry.lastErrorAlertTimestamp == nil)

        // Backward clock jump
        let skew = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 29_990, unitsWritten: Counter128(high: 0, low: units(forGB: 1010))),
            previous: prev,
            config: config
        )
        #expect(skew.status == .clockSkew)
        #expect(skew.entry.deltaGB == nil)
        #expect(skew.alerts.isEmpty)
    }

    @Test func mediaErrorAlertsAndCooldownPersistAcrossCSV() throws {
        var config = MonitorConfig.default
        config.mediaErrorThreshold = 0
        config.alertCooldownSeconds = 1800

        let baseUnits = units(forGB: 100)
        // First media error arrives -> immediate alert
        let baseline = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1000, unitsWritten: Counter128(high: 0, low: baseUnits), mediaErrors: .zero),
            previous: nil,
            config: config
        ).entry

        let firstErr = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1300, unitsWritten: Counter128(high: 0, low: baseUnits), mediaErrors: Counter128(high: 0, low: 1)),
            previous: baseline,
            config: config
        )
        #expect(firstErr.alerts.map(\.kind) == [.mediaErrors])

        // Round-trip through CSV (simulating restart)
        let reparsed = try #require(LogEntry.parseCSVLine(Substring(firstErr.entry.toCSVLine())))
        #expect(reparsed == firstErr.entry)

        // Same count 5 min later -> suppressed by cooldown
        let repeatErr = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1600, unitsWritten: Counter128(high: 0, low: baseUnits), mediaErrors: Counter128(high: 0, low: 1)),
            previous: reparsed,
            config: config
        )
        #expect(repeatErr.alerts.isEmpty)

        // New error increment inside cooldown -> alerts immediately
        let incremented = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1900, unitsWritten: Counter128(high: 0, low: baseUnits), mediaErrors: Counter128(high: 0, low: 2)),
            previous: repeatErr.entry,
            config: config
        )
        #expect(incremented.alerts.map(\.kind) == [.mediaErrors])

        // Same count after cooldown expires -> alerts again
        let afterCooldown = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1900 + 1800, unitsWritten: Counter128(high: 0, low: baseUnits), mediaErrors: Counter128(high: 0, low: 2)),
            previous: incremented.entry,
            config: config
        )
        #expect(afterCooldown.alerts.map(\.kind) == [.mediaErrors])
    }

    @Test func criticalWarningHonorsConfigToggle() {
        var config = MonitorConfig.default
        config.alertOnCriticalWarning = false
        let snap = makeSnapshot(timestamp: 5000, unitsWritten: Counter128(high: 0, low: 100), criticalWarning: 0x04)

        let disabled = MonitorEvaluator.evaluate(snapshot: snap, previous: nil, config: config)
        #expect(disabled.alerts.isEmpty)

        config.alertOnCriticalWarning = true
        let enabled = MonitorEvaluator.evaluate(snapshot: snap, previous: nil, config: config)
        #expect(enabled.alerts.map(\.kind) == [.criticalWarning])
    }

    @Test func appendOnlyLoggerPreservesInodePrefixAndExclusions() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logger = AppendOnlyLogger(directoryURL: dir)
        let entry1 = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 100, unitsWritten: Counter128(high: 0, low: 1000)),
            previous: nil,
            config: .default
        ).entry
        let r1 = try logger.append(entry1, maxLogBytes: 5 * 1024 * 1024)
        #expect(!r1.didRotate)

        var st1 = stat()
        #expect(stat(logger.logFileURL.path, &st1) == 0)
        let bytes1 = try Data(contentsOf: logger.logFileURL)

        let entry2 = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 400, unitsWritten: Counter128(high: 0, low: 2000)),
            previous: entry1,
            config: .default
        ).entry
        let r2 = try logger.append(entry2, maxLogBytes: 5 * 1024 * 1024)
        #expect(!r2.didRotate)

        var st2 = stat()
        #expect(stat(logger.logFileURL.path, &st2) == 0)
        #expect(st1.st_ino == st2.st_ino)

        let bytes2 = try Data(contentsOf: logger.logFileURL)
        #expect(bytes2.count > bytes1.count)
        #expect(bytes2.prefix(bytes1.count) == bytes1)

        let meta = logger.metadata()
        #expect(meta.isSpotlightExcluded)
        #expect(meta.isExcludedFromBackup)
        #expect(meta.fileSizeBytes == Int64(bytes2.count))
    }

    @Test func appendOnlyLoggerTailReadHandlesLargeFileAndCorruptTrailingLine() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logger = AppendOnlyLogger(directoryURL: dir)
        try logger.ensureExcludedDirectory()

        // Write > 200 KB of synthetic CSV rows so tail read definitely seeks past start.
        var text = LogEntry.csvHeader + "\n"
        var lastValid: LogEntry?
        for i in 0..<3000 {
            let entry = LogEntry(
                timestamp: Double(10_000 + i * 300),
                serialHash: "0123456789abcdef",
                dataUnitsWritten: Counter128(high: 0, low: UInt64(100_000 + i * 100)),
                deltaGB: 0.0512,
                rateGBPerHour: 0.614,
                elapsedSeconds: 300,
                mediaErrors: .zero,
                errorLogEntriesLow: 0,
                criticalWarning: 0,
                temperatureCelsius: 33,
                availableSparePercent: 100,
                lastRateAlertTimestamp: nil,
                lastDeltaAlertTimestamp: nil,
                lastErrorAlertTimestamp: nil
            )
            text += entry.toCSVLine() + "\n"
            lastValid = entry
        }
        // Append a truncated/corrupt trailing line.
        text += "12345,corrupt_partial_line"
        try Data(text.utf8).write(to: logger.logFileURL)

        let fileSize = try #require(FileManager.default.attributesOfItem(atPath: logger.logFileURL.path)[.size] as? Int)
        #expect(fileSize > 200_000)

        let readBack = logger.readLastEntry()
        #expect(readBack == lastValid)
    }

    @Test func appendOnlyLoggerRotatesOnlyAtThresholdAndReplacesBackup() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logger = AppendOnlyLogger(directoryURL: dir)
        let smallLimit = 1024

        var didRotate = false
        var prev: LogEntry?
        for i in 0..<30 {
            let snap = makeSnapshot(timestamp: Double(1000 + i * 300), unitsWritten: Counter128(high: 0, low: UInt64(10_000 + i * 50)))
            let eval = MonitorEvaluator.evaluate(snapshot: snap, previous: prev, config: .default)
            let res = try logger.append(eval.entry, maxLogBytes: smallLimit)
            if res.didRotate { didRotate = true }
            prev = eval.entry
        }

        #expect(didRotate)
        #expect(FileManager.default.fileExists(atPath: logger.rotatedLogFileURL.path))
        let lastFromLog = try #require(logger.readLastEntry())
        let expectedFromCSV = try #require(prev.flatMap { LogEntry.parseCSVLine(Substring($0.toCSVLine())) })
        #expect(lastFromLog == expectedFromCSV)

        let rotatedSize = try #require(FileManager.default.attributesOfItem(atPath: logger.rotatedLogFileURL.path)[.size] as? Int)
        #expect(rotatedSize >= smallLimit)
    }

    @Test @MainActor func controllerDeliversSpikeAlertWithoutWritingUserDefaultsOnPoll() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "raed.mac-ssd-monitor.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let configStore = ConfigStore(suiteName: suiteName)
        let reader = FakeNVMeReader(snapshot: makeSnapshot(timestamp: 1000, unitsWritten: Counter128(high: 0, low: units(forGB: 100))))
        let notifier = FakeNotifier()
        let logger = AppendOnlyLogger(directoryURL: dir)
        let clock = FakeClock(1000)

        let controller = SSDMonitorController(
            reader: reader,
            logger: logger,
            notifier: notifier,
            configStore: configStore,
            nowProvider: { clock.now }
        )

        // Baseline poll -> no alerts, zero UserDefaults writes
        await controller.checkNow()
        #expect(controller.latestEvaluation?.status == .baseline)
        #expect(notifier.sentAlerts.isEmpty)
        #expect(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("poll") || $0.hasPrefix("write") }.isEmpty)

        // Second poll 5 min later with 10 GB written -> 120 GB/hr -> both rate & delta alerts
        clock.now = 1300
        reader.nextSnapshot = makeSnapshot(timestamp: clock.now, unitsWritten: Counter128(high: 0, low: units(forGB: 110)))
        await controller.checkNow()

        #expect(controller.latestEvaluation?.status == .normal)
        #expect(notifier.sentAlerts.map(\.kind).contains(.writeRate))
        #expect(notifier.sentAlerts.map(\.kind).contains(.writeDelta))
        #expect(defaults.object(forKey: "pollIntervalSeconds") == nil)
        #expect(defaults.object(forKey: "writeRateThresholdGBPerHour") == nil)
    }
}
