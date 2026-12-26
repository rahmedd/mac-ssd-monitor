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
    private(set) var state: MonitorState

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
        self.state = MonitorState(config: configStore.load(), logMetadata: logger.metadata())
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
            if state.notificationState == .notDetermined {
                await requestNotificationPermission()
            }
        }
    }

    func checkNow() async {
        guard !state.isChecking else { return }
        state.isChecking = true
        defer { state.isChecking = false }

        let currentConfig = state.config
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

            state.latestSnapshot = outcome.0
            state.latestEvaluation = outcome.1
            state.writeReport = outcome.2

            // Send alerts before logging: a failing drive is exactly when log
            // writes are likely to fail too, and that must never suppress them.
            var entry = outcome.1.entry
            for alert in outcome.1.alerts {
                if await !notifier.send(alert: alert) {
                    entry.clearAlert(alert.kind)
                }
            }
            lastEntry = entry
            state.lastError = await Task.detached(priority: .utility) { [entry] () -> String? in
                do {
                    _ = try currentLogger.append(entry, maxLogBytes: currentConfig.maxLogSizeBytes)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            state.logMetadata = logger.metadata()
        } catch {
            state.lastError = error.localizedDescription
        }
    }

    func updateConfig(_ newConfig: MonitorConfig) {
        let normalized = newConfig.clamped()
        let intervalChanged = normalized.pollIntervalSeconds != state.config.pollIntervalSeconds
        state.config = normalized
        configStore.save(normalized)
        if intervalChanged && didStart {
            scheduleTimer()
        }
    }

    func refreshStatusMetadata() {
        state.logMetadata = logger.metadata()
        refreshLaunchAtLogin()
        Task {
            await refreshNotificationState()
        }
    }

    func refreshNotificationState() async {
        state.notificationState = await notifier.permissionState()
    }

    func requestNotificationPermission() async {
        _ = await notifier.requestPermission()
        await refreshNotificationState()
    }

    func sendTestNotification() async {
        do {
            try await notifier.sendTestNotification()
            state.statusBannerMessage = "Test notification sent."
            await refreshNotificationState()
        } catch {
            state.statusBannerMessage = error.localizedDescription
        }
    }

    func clearStatusBanner() {
        state.statusBannerMessage = nil
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLogin()
            state.statusBannerMessage = nil
        } catch {
            refreshLaunchAtLogin()
            // Settings explains a missing approval next to the toggle.
            state.statusBannerMessage = state.launchAtLoginNeedsApproval
                ? nil
                : "Launch at Login failed: \(error.localizedDescription)"
        }
    }

    private func refreshLaunchAtLogin() {
        let status = SMAppService.mainApp.status
        state.launchAtLoginEnabled = status == .enabled
        state.launchAtLoginNeedsApproval = status == .requiresApproval
    }

    private func handleSystemWake() async {
        let lastTS = state.latestEvaluation?.entry.timestamp ?? logger.readLastEntry()?.timestamp
        guard let lastTS else {
            await checkNow()
            return
        }
        if (nowProvider() - lastTS) >= state.config.pollIntervalSeconds {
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

        // `state.config` is always clamped, so the interval is within its limits.
        let interval = state.config.pollIntervalSeconds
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
