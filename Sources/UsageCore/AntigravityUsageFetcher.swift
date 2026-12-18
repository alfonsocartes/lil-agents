import Foundation

public struct AntigravityCredentials: Equatable, Sendable {
    public var accessToken: String
    public var expiresAt: Date?

    public init(accessToken: String, expiresAt: Date? = nil) {
        self.accessToken = accessToken
        self.expiresAt = expiresAt
    }
}

public struct AntigravityUsageFetcher: UsageProviding, Sendable {
    private static let usageURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!

    private let credentials: @Sendable () throws -> AntigravityCredentials
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let now: @Sendable () -> Date

    public init(
        credentials: @escaping @Sendable () throws -> AntigravityCredentials,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.credentials = credentials
        self.transport = transport
        self.now = now
    }

    public func fetchUsage() async throws -> ProviderUsage {
        let credentials: AntigravityCredentials
        do {
            credentials = try self.credentials()
        } catch let error as UsageFetchError {
            throw error
        } catch {
            throw UsageFetchError.credentialsMissing
        }

        if let expiresAt = credentials.expiresAt, expiresAt <= now() {
            throw UsageFetchError.tokenExpired
        }

        var request = URLRequest(url: Self.usageURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("antigravity/cli/1.6.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("{}".utf8)

        let (data, response) = try await HTTPRetryAfter.perform(request, transport: transport)
        guard let http = response as? HTTPURLResponse else {
            throw UsageFetchError.badResponse("non-HTTP response")
        }
        try HTTPRetryAfter.validate(response: http, now: now())

        let decoded = try Self.decode(data)
        return Self.providerUsage(from: decoded, fetchedAt: now())
    }

    // MARK: - Response decoding (tolerant — every field optional)

    private struct QuotaSummaryResponse: Decodable {
        struct Group: Decodable {
            var displayName: String?
            var buckets: [Bucket]?
        }

        struct Bucket: Decodable {
            var bucketId: String?
            var window: String?
            var remainingFraction: Double?
            var resetTime: String?
        }

        var groups: [Group]?
    }

    private static func decode(_ data: Data) throws -> QuotaSummaryResponse {
        do {
            return try JSONDecoder().decode(QuotaSummaryResponse.self, from: data)
        } catch {
            throw UsageFetchError.badResponse("decode failed: \(error)")
        }
    }

    private static func providerUsage(from response: QuotaSummaryResponse, fetchedAt: Date) -> ProviderUsage {
        let groups = response.groups ?? []
        let allBuckets = groups.flatMap { $0.buckets ?? [] }
        let geminiBuckets = groups
            .filter { $0.displayName?.lowercased().contains("gemini") == true }
            .flatMap { $0.buckets ?? [] }

        let sessionBucket = allBuckets.first { $0.bucketId == "gemini-5h" }
            ?? geminiBuckets.first { $0.window == "5h" }
        let weeklyBucket = allBuckets.first { $0.bucketId == "gemini-weekly" }
            ?? geminiBuckets.first { $0.window == "weekly" }

        return ProviderUsage(
            session: window(from: sessionBucket),
            weekly: window(from: weeklyBucket),
            fetchedAt: fetchedAt
        )
    }

    private static func window(from bucket: QuotaSummaryResponse.Bucket?) -> UsageWindow? {
        guard let bucket, let remaining = bucket.remainingFraction else { return nil }
        let usedPercent = min(100, max(0, (1.0 - remaining) * 100))
        return UsageWindow(percent: usedPercent, resetsAt: ISO8601Dates.parse(bucket.resetTime))
    }
}
