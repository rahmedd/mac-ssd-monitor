//
//  SettingsView.swift
//  mac-ssd-monitor
//

import AppKit
import Foundation
import SwiftUI

struct SettingsView: View {
    static let windowID = "settings"
    private static let fieldWidth: CGFloat = 90

    @Bindable var controller: SSDMonitorController

    @State private var draft: MonitorConfig
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case writeRate, dailyWrites, minRateInterval, mediaErrors, cooldown, pollInterval, maxLogSize
    }

    init(controller: SSDMonitorController) {
        self.controller = controller
        _draft = State(initialValue: controller.config)
    }

    /// Shows the default when a field is cleared.
    private static func placeholder(_ setting: KeyPath<MonitorConfig, Double>) -> String {
        MonitorConfig.default[keyPath: setting].formatted()
    }

    private var effectiveDraft: MonitorConfig {
        draft.clamped()
    }

    private var hasUnsavedChanges: Bool {
        effectiveDraft != controller.config
    }

    var body: some View {
        Form {
            Section("Alert Thresholds") {
                LabeledContent("Write rate (GB/hr)") {
                    TextField("", value: $draft.writeRateThresholdGBPerHour, format: .number, prompt: Text(Self.placeholder(\.writeRateThresholdGBPerHour)))
                        .focused($focusedField, equals: .writeRate)
                        .labelsHidden()
                        .frame(width: Self.fieldWidth)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Writes per 24 hours (GB)") {
                    TextField("", value: $draft.dailyWriteThresholdGB, format: .number, prompt: Text(Self.placeholder(\.dailyWriteThresholdGB)))
                        .focused($focusedField, equals: .dailyWrites)
                        .labelsHidden()
                        .frame(width: Self.fieldWidth)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Min interval for rate alerts (s)") {
                    TextField("", value: $draft.minRateIntervalSeconds, format: .number, prompt: Text(Self.placeholder(\.minRateIntervalSeconds)))
                        .focused($focusedField, equals: .minRateInterval)
                        .labelsHidden()
                        .frame(width: Self.fieldWidth)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("NVMe media errors threshold") {
                    TextField("", value: $draft.mediaErrorThreshold, format: .number, prompt: Text(MonitorConfig.default.mediaErrorThreshold.formatted()))
                        .focused($focusedField, equals: .mediaErrors)
                        .labelsHidden()
                        .frame(width: Self.fieldWidth)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Write rate alert cooldown (min)") {
                    TextField("", value: $draft.alertCooldownMinutes, format: .number, prompt: Text(Self.placeholder(\.alertCooldownMinutes)))
                        .focused($focusedField, equals: .cooldown)
                        .labelsHidden()
                        .frame(width: Self.fieldWidth)
                        .multilineTextAlignment(.trailing)
                }
                Toggle("Alert on NVMe critical warning flags", isOn: $draft.alertOnCriticalWarning)
                Text("Set a write threshold to 0 to disable that alert. The 24-hour alert repeats at most once a day. New media errors and critical warnings alert immediately, then once a day while they last.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Monitoring & Log Rotation") {
                LabeledContent("Poll interval (s)") {
                    TextField("", value: $draft.pollIntervalSeconds, format: .number, prompt: Text(Self.placeholder(\.pollIntervalSeconds)))
                        .focused($focusedField, equals: .pollInterval)
                        .labelsHidden()
                        .frame(width: Self.fieldWidth)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Rotate log at (MB)") {
                    TextField("", value: $draft.maxLogSizeMB, format: .number, prompt: Text(Self.placeholder(\.maxLogSizeMB)))
                        .focused($focusedField, equals: .maxLogSize)
                        .labelsHidden()
                        .frame(width: Self.fieldWidth)
                        .multilineTextAlignment(.trailing)
                }
                Toggle(
                    "Launch at Login",
                    isOn: Binding(
                        get: { controller.launchAtLoginEnabled },
                        set: { controller.setLaunchAtLogin($0) }
                    )
                )
                if controller.launchAtLoginNeedsApproval {
                    LabeledContent {
                        Button("Open Login Items…") {
                            controller.openLoginItemsSettings()
                        }
                    } label: {
                        Text("macOS needs your approval. Allow mac-ssd-monitor under Login Items in System Settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Notifications") {
                LabeledContent("Status") {
                    Text(controller.notificationState.displayLabel)
                        .foregroundStyle(controller.notificationState == .denied ? .red : .secondary)
                }
                HStack {
                    if controller.notificationState == .denied {
                        Button("Open System Settings") {
                            UNNotificationSender.openSystemNotificationSettings()
                        }
                    } else if controller.notificationState != .authorized && controller.notificationState != .provisional {
                        Button("Enable Notifications") {
                            Task { await controller.requestNotificationPermission() }
                        }
                    }
                    Button("Send Test Notification") {
                        Task { await controller.sendTestNotification() }
                    }
                }
                if let banner = controller.statusBannerMessage {
                    Text(banner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Log Storage") {
                LabeledContent("Path") {
                    Text(controller.logger.logFileURL.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                LabeledContent("Current size") {
                    Text(ByteCountFormatter.string(fromByteCount: controller.logMetadata.fileSizeBytes, countStyle: .file))
                        .monospacedDigit()
                }
                LabeledContent("Spotlight / Time Machine") {
                    Text(exclusionStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Reveal Log in Finder") {
                    controller.revealLogInFinder()
                }
            }

            Section {
                HStack {
                    Button("Reset Defaults") {
                        draft = .default
                    }
                    Spacer()
                    Button("Save") {
                        // A macOS value TextField only writes to its binding when
                        // editing ends, so end it first, then save on the next turn
                        // once the typed value has reached `draft`.
                        focusedField = nil
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        DispatchQueue.main.async {
                            saveDraft()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    // While a field is being edited its new value isn't in `draft` yet.
                    .disabled(!hasUnsavedChanges && focusedField == nil)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 590)
        .onAppear {
            draft = controller.config
            controller.clearStatusBanner()
            controller.refreshStatusMetadata()
        }
        // Pick up changes made in System Settings, such as a login item approval.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.refreshStatusMetadata()
        }
    }

    private func saveDraft() {
        let normalized = effectiveDraft
        controller.updateConfig(normalized)
        draft = normalized
    }

    private var exclusionStatusText: String {
        let spotlight = controller.logMetadata.isSpotlightExcluded ? "Spotlight excluded (.noindex)" : "Spotlight default"
        let backup = controller.logMetadata.isExcludedFromBackup ? "Time Machine excluded" : "Not excluded yet"
        return "\(spotlight) · \(backup)"
    }
}
