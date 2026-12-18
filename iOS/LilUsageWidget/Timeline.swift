import Foundation
import UsageCore
import WidgetKit

enum UsageTimeline {
    static let interval: TimeInterval = WidgetSchedule.defaultInterval
    static let appURL = URL(string: "lilusage://")!

    static func loadAndMaybeRefresh() async -> UsageSnapshot {
        AppGroup.snapshotStore.load()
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
        await makeEntry(kind: configuration.provider.kind)
    }

    func timeline(for configuration: SelectProviderIntent, in context: Context) async -> Timeline<ProviderEntry> {
        let full = await UsageTimeline.loadAndMaybeRefresh()
        let kind = configuration.provider.kind
        let entry = ProviderEntry(date: Date(), kind: kind, snapshot: full[kind])
        let next = UsageTimeline.nextUpdate(snapshot: full, now: entry.date)
        return Timeline(entries: [entry], policy: .after(next))
    }

    private func makeEntry(kind: ProviderKind) async -> ProviderEntry {
        let snapshot = await UsageTimeline.loadAndMaybeRefresh()
        return ProviderEntry(date: Date(), kind: kind, snapshot: snapshot[kind])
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
        Task {
            completion(await makeEntry())
        }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<StackEntry>) -> Void) {
        Task {
            let entry = await makeEntry()
            let next = UsageTimeline.nextUpdate(snapshot: entry.snapshot, now: entry.date)
            completion(Timeline(entries: [entry], policy: .after(next)))
        }
    }

    private func makeEntry() async -> StackEntry {
        let snapshot = await UsageTimeline.loadAndMaybeRefresh()
        return StackEntry(date: Date(), snapshot: snapshot, settings: EnabledSettings.settings)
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
