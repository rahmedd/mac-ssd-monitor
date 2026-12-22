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

nonisolated struct LogStorageMetadata: Equatable, Sendable {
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
        return library.appendingPathComponent("Logs/mac-ssd-monitor.noindex", isDirectory: true)
    }()

    static let tailReadWindowBytes: Int = 4096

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
    func readLastEntry() -> LogEntry? {
        let fd = open(logFileURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            return nil
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else {
            return nil
        }

        let fileSize = st.st_size
        let window = Int64(Self.tailReadWindowBytes)
        let readOffset = max(0, fileSize - window)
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
        if readOffset > 0, let firstNewline = slice.firstIndex(of: 0x0A) {
            slice = slice[slice.index(after: firstNewline)...]
        }

        let tailText = String(decoding: slice, as: UTF8.self)
        let lines = tailText.split(separator: "\n", omittingEmptySubsequences: true)
        for line in lines.reversed() {
            if let entry = LogEntry.parseCSVLine(line) {
                return entry
            }
        }
        return nil
    }

    /// Appends exactly one compact CSV line via `O_APPEND` without `fsync()`.
    /// Rotates `writes.log` → `writes.log.1` only when current size >= `maxLogBytes`.
    func append(_ entry: LogEntry, maxLogBytes: Int) throws -> AppendResult {
        try ensureExcludedDirectory()

        let effectiveMaxBytes = Int64(max(1024, maxLogBytes))
        var st = stat()
        var currentSize: Int64 = 0
        var fileExists = false
        var didRotate = false

        if stat(logFileURL.path, &st) == 0 {
            fileExists = true
            currentSize = st.st_size
            if currentSize >= effectiveMaxBytes {
                if rename(logFileURL.path, rotatedLogFileURL.path) != 0 {
                    throw LoggerError.posixFailure(operation: "rotate", code: errno)
                }
                didRotate = true
                fileExists = false
                currentSize = 0
            }
        } else if errno != ENOENT {
            throw LoggerError.posixFailure(operation: "stat", code: errno)
        }

        let line = entry.toCSVLine() + "\n"
        let payload = fileExists ? line : (LogEntry.csvHeader + "\n" + line)
        let bytes = Array(payload.utf8)

        let fd = open(logFileURL.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw LoggerError.posixFailure(operation: "open", code: errno)
        }
        defer { close(fd) }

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
        let spotlightExcluded = directoryURL.pathExtension == "noindex"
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
