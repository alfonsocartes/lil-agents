import Foundation
import Synchronization
import Testing
@testable import UsageCore

@Suite struct UsageRefresherTests {
    private let usage = ProviderUsage(
        session: UsageWindow(percent: 40, resetsAt: nil),
        weekly: nil,
        fetchedAt: fixedNow
    )

    @Test func applyEnabledFlagsHidesDisabledWithoutFetching() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        try store.save(UsageSnapshot(
            claude: ProviderSnapshot(
                enabled: true, usage: usage, lastAttemptAt: fixedNow,
                retryAfterUntil: fixedNow.addingTimeInterval(30)
            ),
            grok: .empty,
            codex: ProviderSnapshot(enabled: true, usage: usage, lastAttemptAt: fixedNow)
        ))
        let provider = StubUsageProvider([.success(usage)])
        let refresher = UsageRefresher(
            snapshotStore: store,
            tokens: MemoryTokenStore([.codex: "tok"]),
            claudeProvider: provider,
            now: { fixedNow },
            refreshGate: TokenRefresh.Gate()
        )

        let snapshot = await refresher.applyEnabledFlags(
            UsageSettings(claudeEnabled: true, grokEnabled: false, codexEnabled: false)
        )
        #expect(snapshot.claude.enabled == true)
        #expect(snapshot.claude.lastAttemptAt == fixedNow)
        #expect(snapshot.codex.enabled == false)
        #expect(snapshot.codex.usage == usage)
        #expect(snapshot.codex.lastAttemptAt == nil)
        #expect(provider.callCount == 0)
        #expect(store.load().codex.enabled == false)
    }

    @Test func disabledSkipsFetchAndKeepsLastUsage() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        try store.save(UsageSnapshot(
            claude: ProviderSnapshot(enabled: true, usage: usage, lastError: nil, lastAttemptAt: fixedNow),
            grok: .empty,
            codex: .empty
        ))
        let provider = StubUsageProvider([.success(usage)])
        let tokens = MemoryTokenStore([.claude: "tok"])
        let refresher = UsageRefresher(
            snapshotStore: store,
            tokens: tokens,
            claudeProvider: provider,
            now: { fixedNow },
            refreshGate: TokenRefresh.Gate()
        )

        let snapshot = await refresher.refreshAll(settings: UsageSettings(claudeEnabled: false))
        #expect(snapshot.claude.enabled == false)
        #expect(snapshot.claude.usage == usage)
        #expect(snapshot.claude.lastAttemptAt == nil)
        #expect(snapshot.claude.retryAfterUntil == nil)
        #expect(provider.callCount == 0)
    }

    @Test func reEnableAfterDisableFetchesImmediately() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        try store.save(UsageSnapshot(
            claude: ProviderSnapshot(
                enabled: true,
                usage: usage,
                lastError: nil,
                lastAttemptAt: fixedNow,
                retryAfterUntil: fixedNow.addingTimeInterval(120)
            ),
            grok: .empty,
            codex: .empty
        ))
        let provider = StubUsageProvider([.success(usage)])
        let clock = TestClock(fixedNow)
        let refresher = UsageRefresher(
            snapshotStore: store,
            tokens: MemoryTokenStore([.claude: "tok"]),
            claudeProvider: provider,
            now: { clock.now },
            refreshGate: TokenRefresh.Gate()
        )

        _ = await refresher.refreshAll(settings: UsageSettings(claudeEnabled: false), minAge: 60)
        #expect(provider.callCount == 0)

        let snapshot = await refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(provider.callCount == 1)
        #expect(snapshot.claude.enabled == true)
        #expect(snapshot.claude.usage == usage)
        #expect(snapshot.claude.lastAttemptAt == fixedNow)
        #expect(snapshot.claude.retryAfterUntil == nil)
    }

    @Test func successWritesAvailable() async {
        let env = makeEnv(claude: StubUsageProvider([.success(usage)]))
        defer { cleanup(env.dir) }

        let snapshot = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(snapshot.claude.enabled == true)
        #expect(snapshot.claude.usage == usage)
        #expect(snapshot.claude.lastError == nil)
        #expect(snapshot.claude.lastAttemptAt == fixedNow)
        #expect(snapshot.claude.retryAfterUntil == nil)
        #expect(env.claude.callCount == 1)
        #expect(env.store.load() == snapshot)
    }

    @Test func failThenFailKeepsUnavailable() async {
        let env = makeEnv(claude: StubUsageProvider([
            .failure(.network("a")),
            .failure(.network("b")),
        ]))
        defer { cleanup(env.dir) }

        let first = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(first.claude.usage == nil)
        #expect(first.claude.lastError == .network("a"))
        #expect(env.claude.callCount == 1)

        env.clock.advance(61)
        let second = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(second.claude.usage == nil)
        #expect(second.claude.lastError == .network("b"))
        #expect(env.claude.callCount == 2)
    }

    @Test func successThenFailKeepsUsageAndLastError() async {
        let env = makeEnv(claude: StubUsageProvider([
            .success(usage),
            .failure(.network("boom")),
        ]))
        defer { cleanup(env.dir) }

        let first = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(first.claude.usage == usage)
        #expect(first.claude.lastError == nil)

        env.clock.advance(61)
        let second = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(second.claude.usage == usage)
        #expect(second.claude.lastError == .network("boom"))
        #expect(env.claude.callCount == 2)
    }

    @Test func minAgeThrottlesIncludingAfterFailures() async {
        let env = makeEnv(claude: StubUsageProvider([
            .failure(.network("down")),
            .success(usage),
        ]))
        defer { cleanup(env.dir) }

        _ = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(env.claude.callCount == 1)

        _ = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(env.claude.callCount == 1)

        env.clock.advance(61)
        let later = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(env.claude.callCount == 2)
        #expect(later.claude.usage == usage)
        #expect(later.claude.lastError == nil)
    }

    @Test func retryAfterGateBlocksEvenAfterMinAge() async {
        let env = makeEnv(claude: StubUsageProvider([
            .failure(.rateLimited(retryAfter: 120)),
            .success(usage),
        ]))
        defer { cleanup(env.dir) }

        let first = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(env.claude.callCount == 1)
        #expect(first.claude.lastError == .rateLimited(retryAfter: 120))
        #expect(first.claude.retryAfterUntil == fixedNow.addingTimeInterval(120))

        // Past the 60s minAge but still within the 120s Retry-After window.
        env.clock.advance(90)
        _ = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(env.claude.callCount == 1)

        env.clock.advance(60)   // total +150s
        let later = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(env.claude.callCount == 2)
        #expect(later.claude.usage == usage)
        #expect(later.claude.retryAfterUntil == nil)
    }

    @Test func tokenExpiredStillThrottlesUntilRefreshNow() async {
        let env = makeEnv(claude: StubUsageProvider([
            .failure(.tokenExpired),
            .success(usage),
        ]))
        defer { cleanup(env.dir) }

        let first = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(first.claude.lastError == .tokenExpired)
        #expect(env.claude.callCount == 1)

        _ = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(env.claude.callCount == 1)

        let forced = await env.refresher.refreshNow(settings: UsageSettings(claudeEnabled: true))
        #expect(env.claude.callCount == 2)
        #expect(forced.claude.usage == usage)
        #expect(forced.claude.lastError == nil)
    }

    @Test func refreshNowBypassesRetryAfterSoANewTokenCanFetch() async {
        let env = makeEnv(claude: StubUsageProvider([
            .failure(.rateLimited(retryAfter: 120)),
            .success(usage),
        ]))
        defer { cleanup(env.dir) }

        _ = await env.refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(env.claude.callCount == 1)

        let forced = await env.refresher.refreshNow(settings: UsageSettings(claudeEnabled: true))
        #expect(env.claude.callCount == 2)
        #expect(forced.claude.usage == usage)
        #expect(forced.claude.retryAfterUntil == nil)
    }

    @Test func defaultMinAgeIsTwentyMinutes() {
        #expect(UsageRefresher.defaultMinAge == 20 * 60)
    }

    @Test func credentialsMissingDoesNotNetwork() async {
        let dir = makeTempDir()
        defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        let provider = StubUsageProvider([.success(usage)])
        let refresher = UsageRefresher(
            snapshotStore: store,
            tokens: MemoryTokenStore(),
            claudeProvider: provider,
            now: { fixedNow },
            refreshGate: TokenRefresh.Gate()
        )

        let snapshot = await refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(snapshot.claude.enabled == true)
        #expect(snapshot.claude.usage == nil)
        #expect(snapshot.claude.lastError == .credentialsMissing)
        #expect(provider.callCount == 0)
    }

    @Test func productionPathParsesTokenAndFetches() async {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokens = MemoryTokenStore([
            .claude: #"{"claudeAiOauth": {"accessToken": "tok-123", "expiresAt": 9999999999999}}"#
        ])
        let transport = TransportSpy([.success(status: 200, body: Data(#"{"five_hour": {"utilization": 62.5}}"#.utf8))])
        let refresher = UsageRefresher(
            snapshotStore: SnapshotStore(directory: dir),
            tokens: tokens,
            now: { fixedNow },
            transport: transport.handle,
            refreshGate: TokenRefresh.Gate()
        )

        let snapshot = await refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(transport.callCount == 1)
        #expect(transport.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer tok-123")
        #expect(transport.requests.first?.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
        #expect(snapshot.claude.usage?.session?.percent == 62.5)
        #expect(snapshot.claude.lastError == nil)
    }

    @Test func productionPathHonorsClaudeLocalExpiryWithoutNetwork() async {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let expiredMs = Int64(fixedNow.timeIntervalSince1970 * 1000) - 1000
        let tokens = MemoryTokenStore([
            .claude: #"{"claudeAiOauth": {"accessToken": "tok-123", "expiresAt": \#(expiredMs)}}"#
        ])
        let transport = TransportSpy([.success(status: 200, body: Data("{}".utf8))])
        let refresher = UsageRefresher(
            snapshotStore: SnapshotStore(directory: dir),
            tokens: tokens,
            now: { fixedNow },
            transport: transport.handle,
            refreshGate: TokenRefresh.Gate()
        )

        let snapshot = await refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(transport.callCount == 0)
        #expect(snapshot.claude.lastError == .tokenExpired)
        #expect(snapshot.claude.usage == nil)
    }

    @Test func productionPathParsesAntigravityTokenAndFetches() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokens = MemoryTokenStore([
            .antigravity: #"{"auth_method":"consumer","token":{"access_token":"ya29.ag","expiry":"2099-01-01T00:00:00Z"}}"#
        ])
        let body = """
        {
          "groups": [
            {
              "displayName": "Gemini Models",
              "buckets": [
                {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.91},
                {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.36}
              ]
            }
          ]
        }
        """
        let transport = TransportSpy([.success(status: 200, body: Data(body.utf8))])
        let refresher = UsageRefresher(
            snapshotStore: SnapshotStore(directory: dir),
            tokens: tokens,
            now: { fixedNow },
            transport: transport.handle,
            refreshGate: TokenRefresh.Gate()
        )

        let snapshot = await refresher.refreshAll(settings: UsageSettings(antigravityEnabled: true), minAge: 60)
        #expect(transport.callCount == 1)
        #expect(transport.requests.first?.httpMethod == "POST")
        #expect(transport.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.ag")
        #expect(transport.requests.first?.value(forHTTPHeaderField: "User-Agent") == "antigravity/cli/1.6.0")
        let sessionPercent = try #require(snapshot.antigravity.usage?.session?.percent)
        let weeklyPercent = try #require(snapshot.antigravity.usage?.weekly?.percent)
        #expect(abs(sessionPercent - 9.0) < 0.001)
        #expect(abs(weeklyPercent - 64.0) < 0.001)
        #expect(snapshot.antigravity.lastError == nil)
    }

    @Test func productionPathHonorsAntigravityLocalExpiryWithoutNetwork() async {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokens = MemoryTokenStore([
            .antigravity: #"{"token":{"access_token":"ya29.old","expiry":"2020-01-01T00:00:00Z"}}"#
        ])
        let transport = TransportSpy([.success(status: 200, body: Data("{}".utf8))])
        let refresher = UsageRefresher(
            snapshotStore: SnapshotStore(directory: dir),
            tokens: tokens,
            now: { fixedNow },
            transport: transport.handle,
            refreshGate: TokenRefresh.Gate()
        )

        let snapshot = await refresher.refreshAll(settings: UsageSettings(antigravityEnabled: true), minAge: 60)
        #expect(transport.callCount == 0)
        #expect(snapshot.antigravity.lastError == .tokenExpired)
        #expect(snapshot.antigravity.usage == nil)
    }

    @Test func postRefreshRateLimitPreservesRetryAfterInsteadOfTokenExpired() async {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let futureMs = Int64(fixedNow.addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        let tokens = MemoryTokenStore([
            .claude: #"{"claudeAiOauth":{"accessToken":"tok-old","refreshToken":"ref-1","expiresAt":\#(futureMs)}}"#,
        ])
        let transport = TransportSpy([
            .success(status: 401, body: Data()),
            .success(status: 200, body: Data(#"{"access_token":"tok-new","refresh_token":"ref-2","expires_in":3600}"#.utf8)),
            .success(status: 429, headers: ["Retry-After": "90"], body: Data()),
        ])
        let refresher = UsageRefresher(
            snapshotStore: SnapshotStore(directory: dir),
            tokens: tokens,
            now: { fixedNow },
            transport: transport.handle,
            refreshGate: TokenRefresh.Gate()
        )

        let snapshot = await refresher.refreshAll(settings: UsageSettings(claudeEnabled: true), minAge: 60)
        #expect(transport.callCount == 3)
        #expect(snapshot.claude.lastError == .rateLimited(retryAfter: 90))
        #expect(snapshot.claude.retryAfterUntil == fixedNow.addingTimeInterval(90))
    }

    @Test func mergeOnSavePreservesConcurrentDisableToggle() async throws {
        struct DelayedProvider: UsageProviding {
            let usage: ProviderUsage
            func fetchUsage() async throws -> ProviderUsage {
                try await Task.sleep(for: .milliseconds(80))
                return usage
            }
        }

        let dir = makeTempDir(); defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        try store.save(UsageSnapshot(
            claude: ProviderSnapshot(enabled: true),
            grok: .empty,
            codex: .empty
        ))
        let refresher = UsageRefresher(
            snapshotStore: store,
            tokens: MemoryTokenStore([.claude: "tok"]),
            claudeProvider: DelayedProvider(usage: usage),
            now: { fixedNow },
            refreshGate: TokenRefresh.Gate()
        )

        let refreshTask = Task {
            await refresher.refreshNow(settings: UsageSettings(claudeEnabled: true))
        }
        try await Task.sleep(for: .milliseconds(20))
        _ = await refresher.applyEnabledFlags(UsageSettings(claudeEnabled: false))
        let result = await refreshTask.value

        #expect(result.claude.enabled == false)
        #expect(store.load().claude.enabled == false)
    }

    @Test func authoritativeCurrentSettingsPreventsTwoHopDisableRevert() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        try store.save(UsageSnapshot(
            claude: ProviderSnapshot(enabled: false),
            grok: .empty,
            codex: .empty
        ))
        let liveSettings = Mutex(UsageSettings(claudeEnabled: false))
        let provider = StubUsageProvider([.success(usage)])
        let refresher = UsageRefresher(
            snapshotStore: store,
            tokens: MemoryTokenStore([.claude: "tok"]),
            claudeProvider: provider,
            now: { fixedNow },
            refreshGate: TokenRefresh.Gate(),
            currentSettings: { liveSettings.withLock { $0 } }
        )

        // Simulates a stale `refreshNow(settings: claudeEnabled: true)` that
        // was launched before `applyEnabledFlags(claudeEnabled: false)` ran.
        let result = await refresher.refreshNow(settings: UsageSettings(claudeEnabled: true))
        #expect(result.claude.enabled == false)
        #expect(store.load().claude.enabled == false)
        #expect(provider.callCount == 0)
    }

    @Test func cancelledRefreshPreservesPriorSlotWithoutWritingNetworkError() async throws {
        struct CancellingProvider: UsageProviding {
            func fetchUsage() async throws -> ProviderUsage {
                try await Task.sleep(for: .seconds(5))
                throw URLError(.cancelled)
            }
        }

        let dir = makeTempDir(); defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        let prior = ProviderSnapshot(
            enabled: true,
            usage: usage,
            lastError: nil,
            lastAttemptAt: fixedNow.addingTimeInterval(-3600)
        )
        try store.save(UsageSnapshot(claude: prior, grok: .empty, codex: .empty))
        let refresher = UsageRefresher(
            snapshotStore: store,
            tokens: MemoryTokenStore([.claude: "tok"]),
            claudeProvider: CancellingProvider(),
            now: { fixedNow },
            refreshGate: TokenRefresh.Gate()
        )

        let task = Task {
            await refresher.refreshNow(settings: UsageSettings(claudeEnabled: true))
        }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        _ = await task.value

        let saved = store.load()
        #expect(saved.claude == prior)
    }

    @Test func concurrentRefreshersSharingDirectorySerializeAndAvoidDuplicateFetch() async {
        final class DelayedCountingProvider: UsageProviding, Sendable {
            private let usage: ProviderUsage
            private let count = Mutex(0)
            var callCount: Int { count.withLock { $0 } }

            init(usage: ProviderUsage) { self.usage = usage }

            func fetchUsage() async throws -> ProviderUsage {
                count.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(80))
                return usage
            }
        }

        let dir = makeTempDir(); defer { cleanup(dir) }
        let provider = DelayedCountingProvider(usage: usage)
        let tokens = MemoryTokenStore([.claude: "tok"])
        let refresher1 = UsageRefresher(
            snapshotStore: SnapshotStore(directory: dir),
            tokens: tokens,
            claudeProvider: provider,
            now: { fixedNow },
            refreshGate: TokenRefresh.Gate()
        )
        let refresher2 = UsageRefresher(
            snapshotStore: SnapshotStore(directory: dir),
            tokens: tokens,
            claudeProvider: provider,
            now: { fixedNow },
            refreshGate: TokenRefresh.Gate()
        )

        let settings = UsageSettings(claudeEnabled: true)
        async let first = refresher1.refreshAll(settings: settings, minAge: 60)
        async let second = refresher2.refreshAll(settings: settings, minAge: 60)
        let (snap1, snap2) = await (first, second)

        #expect(provider.callCount == 1)
        #expect(snap1.claude.usage == usage)
        #expect(snap2.claude.usage == usage)
        #expect(snap1.claude.lastAttemptAt == fixedNow)
        #expect(snap2.claude.lastAttemptAt == fixedNow)
    }

    private struct Env {
        var dir: URL
        var store: SnapshotStore
        var clock: TestClock
        var claude: StubUsageProvider
        var refresher: UsageRefresher
    }

    private func makeEnv(claude: StubUsageProvider) -> Env {
        let dir = makeTempDir()
        let store = SnapshotStore(directory: dir)
        let clock = TestClock(fixedNow)
        let tokens = MemoryTokenStore([.claude: "tok"])
        let refresher = UsageRefresher(
            snapshotStore: store,
            tokens: tokens,
            claudeProvider: claude,
            now: { clock.now },
            refreshGate: TokenRefresh.Gate()
        )
        return Env(dir: dir, store: store, clock: clock, claude: claude, refresher: refresher)
    }
}
