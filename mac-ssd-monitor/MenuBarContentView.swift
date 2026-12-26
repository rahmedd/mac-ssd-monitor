//
//  MenuBarContentView.swift
//  mac-ssd-monitor
//

import SwiftUI

struct MenuBarContentView: View {
    let model: PanelModel

    private var state: MonitorState { model.state }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Divider()

            if let error = state.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let evaluation = state.latestEvaluation, !evaluation.alerts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(evaluation.alerts.enumerated()), id: \.offset) { _, alert in
                        Label("\(alert.title): \(alert.body)", systemImage: "bell.badge.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            metricsGrid

            if let report = state.writeReport {
                Divider()
                TopWritersView(report: report)
            }

            if let evaluation = state.latestEvaluation, evaluation.rateSuppressedForShortInterval {
                Text("Rate alert suppressed (interval shorter than \(Int(state.config.minRateIntervalSeconds))s minimum).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let entry = state.latestEvaluation?.entry {
                Text("Last checked \(Date(timeIntervalSince1970: entry.timestamp), style: .relative) ago")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            actionsRow
        }
        .padding(14)
        .frame(width: 310)
        .onAppear {
            model.refreshStatus()
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: state.menuBarSymbolName)
                .font(.title3)
                .foregroundStyle(state.hasActiveAlertOrError ? .orange : .primary)

            VStack(alignment: .leading, spacing: 1) {
                Text(state.latestSnapshot?.model ?? NVMeSnapshot.fallbackModelName)
                    .font(.headline)
                    .lineLimit(1)
                Text(statusSummary)
                    .font(.caption)
                    .foregroundStyle(statusColor)
            }

            Spacer()

            if state.isChecking {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    private var metricsGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow {
                metricLabel("Last Delta")
                metricValue(deltaText)
            }
            GridRow {
                metricLabel("Write Rate")
                metricValue(rateText)
            }
            GridRow {
                metricLabel("Elapsed")
                metricValue(elapsedText)
            }
            GridRow {
                metricLabel("Last 24 Hours")
                metricValue(dailyText)
            }
            GridRow {
                metricLabel("Lifetime Written")
                metricValue(lifetimeWrittenText)
            }
            GridRow {
                metricLabel("Media Errors")
                metricValue(state.latestSnapshot.map { String($0.mediaErrors) } ?? "—")
            }
            GridRow {
                metricLabel("Temp / Used / Spare")
                metricValue(healthSummaryText)
            }
        }
    }

    private var actionsRow: some View {
        HStack(spacing: 8) {
            Button {
                model.checkNow()
            } label: {
                Text("Check Now")
            }
            .disabled(state.isChecking)

            Button("Settings…") {
                model.openSettings()
            }

            Spacer()

            Button {
                model.revealLogInFinder()
            } label: {
                Image(systemName: "folder")
            }
            .help("Reveal Log in Finder")

            Button("Quit") {
                model.quit()
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func metricLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func metricValue(_ value: String) -> some View {
        Text(value)
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var statusSummary: String {
        if state.lastError != nil {
            // The error itself is shown below, so don't let it hide a drive problem.
            return state.activeHealthIssue ?? (state.latestSnapshot == nil ? "Read Error" : "Error")
        }
        guard let evaluation = state.latestEvaluation else {
            return "Waiting for first reading…"
        }
        if !evaluation.alerts.isEmpty {
            return "Alert Triggered"
        }
        if let issue = state.activeHealthIssue ?? state.activeWriteIssue {
            return issue
        }
        switch evaluation.status {
        case .baseline:
            return "Baseline Recorded"
        case .normal:
            return "Healthy"
        case .rebaselined(.counterReset):
            return "Re-baselined (counter reset)"
        case .rebaselined(.driveChanged):
            return "Re-baselined (drive changed)"
        case .clockSkew:
            return "Skipped (clock moved backward)"
        }
    }

    private var statusColor: Color {
        if state.lastError != nil {
            return .red
        }
        if let alerts = state.latestEvaluation?.alerts, !alerts.isEmpty {
            return .orange
        }
        if state.activeHealthIssue != nil || state.activeWriteIssue != nil {
            return .orange
        }
        return .secondary
    }

    private var deltaText: String {
        guard let delta = state.latestEvaluation?.entry.deltaGB else { return "—" }
        return String(format: "%.3f GB", delta)
    }

    private var rateText: String {
        guard let rate = state.latestEvaluation?.entry.rateGBPerHour else { return "—" }
        return String(format: "%.2f GB/hr", rate)
    }

    private var elapsedText: String {
        guard let elapsed = state.latestEvaluation?.entry.elapsedSeconds else { return "—" }
        return MonitorEvaluator.formatDuration(elapsed)
    }

    private var dailyText: String {
        guard let daily = state.latestEvaluation?.dailyWrites else { return "—" }
        let total = String(format: "%.1f GB", daily.gigabytes)
        // Say so while the log doesn't reach back a full day yet.
        guard daily.coveredSeconds < DailyWrites.windowSeconds else { return total }
        return "\(total) in \(MonitorEvaluator.formatDuration(daily.coveredSeconds))"
    }

    private var lifetimeWrittenText: String {
        guard let gb = state.latestSnapshot?.totalWrittenGB else { return "—" }
        if gb >= 1000 {
            return String(format: "%.2f TB", gb / 1000.0)
        }
        return String(format: "%.1f GB", gb)
    }

    private var healthSummaryText: String {
        guard let snapshot = state.latestSnapshot else { return "—" }
        let temp = snapshot.temperatureCelsius.map { "\($0)°C" } ?? "—"
        return "\(temp) · \(snapshot.percentageUsed)% · \(snapshot.availableSparePercent)%"
    }
}
