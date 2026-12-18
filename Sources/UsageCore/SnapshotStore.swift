import Foundation

public struct UsageSnapshot: Codable, Equatable, Sendable {
    public var claude: ProviderSnapshot
    public var grok: ProviderSnapshot
    public var codex: ProviderSnapshot
    public var antigravity: ProviderSnapshot

    private enum CodingKeys: String, CodingKey {
        case claude, grok, codex, antigravity
    }

    public init(
        claude: ProviderSnapshot,
        grok: ProviderSnapshot,
        codex: ProviderSnapshot,
        antigravity: ProviderSnapshot = .empty
    ) {
        self.claude = claude
        self.grok = grok
        self.codex = codex
        self.antigravity = antigravity
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.claude = try container.decodeIfPresent(ProviderSnapshot.self, forKey: .claude) ?? .empty
        self.grok = try container.decodeIfPresent(ProviderSnapshot.self, forKey: .grok) ?? .empty
        self.codex = try container.decodeIfPresent(ProviderSnapshot.self, forKey: .codex) ?? .empty
        self.antigravity = try container.decodeIfPresent(ProviderSnapshot.self, forKey: .antigravity) ?? .empty
    }

    public static var empty: UsageSnapshot {
        UsageSnapshot(claude: .empty, grok: .empty, codex: .empty, antigravity: .empty)
    }

    func slot(for kind: ProviderKind) -> ProviderSnapshot {
        switch kind {
        case .claude: claude
        case .grok: grok
        case .codex: codex
        case .antigravity: antigravity
        }
    }
}

public struct ProviderSnapshot: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// Last successful fetch, kept across later failures (stale) and while
    /// the provider is disabled.
    public var usage: ProviderUsage?
    /// Nil if the last fetch succeeded.
    public var lastError: UsageFetchError?
    public var lastAttemptAt: Date?
    /// 429 backoff deadline. `UsageRefresher` skips network while `now` is
    /// still before this, even if `minAge` has elapsed.
    public var retryAfterUntil: Date?

    public init(
        enabled: Bool = false,
        usage: ProviderUsage? = nil,
        lastError: UsageFetchError? = nil,
        lastAttemptAt: Date? = nil,
        retryAfterUntil: Date? = nil
    ) {
        self.enabled = enabled
        self.usage = usage
        self.lastError = lastError
        self.lastAttemptAt = lastAttemptAt
        self.retryAfterUntil = retryAfterUntil
    }

    public static var empty: ProviderSnapshot {
        ProviderSnapshot()
    }
}

/// Codable snapshot file `usage-snapshot.json` in an injected directory
/// (App Group later). Never includes tokens.
public struct SnapshotStore: Sendable {
    public static let filename = "usage-snapshot.json"

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func load() -> UsageSnapshot {
        let url = directory.appendingPathComponent(Self.filename)
        guard let data = try? Data(contentsOf: url) else { return .empty }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(UsageSnapshot.self, from: data)) ?? .empty
    }

    public func save(_ snapshot: UsageSnapshot) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        let dest = directory.appendingPathComponent(Self.filename)
        let temp = directory.appendingPathComponent("usage-snapshot-\(UUID().uuidString).tmp")
        var moved = false
        defer {
            if !moved {
                try? FileManager.default.removeItem(at: temp)
            }
        }
        try data.write(to: temp)
        if FileManager.default.fileExists(atPath: dest.path) {
            _ = try FileManager.default.replaceItemAt(dest, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: dest)
        }
        moved = true
    }
}

public enum WidgetSchedule {
    public static let defaultInterval: TimeInterval = UsageRefresher.defaultMinAge

    /// Next WidgetKit timeline wake: earliest per-enabled-provider future
    /// eligibility. When `lastAttemptAt + interval <= now` (stale snapshot),
    /// schedule `now + interval` instead of clamping to `now + 60` so
    /// WidgetKit never spins every 60s when the widget only loads from disk.
    public static func nextUpdate(
        snapshot: UsageSnapshot,
        now: Date = Date(),
        interval: TimeInterval = defaultInterval
    ) -> Date {
        var candidates: [Date] = []
        for kind in ProviderKind.allCases {
            let slot = snapshot.slot(for: kind)
            guard slot.enabled else { continue }
            if let retry = slot.retryAfterUntil, retry > now {
                candidates.append(retry)
            } else if let last = slot.lastAttemptAt {
                let eligible = last.addingTimeInterval(interval)
                candidates.append(eligible > now ? eligible : now.addingTimeInterval(interval))
            } else {
                candidates.append(now.addingTimeInterval(interval))
            }
        }
        let soonest = candidates.min() ?? now.addingTimeInterval(interval)
        return max(soonest, now.addingTimeInterval(60))
    }
}
