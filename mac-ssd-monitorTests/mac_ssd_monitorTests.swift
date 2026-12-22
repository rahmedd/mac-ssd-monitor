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

private final class FakeProcessReader: ProcessWriteReading, @unchecked Sendable {
    var samples: [ProcessWriteSample]? = []
    var boot: TimeInterval?

    func sample() -> [ProcessWriteSample]? { samples }
    func bootTime() -> TimeInterval? { boot }
}

private func proc(_ pid: Int32, _ name: String, _ bytes: UInt64, start: UInt64 = 1) -> ProcessWriteSample {
    ProcessWriteSample(identity: .init(pid: pid, startTime: start), appName: name, bytesWritten: bytes)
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

        let result = MonitorEvaluator.evaluate(snapshot: afterSleep, previous: prev, config: config)
        #expect(result.status == .normal)
        #expect(abs((result.entry.rateGBPerHour ?? 0) - 0.25) < 0.01)
        #expect(result.alerts.isEmpty)
    }

    @Test func shortIntervalSuppressesRateAlert() {
        let baseUnits = units(forGB: 100)
        let prev = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 20_000, unitsWritten: Counter128(high: 0, low: baseUnits)),
            previous: nil,
            config: .default
        ).entry

        var config = MonitorConfig.default
        config.minRateIntervalSeconds = 60
        config.writeRateThresholdGBPerHour = 25

        // Only 10 seconds elapsed with 0.5 GB written: rate = 180 GB/hr (suppressed)
        let shortSmall = makeSnapshot(
            timestamp: 20_010,
            unitsWritten: Counter128(high: 0, low: baseUnits + units(forGB: 0.5))
        )
        let smallResult = MonitorEvaluator.evaluate(snapshot: shortSmall, previous: prev, config: config)
        #expect(smallResult.rateSuppressedForShortInterval == true)
        #expect(smallResult.alerts.isEmpty)
    }

    /// Baseline entries at a steady write rate, oldest first.
    private func history(hours: Int, gbPerHour: Double, serial: String = "00d309d93c7ba02e") -> [LogEntry] {
        (0..<hours).map { hour in
            MonitorEvaluator.evaluate(
                snapshot: makeSnapshot(
                    timestamp: 1_000_000 + Double(hour) * 3600,
                    unitsWritten: Counter128(high: 0, low: units(forGB: 500 + Double(hour) * gbPerHour)),
                    serial: serial
                ),
                previous: nil,
                config: .default
            ).entry
        }
    }

    private func snapshot(hour: Int, gbPerHour: Double) -> NVMeSnapshot {
        makeSnapshot(
            timestamp: 1_000_000 + Double(hour) * 3600,
            unitsWritten: Counter128(high: 0, low: units(forGB: 500 + Double(hour) * gbPerHour))
        )
    }

    @Test func slowSteadyWriterTriggersDailyAlertOncePerDay() throws {
        let entries = history(hours: 30, gbPerHour: 10)
        let result = MonitorEvaluator.evaluate(
            snapshot: snapshot(hour: 30, gbPerHour: 10), previous: entries.last, history: entries, config: .default
        )
        let daily = try #require(result.dailyWrites)
        #expect(abs(daily.gigabytes - 240) < 0.01)
        #expect(daily.coveredSeconds == 86_400)
        #expect(result.alerts.map(\.kind) == [.dailyWrites])
        #expect(result.alerts.first?.body == "240 GB written in the last 24h 0m (threshold: 150 GB per 24 hours).")

        // The next hour is still over the limit but stays quiet.
        let next = MonitorEvaluator.evaluate(
            snapshot: snapshot(hour: 31, gbPerHour: 10), previous: result.entry, history: entries + [result.entry], config: .default
        )
        #expect((next.dailyWrites?.gigabytes ?? 0) > 150)
        #expect(next.alerts.isEmpty)

        var off = MonitorConfig.default
        off.dailyWriteThresholdGB = 0
        let disabled = MonitorEvaluator.evaluate(
            snapshot: snapshot(hour: 30, gbPerHour: 10), previous: entries.last, history: entries, config: off
        )
        #expect(disabled.alerts.isEmpty)
    }

    @Test func downtimeCountsOnlyItsShareOfTheLastDay() throws {
        // 300 GB over a 72-hour gap is about 100 GB per day.
        let before = history(hours: 1, gbPerHour: 0)
        let after = makeSnapshot(
            timestamp: 1_000_000 + 72 * 3600,
            unitsWritten: Counter128(high: 0, low: units(forGB: 800))
        )
        let result = MonitorEvaluator.evaluate(snapshot: after, previous: before.last, history: before, config: .default)
        #expect(abs((result.dailyWrites?.gigabytes ?? 0) - 100) < 0.01)
        #expect(result.alerts.isEmpty)
    }

    @Test func dailyTotalStopsAtDriveChangeAndReportsPartialCoverage() throws {
        let entries = history(hours: 5, gbPerHour: 90, serial: "old-drive") + Array(history(hours: 10, gbPerHour: 2).suffix(5))
        let daily = try #require(DailyWrites(snapshot: snapshot(hour: 10, gbPerHour: 2), history: entries))
        #expect(abs(daily.gigabytes - 10) < 0.01)
        #expect(daily.coveredSeconds == 5 * 3600)
        #expect(DailyWrites(snapshot: snapshot(hour: 1, gbPerHour: 2), history: []) == nil)
    }

    @Test func readEntriesReachesCutoffAcrossWindowsAndRotation() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let logger = AppendOnlyLogger(directoryURL: dir)
        let entries = history(hours: 3000, gbPerHour: 1)
        func csv(_ part: ArraySlice<LogEntry>) -> Data {
            Data((LogEntry.csvHeader + "\n" + part.map { $0.toCSVLine() + "\n" }.joined()).utf8)
        }
        try csv(entries[..<2000]).write(to: logger.rotatedLogFileURL)
        try csv(entries[2000...]).write(to: logger.logFileURL)

        // Each result starts at the last entry at or before the cutoff.
        for start in [2990, 2100, 2000, 1990, 100, 0] {
            let found = logger.readEntries(since: entries[start].timestamp + 1)
            #expect(found.map(\.timestamp) == entries[start...].map(\.timestamp))
        }
        #expect(logger.readEntries(since: 0).count == 3000)
        #expect(AppendOnlyLogger(directoryURL: dir.appendingPathComponent("none")).readEntries(since: 0).isEmpty)
    }

    @Test func clampedReplacesNaNWithDefaults() {
        var config = MonitorConfig.default
        config.maxLogSizeMB = .nan
        config.pollIntervalSeconds = .nan
        config.dailyWriteThresholdGB = .nan
        let clamped = config.clamped()
        #expect(clamped.maxLogSizeMB == MonitorConfig.default.maxLogSizeMB)
        #expect(clamped.pollIntervalSeconds == MonitorConfig.default.pollIntervalSeconds)
        #expect(clamped.dailyWriteThresholdGB == MonitorConfig.default.dailyWriteThresholdGB)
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
        config.dailyWriteThresholdGB = 1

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
            lastDailyAlertTimestamp: 29_900,
            lastErrorAlertTimestamp: 29_900
        )
        let swapped = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 30_300, unitsWritten: Counter128(high: 0, low: 50), serial: "different-drive"),
            previous: priorWithAlert,
            config: config
        )
        #expect(swapped.status == .rebaselined(.driveChanged))
        #expect(swapped.entry.lastRateAlertTimestamp == nil)
        #expect(swapped.entry.lastDailyAlertTimestamp == nil)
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

        // Same count hours later -> still quiet, so old errors don't nag
        let hoursLater = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1900 + 6 * 3600, unitsWritten: Counter128(high: 0, low: baseUnits), mediaErrors: Counter128(high: 0, low: 2)),
            previous: incremented.entry,
            config: config
        )
        #expect(hoursLater.alerts.isEmpty)

        // Same count a day later -> one reminder
        let afterCooldown = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1900 + MonitorEvaluator.healthReminderSeconds, unitsWritten: Counter128(high: 0, low: baseUnits), mediaErrors: Counter128(high: 0, low: 2)),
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
                lastDailyAlertTimestamp: nil,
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

        // Second poll 5 min later with 10 GB written -> 120 GB/hr -> rate alert
        clock.now = 1300
        reader.nextSnapshot = makeSnapshot(timestamp: clock.now, unitsWritten: Counter128(high: 0, low: units(forGB: 110)))
        await controller.checkNow()

        #expect(controller.latestEvaluation?.status == .normal)
        #expect(notifier.sentAlerts.map(\.kind) == [.writeRate])
        #expect(defaults.object(forKey: "pollIntervalSeconds") == nil)
        #expect(defaults.object(forKey: "writeRateThresholdGBPerHour") == nil)
    }

    @Test func helpersAreGroupedUnderTheirApp() {
        #expect(LibprocWriteReader.appName(forPath: "/Applications/Foo.app/Contents/Frameworks/Foo Helper.app/Contents/MacOS/Foo Helper") == "Foo")
        #expect(LibprocWriteReader.appName(forPath: "/usr/libexec/siriactionsd") == "siriactionsd")
    }

    @Test func realReaderSeesThisProcess() throws {
        let samples = try #require(LibprocWriteReader().sample())
        #expect(samples.contains { $0.identity.pid == getpid() })
        #expect(LibprocWriteReader().bootTime() != nil)
    }

    @Test func writesAreAttributedPerIntervalAndSession() async {
        let reader = FakeProcessReader()
        let monitor = ProcessWriteMonitor(reader: reader)
        func close(units: UInt64) async -> WriteReport {
            await monitor.closeInterval(
                snapshot: makeSnapshot(timestamp: 1000, unitsWritten: Counter128(high: 0, low: units)),
                previousEntry: nil
            )
        }

        // Bytes written before the monitor started are not counted.
        reader.samples = [proc(1, "Old", 5_000_000_000)]
        let first = await close(units: 1000)
        #expect(first.interval == nil)
        #expect(first.session.writers.isEmpty)

        // A new process is counted in full, even if it exits before the check.
        reader.samples = [proc(1, "Old", 5_000_100_000), proc(2, "Brief", 300_000)]
        await monitor.sample()
        // A failed read must not make old counters look like new writes.
        reader.samples = nil
        await monitor.sample()
        // PID 2 is reused by a different process.
        reader.samples = [proc(1, "Old", 5_000_100_000), proc(2, "Reused", 50_000, start: 9)]
        let second = await close(units: 1002)
        #expect(second.interval?.writers == [
            WriterUsage(name: "Brief", bytes: 300_000),
            WriterUsage(name: "Old", bytes: 100_000),
            WriterUsage(name: "Reused", bytes: 50_000),
        ])
        #expect(second.interval?.otherBytes == 1_024_000 - 450_000)

        // The interval restarts; the session keeps adding up.
        reader.samples = [proc(1, "Old", 5_000_150_000)]
        let third = await close(units: 1003)
        #expect(third.interval?.writers == [WriterUsage(name: "Old", bytes: 50_000)])
        #expect(third.session.writers.first { $0.name == "Old" }?.bytes == 150_000)
        #expect(third.session.otherBytes == 3 * 512_000 - 500_000)
    }

    @Test func firstCheckIsAttributedOnlyAfterReboot() async {
        let previous = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1000, unitsWritten: Counter128(high: 0, low: 1000)),
            previous: nil,
            config: .default
        ).entry
        let snapshot = makeSnapshot(timestamp: 2000, unitsWritten: Counter128(high: 0, low: 1010))

        let reader = FakeProcessReader()
        reader.samples = [proc(1, "App", 120_000)]

        reader.boot = 500
        let noReboot = await ProcessWriteMonitor(reader: reader).closeInterval(snapshot: snapshot, previousEntry: previous)
        #expect(noReboot.interval == nil)

        reader.boot = 1500
        let rebooted = await ProcessWriteMonitor(reader: reader).closeInterval(snapshot: snapshot, previousEntry: previous)
        #expect(rebooted.interval?.writers == [WriterUsage(name: "App", bytes: 120_000)])
        #expect(rebooted.interval?.otherBytes == 5_000_000)
    }

    @Test @MainActor func writeAlertNamesTopWriters() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteName = "raed.mac-ssd-monitor.tests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let reader = FakeNVMeReader(snapshot: makeSnapshot(timestamp: 1000, unitsWritten: Counter128(high: 0, low: units(forGB: 100))))
        let processes = FakeProcessReader()
        processes.samples = [proc(1, "Busy", 0)]
        let notifier = FakeNotifier()
        let clock = FakeClock(1000)
        let controller = SSDMonitorController(
            reader: reader,
            logger: AppendOnlyLogger(directoryURL: dir),
            notifier: notifier,
            configStore: ConfigStore(suiteName: suiteName),
            processMonitor: ProcessWriteMonitor(reader: processes),
            nowProvider: { clock.now }
        )
        await controller.checkNow()

        clock.now = 1300
        processes.samples = [proc(1, "Busy", 8_000_000_000)]
        reader.nextSnapshot = makeSnapshot(timestamp: 1300, unitsWritten: Counter128(high: 0, low: units(forGB: 110)))
        await controller.checkNow()

        let body = try #require(notifier.sentAlerts.first { $0.kind == .writeRate }?.body)
        #expect(body.contains("Top writers: Busy 8 GB, System & other 2 GB."))
        #expect(controller.writeReport?.interval?.writers.first?.name == "Busy")
    }

    /// Existing logs depend on this exact layout. If this fails, the log format
    /// changed; don't just update the expected text.
    @Test func logFormatIsUnchangedAndEveryColumnRoundTrips() throws {
        // Every value is different, so swapping any two columns fails.
        let entry = LogEntry(
            timestamp: 1001.5,
            serialHash: "abc",
            dataUnitsWritten: Counter128(high: 2, low: 3),
            deltaGB: 4.25,
            rateGBPerHour: 5.5,
            elapsedSeconds: 6.5,
            mediaErrors: Counter128(high: 7, low: 8),
            errorLogEntriesLow: 9,
            criticalWarning: 10,
            temperatureCelsius: 11,
            availableSparePercent: 12,
            lastRateAlertTimestamp: 13,
            lastDailyAlertTimestamp: 14,
            lastErrorAlertTimestamp: 15
        )
        let line = "1001.500,abc,2,3,4.2500,5.500,6.5,7,8,9,10,11,12,13.000,14.000,15.000"
        #expect(entry.toCSVLine() == line)
        #expect(LogEntry.parseCSVLine(Substring(line)) == entry)
        #expect(LogEntry.csvHeader == "# v1,ts,serial_hash,units_hi,units_lo,delta_gb,rate_gb_hr,elapsed_s,media_err_hi,media_err_lo,err_log_lo,crit_warn,temp_c,spare_pct,last_rate_alert_ts,last_daily_alert_ts,last_err_alert_ts")
        #expect(LogEntry.parseCSVLine(Substring(line + ",16")) == nil)
    }

    @Test func defaultsAreWithinLimitsAndKeepTheirValues() {
        let config = MonitorConfig.default
        #expect(config.clamped() == config)
        #expect(config.pollIntervalSeconds == 300)
        #expect(config.minRateIntervalSeconds == 60)
        #expect(config.alertCooldownSeconds == 1800)
        #expect(config.alertCooldownMinutes == 30)
        #expect(config.maxLogSizeBytes == 5_242_880)

        var low = config
        low.pollIntervalSeconds = 1
        low.alertCooldownMinutes = 100_000
        #expect(low.clamped().pollIntervalSeconds == 10)
        #expect(low.clamped().alertCooldownSeconds == 86_400)
    }
}
