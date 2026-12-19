import Foundation
import Synchronization
import Testing
@testable import UsageCore

@Suite struct CrossProcessLockTests {
    private actor Signal {
        private var signalled = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if signalled { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func signal() {
            signalled = true
            let pending = waiters
            waiters.removeAll()
            for continuation in pending {
                continuation.resume()
            }
        }
    }

    private struct TrackerState {
        var active = 0
        var maxActive = 0
        var events: [String] = []
    }

    @Test func mutualExclusionSerializesConcurrentTasks() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let lock = CrossProcessLock(url: dir.appendingPathComponent("nested/test.lock"))
        let acquired = Signal()
        let state = Mutex(TrackerState())

        let first = Task {
            try await lock.withLock {
                state.withLock {
                    $0.active += 1
                    $0.maxActive = max($0.maxActive, $0.active)
                    $0.events.append("enter1")
                }
                await acquired.signal()
                try await Task.sleep(for: .milliseconds(80))
                state.withLock {
                    $0.active -= 1
                    $0.events.append("exit1")
                }
            }
        }

        await acquired.wait()

        let second = Task {
            try await lock.withLock {
                state.withLock {
                    $0.active += 1
                    $0.maxActive = max($0.maxActive, $0.active)
                    $0.events.append("enter2")
                }
                state.withLock {
                    $0.active -= 1
                    $0.events.append("exit2")
                }
            }
        }

        try await first.value
        try await second.value

        let snapshot = state.withLock { $0 }
        #expect(snapshot.maxActive == 1)
        #expect(snapshot.events == ["enter1", "exit1", "enter2", "exit2"])
    }

    @Test func cancellationWhileWaitingThrowsCancellationError() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let lock = CrossProcessLock(url: dir.appendingPathComponent("cancel.lock"))
        let acquired = Signal()
        let release = Signal()

        let holder = Task {
            try await lock.withLock {
                await acquired.signal()
                await release.wait()
            }
        }

        await acquired.wait()

        let waiter = Task {
            try await lock.withLock(timeout: 5) {
                return 42
            }
        }

        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()

        do {
            _ = try await waiter.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }

        await release.signal()
        try await holder.value
    }
}
