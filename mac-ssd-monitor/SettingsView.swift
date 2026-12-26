//
//  SettingsView.swift
//  mac-ssd-monitor
//

import AppKit
import Foundation
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    private static let fieldWidth: CGFloat = 90

    let model: PanelModel

    @State private var draft: MonitorConfig
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case writeRate, dailyWrites, minRateInterval, mediaErrors, cooldown, pollInterval, maxLogSize
    }

    init(model: PanelModel) {
        self.model = model
        _draft = State(initialValue: model.state.config)
    }

    /// Shows the default when a field is cleared.
    private static func placeholder(_ setting: KeyPath<MonitorConfig, Double>) -> String {
        MonitorConfig.default[keyPath: setting].formatted()
    }

    private var effectiveDraft: MonitorConfig {
        draft.clamped()
    }

    private var hasUnsavedChanges: Bool {
        effectiveDraft != model.state.config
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
                        get: { model.state.launchAtLoginEnabled },
                        set: { model.setLaunchAtLogin($0) }
                    )
                )
                if model.state.launchAtLoginNeedsApproval {
                    LabeledContent {
                        Button("Open Login Items…") {
                            SMAppService.openSystemSettingsLoginItems()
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
                    Text(model.state.notificationState.displayLabel)
                        .foregroundStyle(model.state.notificationState == .denied ? .red : .secondary)
                }
                HStack {
                    if model.state.notificationState == .denied {
                        Button("Open System Settings") {
                            UNNotificationSender.openSystemNotificationSettings()
                        }
                    } else if model.state.notificationState != .authorized && model.state.notificationState != .provisional {
                        Button("Enable Notifications") {
                            model.requestNotificationPermission()
                        }
                    }
                    Button("Send Test Notification") {
                        model.sendTestNotification()
                    }
                }
                if let banner = model.state.statusBannerMessage {
                    Text(banner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Log Storage") {
                LabeledContent("Path") {
                    Text(model.logger.logFileURL.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                LabeledContent("Current size") {
                    Text(ByteCountFormatter.string(fromByteCount: model.state.logMetadata.fileSizeBytes, countStyle: .file))
                        .monospacedDigit()
                }
                LabeledContent("Spotlight / Time Machine") {
                    Text(exclusionStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Reveal Log in Finder") {
                    model.revealLogInFinder()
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
            draft = model.state.config
            model.clearStatusBanner()
            model.refreshStatus()
        }
        // Pick up changes made in System Settings, such as a login item approval.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshStatus()
        }
    }

    private func saveDraft() {
        let normalized = effectiveDraft
        model.updateConfig(normalized)
        draft = normalized
    }

    private var exclusionStatusText: String {
        let spotlight = model.state.logMetadata.isSpotlightExcluded ? "Spotlight excluded (.noindex)" : "Spotlight default"
        let backup = model.state.logMetadata.isExcludedFromBackup ? "Time Machine excluded" : "Not excluded yet"
        return "\(spotlight) · \(backup)"
    }
}
