import Foundation
import UsageCore
import WidgetKit

enum UsageTimeline {
    static let interval: TimeInterval = WidgetSchedule.defaultInterval
    static let appURL = URL(string: "lilusage://")!

    private static let refresher = UsageRefresher(
        snapshotStore: AppGroup.snapshotStore,
        tokens: KeychainTokenStore(),
        currentSettings: { EnabledSettings.settings }
    )

    static func loadSnapshot() -> UsageSnapshot {
        AppGroup.snapshotStore.load()
    }

    static func loadAndMaybeRefresh() async -> UsageSnapshot {
        await refresher.refreshAll(settings: EnabledSettings.settings)
    }

    static func nextUpdate(snapshot: UsageSnapshot, now: Date = Date()) -> Date {
        WidgetSchedule.nextUpdate(snapshot: snapshot, now: now, interval: interval)
    }
}

struct ProviderEntry: TimelineEntry, Sendable {
    let date: Date
    let kind: ProviderKind
    let snapshot: ProviderSnapshot
}

struct StackEntry: TimelineEntry, Sendable {
    let date: Date
    let snapshot: UsageSnapshot
    let settings: UsageSettings
}

struct ProviderTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> ProviderEntry {
        ProviderEntry(date: Date(), kind: .claude, snapshot: .preview)
    }

    func snapshot(for configuration: SelectProviderIntent, in context: Context) async -> ProviderEntry {
        let full = UsageTimeline.loadSnapshot()
        let kind = configuration.provider.kind
        return ProviderEntry(date: Date(), kind: kind, snapshot: full[kind])
    }

    func timeline(for configuration: SelectProviderIntent, in context: Context) async -> Timeline<ProviderEntry> {
        let full = await UsageTimeline.loadAndMaybeRefresh()
        let kind = configuration.provider.kind
        let entry = ProviderEntry(date: Date(), kind: kind, snapshot: full[kind])
        let next = UsageTimeline.nextUpdate(snapshot: full, now: entry.date)
        return Timeline(entries: [entry], policy: .after(next))
    }
}

struct StackTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> StackEntry {
        StackEntry(
            date: Date(),
            snapshot: UsageSnapshot(claude: .preview, grok: .preview, codex: .preview, antigravity: .preview),
            settings: UsageSettings(claudeEnabled: true, grokEnabled: true, codexEnabled: true, antigravityEnabled: true)
        )
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (StackEntry) -> Void) {
        let snapshot = UsageTimeline.loadSnapshot()
        completion(StackEntry(date: Date(), snapshot: snapshot, settings: EnabledSettings.settings))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<StackEntry>) -> Void) {
        Task {
            let snapshot = await UsageTimeline.loadAndMaybeRefresh()
            let entry = StackEntry(date: Date(), snapshot: snapshot, settings: EnabledSettings.settings)
            let next = UsageTimeline.nextUpdate(snapshot: entry.snapshot, now: entry.date)
            completion(Timeline(entries: [entry], policy: .after(next)))
        }
    }
}

extension ProviderSnapshot {
    static var preview: ProviderSnapshot {
        ProviderSnapshot(
            enabled: true,
            usage: ProviderUsage(
                session: UsageWindow(percent: 62, resetsAt: Date().addingTimeInterval(3 * 3600)),
                weekly: UsageWindow(percent: 41, resetsAt: Date().addingTimeInterval(4 * 86400)),
                fetchedAt: Date()
            )
        )
    }
}
