import Foundation

/// Coalesces concurrent refresh requests on `@MainActor` while ensuring a
/// forced or newer-epoch request (such as enabling a provider mid-refresh)
/// waits for the in-flight run and then executes a fresh pass.
@MainActor
public final class RefreshCoalescer<Result: Sendable> {
    private var inFlight: Task<Result, Never>?
    private var inFlightIsForced = false
    private var inFlightEpoch: UInt64 = 0
    private var inFlightRunID: UInt64?
    private var nextRunID: UInt64 = 1
    private var epoch: UInt64 = 0

    public init() {}

    internal var hasInFlight: Bool {
        inFlight != nil
    }

    @discardableResult
    public func bumpEpoch() -> UInt64 {
        epoch &+= 1
        return epoch
    }

    public func run(
        force: Bool,
        minEpoch: UInt64 = 0,
        operation: @escaping @MainActor @Sendable () async -> Result
    ) async -> Result {
        while let existing = inFlight {
            let satisfiesForce = !force || inFlightIsForced
            let satisfiesEpoch = inFlightEpoch >= minEpoch
            if satisfiesForce && satisfiesEpoch {
                return await existing.value
            }
            _ = await existing.value
        }

        let runID = nextRunID
        nextRunID &+= 1
        let startEpoch = epoch
        let task = Task { @MainActor in
            let result = await operation()
            if self.inFlightRunID == runID {
                self.inFlight = nil
                self.inFlightIsForced = false
                self.inFlightEpoch = 0
                self.inFlightRunID = nil
            }
            return result
        }
        inFlight = task
        inFlightIsForced = force
        inFlightEpoch = startEpoch
        inFlightRunID = runID
        return await task.value
    }
}
