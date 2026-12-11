import CmuxAuthRuntime
import Foundation
import Observation

/// Lightweight operation recorder kept for SSH/RemoteTui operation tracing.
@MainActor
@Observable
public final class CloudOperationRecorder {
    public private(set) var operations: [CloudOperationSnapshot] = []
    @ObservationIgnored private let identity: @MainActor () -> AuthenticatedSessionIdentity?
    @ObservationIgnored private var active: [String: CloudOperationContext] = [:]

    public init(identity: @escaping @MainActor () -> AuthenticatedSessionIdentity? = { nil }) {
        self.identity = identity
    }

    public func begin(_ operation: CloudOperationKind, foreground: Bool = true, file: StaticString = #fileID, line: UInt = #line) -> CloudOperationContext {
        let traceID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let spanID = String(traceID.prefix(16))
        let context = CloudOperationContext(
            recorder: self, identity: identity(), operationID: UUID(), traceID: traceID,
            spanID: spanID, parentSpanID: nil, operation: operation, phase: .operation,
            attempt: 0, startedAt: Date(), clock: .now,
            sourceFile: String(describing: file).split(separator: "/").last.map(String.init) ?? "unknown.swift", sourceLine: Int(line)
        )
        operations.append(CloudOperationSnapshot(
            id: context.operationID, traceID: context.traceID, operation: operation,
            startedAt: context.startedAt, foreground: foreground, steps: [], outcome: nil, failure: nil
        ))
        active[context.spanID] = context
        trim()
        return context
    }

    public func beginChild(of parent: CloudOperationContext, phase: CloudOperationPhase, attempt: Int, file: StaticString = #fileID, line: UInt = #line) -> CloudOperationContext {
        let spanID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
        let child = CloudOperationContext(
            recorder: self, identity: parent.identity, operationID: parent.operationID, traceID: parent.traceID,
            spanID: spanID, parentSpanID: parent.spanID,
            operation: parent.operation, phase: phase, attempt: attempt, startedAt: Date(), clock: .now,
            sourceFile: String(describing: file).split(separator: "/").last.map(String.init) ?? "unknown.swift", sourceLine: Int(line)
        )
        active[child.spanID] = child
        if let index = operations.firstIndex(where: { $0.id == parent.operationID }) {
            operations[index].steps.append(.init(id: child.spanID, phase: phase, startedAt: child.startedAt))
        }
        return child
    }

    public func reference(operationID: String?, traceID: String?, spanID: String?) -> CloudOperationContext? {
        guard let spanID, let value = active[spanID], value.operationID.uuidString.lowercased() == operationID,
              value.traceID == traceID, value.identity == identity() else { return nil }
        return value
    }

    func applyRemoteSteps(_ steps: [CloudRemoteOperationStep], context: CloudOperationContext) {
        guard active[context.spanID] != nil,
              let index = operations.firstIndex(where: { $0.id == context.operationID }) else { return }
        for step in steps.prefix(64) {
            let value = CloudOperationSnapshot.Step(
                id: step.id, phase: step.phase, startedAt: Date(timeIntervalSince1970: Double(step.startedAtMs) / 1000),
                outcome: CloudOperationOutcome(rawValue: step.outcome),
                durationMs: step.endedAtMs.map { max(0, $0 - step.startedAtMs) }, isRemote: true
            )
            if let existing = operations[index].steps.firstIndex(where: { $0.id == step.id }) {
                operations[index].steps[existing] = value
            } else {
                operations[index].steps.append(value)
            }
        }
    }

    public func finish(_ context: CloudOperationContext, error: Error? = nil, httpStatus: Int? = nil, errorNumber: Int? = nil) async {
        _ = errorNumber
        guard active.removeValue(forKey: context.spanID) != nil else { return }
        let failure = error.map(CloudDiagnosticFailure.classify)
            ?? httpStatus.flatMap { $0 >= 400 ? CloudDiagnosticFailure.classify(status: $0) : nil }
        let outcome: CloudOperationOutcome = failure == .cancelled ? .cancelled
            : failure == .timeout ? .timeout : failure == nil ? .success : .failure
        let duration = context.clock.duration(to: .now)
        let milliseconds = max(0, duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
        if let index = operations.firstIndex(where: { $0.id == context.operationID }) {
            if context.parentSpanID == nil {
                operations[index].outcome = outcome
                operations[index].failure = failure
                operations[index].durationMs = milliseconds
            } else if let step = operations[index].steps.firstIndex(where: { $0.id == context.spanID }) {
                operations[index].steps[step].outcome = outcome
                operations[index].steps[step].failure = failure
                operations[index].steps[step].durationMs = milliseconds
            }
            if failure != nil && failure != .cancelled { operations[index].foreground = true }
        }
        trim()
    }

    public func perform<T>(
        _ operation: CloudOperationKind, foreground: Bool = true, file: StaticString = #fileID, line: UInt = #line,
        isolation: isolated (any Actor)? = #isolation,
        _ work: () async throws -> T
    ) async rethrows -> T {
        let root = await begin(operation, foreground: foreground, file: file, line: line)
        return try await CloudOperationContext.withCurrent(root) {
            do {
                let value = try await work()
                await finish(root)
                return value
            } catch {
                await finish(root, error: error)
                throw error
            }
        }
    }

    public func recordFileTransferFailure(phase: CloudOperationPhase, failure: CloudDiagnosticFailure, errorNumber: Int?) async -> String? {
        guard identity() != nil else { return nil }
        let root = begin(.file)
        let child = beginChild(of: root, phase: phase, attempt: 0)
        await finish(child, error: failure, errorNumber: errorNumber)
        await finish(root, error: failure, errorNumber: errorNumber)
        return "operation=\(root.operationID.uuidString.lowercased()) trace=\(root.traceID)"
    }

    public func dismiss(_ id: UUID) { operations.removeAll { $0.id == id && !$0.isRunning } }
    public func reset() {
        operations.removeAll()
        active.removeAll()
    }

    private func trim() {
        while operations.count > 100, let index = operations.firstIndex(where: { !$0.isRunning && !$0.needsAttention }) {
            operations.remove(at: index)
        }
        while operations.count > 200, let index = operations.firstIndex(where: { !$0.isRunning }) {
            operations.remove(at: index)
        }
    }
}
