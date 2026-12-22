//
//  TopWritersView.swift
//  mac-ssd-monitor
//

import SwiftUI

struct TopWritersView: View {
    let report: WriteReport

    private enum Period: String, CaseIterable {
        case interval = "Last Check"
        case session = "Since Start"
    }

    private static let rowLimit = 5

    @State private var period: Period = .interval
    @State private var leastFirst = false

    private var breakdown: WriteBreakdown? {
        switch period {
        case .interval: return report.interval
        case .session: return report.session
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Top Writers")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button(leastFirst ? "Least" : "Most", systemImage: leastFirst ? "arrow.up" : "arrow.down") {
                    leastFirst.toggle()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .help("Switch between most and least written")
            }

            Picker("Period", selection: $period) {
                ForEach(Period.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)

            if let breakdown {
                ForEach(rows(of: breakdown)) { writer in
                    row(writer.name, bytes: writer.bytes)
                }
                row(WriteBreakdown.otherLabel, bytes: breakdown.otherBytes)
                    .foregroundStyle(.secondary)
                    .help("System processes macOS doesn't let this app read, processes that exited between samples, and file system overhead.")
            } else {
                Text("Available after the next check.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func rows(of breakdown: WriteBreakdown) -> [WriterUsage] {
        let ordered = leastFirst ? breakdown.writers.reversed() : breakdown.writers
        return Array(ordered.prefix(Self.rowLimit))
    }

    private func row(_ name: String, bytes: UInt64) -> some View {
        HStack {
            Text(name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(WriteBreakdown.format(bytes))
                .monospacedDigit()
        }
        .font(.caption)
    }
}

#Preview {
    TopWritersView(report: WriteReport(
        interval: WriteBreakdown(
            bytesByApp: [
                "Xcode": 1_840_000_000,
                "siriactionsd": 986_400_000,
                "Safari": 85_300_000,
                "IntelligencePlatformComputeService": 128_500_000,
                "corespotlightd": 76_100_000,
                "Mail": 4_096,
            ],
            diskBytes: 20_000_000_000
        ),
        session: WriteBreakdown(bytesByApp: [:], diskBytes: 0)
    ))
    .padding(14)
    .frame(width: 310)
}
