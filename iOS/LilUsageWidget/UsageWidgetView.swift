import SwiftUI
import UsageCore
import WidgetKit

struct ProviderUsageBody: View {
    let kind: ProviderKind
    let snapshot: ProviderSnapshot
    var now: Date = Date()
    var layout: UsageWindowLine.Layout = .inlineReset
    var showsTitle: Bool = true
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 4) {
            if showsTitle {
                HStack(spacing: compact ? 4 : 6) {
                    ProviderLogo(kind: kind)
                        .frame(width: compact ? 10 : 12, height: compact ? 10 : 12)
                    Text(ProviderChrome.title(kind))
                        .fontWeight(.medium)
                        .lineLimit(1)
                }
                .font(compact ? .caption2 : .caption)
            }
            content
        }
        .opacity(snapshot.lastError != nil && snapshot.usage != nil ? 0.6 : 1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var content: some View {
        if let usage = snapshot.usage {
            ForEach(ProviderChrome.windowLabels(kind), id: \.self) { label in
                windowRow(
                    label: label,
                    window: ProviderChrome.window(kind: kind, label: label, usage: usage)
                )
            }
        } else if let error = snapshot.lastError {
            Text(ProviderChrome.errorText(error, kind: kind))
                .font(compact ? .caption2 : .caption)
                .foregroundStyle(.secondary)
                .lineLimit(compact ? 2 : nil)
        } else {
            ForEach(ProviderChrome.windowLabels(kind), id: \.self) { label in
                windowRow(label: label, window: nil)
            }
        }
    }

    @ViewBuilder
    private func windowRow(label: String, window: UsageWindow?) -> some View {
        if compact {
            compactWindowLine(label: label, window: window)
        } else {
            UsageWindowLine(label: label, window: window, now: now, layout: layout)
        }
    }

    private func compactWindowLine(label: String, window: UsageWindow?) -> some View {
        let percent = window?.percent
        let urgency = UsageUrgency(percent: percent)
        return HStack(spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            UsageGauge(percent: percent)
                .frame(height: 3)
            Text(UsageFormatting.percentLabel(percent))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(urgency.tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
                .frame(width: 30, alignment: .trailing)
        }
    }
}
