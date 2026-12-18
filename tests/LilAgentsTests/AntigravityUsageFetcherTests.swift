import Foundation
import Testing
@testable import LilAgents

// MARK: - Shared fixtures

private func writeAntigravityToken(_ contents: String, in dir: URL) -> URL {
    let tokenURL = dir
        .appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        .appendingPathComponent("antigravity-oauth-token")
    try! FileManager.default.createDirectory(
        at: tokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(contents.utf8).write(to: tokenURL)
    return tokenURL
}

private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

private let validTokenJSON = """
{"token": {"access_token": "tok-agy", "refresh_token": "ref-agy", "expiry": "2099-01-01T00:00:00Z"}}
"""

private let expiredTokenJSON = """
{"token": {"access_token": "tok-old", "refresh_token": "ref-agy", "expiry": "2020-01-01T00:00:00Z"}}
"""

private let nanoUnexpiredTokenJSON = """
{"token": {"access_token": "tok-nano", "refresh_token": "ref-agy", "expiry": "2099-01-01T00:00:00.123456789Z"}}
"""

private let nanoExpiredTokenJSON = """
{"token": {"access_token": "tok-nano-old", "refresh_token": "ref-agy", "expiry": "2020-01-01T00:00:00.987654321Z"}}
"""

private let happyQuotaBody = """
{
  "groups": [
    {
      "displayName": "Claude Models",
      "buckets": [
        {"bucketId": "claude-5h", "window": "5h", "remainingFraction": 0.1, "resetTime": "2026-08-22T05:00:00Z"},
        {"bucketId": "claude-weekly", "window": "weekly", "remainingFraction": 0.2, "resetTime": "2026-08-29T00:00:00Z"}
      ]
    },
    {
      "displayName": "Gemini Models",
      "buckets": [
        {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.75, "resetTime": "2026-08-22T05:00:00Z"},
        {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.4, "resetTime": "2026-08-29T00:00:00Z"}
      ]
    }
  ]
}
"""

private let cliUsageJSON = """
{
  "command": {
    "data": {
      "groups": [
        {
          "name": "Claude",
          "buckets": [
            {"id": "claude-5h", "window": "5h", "remaining_fraction": 0.05, "reset_time": "2026-08-22T05:00:00Z"}
          ]
        },
        {
          "name": "Gemini Models",
          "buckets": [
            {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.65, "reset_time": "2026-08-22T05:00:00Z"},
            {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.2, "reset_time": "2026-08-29T00:00:00Z"}
          ]
        }
      ]
    }
  }
}
"""

private func isoDate(_ string: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: string)
}

// MARK: - Decoding & happy path

@Suite struct AntigravityUsageDecodingTests {
    @Test func happyPathSendsExpectedRequestAndDecodesGeminiBucketsOnly() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(validTokenJSON, in: dir)
        let spy = TransportSpy([.success(status: 200, body: Data(happyQuotaBody.utf8))])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        let usage = try await fetcher.fetchUsage()
        #expect(abs((usage.session?.percent ?? -1) - 25.0) < 0.0001)
        #expect(abs((usage.weekly?.percent ?? -1) - 60.0) < 0.0001)
        #expect(usage.session?.resetsAt == isoDate("2026-08-22T05:00:00Z"))
        #expect(usage.weekly?.resetsAt == isoDate("2026-08-29T00:00:00Z"))
        #expect(usage.fetchedAt == fixedNow)

        #expect(spy.callCount == 1)
        let req = try #require(spy.requests.first)
        #expect(req.httpMethod == "POST")
        #expect(req.url?.absoluteString == "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok-agy")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(req.value(forHTTPHeaderField: "User-Agent") == "antigravity/cli/1.6.0")
        #expect(req.httpBody == Data("{}".utf8))
    }

    @Test func fallsBackToGeminiGroupDisplayNameAndWindowWhenBucketIDsDiffer() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(validTokenJSON, in: dir)
        let body = """
        {
          "groups": [
            {
              "displayName": "Other Models",
              "buckets": [
                {"bucketId": "other-5h", "window": "5h", "remainingFraction": 0.1},
                {"bucketId": "other-weekly", "window": "weekly", "remainingFraction": 0.1}
              ]
            },
            {
              "displayName": "Google GEMINI Pro",
              "buckets": [
                {"bucketId": "custom-short", "window": "5h", "remainingFraction": 0.8},
                {"bucketId": "custom-long", "window": "weekly", "remainingFraction": 0.5}
              ]
            }
          ]
        }
        """
        let spy = TransportSpy([.success(status: 200, body: Data(body.utf8))])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        let usage = try await fetcher.fetchUsage()
        #expect(abs((usage.session?.percent ?? -1) - 20.0) < 0.0001)
        #expect(abs((usage.weekly?.percent ?? -1) - 50.0) < 0.0001)
    }

    @Test func remainingFractionInversionClampsToZeroThroughHundred() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(validTokenJSON, in: dir)
        let body = """
        {
          "groups": [
            {
              "displayName": "Gemini Models",
              "buckets": [
                {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 1.25},
                {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": -0.2}
              ]
            }
          ]
        }
        """
        let spy = TransportSpy([.success(status: 200, body: Data(body.utf8))])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        let usage = try await fetcher.fetchUsage()
        #expect(usage.session?.percent == 0)
        #expect(usage.weekly?.percent == 100)
    }

    @Test func rfc3339NanoExpiryParsesBothUnexpiredAndExpired() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }

        let unexpiredURL = writeAntigravityToken(nanoUnexpiredTokenJSON, in: dir)
        let unexpiredSpy = TransportSpy([.success(status: 200, body: Data(happyQuotaBody.utf8))])
        let unexpiredFetcher = AntigravityUsageFetcher(
            credentialsFileURL: { unexpiredURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: unexpiredSpy.handle,
            now: { fixedNow }
        )
        _ = try await unexpiredFetcher.fetchUsage()
        #expect(unexpiredSpy.callCount == 1)

        let expiredURL = writeAntigravityToken(nanoExpiredTokenJSON, in: dir)
        let expiredSpy = TransportSpy([.success(status: 200, body: Data(happyQuotaBody.utf8))])
        let expiredFetcher = AntigravityUsageFetcher(
            credentialsFileURL: { expiredURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: expiredSpy.handle,
            now: { fixedNow }
        )
        do {
            _ = try await expiredFetcher.fetchUsage()
            Issue.record("expected .tokenExpired")
        } catch let error as UsageFetchError {
            #expect(error == .tokenExpired)
        }
        #expect(expiredSpy.callCount == 0)
    }
}

// MARK: - Expiry recovery & error mapping

@Suite struct AntigravityUsageFetcherTests {
    @Test func localExpiryRefreshesViaOAuthAndRetriesQuotaOnce() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(expiredTokenJSON, in: dir)
        let spy = TransportSpy([
            .success(status: 200, body: Data(#"{"access_token":"tok-refreshed","expires_in":3600}"#.utf8)),
            .success(status: 200, body: Data(happyQuotaBody.utf8)),
        ])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { "test-secret" },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        let usage = try await fetcher.fetchUsage()
        #expect(abs((usage.session?.percent ?? -1) - 25.0) < 0.0001)
        #expect(abs((usage.weekly?.percent ?? -1) - 60.0) < 0.0001)
        #expect(spy.callCount == 2)

        let refreshReq = spy.requests[0]
        #expect(refreshReq.url?.absoluteString == "https://oauth2.googleapis.com/token")
        #expect(refreshReq.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let refreshBody = String(data: refreshReq.httpBody ?? Data(), encoding: .utf8) ?? ""
        #expect(refreshBody.contains("grant_type=refresh_token"))
        #expect(refreshBody.contains("refresh_token=ref-agy"))
        #expect(refreshBody.contains("client_secret=test-secret"))

        let quotaReq = spy.requests[1]
        #expect(quotaReq.url?.absoluteString == "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")
        #expect(quotaReq.value(forHTTPHeaderField: "Authorization") == "Bearer tok-refreshed")
    }

    @Test func localExpiryFallsBackToCLIUsageJSONWithoutNetworkCall() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(expiredTokenJSON, in: dir)
        let spy = TransportSpy([.success(status: 200, body: Data("{}".utf8))])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { nil },
            cliUsageFallback: { Data(cliUsageJSON.utf8) },
            transport: spy.handle,
            now: { fixedNow }
        )

        let usage = try await fetcher.fetchUsage()
        #expect(spy.callCount == 0)
        #expect(abs((usage.session?.percent ?? -1) - 35.0) < 0.0001)
        #expect(abs((usage.weekly?.percent ?? -1) - 80.0) < 0.0001)
        #expect(usage.session?.resetsAt == isoDate("2026-08-22T05:00:00Z"))
        #expect(usage.weekly?.resetsAt == isoDate("2026-08-29T00:00:00Z"))
    }

    @Test func unauthorizedFallsBackToCLIUsageJSON() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(validTokenJSON, in: dir)
        let spy = TransportSpy([.success(status: 401, body: Data())])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { nil },
            cliUsageFallback: { Data(cliUsageJSON.utf8) },
            transport: spy.handle,
            now: { fixedNow }
        )

        let usage = try await fetcher.fetchUsage()
        #expect(spy.callCount == 1)
        #expect(abs((usage.session?.percent ?? -1) - 35.0) < 0.0001)
        #expect(abs((usage.weekly?.percent ?? -1) - 80.0) < 0.0001)
    }

    @Test(arguments: [401, 403]) func authErrorWithoutRecoveryMapsToTokenExpired(status: Int) async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(validTokenJSON, in: dir)
        let spy = TransportSpy([.success(status: status, body: Data())])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        do {
            _ = try await fetcher.fetchUsage()
            Issue.record("expected .tokenExpired")
        } catch let error as UsageFetchError {
            #expect(error == .tokenExpired)
        }
    }

    @Test func rateLimitParsesRetryAfterHeader() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(validTokenJSON, in: dir)
        let spy = TransportSpy([
            .success(status: 429, headers: ["Retry-After": "90"], body: Data()),
        ])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        do {
            _ = try await fetcher.fetchUsage()
            Issue.record("expected .rateLimited")
        } catch let error as UsageFetchError {
            #expect(error == .rateLimited(retryAfter: 90))
        }
    }

    @Test func serverErrorMapsToBadResponse() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(validTokenJSON, in: dir)
        let spy = TransportSpy([.success(status: 500, body: Data())])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        do {
            _ = try await fetcher.fetchUsage()
            Issue.record("expected .badResponse")
        } catch let error as UsageFetchError {
            #expect(error == .badResponse("HTTP 500"))
        }
    }

    @Test func missingOrEmptyCredentialsMapToCredentialsMissing() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let missingURL = dir.appendingPathComponent("nonexistent-token")
        let spy = TransportSpy([.success(status: 200, body: Data("{}".utf8))])
        let missingFetcher = AntigravityUsageFetcher(
            credentialsFileURL: { missingURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )
        do {
            _ = try await missingFetcher.fetchUsage()
            Issue.record("expected .credentialsMissing")
        } catch let error as UsageFetchError {
            #expect(error == .credentialsMissing)
        }
        #expect(spy.callCount == 0)

        let emptyTokenURL = writeAntigravityToken(#"{"token": {"access_token": ""}}"#, in: dir)
        let emptyFetcher = AntigravityUsageFetcher(
            credentialsFileURL: { emptyTokenURL },
            clientSecret: { nil },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )
        do {
            _ = try await emptyFetcher.fetchUsage()
            Issue.record("expected .credentialsMissing")
        } catch let error as UsageFetchError {
            #expect(error == .credentialsMissing)
        }
        #expect(spy.callCount == 0)
    }

    @Test func postRefreshRateLimitPropagatesRetryAfterInsteadOfTokenExpired() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(expiredTokenJSON, in: dir)
        let spy = TransportSpy([
            .success(status: 200, body: Data(#"{"access_token":"tok-refreshed","expires_in":3600}"#.utf8)),
            .success(status: 429, headers: ["Retry-After": "120"], body: Data()),
        ])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { "test-secret" },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        do {
            _ = try await fetcher.fetchUsage()
            Issue.record("expected .rateLimited")
        } catch let error as UsageFetchError {
            #expect(error == .rateLimited(retryAfter: 120))
        }
        #expect(spy.callCount == 2)
    }

    @Test func refreshedTokenIsReusedFromInMemoryCacheWithoutSecondOAuthPost() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(expiredTokenJSON, in: dir)
        let spy = TransportSpy([
            .success(status: 200, body: Data(#"{"access_token":"tok-cached","expires_in":3600}"#.utf8)),
            .success(status: 200, body: Data(happyQuotaBody.utf8)),
            .success(status: 200, body: Data(happyQuotaBody.utf8)),
        ])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { "test-secret" },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        _ = try await fetcher.fetchUsage()
        _ = try await fetcher.fetchUsage()

        #expect(spy.callCount == 3)
        #expect(spy.requests[0].url?.absoluteString == "https://oauth2.googleapis.com/token")
        #expect(spy.requests[1].url?.absoluteString == "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")
        #expect(spy.requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer tok-cached")
        #expect(spy.requests[2].url?.absoluteString == "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")
        #expect(spy.requests[2].value(forHTTPHeaderField: "Authorization") == "Bearer tok-cached")
        // On-disk credentials file must remain untouched.
        #expect(try String(contentsOf: tokenURL, encoding: .utf8) == expiredTokenJSON)
    }

    @Test func accountSwitchOnDiskInvalidatesInMemoryCachedToken() async throws {
        let dir = makeTempDir(); defer { cleanup(dir) }
        let tokenURL = writeAntigravityToken(expiredTokenJSON, in: dir)
        let spy = TransportSpy([
            .success(status: 200, body: Data(#"{"access_token":"tok-account-a-cached","expires_in":3600}"#.utf8)),
            .success(status: 200, body: Data(happyQuotaBody.utf8)),
            .success(status: 200, body: Data(happyQuotaBody.utf8)),
        ])
        let fetcher = AntigravityUsageFetcher(
            credentialsFileURL: { tokenURL },
            clientSecret: { "test-secret" },
            cliUsageFallback: { nil },
            transport: spy.handle,
            now: { fixedNow }
        )

        // First fetch refreshes Account A and populates the in-memory cache.
        _ = try await fetcher.fetchUsage()
        #expect(spy.callCount == 2)
        #expect(spy.requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer tok-account-a-cached")

        // User logs `agy` into Account B on disk; the cached Account A token must not be reused.
        let accountBJSON = """
        {"token": {"access_token": "tok-account-b", "refresh_token": "ref-account-b", "expiry": "2099-01-01T00:00:00Z"}}
        """
        try Data(accountBJSON.utf8).write(to: tokenURL)

        _ = try await fetcher.fetchUsage()
        #expect(spy.callCount == 3)
        #expect(spy.requests[2].url?.absoluteString == "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")
        #expect(spy.requests[2].value(forHTTPHeaderField: "Authorization") == "Bearer tok-account-b")
    }
}
