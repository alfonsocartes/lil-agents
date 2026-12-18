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
        tokens: KeychainTokenStore(),
        currentSettings: { EnabledSettings.settings }
    )

    private let refresher: UsageRefresher
    private let coalescer = RefreshCoalescer<UsageSnapshot>()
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
        let requiredEpoch = coalescer.bumpEpoch()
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
        let result = await coalescer.run(force: force, minEpoch: minEpoch) { [weak self] in
            guard let self else { return AppGroup.snapshotStore.load() }
            return await self.performRefresh(force: force)
        }
        snapshot = result
    }

    /// Persist the toggle first so widgets hide a provider immediately,
    /// then fetch. Handoff only auto-enables providers the user has never
    /// toggled — an explicit off is not flipped back on by a leftover token.
    private func performRefresh(force: Bool) async -> UsageSnapshot {
        let before = snapshot
        importHandoffTokens()
        let initialSettings = EnabledSettings.settings
        snapshot = await refresher.applyEnabledFlags(initialSettings)
        let settings = EnabledSettings.settings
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
