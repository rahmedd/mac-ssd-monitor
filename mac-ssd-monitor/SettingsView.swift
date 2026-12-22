//
//  SettingsView.swift
//  mac-ssd-monitor
//

import AppKit
import Foundation
import SwiftUI

struct SettingsView: View {
    @Bindable var controller: SSDMonitorController

    @State private var draft: MonitorConfig
    @State private var cooldownMinutes: Double
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case writeRate, writeDelta, minRateInterval, mediaErrors, cooldown, pollInterval, maxLogSize
    }

    init(controller: SSDMonitorController) {
        self.controller = controller
        _draft = State(initialValue: controller.config)
        _cooldownMinutes = State(initialValue: controller.config.alertCooldownSeconds / 60.0)
    }

    private var effectiveDraft: MonitorConfig {
        var copy = draft
        copy.alertCooldownSeconds = cooldownMinutes * 60.0
        return copy.clamped()
    }

    private var hasUnsavedChanges: Bool {
        effectiveDraft != controller.config
    }

    var body: some View {
        Form {
            Section("Alert Thresholds") {
                LabeledContent("Write rate (GB/hr)") {
                    TextField("25", value: $draft.writeRateThresholdGBPerHour, format: .number)
                        .focused($focusedField, equals: .writeRate)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Single-interval delta (GB)") {
                    TextField("5", value: $draft.writeDeltaThresholdGB, format: .number)
                        .focused($focusedField, equals: .writeDelta)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Min interval for rate alerts (s)") {
                    TextField("60", value: $draft.minRateIntervalSeconds, format: .number)
                        .focused($focusedField, equals: .minRateInterval)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("NVMe media errors threshold") {
                    TextField("0", value: $draft.mediaErrorThreshold, format: .number)
                        .focused($focusedField, equals: .mediaErrors)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Alert cooldown (min)") {
                    TextField("30", value: $cooldownMinutes, format: .number)
                        .focused($focusedField, equals: .cooldown)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                }
                Toggle("Alert on NVMe critical warning flags", isOn: $draft.alertOnCriticalWarning)
                Text("Set write rate or delta threshold to 0 to disable that alert. New media errors always alert immediately.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Monitoring & Log Rotation") {
                LabeledContent("Poll interval (s)") {
                    TextField("300", value: $draft.pollIntervalSeconds, format: .number)
                        .focused($focusedField, equals: .pollInterval)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Rotate log at (MB)") {
                    TextField("5", value: $draft.maxLogSizeMB, format: .number)
                        .focused($focusedField, equals: .maxLogSize)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                }
                Toggle(
                    "Launch at Login",
                    isOn: Binding(
                        get: { controller.launchAtLoginEnabled },
                        set: { controller.setLaunchAtLogin($0) }
                    )
                )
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
                        cooldownMinutes = MonitorConfig.default.alertCooldownSeconds / 60.0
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
            cooldownMinutes = controller.config.alertCooldownSeconds / 60.0
            controller.clearStatusBanner()
            controller.refreshStatusMetadata()
        }
    }

    private func saveDraft() {
        let normalized = effectiveDraft
        controller.updateConfig(normalized)
        draft = normalized
        cooldownMinutes = normalized.alertCooldownSeconds / 60.0
    }

    private var exclusionStatusText: String {
        let spotlight = controller.logMetadata.isSpotlightExcluded ? "Spotlight excluded (.noindex)" : "Spotlight default"
        let backup = controller.logMetadata.isExcludedFromBackup ? "Time Machine excluded" : "Not excluded yet"
        return "\(spotlight) · \(backup)"
    }
}
