import Dispatch
import Foundation
import Synchronization
import SubzeroCore

/// Reads and writes the domain history off the main actor, on one serial queue: the read first,
/// then the writes in order. Writes coalesce: while one runs, only the latest history waiting
/// after it is written.
final class DomainHistoryWriter: Sendable {
    private struct Pending: Sendable {
        let history: DomainHistory
        let onError: @Sendable (any Error) -> Void
    }

    private struct State: Sendable {
        var pending: Pending?
        /// A drain is queued or running: a new history only replaces `pending`.
        var draining = false
        /// The read's result, until taken.
        var loaded: DomainHistoryLoad?
    }

    private let store: any DomainHistoryStoring
    private let queue = DispatchQueue(label: "Subzero.domain-history", qos: .utility)
    private let state = Mutex(State())

    init(store: any DomainHistoryStoring) {
        self.store = store
    }

    /// Reads the file; `done` runs on the queue once the result can be taken.
    func load(then done: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            let result = store.load()
            state.withLock { $0.loaded = result }
            done()
        }
    }

    /// The read's result, once: nil before it ends and after it was taken.
    func takeLoaded() -> DomainHistoryLoad? {
        state.withLock { state in
            defer { state.loaded = nil }
            return state.loaded
        }
    }

    /// Writes `history` after the work already queued; a later call before it starts replaces it.
    func save(_ history: DomainHistory, onError: @escaping @Sendable (any Error) -> Void) {
        let schedule = state.withLock { state -> Bool in
            state.pending = Pending(history: history, onError: onError)
            defer { state.draining = true }
            return !state.draining
        }
        guard schedule else { return }
        queue.async { [self] in drain() }
    }

    private func drain() {
        while let next = state.withLock({ state -> Pending? in
            guard let pending = state.pending else {
                state.draining = false
                return nil
            }
            state.pending = nil
            return pending
        }) {
            do {
                try store.save(next.history)
            } catch {
                next.onError(error)
            }
        }
    }

    /// Blocks until everything queued so far is done, at most `timeout` seconds. For quitting.
    @discardableResult
    func wait(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Returns once everything queued so far is done. For tests.
    func idle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }
}
