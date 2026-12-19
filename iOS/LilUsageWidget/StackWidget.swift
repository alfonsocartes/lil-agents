import SwiftUI
import UsageCore
import WidgetKit

struct StackWidget: Widget {
    let kind = "LilUsageStack"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: StackTimelineProvider()) { entry in
            StackWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(UsageTimeline.appURL)
        }
        .configurationDisplayName("Stack")
        .description("Usage for every enabled provider.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct StackWidgetView: View {
    let entry: StackEntry
    @Environment(\.widgetFamily) private var family

    private static let mediumGridColumns = [
        GridItem(.flexible(), spacing: 10, alignment: .top),
        GridItem(.flexible(), spacing: 10, alignment: .top),
    ]

    private var enabledKinds: [ProviderKind] {
        // Snapshot `enabled` is written atomically with usage; don't wait
        // on App Group UserDefaults (cfprefsd) to flush.
        ProviderKind.allCases.filter { entry.snapshot[$0].enabled }
    }

    var body: some View {
        if enabledKinds.isEmpty {
            Text("Enable a provider in lil usage")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if family == .systemMedium, enabledKinds.count >= 3 {
            LazyVGrid(columns: Self.mediumGridColumns, alignment: .leading, spacing: 8) {
                ForEach(enabledKinds, id: \.self) { kind in
                    ProviderUsageBody(
                        kind: kind,
                        snapshot: entry.snapshot[kind],
                        now: entry.date,
                        compact: true
                    )
                }
            }
        } else {
            VStack(alignment: .leading, spacing: verticalSpacing) {
                ForEach(enabledKinds, id: \.self) { kind in
                    ProviderUsageBody(
                        kind: kind,
                        snapshot: entry.snapshot[kind],
                        now: entry.date,
                        layout: .inlineReset
                    )
                }
            }
        }
    }

    private var verticalSpacing: CGFloat {
        if family == .systemMedium {
            return 6
        }
        return enabledKinds.count >= 4 ? 4 : 8
    }
}
