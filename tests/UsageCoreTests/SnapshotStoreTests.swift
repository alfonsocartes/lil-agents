import Foundation
import Testing
@testable import UsageCore

@Suite struct SnapshotStoreTests {
    @Test func missingFileReturnsEmptyDisabledSnapshots() {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        let snapshot = store.load()
        #expect(snapshot == .empty)
        #expect(snapshot.claude.enabled == false)
        #expect(snapshot.grok.enabled == false)
        #expect(snapshot.codex.enabled == false)
        #expect(snapshot.antigravity.enabled == false)
        #expect(snapshot.claude.usage == nil)
        #expect(snapshot.claude.lastError == nil)
    }

    @Test func roundTripsUsageAndError() throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        let usage = ProviderUsage(
            session: UsageWindow(percent: 62.5, resetsAt: Date(timeIntervalSince1970: 1_700_003_600)),
            weekly: UsageWindow(percent: 41, resetsAt: nil),
            fetchedAt: fixedNow
        )
        let original = UsageSnapshot(
            claude: ProviderSnapshot(
                enabled: true,
                usage: usage,
                lastError: nil,
                lastAttemptAt: fixedNow,
                retryAfterUntil: nil
            ),
            grok: ProviderSnapshot(
                enabled: true,
                usage: nil,
                lastError: .rateLimited(retryAfter: 120),
                lastAttemptAt: fixedNow,
                retryAfterUntil: fixedNow.addingTimeInterval(120)
            ),
            codex: ProviderSnapshot(
                enabled: false,
                usage: nil,
                lastError: .network("boom"),
                lastAttemptAt: nil,
                retryAfterUntil: nil
            ),
            antigravity: ProviderSnapshot(
                enabled: true,
                usage: usage,
                lastError: nil,
                lastAttemptAt: fixedNow,
                retryAfterUntil: nil
            )
        )
        try store.save(original)
        let loaded = store.load()
        #expect(loaded == original)
        #expect(loaded.claude.usage?.session?.percent == 62.5)
        #expect(loaded.grok.lastError == .rateLimited(retryAfter: 120))
        #expect(loaded.codex.lastError == .network("boom"))
        #expect(loaded.antigravity.usage?.session?.percent == 62.5)
    }

    @Test func decodesLegacyThreeProviderJSONWithoutAntigravity() throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let legacyJSON = """
        {
          "claude": {
            "enabled": true,
            "lastAttemptAt": "2023-11-14T22:13:20Z",
            "usage": {
              "fetchedAt": "2023-11-14T22:13:20Z",
              "session": {"percent": 55}
            }
          },
          "codex": {"enabled": false},
          "grok": {"enabled": true}
        }
        """
        let url = dir.appendingPathComponent(SnapshotStore.filename)
        try Data(legacyJSON.utf8).write(to: url)

        let loaded = SnapshotStore(directory: dir).load()
        #expect(loaded.claude.enabled == true)
        #expect(loaded.claude.usage?.session?.percent == 55)
        #expect(loaded.grok.enabled == true)
        #expect(loaded.codex.enabled == false)
        #expect(loaded.antigravity == .empty)
    }

    @Test func tokensNeverAppearInFileBytes() throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let store = SnapshotStore(directory: dir)
        let usage = ProviderUsage(session: nil, weekly: UsageWindow(percent: 7, resetsAt: nil), fetchedAt: fixedNow)
        try store.save(UsageSnapshot(
            claude: ProviderSnapshot(enabled: true, usage: usage, lastError: .tokenExpired),
            grok: .empty,
            codex: .empty
        ))
        let data = try Data(contentsOf: dir.appendingPathComponent(SnapshotStore.filename))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("accessToken"))
        #expect(!text.contains("access_token"))
        #expect(!text.contains("refresh_token"))
        #expect(!text.contains("Bearer"))
        #expect(!text.contains("tok-"))
        #expect(!text.lowercased().contains("\"key\""))
    }
}

@Suite struct WidgetScheduleTests {
    private let interval: TimeInterval = 20 * 60

    @Test func freshSnapshotSchedulesAtLastAttemptPlusInterval() {
        let snapshot = UsageSnapshot(
            claude: ProviderSnapshot(
                enabled: true,
                lastAttemptAt: fixedNow.addingTimeInterval(-5 * 60)
            ),
            grok: .empty,
            codex: .empty
        )
        let next = WidgetSchedule.nextUpdate(snapshot: snapshot, now: fixedNow, interval: interval)
        #expect(next == fixedNow.addingTimeInterval(15 * 60))
    }

    @Test func staleSnapshotSchedulesFullIntervalFromNowInsteadOfSpinning() {
        let stale = UsageSnapshot(
            claude: ProviderSnapshot(
                enabled: true,
                lastAttemptAt: fixedNow.addingTimeInterval(-30 * 60)
            ),
            grok: .empty,
            codex: .empty
        )
        let next = WidgetSchedule.nextUpdate(snapshot: stale, now: fixedNow, interval: interval)
        #expect(next == fixedNow.addingTimeInterval(interval))

        let exactBoundary = UsageSnapshot(
            claude: ProviderSnapshot(
                enabled: true,
                lastAttemptAt: fixedNow.addingTimeInterval(-interval)
            ),
            grok: .empty,
            codex: .empty
        )
        let boundaryNext = WidgetSchedule.nextUpdate(snapshot: exactBoundary, now: fixedNow, interval: interval)
        #expect(boundaryNext == fixedNow.addingTimeInterval(interval))
    }

    @Test func retryAfterSnapshotSchedulesAtRetryDeadline() {
        let snapshot = UsageSnapshot(
            claude: ProviderSnapshot(
                enabled: true,
                lastAttemptAt: fixedNow.addingTimeInterval(-30 * 60)
            ),
            grok: ProviderSnapshot(
                enabled: true,
                lastAttemptAt: fixedNow.addingTimeInterval(-60),
                retryAfterUntil: fixedNow.addingTimeInterval(5 * 60)
            ),
            codex: .empty
        )
        let next = WidgetSchedule.nextUpdate(snapshot: snapshot, now: fixedNow, interval: interval)
        #expect(next == fixedNow.addingTimeInterval(5 * 60))
    }
}
