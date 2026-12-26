//
//  AppendOnlyLogger.swift
//  mac-ssd-monitor
//

import Darwin
import Foundation

nonisolated struct AppendResult: Equatable, Sendable {
    let didRotate: Bool
    let logSizeBytes: Int64
}

nonisolated struct LogStorageMetadata: Codable, Equatable, Sendable {
    let fileSizeBytes: Int64
    let isExcludedFromBackup: Bool
    let isSpotlightExcluded: Bool
}

nonisolated enum LoggerError: LocalizedError, Sendable {
    case posixFailure(operation: String, code: Int32)

    var errorDescription: String? {
        switch self {
        case .posixFailure(let operation, let code):
            let message = String(cString: strerror(code))
            return "Log \(operation) failed: \(message) (\(code))."
        }
    }
}

/// Minimal append-only CSV logger with O(1) tail reads, no log rewriting/trimming,
/// one-time Time Machine exclusion (`isExcludedFromBackup`), Spotlight `.noindex`
/// directory naming, and atomic single-backup rotation only when exceeding `maxLogBytes`.
nonisolated final class AppendOnlyLogger: Sendable {
    static let defaultDirectoryURL: URL = {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library", isDirectory: true)
        return library.appendingPathComponent("Logs/mac-ssd-monitor.\(spotlightExcludedExtension)", isDirectory: true)
    }()

    /// Room for about 40 log lines, enough to skip past a damaged last line.
    static let tailReadWindowBytes = 4096
    /// A day of 5-minute checks is about 30 KB, so the first read normally covers it.
    private static let historyReadWindowBytes = 64 * 1024
    private static let historyReadGrowthFactor = 4
    /// Keeps a tiny limit from rotating the log on every check.
    private static let minimumRotationBytes = 1024
    private static let spotlightExcludedExtension = "noindex"
    private static let newline: UInt8 = 0x0A

    let directoryURL: URL
    let logFileURL: URL
    let rotatedLogFileURL: URL

    init(directoryURL: URL = AppendOnlyLogger.defaultDirectoryURL) {
        self.directoryURL = directoryURL
        self.logFileURL = directoryURL.appendingPathComponent("writes.log", isDirectory: false)
        self.rotatedLogFileURL = directoryURL.appendingPathComponent("writes.log.1", isDirectory: false)
    }

    /// Reads only the last 4 KB of `writes.log` so memory and I/O stay constant
    /// regardless of file size. Gracefully ignores trailing partial or malformed lines.
    /// Falls back to the rotated log, in case rotation was interrupted.
    func readLastEntry() -> LogEntry? {
        for url in [logFileURL, rotatedLogFileURL] {
            guard let tail = readTail(of: url, maxBytes: Self.tailReadWindowBytes) else { continue }
            for line in tail.lines.reversed() {
                if let entry = LogEntry.parseCSVLine(line) {
                    return entry
                }
            }
        }
        return nil
    }

    /// Entries from `cutoff` onwards, oldest first, plus the last one before it.
    /// Reads back only as far as needed, continuing into the rotated log.
    /// Leaves out entries dated after `now` or out of order.
    func readEntries(since cutoff: TimeInterval, now: TimeInterval = .infinity) -> [LogEntry] {
        let current = readEntries(in: logFileURL, since: cutoff, now: now)
        if let oldest = current.first, oldest.timestamp <= cutoff {
            return current
        }
        return readEntries(in: rotatedLogFileURL, since: cutoff, now: now) + current
    }

    private func readEntries(in url: URL, since cutoff: TimeInterval, now: TimeInterval) -> [LogEntry] {
        var window = Self.historyReadWindowBytes
        while let tail = readTail(of: url, maxBytes: window) {
            // Skip entries logged while the clock was wrong.
            var latest = -TimeInterval.infinity
            let entries = tail.lines.compactMap { LogEntry.parseCSVLine($0) }.filter { entry in
                guard entry.timestamp >= latest, entry.timestamp <= now else { return false }
                latest = entry.timestamp
                return true
            }
            if let start = entries.lastIndex(where: { $0.timestamp <= cutoff }) {
                return Array(entries[start...])
            }
            if tail.reachedStart {
                return entries
            }
            window *= Self.historyReadGrowthFactor
        }
        return []
    }

    private func readTail(of url: URL, maxBytes: Int) -> (lines: [Substring], reachedStart: Bool)? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            return nil
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else {
            return nil
        }

        let fileSize = st.st_size
        let readOffset = max(0, fileSize - Int64(maxBytes))
        let bytesToRead = Int(fileSize - readOffset)

        if lseek(fd, readOffset, SEEK_SET) < 0 {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: bytesToRead)
        var totalRead = 0
        while totalRead < bytesToRead {
            let chunk = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base.advanced(by: totalRead), bytesToRead - totalRead)
            }
            if chunk > 0 {
                totalRead += chunk
            } else if chunk == 0 {
                break
            } else if errno != EINTR {
                return nil
            }
        }

        guard totalRead > 0 else {
            return nil
        }

        var slice = buffer[..<totalRead]
        // If we started mid-file, drop the potentially truncated leading line.
        if readOffset > 0, let firstNewline = slice.firstIndex(of: Self.newline) {
            slice = slice[slice.index(after: firstNewline)...]
        }

        let text = String(decoding: slice, as: UTF8.self)
        return (text.split(separator: "\n", omittingEmptySubsequences: true), readOffset == 0)
    }

    /// Appends exactly one compact CSV line via `O_APPEND` without `fsync()`.
    /// Rotates `writes.log` → `writes.log.1` only when current size >= `maxLogBytes`.
    func append(_ entry: LogEntry, maxLogBytes: Int) throws -> AppendResult {
        try ensureExcludedDirectory()

        let effectiveMaxBytes = Int64(max(Self.minimumRotationBytes, maxLogBytes))
        var st = stat()
        var currentSize: Int64 = 0
        var didRotate = false

        if stat(logFileURL.path, &st) == 0 {
            currentSize = st.st_size
            if currentSize >= effectiveMaxBytes {
                if rename(logFileURL.path, rotatedLogFileURL.path) != 0 {
                    throw LoggerError.posixFailure(operation: "rotate", code: errno)
                }
                didRotate = true
                currentSize = 0
            }
        } else if errno != ENOENT {
            throw LoggerError.posixFailure(operation: "stat", code: errno)
        }

        let fd = open(logFileURL.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw LoggerError.posixFailure(operation: "open", code: errno)
        }
        defer { close(fd) }

        var payload = entry.toCSVLine() + "\n"
        var lastByte: UInt8 = 0
        if currentSize == 0 {
            payload = LogEntry.csvHeader + "\n" + payload
        } else if pread(fd, &lastByte, 1, currentSize - 1) != 1 || lastByte != Self.newline {
            // An earlier write was cut short. Start a new line so that only the
            // damaged one is lost.
            payload = "\n" + payload
        }
        let bytes = Array(payload.utf8)

        var written = 0
        while written < bytes.count {
            let chunk = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return write(fd, base.advanced(by: written), bytes.count - written)
            }
            if chunk > 0 {
                written += chunk
            } else if chunk < 0 && errno == EINTR {
                continue
            } else {
                throw LoggerError.posixFailure(operation: "write", code: errno)
            }
        }

        return AppendResult(
            didRotate: didRotate,
            logSizeBytes: currentSize + Int64(written)
        )
    }

    func metadata() -> LogStorageMetadata {
        var st = stat()
        let size: Int64 = stat(logFileURL.path, &st) == 0 ? st.st_size : 0
        let excluded = (try? directoryURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
        let spotlightExcluded = directoryURL.pathExtension == Self.spotlightExcludedExtension
        return LogStorageMetadata(
            fileSizeBytes: size,
            isExcludedFromBackup: excluded,
            isSpotlightExcluded: spotlightExcluded
        )
    }

    func ensureExcludedDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: nil)
        }

        // Check before writing xattr so routine polls never issue redundant metadata writes.
        let currentValues = try? directoryURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        if currentValues?.isExcludedFromBackup != true {
            var dirURL = directoryURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dirURL.setResourceValues(values)
        }
    }
}
