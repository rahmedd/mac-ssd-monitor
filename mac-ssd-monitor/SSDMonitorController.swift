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
    private(set) var lastError: String?
    private(set) var logMetadata: LogStorageMetadata
    private(set) var notificationState: NotificationPermissionState = .unknown
    private(set) var launchAtLoginEnabled: Bool = false
    private(set) var isChecking: Bool = false
    private(set) var statusBannerMessage: String?

    let logger: AppendOnlyLogger
    private let reader: any NVMeReading
    private let notifier: any AlertDelivering
    private let configStore: ConfigStore
    private let nowProvider: @Sendable () -> TimeInterval

    private var timer: DispatchSourceTimer?
    private var wakeObserver: (any NSObjectProtocol)?
    private var didStart = false

    var hasActiveAlertOrError: Bool {
        if lastError != nil || activeHealthIssue != nil {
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
        if snapshot.mediaErrors > Counter128(high: 0, low: config.mediaErrorThreshold) {
            return "Media Errors Above Threshold"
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
        nowProvider: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.reader = reader
        self.logger = logger
        self.notifier = notifier
        self.configStore = configStore
        self.nowProvider = nowProvider
        self.config = configStore.load()
        self.logMetadata = logger.metadata()
        self.launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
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
        Task {
            await refreshNotificationState()
            if notificationState == .notDetermined {
                await requestNotificationPermission()
            }
            await checkNow()
        }
    }

    func checkNow() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        let currentConfig = config
        let currentReader = reader
        let currentLogger = logger
        let currentNow = nowProvider()

        do {
            let outcome = try await Task.detached(priority: .utility) { () throws -> (NVMeSnapshot, EvaluationResult, String?) in
                let snapshot = try currentReader.read(at: currentNow)
                let previous = currentLogger.readLastEntry()
                let evaluation = MonitorEvaluator.evaluate(
                    snapshot: snapshot,
                    previous: previous,
                    config: currentConfig
                )
                // A logging failure must never suppress health alerts: a failing
                // drive is exactly when log writes are likely to fail too.
                var logErrorMessage: String?
                do {
                    _ = try currentLogger.append(
                        evaluation.entry,
                        maxLogBytes: currentConfig.maxLogSizeBytes
                    )
                } catch {
                    logErrorMessage = error.localizedDescription
                }
                return (snapshot, evaluation, logErrorMessage)
            }.value

            latestSnapshot = outcome.0
            latestEvaluation = outcome.1
            lastError = outcome.2
            logMetadata = logger.metadata()

            for alert in outcome.1.alerts {
                await notifier.send(alert: alert)
            }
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
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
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
            launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
            statusBannerMessage = nil
        } catch {
            launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
            statusBannerMessage = "Launch at Login failed: \(error.localizedDescription)"
        }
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

    private func scheduleTimer() {
        timer?.cancel()
        timer = nil

        let interval = max(10, config.pollIntervalSeconds)
        let leewaySeconds = min(30, max(1, Int(interval * 0.1)))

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
