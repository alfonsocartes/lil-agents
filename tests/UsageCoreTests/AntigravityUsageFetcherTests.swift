import Foundation
import Testing
@testable import UsageCore

private struct DummyError: Error {}

private let futureExpiry = fixedNow.addingTimeInterval(3600)

private func validCredentials(expiresAt: Date? = futureExpiry) -> AntigravityCredentials {
    AntigravityCredentials(accessToken: "ya29.test-token", expiresAt: expiresAt)
}

private func makeFetcher(
    credentials: @escaping @Sendable () throws -> AntigravityCredentials = { validCredentials() },
    transport: TransportSpy,
    now: Date = fixedNow
) -> AntigravityUsageFetcher {
    AntigravityUsageFetcher(credentials: credentials, transport: transport.handle, now: { now })
}

// MARK: - Response decoding

@Suite struct AntigravityUsageDecodingTests {
    private func fetch(body: String) async throws -> ProviderUsage {
        let transport = TransportSpy([.success(status: 200, body: Data(body.utf8))])
        return try await makeFetcher(transport: transport).fetchUsage()
    }

    @Test func decodesGeminiBucketsAndIgnoresThirdPartyModels() async throws {
        let usage = try await fetch(body: """
        {
          "groups": [
            {
              "displayName": "Claude and GPT models",
              "buckets": [
                {"bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.1, "resetTime": "2026-12-23T00:00:00Z"},
                {"bucketId": "3p-5h", "window": "5h", "remainingFraction": 0.2, "resetTime": "2026-12-18T05:00:00Z"}
              ]
            },
            {
              "displayName": "Gemini Models",
              "buckets": [
                {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.36, "resetTime": "2026-12-22T15:13:48Z"},
                {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.91, "resetTime": "2026-12-18T04:04:48Z"}
              ]
            }
          ]
        }
        """)
        let sessionPercent = try #require(usage.session?.percent)
        let weeklyPercent = try #require(usage.weekly?.percent)
        #expect(abs(sessionPercent - 9.0) < 0.001)
        #expect(abs(weeklyPercent - 64.0) < 0.001)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        #expect(usage.session?.resetsAt == formatter.date(from: "2026-12-18T04:04:48Z"))
        #expect(usage.weekly?.resetsAt == formatter.date(from: "2026-12-22T15:13:48Z"))
    }

    @Test func clampsOutOfRangeRemainingFraction() async throws {
        let usage = try await fetch(body: """
        {
          "groups": [
            {
              "displayName": "Gemini Models",
              "buckets": [
                {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 1.25},
                {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": -0.5}
              ]
            }
          ]
        }
        """)
        #expect(usage.session?.percent == 0)
        #expect(usage.weekly?.percent == 100)
    }

    @Test func fallsBackToGeminiGroupWindowWhenBucketIdDiffers() async throws {
        let usage = try await fetch(body: """
        {
          "groups": [
            {
              "displayName": "Claude and GPT models",
              "buckets": [
                {"bucketId": "3p-5h", "window": "5h", "remainingFraction": 0.1},
                {"bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.2}
              ]
            },
            {
              "displayName": "Google GEMINI Pro",
              "buckets": [
                {"bucketId": "other-5h", "window": "5h", "remainingFraction": 0.75},
                {"bucketId": "other-weekly", "window": "weekly", "remainingFraction": 0.5}
              ]
            }
          ]
        }
        """)
        #expect(usage.session?.percent == 25)
        #expect(usage.weekly?.percent == 50)
    }

    @Test func neverFallsBackToThirdPartyBucketsWhenGeminiAbsent() async throws {
        let usage = try await fetch(body: """
        {
          "groups": [
            {
              "displayName": "Claude and GPT models",
              "buckets": [
                {"bucketId": "3p-5h", "window": "5h", "remainingFraction": 0.1},
                {"bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.2}
              ]
            }
          ]
        }
        """)
        #expect(usage.session == nil)
        #expect(usage.weekly == nil)
    }

    @Test func emptyObjectDecodesToNilWindows() async throws {
        let usage = try await fetch(body: "{}")
        #expect(usage.session == nil)
        #expect(usage.weekly == nil)
    }
}

// MARK: - Fetch policy / error mapping

@Suite struct AntigravityUsageFetcherTests {
    @Test func requestUsesExpectedEndpointMethodHeadersAndBody() async throws {
        let transport = TransportSpy([.success(status: 200, body: Data("{}".utf8))])
        _ = try await makeFetcher(transport: transport).fetchUsage()
        let request = transport.requests.first
        #expect(request?.url?.absoluteString == "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")
        #expect(request?.httpMethod == "POST")
        #expect(request?.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test-token")
        #expect(request?.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request?.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request?.value(forHTTPHeaderField: "User-Agent") == "antigravity/cli/1.6.0")
        #expect(request?.httpBody == Data("{}".utf8))
    }

    @Test func credentialsClosureThrowingNonUsageErrorMapsToCredentialsMissingWithoutNetwork() async throws {
        let transport = TransportSpy([.success(status: 200, body: Data("{}".utf8))])
        let fetcher = makeFetcher(credentials: { throw DummyError() }, transport: transport)
        await expectError(fetcher, .credentialsMissing)
        #expect(transport.callCount == 0)
    }

    @Test func localExpiryShortCircuitsWithoutCallingTransport() async throws {
        let expired = fixedNow.addingTimeInterval(-1)
        let transport = TransportSpy([.success(status: 200, body: Data("{}".utf8))])
        let fetcher = makeFetcher(credentials: { validCredentials(expiresAt: expired) }, transport: transport)
        await expectError(fetcher, .tokenExpired)
        #expect(transport.callCount == 0)
    }

    @Test(arguments: [401, 403]) func authErrorStatusesMapToTokenExpired(status: Int) async throws {
        let transport = TransportSpy([.success(status: status, body: Data())])
        let fetcher = makeFetcher(transport: transport)
        await expectError(fetcher, .tokenExpired)
    }

    @Test func rateLimitedParsesRetryAfter() async throws {
        let transport = TransportSpy([.success(status: 429, headers: ["Retry-After": "45"], body: Data())])
        let fetcher = makeFetcher(transport: transport)
        await expectError(fetcher, .rateLimited(retryAfter: 45))
    }

    @Test func serverErrorMapsToBadResponse() async throws {
        let transport = TransportSpy([.success(status: 500, body: Data())])
        let fetcher = makeFetcher(transport: transport)
        do {
            _ = try await fetcher.fetchUsage()
            Issue.record("expected .badResponse")
        } catch let error as UsageFetchError {
            guard case .badResponse = error else {
                Issue.record("expected .badResponse, got \(error)")
                return
            }
        }
    }

    @Test func transportErrorMapsToNetwork() async throws {
        let transport = TransportSpy([.failure(URLError(.notConnectedToInternet))])
        let fetcher = makeFetcher(transport: transport)
        do {
            _ = try await fetcher.fetchUsage()
            Issue.record("expected .network")
        } catch let error as UsageFetchError {
            guard case .network = error else {
                Issue.record("expected .network, got \(error)")
                return
            }
        }
    }

    private func expectError(_ fetcher: AntigravityUsageFetcher, _ expected: UsageFetchError) async {
        do {
            _ = try await fetcher.fetchUsage()
            Issue.record("expected \(expected)")
        } catch let error as UsageFetchError {
            #expect(error == expected)
        } catch {
            Issue.record("expected UsageFetchError, got \(error)")
        }
    }
}
