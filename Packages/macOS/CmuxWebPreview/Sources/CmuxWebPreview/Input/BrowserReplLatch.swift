import Foundation

/// A one-shot signal that main-actor code can wait for with a deadline.
@MainActor
final class BrowserReplLatch {
    private(set) var isSignaled = false
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var nextWaiter = 0

    func signal() {
        guard !isSignaled else { return }
        isSignaled = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values { continuation.resume(returning: true) }
    }

    func wait<C: Clock>(
        until deadline: C.Instant,
        clock: C,
        honoringCancellation: Bool = true
    ) async -> Bool where C.Duration == Duration {
        if isSignaled { return true }
        nextWaiter += 1
        let id = nextWaiter
        let timer = Task { @MainActor [weak self] in
            try? await clock.sleep(until: deadline, tolerance: nil)
            self?.resume(id, false)
        }
        defer { timer.cancel() }
        let register = { (continuation: CheckedContinuation<Bool, Never>) in
            if self.isSignaled || (honoringCancellation && Task.isCancelled) {
                continuation.resume(returning: self.isSignaled)
            } else {
                self.waiters[id] = continuation
            }
        }
        guard honoringCancellation else {
            return await withCheckedContinuation(register)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation(register)
        } onCancel: {
            Task { @MainActor [weak self] in self?.resume(id, false) }
        }
    }

    private func resume(_ id: Int, _ value: Bool) {
        waiters.removeValue(forKey: id)?.resume(returning: value)
    }
}
