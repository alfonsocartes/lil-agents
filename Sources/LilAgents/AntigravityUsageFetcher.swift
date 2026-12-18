import Foundation
import Synchronization

/// Fetches Antigravity's Gemini usage snapshot from Google Cloud Code's
/// internal quota endpoint, reusing the on-disk OAuth token written by `agy`
/// (`~/.gemini/antigravity-cli/antigravity-oauth-token`).
///
/// When the cached access token is locally expired or rejected with 401/403,
/// recovery attempts (1) an OAuth refresh-token exchange if a refresh token
/// and client secret are available, and (2) `agy usage --json` as a local CLI
/// fallback before surfacing `.tokenExpired`.
final class AntigravityUsageFetcher: UsageProviding, Sendable {
    private static let usageURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    private static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    private static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    private static let defaultRefreshLifetime: TimeInterval = 3600
    private static let cliQueue = DispatchQueue(
        label: "com.lilagents.antigravity-cli",
        qos: .utility
    )

    private struct CredentialFingerprint: Equatable, Sendable {
        let accessToken: String
        let refreshToken: String?
    }

    private struct CachedToken: Sendable {
        let fingerprint: CredentialFingerprint
        let accessToken: String
        let expiresAt: Date
    }

    let credentialsFileURL: @Sendable () -> URL
    let clientSecret: @Sendable () -> String?
    let cliUsageFallback: @Sendable () async -> Data?
    let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    let now: @Sendable () -> Date

    /// In-memory cache for OAuth-refreshed access tokens. Never written back
    /// to `agy`'s on-disk credential file; reused across polls until expiry.
    private let refreshedTokenCache = Mutex<CachedToken?>(nil)

    init(
        credentialsFileURL: @escaping @Sendable () -> URL = AntigravityUsageFetcher.defaultCredentialsFileURL,
        clientSecret: @escaping @Sendable () -> String? = AntigravityUsageFetcher.defaultClientSecret,
        cliUsageFallback: @escaping @Sendable () async -> Data? = AntigravityUsageFetcher.defaultCLIUsageFallback,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
            try await URLSession.shared.data(for: request)
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.credentialsFileURL = credentialsFileURL
        self.clientSecret = clientSecret
        self.cliUsageFallback = cliUsageFallback
        self.transport = transport
        self.now = now
    }

    static func defaultCredentialsFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
    }

    static func defaultClientSecret() -> String? {
        if let plist = Bundle.main.object(forInfoDictionaryKey: "AntigravityOAuthClientSecret") as? String {
            let trimmed = plist.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("$(") {
                return trimmed
            }
        }
        if let env = ProcessInfo.processInfo.environment["ANTIGRAVITY_OAUTH_CLIENT_SECRET"] {
            let trimmed = env.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    static func defaultCLIUsageFallback() async -> Data? {
        guard let executableURL = resolveAgyExecutable() else { return nil }
        return await withCheckedContinuation { continuation in
            cliQueue.async {
                continuation.resume(returning: runCLIUsageSync(executableURL: executableURL))
            }
        }
    }

    private static func runCLIUsageSync(executableURL: URL) -> Data? {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["usage", "--json"]

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let timedOut = Mutex(false)
        let timeout = DispatchWorkItem {
            if process.isRunning {
                timedOut.withLock { $0 = true }
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
        defer { timeout.cancel() }

        let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard !timedOut.withLock({ $0 }),
              process.terminationStatus == 0,
              !outputData.isEmpty
        else {
            return nil
        }
        return outputData
    }

    private static func resolveAgyExecutable() -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":").map(String.init) where !dir.isEmpty {
                candidates.append((dir as NSString).appendingPathComponent("agy"))
            }
        }
        candidates.append(
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path
        )
        candidates.append("/opt/homebrew/bin/agy")
        candidates.append("/usr/local/bin/agy")

        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    // MARK: - UsageProviding

    func fetchUsage() async throws -> ProviderUsage {
        let credentials = try readCredentials()
        let fingerprint = CredentialFingerprint(
            accessToken: credentials.accessToken,
            refreshToken: credentials.refreshToken
        )

        let cached: CachedToken? = refreshedTokenCache.withLock { entry -> CachedToken? in
            guard let existing = entry else { return nil }
            guard existing.fingerprint == fingerprint else {
                entry = nil
                return nil
            }
            return existing
        }

        if let cached, cached.expiresAt > now() {
            do {
                return try await fetchQuota(accessToken: cached.accessToken)
            } catch UsageFetchError.tokenExpired {
                refreshedTokenCache.withLock { entry in
                    if entry?.fingerprint == fingerprint {
                        entry = nil
                    }
                }
                return try await recoverFromExpired(
                    refreshToken: credentials.refreshToken,
                    fingerprint: fingerprint
                )
            }
        }

        if let expiresAt = credentials.expiresAt, expiresAt <= now() {
            return try await recoverFromExpired(
                refreshToken: credentials.refreshToken,
                fingerprint: fingerprint
            )
        }

        do {
            return try await fetchQuota(accessToken: credentials.accessToken)
        } catch UsageFetchError.tokenExpired {
            return try await recoverFromExpired(
                refreshToken: credentials.refreshToken,
                fingerprint: fingerprint
            )
        }
    }

    private func fetchQuota(accessToken: String) async throws -> ProviderUsage {
        var request = URLRequest(url: Self.usageURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("antigravity/cli/1.6.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("{}".utf8)

        let (data, response) = try await performRequest(request)
        guard let http = response as? HTTPURLResponse else {
            throw UsageFetchError.badResponse("non-HTTP response")
        }
        try Self.validate(response: http, now: now())

        let decoded = try Self.decodeHTTPResponse(data)
        return Self.providerUsage(from: decoded.groups ?? [], fetchedAt: now())
    }

    private func recoverFromExpired(
        refreshToken: String?,
        fingerprint: CredentialFingerprint
    ) async throws -> ProviderUsage {
        if let refreshToken, !refreshToken.isEmpty,
           let secret = clientSecret()?.trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty,
           let refreshed = await refreshAccessToken(
               refreshToken: refreshToken,
               clientSecret: secret,
               fingerprint: fingerprint
           ) {
            refreshedTokenCache.withLock { $0 = refreshed }
            do {
                return try await fetchQuota(accessToken: refreshed.accessToken)
            } catch UsageFetchError.tokenExpired {
                refreshedTokenCache.withLock { entry in
                    if entry?.fingerprint == fingerprint {
                        entry = nil
                    }
                }
            }
        }

        if let cliData = await cliUsageFallback(),
           let usage = Self.decodeCLIUsage(cliData, fetchedAt: now()) {
            return usage
        }

        throw UsageFetchError.tokenExpired
    }

    private func refreshAccessToken(
        refreshToken: String,
        clientSecret: String,
        fingerprint: CredentialFingerprint
    ) async -> CachedToken? {
        var request = URLRequest(url: Self.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Self.formURLEncode([
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", Self.clientID),
            ("client_secret", clientSecret),
        ])

        guard let (data, response) = try? await performRequest(request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let tokenResponse = try? decoder.decode(RefreshTokenResponse.self, from: data),
              let accessToken = tokenResponse.accessToken,
              !accessToken.isEmpty
        else {
            return nil
        }
        let lifetime = max(0, tokenResponse.expiresIn ?? Self.defaultRefreshLifetime)
        return CachedToken(
            fingerprint: fingerprint,
            accessToken: accessToken,
            expiresAt: now().addingTimeInterval(lifetime)
        )
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await transport(request)
        } catch let error as URLError {
            throw UsageFetchError.network(error.localizedDescription)
        } catch let error as UsageFetchError {
            throw error
        } catch {
            throw UsageFetchError.network(String(describing: error))
        }
    }

    // MARK: - Credentials

    private struct Credentials {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
    }

    private struct TokenFields: Decodable {
        var accessToken: String?
        var refreshToken: String?
        var expiry: String?
        var expiresAt: String?
    }

    private struct CredentialsFile: Decodable {
        var token: TokenFields?
        var accessToken: String?
        var refreshToken: String?
        var expiry: String?
        var expiresAt: String?
    }

    private struct RefreshTokenResponse: Decodable {
        var accessToken: String?
        var expiresIn: TimeInterval?
    }

    private func readCredentials() throws -> Credentials {
        guard let data = try? Data(contentsOf: credentialsFileURL()) else {
            throw UsageFetchError.credentialsMissing
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let file = try? decoder.decode(CredentialsFile.self, from: data) else {
            throw UsageFetchError.credentialsMissing
        }
        let accessToken = file.token?.accessToken ?? file.accessToken
        guard let accessToken, !accessToken.isEmpty else {
            throw UsageFetchError.credentialsMissing
        }
        let refreshToken = file.token?.refreshToken ?? file.refreshToken
        let expiryString = file.token?.expiry ?? file.token?.expiresAt ?? file.expiry ?? file.expiresAt
        return Credentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Self.parseDate(expiryString)
        )
    }

    // MARK: - Response decoding (tolerant — every field optional)

    private struct QuotaSummaryResponse: Decodable {
        struct Group: Decodable {
            var displayName: String?
            var name: String?
            var buckets: [Bucket]?

            var effectiveName: String? { displayName ?? name }
        }

        struct Bucket: Decodable {
            var bucketId: String?
            var id: String?
            var window: String?
            var remainingFraction: Double?
            var resetTime: String?

            var effectiveID: String? { bucketId ?? id }
        }

        var groups: [Group]?
    }

    private struct CLIUsageResponse: Decodable {
        struct Command: Decodable {
            var data: QuotaSummaryResponse?
        }

        var command: Command?
    }

    private static func decodeHTTPResponse(_ data: Data) throws -> QuotaSummaryResponse {
        do {
            return try JSONDecoder().decode(QuotaSummaryResponse.self, from: data)
        } catch {
            throw UsageFetchError.badResponse("decode failed: \(error)")
        }
    }

    private static func decodeCLIUsage(_ data: Data, fetchedAt: Date) -> ProviderUsage? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let decoded = try? decoder.decode(CLIUsageResponse.self, from: data),
              let summary = decoded.command?.data
        else {
            return nil
        }
        return providerUsage(from: summary.groups ?? [], fetchedAt: fetchedAt)
    }

    private static func providerUsage(from groups: [QuotaSummaryResponse.Group], fetchedAt: Date) -> ProviderUsage {
        let allBuckets = groups.flatMap { $0.buckets ?? [] }
        let geminiBuckets = groups
            .filter { $0.effectiveName?.lowercased().contains("gemini") == true }
            .flatMap { $0.buckets ?? [] }

        let sessionBucket = allBuckets.first { $0.effectiveID == "gemini-5h" }
            ?? geminiBuckets.first { $0.window == "5h" }
        let weeklyBucket = allBuckets.first { $0.effectiveID == "gemini-weekly" }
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
        return UsageWindow(percent: usedPercent, resetsAt: parseDate(bucket.resetTime))
    }

    // MARK: - Date parsing (ISO 8601 + Go RFC3339Nano fallback)

    private static func parseDate(_ string: String?) -> Date? {
        guard let string else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) { return date }
        let withoutFractional = ISO8601DateFormatter()
        withoutFractional.formatOptions = [.withInternetDateTime]
        if let date = withoutFractional.date(from: string) { return date }
        guard let truncated = truncateFractionalSecondsToMilliseconds(string) else { return nil }
        return withFractional.date(from: truncated)
    }

    private static func truncateFractionalSecondsToMilliseconds(_ string: String) -> String? {
        guard let dot = string.firstIndex(of: ".") else { return nil }
        let fracStart = string.index(after: dot)
        var fracEnd = fracStart
        while fracEnd < string.endIndex, ("0"..."9").contains(string[fracEnd]) {
            fracEnd = string.index(after: fracEnd)
        }
        let digits = string[fracStart..<fracEnd]
        guard digits.count > 3 else { return nil }
        return String(string[..<fracStart]) + String(digits.prefix(3)) + String(string[fracEnd...])
    }

    // MARK: - Error mapping & form encoding

    private static func validate(response: HTTPURLResponse, now: Date) throws {
        let status = response.statusCode
        if (200..<300).contains(status) { return }
        switch status {
        case 401, 403:
            throw UsageFetchError.tokenExpired
        case 429:
            let retryAfter = parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"), now: now)
            throw UsageFetchError.rateLimited(retryAfter: retryAfter)
        default:
            throw UsageFetchError.badResponse("HTTP \(status)")
        }
    }

    private static func parseRetryAfter(_ header: String?, now: Date) -> TimeInterval? {
        guard let header, !header.isEmpty else { return nil }
        if let seconds = TimeInterval(header) { return seconds }
        if let date = makeHTTPDateFormatter().date(from: header) {
            return date.timeIntervalSince(now)
        }
        return nil
    }

    private static func makeHTTPDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }

    private static func formURLEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}
