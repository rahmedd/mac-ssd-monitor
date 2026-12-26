//
//  PanelMessages.swift
//  mac-ssd-monitor
//

import Foundation
import os

nonisolated let panelLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "mac-ssd-monitor", category: "panel")

/// Sent by the monitor to the panel process.
nonisolated enum MonitorMessage: Codable, Equatable, Sendable {
    case state(MonitorState)
    /// `below` is the menu bar icon's frame in screen coordinates.
    case showPanel(below: CGRect)
    case closePanel
}

/// Sent by the panel process to the monitor.
nonisolated enum PanelMessage: Codable, Equatable, Sendable {
    case panelClosed
    /// The last message before the panel process exits.
    case exiting

    case checkNow
    case updateConfig(MonitorConfig)
    case refreshStatus
    case requestNotificationPermission
    case sendTestNotification
    case clearStatusBanner
    case setLaunchAtLogin(Bool)
    case quit
}

/// Exchanges messages with the other process, as one line of JSON each.
///
/// A message that can't be read or written closes the channel. That happens if the
/// app is replaced while it is running, because the panel then comes from the new
/// version. Carrying on without the message could leave the two out of step.
@MainActor
final class MessageChannel<Incoming: Decodable & Sendable, Outgoing: Encodable> {
    private let input: FileHandle
    private let output: FileHandle
    private let onMessage: (Incoming) -> Void
    private let onClose: () -> Void
    private var isClosed = false

    /// - Parameter onClose: Called once, when the other process has gone or a
    ///   message failed. Not called after `close()`.
    init(
        input: FileHandle,
        output: FileHandle,
        onMessage: @escaping (Incoming) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.input = input
        self.output = output
        self.onMessage = onMessage
        self.onClose = onClose
        // Otherwise, writing after the other process has gone would end this one.
        signal(SIGPIPE, SIG_IGN)

        let lines = LineBuffer()
        input.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            let received = lines.append(data)
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
            // The main queue, unlike separate tasks, keeps messages in order.
            DispatchQueue.main.async {
                received.forEach { self?.receive($0) }
                if data.isEmpty {
                    self?.fail()
                }
            }
        }
    }

    func send(_ message: Outgoing) {
        guard !isClosed else { return }
        do {
            var data = try JSONEncoder().encode(message)
            data.append(LineBuffer.newline)
            try output.write(contentsOf: data)
        } catch {
            panelLog.error("Could not send a message: \(error, privacy: .public)")
            // Not at once: the caller may still be setting up.
            DispatchQueue.main.async { self.fail() }
        }
    }

    /// Also tells the other process, whose input ends.
    func close() {
        isClosed = true
        input.readabilityHandler = nil
        try? output.close()
    }

    private func receive(_ line: Data) {
        guard !isClosed else { return }
        do {
            onMessage(try JSONDecoder().decode(Incoming.self, from: line))
        } catch {
            panelLog.error("Could not read a message: \(error, privacy: .public)")
            fail()
        }
    }

    private func fail() {
        guard !isClosed else { return }
        close()
        onClose()
    }
}

/// Splits incoming data into lines. A line can arrive in several pieces.
nonisolated final class LineBuffer: @unchecked Sendable {
    static let newline: UInt8 = 0x0A

    // Only used from a file handle's readability handler, which runs serially.
    private var pending = Data()

    func append(_ data: Data) -> [Data] {
        pending.append(data)
        var lines: [Data] = []
        while let end = pending.firstIndex(of: Self.newline) {
            lines.append(Data(pending[..<end]))
            pending = Data(pending[pending.index(after: end)...])
        }
        return lines
    }
}
