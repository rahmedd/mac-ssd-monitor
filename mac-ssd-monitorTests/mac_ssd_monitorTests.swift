//
//  mac_ssd_monitorTests.swift
//  mac-ssd-monitorTests
//

import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import mac_ssd_monitor

private func makeSnapshot(
    timestamp: TimeInterval,
    unitsWritten: UInt64,
    serial: String = "00d309d93c7ba02e",
    mediaErrors: UInt64 = 0,
    errorLogEntries: UInt64 = 0,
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
        powerOnHours: 10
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
    var delivers = true

    func permissionState() async -> NotificationPermissionState { .authorized }
    func requestPermission() async -> Bool { true }
    func send(alert: AlertEvent) async -> Bool {
        sentAlerts.append(alert)
        return delivers
    }
    func sendTestNotification() async throws {}
}

private final class FakeProcessReader: ProcessWriteReading, @unchecked Sendable {
    var samples: [ProcessWriteSample]? = []

    func sample() -> [ProcessWriteSample]? { samples }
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

    @Test func largeLifetimeOffsetPreservesExactSmallDelta() {
        // 100 TB baseline + 1 MB (approx 2 units = 1.024 MB)
        let baseUnits = units(forGB: 100_000)
        let deltaUnits: UInt64 = 2
        let prevSnap = makeSnapshot(timestamp: 1_000, unitsWritten: baseUnits)
        let prevResult = MonitorEvaluator.evaluate(snapshot: prevSnap, previous: nil, config: .default)

        let currSnap = makeSnapshot(timestamp: 1_300, unitsWritten: baseUnits + deltaUnits)
        let result = MonitorEvaluator.evaluate(snapshot: currSnap, previous: prevResult.entry, config: .default)

        #expect(result.status == .normal)
        #expect(result.entry.deltaGB != nil)
        #expect(abs((result.entry.deltaGB ?? 0) - 0.001024) < 1e-9)
        #expect(result.alerts.isEmpty)
    }

    @Test func sleepGapUsesWallClockAndAvoidsFalseRateSpike() {
        let baseUnits = units(forGB: 500)
        let prev = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 10_000, unitsWritten: baseUnits),
            previous: nil,
            config: .default
        ).entry

        // 8 hours sleep elapsed, 2 GB written -> 0.25 GB/hr
        let afterSleep = makeSnapshot(
            timestamp: 10_000 + 8 * 3600,
            unitsWritten: baseUnits + units(forGB: 2)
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
            snapshot: makeSnapshot(timestamp: 20_000, unitsWritten: baseUnits),
            previous: nil,
            config: .default
        ).entry

        var config = MonitorConfig.default
        config.minRateIntervalSeconds = 60
        config.writeRateThresholdGBPerHour = 25

        // Only 10 seconds elapsed with 0.5 GB written: rate = 180 GB/hr (suppressed)
        let shortSmall = makeSnapshot(
            timestamp: 20_010,
            unitsWritten: baseUnits + units(forGB: 0.5)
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
                    unitsWritten: units(forGB: 500 + Double(hour) * gbPerHour),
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
            unitsWritten: units(forGB: 500 + Double(hour) * gbPerHour)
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
            unitsWritten: units(forGB: 800)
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
            unitsWritten: 100,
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
        #expect(controller.state.lastError != nil)
        #expect(controller.state.latestSnapshot != nil)
        #expect(controller.state.activeHealthIssue != nil)
    }

    @Test func counterResetDriveChangeAndClockSkewRebaselineCleanly() {
        var config = MonitorConfig.default
        config.writeRateThresholdGBPerHour = 1
        config.dailyWriteThresholdGB = 1

        let prev = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 30_000, unitsWritten: units(forGB: 1000)),
            previous: nil,
            config: config
        ).entry

        // Counter reset
        let reset = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 30_300, unitsWritten: units(forGB: 50)),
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
            mediaErrors: 0,
            errorLogEntries: 0,
            criticalWarning: 0,
            temperatureCelsius: 33,
            availableSparePercent: 100,
            lastRateAlertTimestamp: 29_900,
            lastDailyAlertTimestamp: 29_900,
            lastErrorAlertTimestamp: 29_900
        )
        let swapped = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 30_300, unitsWritten: 50, serial: "different-drive"),
            previous: priorWithAlert,
            config: config
        )
        #expect(swapped.status == .rebaselined(.driveChanged))
        #expect(swapped.entry.lastRateAlertTimestamp == nil)
        #expect(swapped.entry.lastDailyAlertTimestamp == nil)
        #expect(swapped.entry.lastErrorAlertTimestamp == nil)

        // Backward clock jump
        let skew = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 29_990, unitsWritten: units(forGB: 1010)),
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
            snapshot: makeSnapshot(timestamp: 1000, unitsWritten: baseUnits, mediaErrors: 0),
            previous: nil,
            config: config
        ).entry

        let firstErr = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1300, unitsWritten: baseUnits, mediaErrors: 1),
            previous: baseline,
            config: config
        )
        #expect(firstErr.alerts.map(\.kind) == [.mediaErrors])

        // Round-trip through CSV (simulating restart)
        let reparsed = try #require(LogEntry.parseCSVLine(Substring(firstErr.entry.toCSVLine())))
        #expect(reparsed == firstErr.entry)

        // Same count 5 min later -> suppressed by cooldown
        let repeatErr = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1600, unitsWritten: baseUnits, mediaErrors: 1),
            previous: reparsed,
            config: config
        )
        #expect(repeatErr.alerts.isEmpty)

        // New error increment inside cooldown -> alerts immediately
        let incremented = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1900, unitsWritten: baseUnits, mediaErrors: 2),
            previous: repeatErr.entry,
            config: config
        )
        #expect(incremented.alerts.map(\.kind) == [.mediaErrors])

        // Same count hours later -> still quiet, so old errors don't nag
        let hoursLater = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1900 + 6 * 3600, unitsWritten: baseUnits, mediaErrors: 2),
            previous: incremented.entry,
            config: config
        )
        #expect(hoursLater.alerts.isEmpty)

        // Same count a day later -> one reminder
        let afterCooldown = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 1900 + MonitorEvaluator.healthReminderSeconds, unitsWritten: baseUnits, mediaErrors: 2),
            previous: incremented.entry,
            config: config
        )
        #expect(afterCooldown.alerts.map(\.kind) == [.mediaErrors])
    }

    @Test func criticalWarningHonorsConfigToggle() {
        var config = MonitorConfig.default
        config.alertOnCriticalWarning = false
        let snap = makeSnapshot(timestamp: 5000, unitsWritten: 100, criticalWarning: 0x04)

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
            snapshot: makeSnapshot(timestamp: 100, unitsWritten: 1000),
            previous: nil,
            config: .default
        ).entry
        let r1 = try logger.append(entry1, maxLogBytes: 5 * 1024 * 1024)
        #expect(!r1.didRotate)

        var st1 = stat()
        #expect(stat(logger.logFileURL.path, &st1) == 0)
        let bytes1 = try Data(contentsOf: logger.logFileURL)

        let entry2 = MonitorEvaluator.evaluate(
            snapshot: makeSnapshot(timestamp: 400, unitsWritten: 2000),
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
                dataUnitsWritten: UInt64(100_000 + i * 100),
                deltaGB: 0.0512,
                rateGBPerHour: 0.614,
                elapsedSeconds: 300,
                mediaErrors: 0,
                errorLogEntries: 0,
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
            let snap = makeSnapshot(timestamp: Double(1000 + i * 300), unitsWritten: UInt64(10_000 + i * 50))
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
        let reader = FakeNVMeReader(snapshot: makeSnapshot(timestamp: 1000, unitsWritten: units(forGB: 100)))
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
        #expect(controller.state.latestEvaluation?.status == .baseline)
        #expect(notifier.sentAlerts.isEmpty)
        #expect(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("poll") || $0.hasPrefix("write") }.isEmpty)

        // Second poll 5 min later with 10 GB written -> 120 GB/hr -> rate alert
        clock.now = 1300
        reader.nextSnapshot = makeSnapshot(timestamp: clock.now, unitsWritten: units(forGB: 110))
        await controller.checkNow()

        #expect(controller.state.latestEvaluation?.status == .normal)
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
    }

    @Test func writesAreAttributedPerIntervalAndSession() async {
        let reader = FakeProcessReader()
        let monitor = ProcessWriteMonitor(reader: reader)
        func close(units: UInt64) async -> WriteReport {
            await monitor.closeInterval(
                snapshot: makeSnapshot(timestamp: 1000, unitsWritten: units)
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

    @Test @MainActor func writeAlertNamesTopWriters() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteName = "raed.mac-ssd-monitor.tests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let reader = FakeNVMeReader(snapshot: makeSnapshot(timestamp: 1000, unitsWritten: units(forGB: 100)))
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
        reader.nextSnapshot = makeSnapshot(timestamp: 1300, unitsWritten: units(forGB: 110))
        await controller.checkNow()

        let body = try #require(notifier.sentAlerts.first { $0.kind == .writeRate }?.body)
        #expect(body.contains("Top writers: Busy 8 GB, System & other 2 GB."))
        #expect(controller.state.writeReport?.interval?.writers.first?.name == "Busy")
    }

    /// Existing logs depend on this exact layout. If this fails, the log format
    /// changed; don't just update the expected text.
    @Test func logFormatIsUnchangedAndEveryColumnRoundTrips() throws {
        // Every value is different, so swapping any two columns fails.
        let entry = LogEntry(
            timestamp: 1001.5,
            serialHash: "abc",
            dataUnitsWritten: 2,
            deltaGB: 4.25,
            rateGBPerHour: 5.5,
            elapsedSeconds: 6.5,
            mediaErrors: 7,
            errorLogEntries: 9,
            criticalWarning: 10,
            temperatureCelsius: 11,
            availableSparePercent: 12,
            lastRateAlertTimestamp: 13,
            lastDailyAlertTimestamp: 14,
            lastErrorAlertTimestamp: 15,
            lastCriticalAlertTimestamp: 16,
            alertedWarningFlags: 17
        )
        let line = "1001.500,abc,2,4.2500,5.500,6.5,7,9,10,11,12,13.000,14.000,15.000,16.000,17"
        #expect(entry.toCSVLine() == line)
        #expect(LogEntry.parseCSVLine(Substring(line)) == entry)
        #expect(LogEntry.csvHeader == "# v2,ts,serial_hash,units,delta_gb,rate_gb_hr,elapsed_s,media_err,err_log,crit_warn,temp_c,spare_pct,last_rate_alert_ts,last_daily_alert_ts,last_err_alert_ts,last_crit_alert_ts,alerted_crit_warn")
        #expect(LogEntry.parseCSVLine(Substring(line + ",18")) == nil)
        // v1 lines have as many columns but a different layout. They must not be misread.
        #expect(LogEntry.parseCSVLine("1001.500,abc,0,3,4.2500,5.500,300.0,0,0,0,0,33,100,,,") == nil)
        #expect(LogEntry.parseCSVLine("1001.500,abc,0,3,,,,0,0,0,0,33,100,,,") == nil)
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

    // MARK: - Repeated checks

    /// Runs checks through a real controller and log, with a fake drive and clock.
    @MainActor private final class Harness {
        let reader: FakeNVMeReader
        let notifier = FakeNotifier()
        let clock = FakeClock(1_000_000)
        let logger: AppendOnlyLogger
        let controller: SSDMonitorController
        private var gigabytes = 1000.0

        init(directory: URL) {
            reader = FakeNVMeReader(snapshot: makeSnapshot(timestamp: 0, unitsWritten: units(forGB: 1000)))
            logger = AppendOnlyLogger(directoryURL: directory)
            controller = SSDMonitorController(
                reader: reader,
                logger: logger,
                notifier: notifier,
                configStore: ConfigStore(suiteName: "raed.mac-ssd-monitor.tests.\(UUID().uuidString)"),
                processMonitor: ProcessWriteMonitor(reader: FakeProcessReader()),
                nowProvider: { [clock] in clock.now }
            )
        }

        /// Checks once, then moves the clock on by `seconds`.
        func check(writing gb: Double = 0, warning: UInt8 = 0, mediaErrors: UInt64 = 0, then seconds: TimeInterval = 300) async {
            gigabytes += gb
            reader.nextSnapshot = makeSnapshot(
                timestamp: clock.now,
                unitsWritten: units(forGB: gigabytes),
                mediaErrors: mediaErrors,
                criticalWarning: warning
            )
            await controller.checkNow()
            clock.now += seconds
        }
    }

    @Test @MainActor func rateAlertFiresWhenPollingFasterThanTheMinimumInterval() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = Harness(directory: dir)

        // 960 GB/hr, checked every 30 s against a 60 s minimum.
        await harness.check(then: 30)
        await harness.check(writing: 8, then: 30)
        #expect(harness.notifier.sentAlerts.isEmpty)
        #expect(harness.controller.state.latestEvaluation?.rateSuppressedForShortInterval == true)
        await harness.check(writing: 8, then: 30)
        #expect(harness.notifier.sentAlerts.map(\.kind) == [.writeRate])
        #expect(harness.notifier.sentAlerts.first?.body.hasPrefix("960.0 GB/hr over 1m 0s") == true)

        // The cooldown still applies.
        for _ in 0..<10 { await harness.check(writing: 8, then: 30) }
        #expect(harness.notifier.sentAlerts.count == 1)
    }

    @Test @MainActor func alertsDoNotRepeatWhenTheLogCannotBeWritten() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let blocker = dir.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocker)
        let harness = Harness(directory: blocker)

        for _ in 0..<4 { await harness.check(writing: 1, warning: 0x04) }
        #expect(harness.notifier.sentAlerts.map(\.kind) == [.criticalWarning])
        #expect(harness.controller.state.lastError != nil)
        // The rate covers one interval, not the time since the last logged entry.
        #expect(harness.controller.state.latestEvaluation?.entry.elapsedSeconds == 300)
    }

    @Test @MainActor func undeliveredAlertIsRetriedOnTheNextCheck() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = Harness(directory: dir)

        harness.notifier.delivers = false
        await harness.check(warning: 0x04, mediaErrors: 1)
        #expect(harness.logger.readLastEntry()?.lastCriticalAlertTimestamp == nil)
        #expect(harness.logger.readLastEntry()?.lastErrorAlertTimestamp == nil)

        harness.notifier.delivers = true
        harness.notifier.sentAlerts = []
        await harness.check(warning: 0x04, mediaErrors: 1)
        await harness.check(warning: 0x04, mediaErrors: 1)
        #expect(harness.notifier.sentAlerts.map(\.kind) == [.mediaErrors, .criticalWarning])
    }

    @Test @MainActor func writeProblemsStayVisibleDuringTheCooldown() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = Harness(directory: dir)

        await harness.check()
        #expect(!harness.controller.state.hasActiveAlertOrError)
        await harness.check(writing: 10)
        await harness.check(writing: 10)
        #expect(harness.notifier.sentAlerts.count == 1)
        #expect(harness.controller.state.latestEvaluation?.alerts.isEmpty == true)
        #expect(harness.controller.state.activeWriteIssue == "Write Rate Above Threshold")
        #expect(harness.controller.state.hasActiveAlertOrError)

        // 24-hour total over the limit, with the rate back to normal.
        await harness.check(writing: 140, then: 3600)
        await harness.check(writing: 1)
        #expect(harness.controller.state.activeWriteIssue == "24-Hour Writes Above Threshold")
    }

    @Test @MainActor func mediaErrorsDoNotPostponeCriticalWarningReminders() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = Harness(directory: dir)

        // A new media error every 20 hours for 5 days, checked every 4 hours.
        for hour in stride(from: 0, to: 120, by: 4) {
            await harness.check(warning: 0x04, mediaErrors: UInt64(hour / 20), then: 4 * 3600)
        }
        #expect(harness.notifier.sentAlerts.filter { $0.kind == .criticalWarning }.count == 5)
    }

    @Test @MainActor func onlyNewCriticalWarningFlagsAlertAtOnce() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = Harness(directory: dir)

        // A flickering flag alerts once.
        for index in 0..<8 { await harness.check(warning: index.isMultiple(of: 2) ? 0 : 0x02) }
        #expect(harness.notifier.sentAlerts.count == 1)
        // A different flag alerts at once; clearing one of two doesn't.
        await harness.check(warning: 0x06)
        #expect(harness.notifier.sentAlerts.count == 2)
        await harness.check(warning: 0x04)
        #expect(harness.notifier.sentAlerts.count == 2)
    }

    @Test @MainActor func wrongClockDoesNotWipeTheDailyTotal() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = Harness(directory: dir)

        // 12 GB/hr for 12 hours, then the clock is wrong for a few checks.
        for _ in 0..<144 { await harness.check(writing: 1) }
        for offset in [-3 * 86_400.0, 3 * 86_400.0] {
            harness.clock.now += offset
            for _ in 0..<3 { await harness.check() }
            harness.clock.now -= offset
            await harness.check()
            let daily = try #require(harness.controller.state.latestEvaluation?.dailyWrites)
            #expect(abs(daily.gigabytes - 143) < 0.01)
            #expect(daily.coveredSeconds > 12 * 3600 - 1 && daily.coveredSeconds < 13 * 3600)
        }

        // The alert that was due still fires.
        harness.notifier.sentAlerts = []
        for _ in 0..<8 { await harness.check(writing: 1) }
        #expect(harness.notifier.sentAlerts.map(\.kind) == [.dailyWrites])
    }

    @Test @MainActor func panelReceivesTheFullState() async throws {
        let snapshot = makeSnapshot(timestamp: 1_000, unitsWritten: .max, mediaErrors: 2)
        let evaluation = MonitorEvaluator.evaluate(snapshot: snapshot, previous: nil, config: .default)
        #expect(!evaluation.alerts.isEmpty)
        let state = MonitorState(
            config: .default,
            latestSnapshot: snapshot,
            latestEvaluation: evaluation,
            writeReport: WriteReport(
                interval: nil,
                session: WriteBreakdown(bytesByApp: ["Line\nbreak": 5], diskBytes: 9)
            ),
            lastError: "Failed",
            logMetadata: LogStorageMetadata(fileSizeBytes: 1, isExcludedFromBackup: true, isSpotlightExcluded: true),
            notificationState: .authorized,
            launchAtLoginEnabled: true,
            launchAtLoginNeedsApproval: false,
            isChecking: false,
            statusBannerMessage: nil
        )
        let sent: [MonitorMessage] = [.state(state), .showPanel(below: CGRect(x: 1, y: 2, width: 3, height: 4)), .closePanel]

        let toPanel = Pipe()
        let fromPanel = Pipe()
        let (received, continuation) = AsyncStream.makeStream(of: MonitorMessage.self)
        let monitor = MessageChannel<PanelMessage, MonitorMessage>(
            input: fromPanel.fileHandleForReading, output: toPanel.fileHandleForWriting,
            onMessage: { _ in }, onClose: {}
        )
        let panel = MessageChannel<MonitorMessage, PanelMessage>(
            input: toPanel.fileHandleForReading, output: fromPanel.fileHandleForWriting,
            onMessage: { continuation.yield($0) }, onClose: { continuation.finish() }
        )
        sent.forEach(monitor.send)
        try toPanel.fileHandleForWriting.close()

        var messages: [MonitorMessage] = []
        for await message in received { messages.append(message) }
        #expect(messages == sent)
        panel.close()
        monitor.close()
    }

    @Test @MainActor func unreadableMessageClosesTheChannelOnce() async throws {
        let incoming = Pipe()
        let (events, continuation) = AsyncStream.makeStream(of: String.self)
        let channel = MessageChannel<PanelMessage, MonitorMessage>(
            input: incoming.fileHandleForReading, output: Pipe().fileHandleForWriting,
            onMessage: { _ in continuation.yield("message") }, onClose: { continuation.yield("closed") }
        )
        try incoming.fileHandleForWriting.write(contentsOf: Data("""
            {"checkNow":{}}
            {"fromAnotherVersion":{}}
            {"checkNow":{}}

            """.utf8))
        try incoming.fileHandleForWriting.close()

        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == "message")
        #expect(await iterator.next() == "closed")
        // Neither the message after the bad one nor the end of input counts.
        try await Task.sleep(for: .milliseconds(100))
        continuation.finish()
        #expect(await iterator.next() == nil)
        channel.close()
    }

    @Test func lineBufferJoinsPartialLines() {
        let buffer = LineBuffer()
        #expect(buffer.append(Data("on".utf8)).isEmpty)
        #expect(buffer.append(Data("e\ntwo\nthr".utf8)) == [Data("one".utf8), Data("two".utf8)])
        #expect(buffer.append(Data("ee\n".utf8)) == [Data("three".utf8)])
    }

    @Test func appendAfterTornLineKeepsTheNewEntry() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let logger = AppendOnlyLogger(directoryURL: dir)
        let entries = history(hours: 3, gbPerHour: 1)

        // An empty file still gets a header.
        try Data().write(to: logger.logFileURL)
        _ = try logger.append(entries[0], maxLogBytes: 5_000_000)
        #expect(try String(contentsOf: logger.logFileURL, encoding: .utf8).hasPrefix(LogEntry.csvHeader + "\n"))

        let handle = try FileHandle(forWritingTo: logger.logFileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(entries[1].toCSVLine().prefix(20).utf8))
        try handle.close()

        _ = try logger.append(entries[2], maxLogBytes: 5_000_000)
        #expect(logger.readLastEntry()?.timestamp == entries[2].timestamp)
        #expect(logger.readEntries(since: 0).map(\.timestamp) == [entries[0].timestamp, entries[2].timestamp])
    }

    @Test func lastEntrySurvivesAnInterruptedRotation() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let logger = AppendOnlyLogger(directoryURL: dir)
        let entry = history(hours: 1, gbPerHour: 1)[0]
        _ = try logger.append(entry, maxLogBytes: 5_000_000)
        try FileManager.default.moveItem(at: logger.logFileURL, to: logger.rotatedLogFileURL)
        #expect(logger.readLastEntry()?.timestamp == entry.timestamp)
    }
}
