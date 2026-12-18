import BackgroundTasks
import Observation
import UsageCore
import WidgetKit

@MainActor
@Observable
final class RefreshController {
    nonisolated static let refreshTaskIdentifier = "com.wandity.lilagents.refresh"
    private nonisolated static let sharedRefresher = UsageRefresher(
        snapshotStore: AppGroup.snapshotStore,
        tokens: KeychainTokenStore()
    )

    private let refresher: UsageRefresher
    private var inFlightRefresh: Task<UsageSnapshot, Never>?
    private var inFlightIsForced = false
    private var inFlightEpoch: UInt64 = 0
    private var inFlightRunID: UInt64?
    private var nextRunID: UInt64 = 1
    private var refreshEpoch: UInt64 = 0
    var snapshot: UsageSnapshot

    init() {
        self.refresher = Self.sharedRefresher
        self.snapshot = AppGroup.snapshotStore.load()
    }

    func refreshNow() async {
        await coalesceRefresh(force: true)
    }

    func refreshAll() async {
        await coalesceRefresh(force: false)
    }

    func toggleEnabled(_ kind: ProviderKind, enabled: Bool) async {
        EnabledSettings.set(enabled, kind: kind)
        var requiredEpoch: UInt64 = 0
        if enabled {
            refreshEpoch &+= 1
            requiredEpoch = refreshEpoch
        }
        let before = snapshot
        let updated = await refresher.applyEnabledFlags(EnabledSettings.settings)
        snapshot = updated
        if enabled {
            await coalesceRefresh(force: true, minEpoch: requiredEpoch)
            if snapshot == updated, updated != before {
                WidgetCenter.shared.reloadAllTimelines()
            }
        } else if updated != before {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    private func coalesceRefresh(force: Bool, minEpoch: UInt64 = 0) async {
        while let existing = inFlightRefresh {
            let satisfiesForce = !force || inFlightIsForced
            let satisfiesEpoch = inFlightEpoch >= minEpoch
            if satisfiesForce && satisfiesEpoch {
                snapshot = await existing.value
                return
            }
            _ = await existing.value
        }
        let runID = nextRunID
        nextRunID &+= 1
        let startEpoch = refreshEpoch
        let task = Task { [weak self] () -> UsageSnapshot in
            guard let self else { return AppGroup.snapshotStore.load() }
            let result = await self.performRefresh(force: force)
            if self.inFlightRunID == runID {
                self.inFlightRefresh = nil
                self.inFlightIsForced = false
                self.inFlightEpoch = 0
                self.inFlightRunID = nil
            }
            return result
        }
        inFlightRefresh = task
        inFlightIsForced = force
        inFlightEpoch = startEpoch
        inFlightRunID = runID
        let result = await task.value
        snapshot = result
    }

    /// Persist the toggle first so widgets hide a provider immediately,
    /// then fetch. Handoff only auto-enables providers the user has never
    /// toggled — an explicit off is not flipped back on by a leftover token.
    private func performRefresh(force: Bool) async -> UsageSnapshot {
        let before = snapshot
        importHandoffTokens()
        let settings = EnabledSettings.settings
        snapshot = await refresher.applyEnabledFlags(settings)
        let result = force
            ? await refresher.refreshNow(settings: settings)
            : await refresher.refreshAll(settings: settings)
        snapshot = result
        if !Task.isCancelled, result != before {
            WidgetCenter.shared.reloadAllTimelines()
        }
        return result
    }

    /// If lil agents copied tokens into iCloud Keychain, turn those
    /// providers on so widgets show them without a second tap.
    private func importHandoffTokens() {
        let store = KeychainTokenStore()
        for kind in ProviderKind.allCases {
            guard HandoffEnablement.shouldAutoEnable(
                explicitSetting: EnabledSettings.explicitEnabled(kind)
            ) else { continue }
            if let raw = try? store.load(kind: kind), !raw.isEmpty {
                EnabledSettings.set(true, kind: kind)
            }
        }
    }

    nonisolated static func registerBackgroundTask() {
        _ = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: refreshTaskIdentifier,
            using: nil
        ) { task in
            handleBackground(task)
        }
    }

    nonisolated static func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 20 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    nonisolated private static func handleBackground(_ task: BGTask) {
        scheduleBackgroundRefresh()
        let box = BGTaskBox(task)
        let work = Task {
            let before = AppGroup.snapshotStore.load()
            let after = await sharedRefresher.refreshAll(settings: EnabledSettings.settings)
            if !Task.isCancelled, after != before {
                WidgetCenter.shared.reloadAllTimelines()
            }
            box.complete(!Task.isCancelled)
        }
        task.expirationHandler = {
            work.cancel()
            box.complete(false)
        }
    }
}

/// BGTask isn't Sendable; the scheduler hands it to a background queue.
private final class BGTaskBox: @unchecked Sendable {
    private let task: BGTask
    private let lock = NSLock()
    private var finished = false

    init(_ task: BGTask) { self.task = task }

    func complete(_ success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        task.setTaskCompleted(success: success)
    }
}
