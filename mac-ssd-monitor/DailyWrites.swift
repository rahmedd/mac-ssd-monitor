//
//  DailyWrites.swift
//  mac-ssd-monitor
//

import Foundation

/// Total written over the 24 hours before a reading.
nonisolated struct DailyWrites: Codable, Equatable, Sendable {
    static let windowSeconds = TimeUnits.day

    let gigabytes: Double
    /// Less than a full day while the log is still filling up.
    let coveredSeconds: TimeInterval

    /// - Parameter history: Log entries, oldest first. Should include the last
    ///   entry before the window so its start can be estimated.
    init?(snapshot: NVMeSnapshot, history: [LogEntry]) {
        let cutoff = snapshot.timestamp - Self.windowSeconds
        var laterTime = snapshot.timestamp
        var laterUnits = snapshot.dataUnitsWritten
        var found = false

        for entry in history.reversed() {
            // Stop at a drive swap, counter reset or clock change: readings on
            // either side of one can't be compared.
            guard
                entry.serialHash == snapshot.serialHash,
                entry.timestamp <= laterTime,
                let step = laterUnits.subtracting(entry.dataUnitsWritten)
            else { break }

            found = true
            if entry.timestamp <= cutoff {
                // This gap straddles the start of the window (the app may have
                // been off for days), so count only the share inside it.
                let gap = laterTime - entry.timestamp
                let share = gap > 0 ? (laterTime - cutoff) / gap : 0
                guard let whole = snapshot.dataUnitsWritten.subtracting(laterUnits) else { return nil }
                gigabytes = NVMeUnits.dataUnitsToGB(whole) + NVMeUnits.dataUnitsToGB(step) * share
                coveredSeconds = Self.windowSeconds
                return
            }
            laterTime = entry.timestamp
            laterUnits = entry.dataUnitsWritten
        }

        guard found, let whole = snapshot.dataUnitsWritten.subtracting(laterUnits) else { return nil }
        gigabytes = NVMeUnits.dataUnitsToGB(whole)
        coveredSeconds = snapshot.timestamp - laterTime
    }
}
