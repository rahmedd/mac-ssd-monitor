//
//  mac_ssd_monitorApp.swift
//  mac-ssd-monitor
//

import AppKit

/// The app runs as up to two processes from this one executable: the monitor,
/// which is always running, and the panel, which runs only while it is open.
@main
enum MacSSDMonitorApp {
    static func main() {
        let app = NSApplication.shared
        let delegate: any NSApplicationDelegate = CommandLine.arguments.contains(PanelProcess.launchArgument)
            ? PanelProcess()
            : MonitorProcess()
        app.delegate = delegate
        // `NSApplication.delegate` is weak.
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class MonitorProcess: NSObject, NSApplicationDelegate {
    private let controller = SSDMonitorController()
    private var statusItem: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = StatusItemController(controller: controller)
        controller.start()
    }
}
