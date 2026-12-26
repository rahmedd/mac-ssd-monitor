//
//  StatusItemController.swift
//  mac-ssd-monitor
//

import AppKit
import Observation
import os

/// The menu bar icon. Clicking it starts the panel in a separate process.
///
/// SwiftUI takes 10 MB or more once used, and never gives it back. The monitor
/// runs all day, so it must not create any SwiftUI views itself.
@MainActor
final class StatusItemController: NSObject {
    private let controller: SSDMonitorController
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var symbolName: String?
    private var stateUpdates: Task<Void, Never>?

    private var panelProcess: Process?
    private var channel: MessageChannel<PanelMessage, MonitorMessage>?
    /// Whether the current panel process has sent anything, which it does as soon
    /// as the panel appears.
    private var hasPanelResponded = false
    private var isPanelOpen = false {
        didSet { statusItem.button?.highlight(isPanelOpen) }
    }

    init(controller: SSDMonitorController) {
        self.controller = controller
        super.init()

        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        stateUpdates = Task { [weak self] in
            for await state in Observations({ controller.state }) {
                self?.update(state)
            }
        }
    }

    private func update(_ state: MonitorState) {
        if symbolName != state.menuBarSymbolName {
            symbolName = state.menuBarSymbolName
            statusItem.button?.image = NSImage(
                systemSymbolName: state.menuBarSymbolName,
                accessibilityDescription: state.hasActiveAlertOrError ? "SSD Monitor: needs attention" : "SSD Monitor"
            )
        }
        channel?.send(.state(state))
    }

    @objc private func togglePanel() {
        if isPanelOpen {
            channel?.send(.closePanel)
            return
        }
        guard let button = statusItem.button, let window = button.window else { return }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))

        if channel == nil {
            do {
                try startPanelProcess()
            } catch {
                panelLog.error("Could not start the panel: \(error, privacy: .public)")
                showPanelFailure()
                return
            }
        }
        channel?.send(.showPanel(below: frame))
        // After this click ends, which clears the highlight.
        DispatchQueue.main.async {
            self.isPanelOpen = self.channel != nil
        }
    }

    private func startPanelProcess() throws {
        let toPanel = Pipe()
        let fromPanel = Pipe()
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = [PanelProcess.launchArgument]
        process.standardInput = toPanel
        process.standardOutput = fromPanel
        try process.run()

        panelProcess = process
        hasPanelResponded = false
        channel = MessageChannel(
            input: fromPanel.fileHandleForReading,
            output: toPanel.fileHandleForWriting,
            onMessage: { [weak self, weak process] message in
                guard let self, self.panelProcess === process else { return }
                self.hasPanelResponded = true
                self.handle(message)
            },
            onClose: { [weak self, weak process] in
                guard let self, self.panelProcess === process else { return }
                panelLog.error("The panel ended unexpectedly")
                let neverAppeared = !self.hasPanelResponded
                self.panelProcessEnded()
                if neverAppeared {
                    self.showPanelFailure()
                }
            }
        )
        channel?.send(.state(controller.state))
    }

    /// The next click starts a new process.
    private func panelProcessEnded() {
        channel?.close()
        channel = nil
        panelProcess = nil
        isPanelOpen = false
    }

    /// Offers to quit, because the usual Quit button is in the panel.
    private func showPanelFailure() {
        // Run from the run loop, not the main queue: an alert blocks whichever it is
        // started from, and the drive checks need the main queue.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                let alert = NSAlert()
                alert.messageText = "The SSD Monitor panel couldn't open"
                alert.informativeText = "If you just updated the app, quit and open it again. Your drive is still being monitored."
                alert.addButton(withTitle: "Quit SSD Monitor")
                alert.addButton(withTitle: "Keep Running")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func handle(_ message: PanelMessage) {
        switch message {
        case .panelClosed:
            isPanelOpen = false
        case .exiting:
            panelProcessEnded()
        case .checkNow:
            Task { await controller.checkNow() }
        case .updateConfig(let config):
            controller.updateConfig(config)
        case .refreshStatus:
            controller.refreshStatusMetadata()
        case .requestNotificationPermission:
            Task { await controller.requestNotificationPermission() }
        case .sendTestNotification:
            Task { await controller.sendTestNotification() }
        case .clearStatusBanner:
            controller.clearStatusBanner()
        case .setLaunchAtLogin(let enabled):
            controller.setLaunchAtLogin(enabled)
        case .quit:
            // The panel process exits when its input closes.
            NSApp.terminate(nil)
        }
    }
}
