//
//  SSDMonitorController.swift
//  mac-ssd-monitor
//

import AppKit
import Dispatch
import Foundation
import Observation
import ServiceManagement

@Observable
@MainActor
final class SSDMonitorController {
    private(set) var config: MonitorConfig
    private(set) var latestSnapshot: NVMeSnapshot?
    private(set) var latestEvaluation: EvaluationResult?
    private(set) var writeReport: WriteReport?
    private(set) var lastError: String?
    private(set) var logMetadata: LogStorageMetadata
    private(set) var notificationState: NotificationPermissionState = .unknown
    private(set) var launchAtLoginEnabled: Bool = false
    private(set) var launchAtLoginNeedsApproval: Bool = false
    private(set) var isChecking: Bool = false
    private(set) var statusBannerMessage: String?

    let logger: AppendOnlyLogger
    private let reader: any NVMeReading
    private let notifier: any AlertDelivering
    private let configStore: ConfigStore
    private let processMonitor: ProcessWriteMonitor
    private let nowProvider: @Sendable () -> TimeInterval

    /// How often per-process counters are read between checks. A process that
    /// starts and exits within this window is missed.
    private static let processSampleSeconds = 15
    private static let processSampleLeewaySeconds = 3

    /// Letting macOS delay a check slightly lets it batch wake-ups and save power.
    private static let checkLeewayFraction = 0.1
    private static let checkLeewaySeconds = 1...30

    private var timer: DispatchSourceTimer?
    private var processTimer: DispatchSourceTimer?
    private var wakeObserver: (any NSObjectProtocol)?
    private var didStart = false
    /// The last reading, kept here too in case it couldn't be logged.
    private var lastEntry: LogEntry?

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

    init(
        reader: any NVMeReading = IOKitNVMeReader(),
        logger: AppendOnlyLogger = AppendOnlyLogger(),
        notifier: any AlertDelivering = UNNotificationSender(),
        configStore: ConfigStore = ConfigStore(),
        processMonitor: ProcessWriteMonitor = ProcessWriteMonitor(),
        nowProvider: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.reader = reader
        self.logger = logger
        self.notifier = notifier
        self.configStore = configStore
        self.processMonitor = processMonitor
        self.nowProvider = nowProvider
        self.config = configStore.load()
        self.logMetadata = logger.metadata()
        refreshLaunchAtLogin()
    }

    func start() {
        guard !didStart else { return }
        // Avoid background IOKit/notification activity when hosted by XCTest.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        didStart = true

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleSystemWake()
            }
        }

        UNNotificationSender.installForegroundPresentation()
        scheduleTimer()
        scheduleProcessTimer()
        // Separate tasks: the permission prompt can stay unanswered for a long time.
        Task {
            await checkNow()
        }
        Task {
            await refreshNotificationState()
            if notificationState == .notDetermined {
                await requestNotificationPermission()
            }
        }
    }

    func checkNow() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        let currentConfig = config
        let currentReader = reader
        let currentLogger = logger
        let currentProcessMonitor = processMonitor
        let currentNow = nowProvider()
        let currentLastEntry = lastEntry

        do {
            let outcome = try await Task.detached(priority: .utility) { () async throws -> (NVMeSnapshot, EvaluationResult, WriteReport) in
                let snapshot = try currentReader.read(at: currentNow)
                let previous = currentLastEntry ?? currentLogger.readLastEntry()
                let writeReport = await currentProcessMonitor.closeInterval(
                    snapshot: snapshot
                )
                let evaluation = MonitorEvaluator.evaluate(
                    snapshot: snapshot,
                    previous: previous,
                    history: currentLogger.readEntries(
                        since: snapshot.timestamp - DailyWrites.windowSeconds,
                        now: snapshot.timestamp
                    ),
                    config: currentConfig
                ).namingWriters(writeReport.interval)
                return (snapshot, evaluation, writeReport)
            }.value

            latestSnapshot = outcome.0
            latestEvaluation = outcome.1
            writeReport = outcome.2

            // Send alerts before logging: a failing drive is exactly when log
            // writes are likely to fail too, and that must never suppress them.
            var entry = outcome.1.entry
            for alert in outcome.1.alerts {
                if await !notifier.send(alert: alert) {
                    entry.clearAlert(alert.kind)
                }
            }
            lastEntry = entry
            lastError = await Task.detached(priority: .utility) { [entry] () -> String? in
                do {
                    _ = try currentLogger.append(entry, maxLogBytes: currentConfig.maxLogSizeBytes)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            logMetadata = logger.metadata()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func updateConfig(_ newConfig: MonitorConfig) {
        let normalized = newConfig.clamped()
        let intervalChanged = normalized.pollIntervalSeconds != config.pollIntervalSeconds
        config = normalized
        configStore.save(normalized)
        if intervalChanged && didStart {
            scheduleTimer()
        }
    }

    func refreshStatusMetadata() {
        logMetadata = logger.metadata()
        refreshLaunchAtLogin()
        Task {
            await refreshNotificationState()
        }
    }

    func refreshNotificationState() async {
        notificationState = await notifier.permissionState()
    }

    func requestNotificationPermission() async {
        _ = await notifier.requestPermission()
        await refreshNotificationState()
    }

    func sendTestNotification() async {
        do {
            try await notifier.sendTestNotification()
            statusBannerMessage = "Test notification sent."
            await refreshNotificationState()
        } catch {
            statusBannerMessage = error.localizedDescription
        }
    }

    func clearStatusBanner() {
        statusBannerMessage = nil
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLogin()
            statusBannerMessage = nil
        } catch {
            refreshLaunchAtLogin()
            // Settings explains a missing approval next to the toggle.
            statusBannerMessage = launchAtLoginNeedsApproval
                ? nil
                : "Launch at Login failed: \(error.localizedDescription)"
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func refreshLaunchAtLogin() {
        let status = SMAppService.mainApp.status
        launchAtLoginEnabled = status == .enabled
        launchAtLoginNeedsApproval = status == .requiresApproval
    }

    func revealLogInFinder() {
        let fm = FileManager.default
        if fm.fileExists(atPath: logger.logFileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logger.logFileURL])
        } else if fm.fileExists(atPath: logger.directoryURL.path) {
            NSWorkspace.shared.open(logger.directoryURL)
        } else {
            try? logger.ensureExcludedDirectory()
            NSWorkspace.shared.open(logger.directoryURL)
        }
    }

    private func handleSystemWake() async {
        let lastTS = latestEvaluation?.entry.timestamp ?? logger.readLastEntry()?.timestamp
        guard let lastTS else {
            await checkNow()
            return
        }
        if (nowProvider() - lastTS) >= config.pollIntervalSeconds {
            await checkNow()
        }
    }

    private func scheduleProcessTimer() {
        let monitor = processMonitor
        let interval = DispatchTimeInterval.seconds(Self.processSampleSeconds)
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now(), repeating: interval, leeway: .seconds(Self.processSampleLeewaySeconds))
        source.setEventHandler {
            Task.detached(priority: .utility) {
                await monitor.sample()
            }
        }
        source.resume()
        processTimer = source
    }

    private func scheduleTimer() {
        timer?.cancel()
        timer = nil

        // `config` is always clamped, so the interval is within its limits.
        let interval = config.pollIntervalSeconds
        let leeway = Self.checkLeewaySeconds
        let leewaySeconds = min(max(Int(interval * Self.checkLeewayFraction), leeway.lowerBound), leeway.upperBound)

        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .seconds(leewaySeconds)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                await self?.checkNow()
            }
        }
        source.resume()
        timer = source
    }
}
