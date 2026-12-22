//
//  mac_ssd_monitorApp.swift
//  mac-ssd-monitor
//

import SwiftUI

@main
struct mac_ssd_monitorApp: App {
    @State private var controller: SSDMonitorController

    init() {
        let controller = SSDMonitorController()
        _controller = State(initialValue: controller)
        Task { @MainActor in
            controller.start()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(controller: controller)
        } label: {
            Image(systemName: controller.menuBarSymbolName)
        }
        .menuBarExtraStyle(.window)

        Window("SSD Monitor Settings", id: SettingsView.windowID) {
            SettingsView(controller: controller)
        }
        .windowResizability(.contentSize)
        // Menu bar app: never open Settings on launch (including Launch at Login).
        .defaultLaunchBehavior(.suppressed)
    }
}
