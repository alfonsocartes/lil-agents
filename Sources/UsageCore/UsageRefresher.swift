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
    private let refreshGate: TokenRefresh.Gate
    private let currentSettings: (@Sendable () -> UsageSettings)?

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
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) },
        refreshGate: TokenRefresh.Gate = .shared,
        currentSettings: (@Sendable () -> UsageSettings)? = nil
    ) {
        self.snapshotStore = snapshotStore
        self.tokens = tokens
        self.claudeProvider = claudeProvider
        self.grokProvider = grokProvider
        self.codexProvider = codexProvider
        self.antigravityProvider = antigravityProvider
        self.now = now
        self.transport = transport
        self.refreshGate = refreshGate
        self.currentSettings = currentSettings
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

    private struct SlotOutcome: Sendable {
        var slot: ProviderSnapshot
        var updated: Bool
    }

    public func refreshAll(settings: UsageSettings, minAge: TimeInterval = UsageRefresher.defaultMinAge) async -> UsageSnapshot {
        let lock = CrossProcessLock(
            url: snapshotStore.directory.appendingPathComponent("usage-refresh.lock")
        )
        do {
            return try await lock.withLock {
                await self.refreshAllLocked(settings: settings, minAge: minAge)
            }
        } catch {
            return snapshotStore.load()
        }
    }

    private func refreshAllLocked(settings: UsageSettings, minAge: TimeInterval) async -> UsageSnapshot {
        let initial = snapshotStore.load()
        let current = now()
        let effectiveSettings = currentSettings?() ?? settings
        async let claude = refreshSlot(
            kind: .claude, enabled: effectiveSettings.claudeEnabled, prior: initial.claude,
            minAge: minAge, current: current
        )
        async let grok = refreshSlot(
            kind: .grok, enabled: effectiveSettings.grokEnabled, prior: initial.grok,
            minAge: minAge, current: current
        )
        async let codex = refreshSlot(
            kind: .codex, enabled: effectiveSettings.codexEnabled, prior: initial.codex,
            minAge: minAge, current: current
        )
        async let antigravity = refreshSlot(
            kind: .antigravity, enabled: effectiveSettings.antigravityEnabled, prior: initial.antigravity,
            minAge: minAge, current: current
        )
        let claudeOutcome = await claude
        let grokOutcome = await grok
        let codexOutcome = await codex
        let antigravityOutcome = await antigravity

        let latest = snapshotStore.load()
        let authoritative = currentSettings?()
        let result = UsageSnapshot(
            claude: mergeSlot(
                initial: initial.claude,
                latest: latest.claude,
                outcome: claudeOutcome,
                requestedEnabled: effectiveSettings.claudeEnabled,
                authoritativeEnabled: authoritative?.claudeEnabled
            ),
            grok: mergeSlot(
                initial: initial.grok,
                latest: latest.grok,
                outcome: grokOutcome,
                requestedEnabled: effectiveSettings.grokEnabled,
                authoritativeEnabled: authoritative?.grokEnabled
            ),
            codex: mergeSlot(
                initial: initial.codex,
                latest: latest.codex,
                outcome: codexOutcome,
                requestedEnabled: effectiveSettings.codexEnabled,
                authoritativeEnabled: authoritative?.codexEnabled
            ),
            antigravity: mergeSlot(
                initial: initial.antigravity,
                latest: latest.antigravity,
                outcome: antigravityOutcome,
                requestedEnabled: effectiveSettings.antigravityEnabled,
                authoritativeEnabled: authoritative?.antigravityEnabled
            )
        )
        if !Task.isCancelled || result != latest {
            try? snapshotStore.save(result)
        }
        return result
    }

    private func mergeSlot(
        initial: ProviderSnapshot,
        latest: ProviderSnapshot,
        outcome: SlotOutcome,
        requestedEnabled: Bool,
        authoritativeEnabled: Bool?
    ) -> ProviderSnapshot {
        if authoritativeEnabled == false {
            let base = outcome.updated ? outcome.slot : latest
            return flagged(base, enabled: false)
        }
        if latest.enabled != initial.enabled {
            if !latest.enabled {
                let base = outcome.updated ? outcome.slot : latest
                return flagged(base, enabled: false)
            }
            if outcome.updated && requestedEnabled {
                var merged = outcome.slot
                merged.enabled = true
                return merged
            }
            return latest
        }
        if !outcome.updated {
            return latest
        }
        if let latestAttempt = latest.lastAttemptAt,
           let outcomeAttempt = outcome.slot.lastAttemptAt,
           latestAttempt > outcomeAttempt {
            return latest
        }
        return outcome.slot
    }

    private func refreshSlot(
        kind: ProviderKind,
        enabled: Bool,
        prior: ProviderSnapshot,
        minAge: TimeInterval,
        current: Date
    ) async -> SlotOutcome {
        if Task.isCancelled {
            return SlotOutcome(slot: prior, updated: false)
        }
        if !enabled {
            let disabled = flagged(prior, enabled: false)
            return SlotOutcome(slot: disabled, updated: disabled != prior)
        }

        let raw: String?
        do {
            raw = try tokens.load(kind: kind)
        } catch {
            return SlotOutcome(slot: credentialsMissing(prior: prior, current: current), updated: true)
        }
        guard let raw else {
            return SlotOutcome(slot: credentialsMissing(prior: prior, current: current), updated: true)
        }
        do {
            switch kind {
            case .claude: _ = try TokenParsing.claude(raw)
            case .codex: _ = try TokenParsing.codex(raw)
            case .grok: _ = try TokenParsing.grok(raw, now: current)
            case .antigravity: _ = try TokenParsing.antigravity(raw)
            }
        } catch {
            return SlotOutcome(slot: credentialsMissing(prior: prior, current: current), updated: true)
        }

        // User-initiated `refreshNow` (minAge 0) also drops a leftover 429
        // gate so a newly pasted token is fetched immediately.
        if minAge > 0, let retryUntil = prior.retryAfterUntil, current < retryUntil {
            var slot = prior
            slot.enabled = true
            return SlotOutcome(slot: slot, updated: slot != prior)
        }
        if let last = prior.lastAttemptAt, current.timeIntervalSince(last) < minAge {
            var slot = prior
            slot.enabled = true
            return SlotOutcome(slot: slot, updated: slot != prior)
        }

        var workingRaw = raw
        if injectedProvider(for: kind) == nil {
            workingRaw = await refreshStoredTokenIfNeeded(kind: kind, raw: workingRaw, current: current)
        }
        if Task.isCancelled {
            return SlotOutcome(slot: prior, updated: false)
        }

        let provider: any UsageProviding
        if let injected = injectedProvider(for: kind) {
            provider = injected
        } else {
            do {
                provider = try makeFetcher(kind: kind, raw: workingRaw, current: current)
            } catch {
                return SlotOutcome(slot: credentialsMissing(prior: prior, current: current), updated: true)
            }
        }

        do {
            let usage = try await provider.fetchUsage()
            return SlotOutcome(
                slot: ProviderSnapshot(
                    enabled: true,
                    usage: usage,
                    lastError: nil,
                    lastAttemptAt: current,
                    retryAfterUntil: nil
                ),
                updated: true
            )
        } catch let error as UsageFetchError {
            if Task.isCancelled {
                return SlotOutcome(slot: prior, updated: false)
            }
            if error == .tokenExpired, injectedProvider(for: kind) == nil {
                do {
                    if let retried = try await retryAfterRefresh(kind: kind, failedRaw: workingRaw, current: current) {
                        return SlotOutcome(slot: retried, updated: true)
                    }
                } catch is CancellationError {
                    return SlotOutcome(slot: prior, updated: false)
                } catch let retryError as UsageFetchError {
                    if Task.isCancelled {
                        return SlotOutcome(slot: prior, updated: false)
                    }
                    return SlotOutcome(slot: failed(prior: prior, error: retryError, current: current), updated: true)
                } catch {
                    if Task.isCancelled {
                        return SlotOutcome(slot: prior, updated: false)
                    }
                    return SlotOutcome(
                        slot: failed(prior: prior, error: .network(String(describing: error)), current: current),
                        updated: true
                    )
                }
            }
            return SlotOutcome(slot: failed(prior: prior, error: error, current: current), updated: true)
        } catch is CancellationError {
            return SlotOutcome(slot: prior, updated: false)
        } catch {
            if Task.isCancelled {
                return SlotOutcome(slot: prior, updated: false)
            }
            return SlotOutcome(
                slot: failed(prior: prior, error: .network(String(describing: error)), current: current),
                updated: true
            )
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
                kind: kind,
                tokens: tokens,
                transport: transport,
                now: current,
                gate: refreshGate,
                lockDirectory: snapshotStore.directory,
                previousRaw: raw
            ) else { return raw }
            return updated
        } catch {
            return raw
        }
    }

    private func retryAfterRefresh(kind: ProviderKind, failedRaw: String, current: Date) async throws -> ProviderSnapshot? {
        guard let updated = try await TokenRefresh.refresh(
            kind: kind,
            tokens: tokens,
            transport: transport,
            now: current,
            gate: refreshGate,
            lockDirectory: snapshotStore.directory,
            previousRaw: failedRaw
        ) else { return nil }
        let provider = try makeFetcher(kind: kind, raw: updated, current: current)
        let usage = try await provider.fetchUsage()
        return ProviderSnapshot(
            enabled: true,
            usage: usage,
            lastError: nil,
            lastAttemptAt: current,
            retryAfterUntil: nil
        )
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
