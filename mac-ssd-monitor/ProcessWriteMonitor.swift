//
//  ProcessWriteMonitor.swift
//  mac-ssd-monitor
//

import Darwin
import Foundation

/// One process's cumulative write counter at a point in time.
nonisolated struct ProcessWriteSample: Equatable, Sendable {
    /// PIDs are reused, so a process is identified by PID plus start time.
    struct Identity: Hashable, Sendable {
        let pid: Int32
        let startTime: UInt64
    }

    let identity: Identity
    let appName: String
    let bytesWritten: UInt64
}

nonisolated protocol ProcessWriteReading: Sendable {
    /// Returns `nil` if the process list could not be read.
    func sample() -> [ProcessWriteSample]?
    /// Wall-clock time of the last boot, if known.
    func bootTime() -> TimeInterval?
}

/// Reads write counters through libproc. Without root, macOS only exposes
/// processes owned by the current user; the rest are silently skipped.
nonisolated struct LibprocWriteReader: ProcessWriteReading {
    func sample() -> [ProcessWriteSample]? {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return nil }

        // Leave ample room for processes that launch between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(estimate) * 2)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return nil }

        return pids.prefix(Int(count)).compactMap { pid in
            var usage = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &usage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard status == 0 else { return nil }
            return ProcessWriteSample(
                identity: .init(pid: pid, startTime: usage.ri_proc_start_abstime),
                appName: Self.name(of: pid),
                bytesWritten: usage.ri_diskio_byteswritten
            )
        }
    }

    func bootTime() -> TimeInterval? {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else { return nil }
        return TimeInterval(boot.tv_sec)
    }

    private static func name(of pid: pid_t) -> String {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return "Process \(pid)" }
        return appName(forPath: String(decoding: buffer.prefix(Int(length)), as: UTF8.self))
    }

    /// Groups helpers under their outermost app bundle, so every
    /// "Safari.app/…/Helper" counts towards "Safari".
    static func appName(forPath path: String) -> String {
        let components = path.split(separator: "/")
        if let bundle = components.first(where: { $0.hasSuffix(".app") }) {
            return String(bundle.dropLast(4))
        }
        return components.last.map(String.init) ?? path
    }
}

nonisolated struct WriterUsage: Equatable, Identifiable, Sendable {
    let name: String
    let bytes: UInt64
    var id: String { name }
}

nonisolated struct WriteBreakdown: Equatable, Sendable {
    static let otherLabel = "System & other"

    /// Apps that wrote something, largest first.
    let writers: [WriterUsage]
    /// Drive writes that no visible process accounts for: system processes,
    /// processes that exited between samples, and file system overhead.
    let otherBytes: UInt64

    init(bytesByApp: [String: UInt64], diskBytes: UInt64) {
        writers = bytesByApp
            .filter { $0.value > 0 }
            .map { WriterUsage(name: $0.key, bytes: $0.value) }
            .sorted { ($1.bytes, $0.name) < ($0.bytes, $1.name) }
        let attributed = writers.reduce(UInt64(0)) { $0 + $1.bytes }
        otherBytes = diskBytes > attributed ? diskBytes - attributed : 0
    }

    /// The largest contributors, for alert text.
    func summary(limit: Int = 2) -> String {
        let all = writers + [WriterUsage(name: Self.otherLabel, bytes: otherBytes)]
        return all
            .filter { $0.bytes > 0 }
            .sorted { $0.bytes > $1.bytes }
            .prefix(limit)
            .map { "\($0.name) \(Self.format($0.bytes))" }
            .joined(separator: ", ")
    }

    static func format(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

nonisolated struct WriteReport: Equatable, Sendable {
    /// Writes between the last two checks; `nil` until two checks can be compared.
    let interval: WriteBreakdown?
    /// Writes since the monitor's first check.
    let session: WriteBreakdown
}

/// Accumulates per-app writes in memory. `sample()` runs often so short-lived
/// processes are caught; `closeInterval` runs once per SMART check so app totals
/// and drive totals cover the same period.
actor ProcessWriteMonitor {
    private let reader: any ProcessWriteReading
    private var lastSamples: [ProcessWriteSample.Identity: ProcessWriteSample]?
    private var intervalBytes: [String: UInt64] = [:]
    private var sessionBytes: [String: UInt64] = [:]

    private var driveHash: String?
    private var sessionStartUnits: Counter128?
    private var intervalStartUnits: Counter128?

    init(reader: any ProcessWriteReading = LibprocWriteReader()) {
        self.reader = reader
    }

    func sample() {
        // On failure keep the old counters: dropping them would make every
        // process look new and count its whole history as fresh writes.
        guard let samples = reader.sample() else { return }

        if let lastSamples {
            for sample in samples {
                // A process not seen before started since the last sample.
                let before = lastSamples[sample.identity]?.bytesWritten ?? 0
                guard sample.bytesWritten > before else { continue }
                let delta = sample.bytesWritten - before
                intervalBytes[sample.appName, default: 0] += delta
                sessionBytes[sample.appName, default: 0] += delta
            }
        }
        lastSamples = Dictionary(samples.map { ($0.identity, $0) }, uniquingKeysWith: { _, new in new })
    }

    func closeInterval(snapshot: NVMeSnapshot, previousEntry: LogEntry?) -> WriteReport {
        sample()
        let units = snapshot.dataUnitsWritten

        guard
            driveHash == snapshot.serialHash,
            let sessionStartUnits,
            let intervalStartUnits,
            let sessionDelta = units.subtracting(sessionStartUnits),
            let intervalDelta = units.subtracting(intervalStartUnits)
        else {
            // First check, or the drive or its counter changed: start over.
            driveHash = snapshot.serialHash
            sessionStartUnits = units
            intervalStartUnits = units
            intervalBytes = [:]
            sessionBytes = [:]
            return WriteReport(
                interval: breakdownSinceReboot(snapshot: snapshot, previousEntry: previousEntry),
                session: WriteBreakdown(bytesByApp: [:], diskBytes: 0)
            )
        }

        let report = WriteReport(
            interval: WriteBreakdown(bytesByApp: intervalBytes, diskBytes: Self.bytes(intervalDelta)),
            session: WriteBreakdown(bytesByApp: sessionBytes, diskBytes: Self.bytes(sessionDelta))
        )
        self.intervalStartUnits = units
        intervalBytes = [:]
        return report
    }

    /// After a reboot every running process started after the last logged
    /// reading, so its whole counter belongs to that gap. Without a reboot the
    /// gap can't be attributed, because older processes wrote before it too.
    private func breakdownSinceReboot(snapshot: NVMeSnapshot, previousEntry: LogEntry?) -> WriteBreakdown? {
        guard
            let previousEntry,
            previousEntry.serialHash == snapshot.serialHash,
            let boot = reader.bootTime(), boot > previousEntry.timestamp,
            let delta = snapshot.dataUnitsWritten.subtracting(previousEntry.dataUnitsWritten),
            let lastSamples
        else {
            return nil
        }
        var bytesByApp: [String: UInt64] = [:]
        for sample in lastSamples.values {
            bytesByApp[sample.appName, default: 0] += sample.bytesWritten
        }
        return WriteBreakdown(bytesByApp: bytesByApp, diskBytes: Self.bytes(delta))
    }

    private static func bytes(_ units: Counter128) -> UInt64 {
        UInt64(exactly: (units.doubleValue * NVMeUnits.bytesPerDataUnit).rounded()) ?? .max
    }
}
