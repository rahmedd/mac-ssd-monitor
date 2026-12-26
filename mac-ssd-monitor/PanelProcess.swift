//
//  PanelProcess.swift
//  mac-ssd-monitor
//

import AppKit
import Observation
import SwiftUI

/// What the views show and do. Passes the user's actions on to the monitor.
@Observable
@MainActor
final class PanelModel {
    fileprivate(set) var state: MonitorState
    let logger = AppendOnlyLogger()
    @ObservationIgnored private let send: (PanelMessage) -> Void
    @ObservationIgnored let openSettings: () -> Void

    init(state: MonitorState, send: @escaping (PanelMessage) -> Void = { _ in }, openSettings: @escaping () -> Void = {}) {
        self.state = state
        self.send = send
        self.openSettings = openSettings
    }

    func checkNow() { send(.checkNow) }
    func updateConfig(_ config: MonitorConfig) {
        // Don't wait for the monitor, or Settings would briefly look unsaved.
        state.config = config
        send(.updateConfig(config))
    }
    func refreshStatus() { send(.refreshStatus) }
    func requestNotificationPermission() { send(.requestNotificationPermission) }
    func sendTestNotification() { send(.sendTestNotification) }
    func clearStatusBanner() { send(.clearStatusBanner) }
    func setLaunchAtLogin(_ enabled: Bool) { send(.setLaunchAtLogin(enabled)) }
    func quit() { send(.quit) }

    func revealLogInFinder() {
        if FileManager.default.fileExists(atPath: logger.logFileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logger.logFileURL])
        } else {
            try? logger.ensureExcludedDirectory()
            NSWorkspace.shared.open(logger.directoryURL)
        }
    }
}

/// Shows the panel and Settings, and exits once both are closed so that the
/// memory SwiftUI used is freed.
@MainActor
final class PanelProcess: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static let launchArgument = "--panel"

    private static let gapBelowMenuBar: CGFloat = 5
    private static let screenMargin: CGFloat = 8
    private static let cornerRadius: CGFloat = 12
    /// Stretches to the panel's size. Unlike a layer's corner radius, a mask image
    /// also shapes the window's shadow.
    private static let roundedMask: NSImage = {
        let side = cornerRadius * 2 + 1
        let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        mask.resizingMode = .stretch
        return mask
    }()

    private var channel: MessageChannel<MonitorMessage, PanelMessage>?
    private var model: PanelModel?
    private var panel: NSPanel?
    private var settingsWindow: NSWindow?
    private var iconFrame = CGRect.zero
    private var outsideClickMonitor: Any?
    private var contentController: NSViewController?
    private var contentSizeObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
        channel = MessageChannel(
            input: .standardInput,
            output: .standardOutput,
            onMessage: { [weak self] in self?.handle($0) },
            onClose: { exit(EXIT_SUCCESS) }
        )
    }

    private func handle(_ message: MonitorMessage) {
        switch message {
        case .state(let state):
            if let model {
                model.state = state
            } else {
                model = PanelModel(
                    state: state,
                    send: { [weak self] in self?.channel?.send($0) },
                    openSettings: { [weak self] in self?.showSettings() }
                )
            }
        case .showPanel(let iconFrame):
            self.iconFrame = iconFrame
            showPanel()
        case .closePanel:
            closePanel()
        }
    }

    private func exitIfUnused() {
        guard panel == nil, settingsWindow == nil else { return }
        channel?.send(.exiting)
        exit(EXIT_SUCCESS)
    }

    // MARK: Panel

    private func showPanel() {
        guard panel == nil, let model else { return }

        let content = NSHostingController(rootView: MenuBarContentView(model: model))
        content.sizingOptions = .preferredContentSize
        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.maskImage = Self.roundedMask
        content.view.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(content.view)
        NSLayoutConstraint.activate([
            content.view.topAnchor.constraint(equalTo: background.topAnchor),
            content.view.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            content.view.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            content.view.trailingAnchor.constraint(equalTo: background.trailingAnchor),
        ])

        let panel = MenuBarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.contentView = background
        panel.onCancel = { [weak self] in self?.closePanel() }
        self.panel = panel
        contentController = content
        // The content changes height, for example when a check finds an error.
        contentSizeObservation = content.observe(\.preferredContentSize) { [weak self] _, _ in
            DispatchQueue.main.async { self?.positionPanel() }
        }

        positionPanel()
        panel.makeKeyAndOrderFront(nil)

        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            // The monitor handles clicks on the icon, so it can close the panel
            // instead of opening it again.
            guard let self, !self.iconFrame.contains(NSEvent.mouseLocation) else { return }
            self.closePanel()
        }
    }

    /// Below the icon, moved left if it would leave the screen.
    private func positionPanel() {
        guard let panel, let content = panel.contentView else { return }
        let size = content.fittingSize
        let screen = NSScreen.screens.first { $0.frame.intersects(iconFrame) } ?? NSScreen.main
        var x = iconFrame.minX
        if let visible = screen?.visibleFrame {
            x = max(visible.minX + Self.screenMargin, min(x, visible.maxX - Self.screenMargin - size.width))
        }
        let y = iconFrame.minY - Self.gapBelowMenuBar - size.height
        panel.setFrame(CGRect(origin: CGPoint(x: x, y: y), size: size), display: true)
    }

    private func closePanel() {
        guard let panel else { return }
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        outsideClickMonitor = nil
        self.panel = nil
        contentSizeObservation = nil
        contentController = nil
        panel.close()
        channel?.send(.panelClosed)
        exitIfUnused()
    }

    // MARK: Settings

    private func showSettings() {
        guard let model else { return }
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            window.title = "SSD Monitor Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("settings")
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        closePanel()
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === settingsWindow else { return }
        settingsWindow = nil
        exitIfUnused()
    }

    // MARK: Menu

    /// Never visible, but provides the keyboard shortcuts for Settings.
    private func makeMainMenu() -> NSMenu {
        let app = NSMenu()
        app.addItem(withTitle: "Quit", action: #selector(quit), keyEquivalent: "q").target = self

        let file = NSMenu()
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        file.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize), keyEquivalent: "m")

        let edit = NSMenu()
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a")

        let main = NSMenu()
        for submenu in [app, file, edit] {
            main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = submenu
        }
        return main
    }

    @objc private func quit() {
        model?.quit()
    }
}

/// Borderless panels can't take keyboard focus by default.
private final class MenuBarPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }

    /// The Escape key.
    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}
