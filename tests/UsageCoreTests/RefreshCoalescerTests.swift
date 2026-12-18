import Testing
@testable import UsageCore

@Suite struct RefreshCoalescerTests {
    @MainActor
    private final class Gate {
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var released = false

        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        }

        func release() {
            released = true
            let pending = continuations
            continuations.removeAll()
            for continuation in pending {
                continuation.resume()
            }
        }
    }

    @MainActor
    private final class RunLog {
        var runs: [Bool] = []
    }

    @Test @MainActor func concurrentNonForcedCallsShareOneInFlightRun() async {
        let coalescer = RefreshCoalescer<Int>()
        let started = Gate()
        let finish = Gate()
        let log = RunLog()

        let firstTask = Task { @MainActor in
            await coalescer.run(force: false) {
                log.runs.append(false)
                started.release()
                await finish.wait()
                return 42
            }
        }

        await started.wait()
        #expect(coalescer.hasInFlight)

        let secondTask = Task { @MainActor in
            await coalescer.run(force: false) {
                log.runs.append(false)
                return 99
            }
        }

        await Task.yield()
        finish.release()

        let first = await firstTask.value
        let second = await secondTask.value
        #expect(first == 42)
        #expect(second == 42)
        #expect(log.runs == [false])
        #expect(!coalescer.hasInFlight)
    }

    @Test @MainActor func forcedCallWithBumpedEpochWaitsForInFlightThenRunsFresh() async {
        let coalescer = RefreshCoalescer<Int>()
        let firstStarted = Gate()
        let firstFinish = Gate()
        let log = RunLog()

        let inFlightTask = Task { @MainActor in
            await coalescer.run(force: false) {
                log.runs.append(false)
                firstStarted.release()
                await firstFinish.wait()
                return 1
            }
        }

        await firstStarted.wait()
        let requiredEpoch = coalescer.bumpEpoch()

        let forcedTask = Task { @MainActor in
            await coalescer.run(force: true, minEpoch: requiredEpoch) {
                log.runs.append(true)
                return 2
            }
        }

        await Task.yield()
        #expect(log.runs == [false])

        firstFinish.release()

        let first = await inFlightTask.value
        let second = await forcedTask.value
        #expect(first == 1)
        #expect(second == 2)
        #expect(log.runs == [false, true])
        #expect(!coalescer.hasInFlight)
    }

    @Test @MainActor func inFlightClearsAfterCompletionSoSubsequentCallStartsNewRun() async {
        let coalescer = RefreshCoalescer<Int>()
        let log = RunLog()

        let first = await coalescer.run(force: false) {
            log.runs.append(false)
            return 10
        }
        #expect(first == 10)
        #expect(!coalescer.hasInFlight)

        let second = await coalescer.run(force: false) {
            log.runs.append(false)
            return 20
        }
        #expect(second == 20)
        #expect(log.runs == [false, false])
        #expect(!coalescer.hasInFlight)
    }
}
