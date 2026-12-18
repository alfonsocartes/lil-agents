import Foundation

public struct UsageSettings: Equatable, Sendable {
    public var claudeEnabled: Bool
    public var grokEnabled: Bool
    public var codexEnabled: Bool
    public var antigravityEnabled: Bool

    public init(
        claudeEnabled: Bool = false,
        grokEnabled: Bool = false,
        codexEnabled: Bool = false,
        antigravityEnabled: Bool = false
    ) {
        self.claudeEnabled = claudeEnabled
        self.grokEnabled = grokEnabled
        self.codexEnabled = codexEnabled
        self.antigravityEnabled = antigravityEnabled
    }
}

/// iOS counterpart to LilAgents' `UsageStore` without Observation/timer.
/// Fetches enabled providers concurrently, persists a token-free snapshot.
public actor UsageRefresher {
    public static let defaultMinAge: TimeInterval = 20 * 60

    private let snapshotStore: SnapshotStore
    private let tokens: any TokenStoring
    private let claudeProvider: (any UsageProviding)?
    private let grokProvider: (any UsageProviding)?
    private let codexProvider: (any UsageProviding)?
    private let antigravityProvider: (any UsageProviding)?
    private let now: @Sendable () -> Date
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Test-friendly: inject `any UsageProviding` per kind. Production leaves
    /// providers nil and builds real fetchers from `TokenStoring` + `TokenParsing`.
    public init(
        snapshotStore: SnapshotStore,
        tokens: any TokenStoring,
        claudeProvider: (any UsageProviding)? = nil,
        grokProvider: (any UsageProviding)? = nil,
        codexProvider: (any UsageProviding)? = nil,
        antigravityProvider: (any UsageProviding)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) {
        self.snapshotStore = snapshotStore
        self.tokens = tokens
        self.claudeProvider = claudeProvider
        self.grokProvider = grokProvider
        self.codexProvider = codexProvider
        self.antigravityProvider = antigravityProvider
        self.now = now
        self.transport = transport
    }

    /// Writes `enabled` onto the persisted snapshot without fetching, so
    /// widgets can hide a provider the moment the user toggles it off
    /// instead of waiting on the other providers' network calls.
    public func applyEnabledFlags(_ settings: UsageSettings) -> UsageSnapshot {
        var snap = snapshotStore.load()
        snap.claude = flagged(snap.claude, enabled: settings.claudeEnabled)
        snap.grok = flagged(snap.grok, enabled: settings.grokEnabled)
        snap.codex = flagged(snap.codex, enabled: settings.codexEnabled)
        snap.antigravity = flagged(snap.antigravity, enabled: settings.antigravityEnabled)
        try? snapshotStore.save(snap)
        return snap
    }

    /// User-initiated refresh (host appear, pull-to-refresh, token paste).
    /// Bypasses `minAge`, `lastAttemptAt`, and 429 backoff so a newly pasted
    /// token is fetched immediately. Widget timelines keep the 20-minute
    /// budget via `refreshAll`.
    public func refreshNow(settings: UsageSettings) async -> UsageSnapshot {
        await refreshAll(settings: settings, minAge: 0)
    }

    public func refreshAll(settings: UsageSettings, minAge: TimeInterval = UsageRefresher.defaultMinAge) async -> UsageSnapshot {
        let snapshot = snapshotStore.load()
        let current = now()
        async let claude = refreshSlot(
            kind: .claude, enabled: settings.claudeEnabled, prior: snapshot.claude,
            minAge: minAge, current: current
        )
        async let grok = refreshSlot(
            kind: .grok, enabled: settings.grokEnabled, prior: snapshot.grok,
            minAge: minAge, current: current
        )
        async let codex = refreshSlot(
            kind: .codex, enabled: settings.codexEnabled, prior: snapshot.codex,
            minAge: minAge, current: current
        )
        async let antigravity = refreshSlot(
            kind: .antigravity, enabled: settings.antigravityEnabled, prior: snapshot.antigravity,
            minAge: minAge, current: current
        )
        let result = UsageSnapshot(
            claude: await claude,
            grok: await grok,
            codex: await codex,
            antigravity: await antigravity
        )
        try? snapshotStore.save(result)
        return result
    }

    private func refreshSlot(
        kind: ProviderKind,
        enabled: Bool,
        prior: ProviderSnapshot,
        minAge: TimeInterval,
        current: Date
    ) async -> ProviderSnapshot {
        if !enabled {
            return flagged(prior, enabled: false)
        }

        let raw: String?
        do {
            raw = try tokens.load(kind: kind)
        } catch {
            return credentialsMissing(prior: prior, current: current)
        }
        guard let raw else {
            return credentialsMissing(prior: prior, current: current)
        }
        do {
            switch kind {
            case .claude: _ = try TokenParsing.claude(raw)
            case .codex: _ = try TokenParsing.codex(raw)
            case .grok: _ = try TokenParsing.grok(raw, now: current)
            case .antigravity: _ = try TokenParsing.antigravity(raw)
            }
        } catch {
            return credentialsMissing(prior: prior, current: current)
        }

        // User-initiated `refreshNow` (minAge 0) also drops a leftover 429
        // gate so a newly pasted token is fetched immediately.
        if minAge > 0, let retryUntil = prior.retryAfterUntil, current < retryUntil {
            var slot = prior
            slot.enabled = true
            return slot
        }
        if let last = prior.lastAttemptAt, current.timeIntervalSince(last) < minAge {
            var slot = prior
            slot.enabled = true
            return slot
        }

        var workingRaw = raw
        if injectedProvider(for: kind) == nil {
            workingRaw = await refreshStoredTokenIfNeeded(kind: kind, raw: workingRaw, current: current)
        }

        let provider: any UsageProviding
        if let injected = injectedProvider(for: kind) {
            provider = injected
        } else {
            do {
                provider = try makeFetcher(kind: kind, raw: workingRaw, current: current)
            } catch {
                return credentialsMissing(prior: prior, current: current)
            }
        }

        do {
            let usage = try await provider.fetchUsage()
            return ProviderSnapshot(
                enabled: true,
                usage: usage,
                lastError: nil,
                lastAttemptAt: current,
                retryAfterUntil: nil
            )
        } catch let error as UsageFetchError {
            if error == .tokenExpired, injectedProvider(for: kind) == nil,
               let retried = await retryAfterRefresh(kind: kind, raw: workingRaw, current: current) {
                return retried
            }
            return failed(prior: prior, error: error, current: current)
        } catch {
            return failed(prior: prior, error: .network(String(describing: error)), current: current)
        }
    }

    private func credentialsMissing(prior: ProviderSnapshot, current: Date) -> ProviderSnapshot {
        var slot = prior
        slot.enabled = true
        slot.lastError = .credentialsMissing
        slot.lastAttemptAt = current
        slot.retryAfterUntil = nil
        return slot
    }

    private func failed(prior: ProviderSnapshot, error: UsageFetchError, current: Date) -> ProviderSnapshot {
        var slot = prior
        slot.enabled = true
        slot.lastError = error
        slot.lastAttemptAt = current
        if case .rateLimited(let retryAfter) = error, let retryAfter {
            slot.retryAfterUntil = current.addingTimeInterval(retryAfter)
        } else {
            slot.retryAfterUntil = nil
        }
        return slot
    }

    private func flagged(_ slot: ProviderSnapshot, enabled: Bool) -> ProviderSnapshot {
        var slot = slot
        slot.enabled = enabled
        if !enabled {
            // Keep last-known usage, but drop throttle gates so a re-enable
            // fetches immediately (Mac UsageStore clears lastAttemptAt /
            // retryAfterUntil on disable).
            slot.lastAttemptAt = nil
            slot.retryAfterUntil = nil
        }
        return slot
    }

    private func injectedProvider(for kind: ProviderKind) -> (any UsageProviding)? {
        switch kind {
        case .claude: return claudeProvider
        case .grok: return grokProvider
        case .codex: return codexProvider
        case .antigravity: return antigravityProvider
        }
    }

    private func refreshStoredTokenIfNeeded(kind: ProviderKind, raw: String, current: Date) async -> String {
        guard TokenRefresh.needsRefresh(kind: kind, raw: raw, now: current) else { return raw }
        do {
            guard let updated = try await TokenRefresh.refresh(
                kind: kind, raw: raw, transport: transport, now: current
            ) else { return raw }
            try tokens.save(kind: kind, raw: updated)
            return updated
        } catch {
            return raw
        }
    }

    private func retryAfterRefresh(kind: ProviderKind, raw: String, current: Date) async -> ProviderSnapshot? {
        do {
            guard let updated = try await TokenRefresh.refresh(
                kind: kind, raw: raw, transport: transport, now: current
            ) else { return nil }
            try tokens.save(kind: kind, raw: updated)
            let provider = try makeFetcher(kind: kind, raw: updated, current: current)
            let usage = try await provider.fetchUsage()
            return ProviderSnapshot(
                enabled: true,
                usage: usage,
                lastError: nil,
                lastAttemptAt: current,
                retryAfterUntil: nil
            )
        } catch {
            return nil
        }
    }

    private func makeFetcher(kind: ProviderKind, raw: String, current: Date) throws -> any UsageProviding {
        let clock = now
        let transport = self.transport
        switch kind {
        case .claude:
            let credentials = try TokenParsing.claude(raw)
            return ClaudeUsageFetcher(credentials: { credentials }, transport: transport, now: clock)
        case .codex:
            let credentials = try TokenParsing.codex(raw)
            return CodexUsageFetcher(credentials: { credentials }, transport: transport, now: clock)
        case .grok:
            let token = try TokenParsing.grok(raw, now: current)
            return GrokUsageFetcher(accessToken: { token }, transport: transport, now: clock)
        case .antigravity:
            let credentials = try TokenParsing.antigravity(raw)
            return AntigravityUsageFetcher(credentials: { credentials }, transport: transport, now: clock)
        }
    }
}
