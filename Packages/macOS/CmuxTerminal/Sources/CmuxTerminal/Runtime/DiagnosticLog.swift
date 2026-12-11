public import Foundation
import os

/// Lightweight in-memory diagnostic ring for terminal geometry & work intervals.
public enum DiagnosticEventCode: String, Codable, Sendable, Equatable {
    case terminalWorkStarted = "terminal_work_started"
    case terminalWorkFinished = "terminal_work_finished"
}

public struct DiagnosticEvent: Codable, Sendable, Equatable {
    public let code: DiagnosticEventCode
    public let tNanos: UInt64
    public let ms: UInt32?
    public let terminalWork: TerminalWorkDiagnostic?

    public init(
        code: DiagnosticEventCode,
        tNanos: UInt64,
        ms: UInt32? = nil,
        terminalWork: TerminalWorkDiagnostic? = nil
    ) {
        self.code = code
        self.tNanos = tNanos
        self.ms = ms
        self.terminalWork = terminalWork
    }
}

public struct DiagnosticReport: Sendable, Equatable {
    public static let empty = DiagnosticReport(buildStamp: "", events: [])

    public let buildStamp: String
    public let events: [DiagnosticEvent]

    public init(buildStamp: String, events: [DiagnosticEvent]) {
        self.buildStamp = buildStamp
        self.events = events
    }

    public static func buildStamp(infoDictionary: [String: Any]?) -> String {
        let version = infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(version)+\(build)"
    }

    public func humanReadableExport() -> Data {
        var lines = ["cmux diagnostic report (\(buildStamp)) — \(events.count) events"]
        for event in events {
            let phase = event.terminalWork?.phase.rawValue ?? "-"
            let msPart = event.ms.map { " \($0)ms" } ?? ""
            lines.append("[\(event.tNanos)] \(event.code.rawValue) phase=\(phase)\(msPart)")
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
}

public final class DiagnosticLog: Sendable {
    public enum Role: String, Sendable {
        case macHost
    }

    private let buildStamp: String
    private let capacity: Int
    private let state = OSAllocatedUnfairLock(initialState: [DiagnosticEvent]())

    public init(buildStamp: String = "", role: Role = .macHost, capacity: Int = 256) {
        _ = role
        self.buildStamp = buildStamp
        self.capacity = max(1, capacity)
    }

    public nonisolated func record(_ event: DiagnosticEvent) {
        state.withLock { buffer in
            buffer.append(event)
            if buffer.count > capacity {
                buffer.removeFirst(buffer.count - capacity)
            }
        }
    }

    public func snapshot() async -> DiagnosticReport {
        let events = state.withLock { $0 }
        return DiagnosticReport(buildStamp: buildStamp, events: events)
    }
}
