import Foundation

public enum TokenRefresh {
    /// Coalesces concurrent refresh POSTs per provider so host + BGTask +
    /// overlapping refreshes cannot spend the same rotating refresh_token twice.
    public actor Gate {
        public static let shared = Gate()
        private var inFlight: [ProviderKind: Task<String?, Error>] = [:]

        public init() {}

        func run(
            kind: ProviderKind,
            operation: @escaping @Sendable () async throws -> String?
        ) async throws -> String? {
            if let existing = inFlight[kind] {
                return try await existing.value
            }
            let task = Task<String?, Error> {
                try await operation()
            }
            inFlight[kind] = task
            defer {
                if inFlight[kind] == task {
                    inFlight.removeValue(forKey: kind)
                }
            }
            return try await task.value
        }
    }
    /// Single-flight refresh backed by `TokenStoring`. Reads the latest stored
    /// blob inside the coalesced task, performs the refresh, saves the updated
    /// blob back to `tokens`, and returns it.
    public static func refresh(
        kind: ProviderKind,
        tokens: any TokenStoring,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
        now: Date = Date(),
        antigravityClientSecret: String? = AntigravityOAuth.clientSecret,
        gate: Gate = .shared,
        lockDirectory: URL? = nil,
        previousRaw: String? = nil
    ) async throws -> String? {
        try await gate.run(kind: kind) {
            let perform: @Sendable () async throws -> String? = {
                guard let raw = try tokens.load(kind: kind), !raw.isEmpty else {
                    return nil
                }
                if let previousRaw, raw != previousRaw {
                    return raw
                }
                guard let updated = try await refreshUnlocked(
                    kind: kind,
                    raw: raw,
                    transport: transport,
                    now: now,
                    antigravityClientSecret: antigravityClientSecret
                ) else {
                    return nil
                }
                try tokens.save(kind: kind, raw: updated)
                return updated
            }
            if let lockDirectory {
                let lock = CrossProcessLock(
                    url: lockDirectory.appendingPathComponent("token-refresh-\(kind.rawValue).lock")
                )
                return try await lock.withLock {
                    try await perform()
                }
            }
            return try await perform()
        }
    }

    /// Best-effort refresh using a refresh_token in the stored paste/JSON.
    /// Returns nil if there is nothing to refresh.
    public static func refresh(
        kind: ProviderKind,
        raw: String,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
        now: Date = Date(),
        antigravityClientSecret: String? = AntigravityOAuth.clientSecret,
        gate: Gate = .shared
    ) async throws -> String? {
        try await gate.run(kind: kind) {
            try await refreshUnlocked(
                kind: kind,
                raw: raw,
                transport: transport,
                now: now,
                antigravityClientSecret: antigravityClientSecret
            )
        }
    }

    private static func refreshUnlocked(
        kind: ProviderKind,
        raw: String,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
        now: Date,
        antigravityClientSecret: String?
    ) async throws -> String? {
        let session = try? refreshable(kind: kind, raw: raw, now: now)
        guard let session, let refreshToken = session.refreshToken, !refreshToken.isEmpty else {
            return nil
        }
        var tokens: OAuthTokens
        switch kind {
        case .claude:
            tokens = try await refreshClaude(refreshToken: refreshToken, transport: transport, now: now)
        case .codex:
            var t = try await refreshForm(
                url: URL(string: "\(OAuthClients.codexIssuer)/oauth/token")!,
                clientID: OAuthClients.codexID,
                refreshToken: refreshToken,
                transport: transport,
                now: now
            )
            t.accountID = session.accountID ?? t.accountID
            tokens = t
        case .grok:
            tokens = try await refreshForm(
                url: OAuthClients.grokToken,
                clientID: OAuthClients.grokID,
                refreshToken: refreshToken,
                transport: transport,
                now: now
            )
        case .antigravity:
            guard let secret = antigravityClientSecret?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !secret.isEmpty else {
                return nil
            }
            tokens = try await refreshForm(
                url: OAuthClients.antigravityToken,
                clientID: OAuthClients.antigravityID,
                clientSecret: secret,
                refreshToken: refreshToken,
                transport: transport,
                now: now
            )
        }
        if tokens.refreshToken == nil || tokens.refreshToken?.isEmpty == true {
            tokens.refreshToken = refreshToken
        }
        return CredentialBlob.encode(tokens, kind: kind)
    }

    public static func needsRefresh(kind: ProviderKind, raw: String, now: Date) -> Bool {
        guard let session = try? refreshable(kind: kind, raw: raw, now: now),
              session.refreshToken != nil else { return false }
        guard let expires = session.expiresAt else { return false }
        return expires.addingTimeInterval(-60) <= now
    }

    struct Session {
        var refreshToken: String?
        var accountID: String?
        var expiresAt: Date?
    }

    static func refreshable(kind: ProviderKind, raw: String, now: Date = Date()) throws -> Session {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else {
            return Session()
        }
        switch kind {
        case .claude:
            let file = try JSONDecoder().decode(ClaudeFile.self, from: data)
            let expires = file.claudeAiOauth?.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
            return Session(refreshToken: file.claudeAiOauth?.refreshToken, expiresAt: expires)
        case .codex:
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let file = try decoder.decode(CodexFile.self, from: data)
            return Session(refreshToken: file.tokens?.refreshToken, accountID: file.tokens?.accountId)
        case .grok:
            if let entries = try? JSONDecoder().decode([String: GrokKey].self, from: data),
               let session = pickGrokSession(from: entries, now: now) {
                return session
            }
            if let single = try? JSONDecoder().decode(GrokKey.self, from: data),
               single.hasCredential {
                return Session(refreshToken: single.refreshToken, expiresAt: ISO8601Dates.parse(single.expiresAt))
            }
            return Session()
        case .antigravity:
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let file = try decoder.decode(AntigravityFile.self, from: data)
            let refreshToken = file.token?.refreshToken ?? file.refreshToken
            let expiry = file.token?.expiry ?? file.token?.expiresAt ?? file.expiry ?? file.expiresAt
            return Session(refreshToken: refreshToken, expiresAt: ISO8601Dates.parse(expiry))
        }
    }

    /// Unexpired pool else all; newest `expires_at` wins; a missing date
    /// sorts as newest. Same rule as `TokenParsing.pickGrokAuthEntry`.
    private static func pickGrokSession(from entries: [String: GrokKey], now: Date) -> Session? {
        struct Candidate {
            var refreshToken: String
            var expiresAt: Date?
        }
        let candidates: [Candidate] = entries.values.compactMap { entry in
            guard let refresh = entry.refreshToken, !refresh.isEmpty else { return nil }
            return Candidate(refreshToken: refresh, expiresAt: ISO8601Dates.parse(entry.expiresAt))
        }
        guard !candidates.isEmpty else { return nil }
        let unexpired = candidates.filter { candidate in
            guard let expiresAt = candidate.expiresAt else { return true }
            return expiresAt > now
        }
        let pool = unexpired.isEmpty ? candidates : unexpired
        let chosen = pool.max { a, b in
            (a.expiresAt ?? .distantFuture) < (b.expiresAt ?? .distantFuture)
        }!
        return Session(refreshToken: chosen.refreshToken, expiresAt: chosen.expiresAt)
    }

    private struct ClaudeFile: Decodable {
        struct OAuth: Decodable {
            var refreshToken: String?
            var expiresAt: Int64?
        }
        var claudeAiOauth: OAuth?
    }

    private struct CodexFile: Decodable {
        struct Tokens: Decodable {
            var refreshToken: String?
            var accountId: String?
        }
        var tokens: Tokens?
    }

    private struct GrokKey: Decodable {
        var key: String?
        var refreshToken: String?
        var expiresAt: String?
        enum CodingKeys: String, CodingKey {
            case key, refreshToken, expiresAt, refresh_token, expires_at
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = try c.decodeIfPresent(String.self, forKey: .key)
            refreshToken = try c.decodeIfPresent(String.self, forKey: .refreshToken)
                ?? c.decodeIfPresent(String.self, forKey: .refresh_token)
            expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
                ?? c.decodeIfPresent(String.self, forKey: .expires_at)
        }
        var hasCredential: Bool {
            if let refreshToken, !refreshToken.isEmpty { return true }
            if let key, !key.isEmpty { return true }
            return false
        }
    }

    private struct AntigravityFile: Decodable {
        struct Token: Decodable {
            var refreshToken: String?
            var expiry: String?
            var expiresAt: String?
        }
        var token: Token?
        var refreshToken: String?
        var expiry: String?
        var expiresAt: String?
    }

    private static func refreshClaude(
        refreshToken: String,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
        now: Date
    ) async throws -> OAuthTokens {
        var request = URLRequest(url: OAuthClients.claudeToken)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": OAuthClients.claudeID,
        ])
        return try await sendRefresh(request, transport: transport, now: now)
    }

    private static func refreshForm(
        url: URL,
        clientID: String,
        clientSecret: String? = nil,
        refreshToken: String,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
        now: Date
    ) async throws -> OAuthTokens {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var params: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientID),
        ]
        if let clientSecret {
            params.append(("client_secret", clientSecret))
        }
        request.httpBody = FormURLEncoder.encode(params)
        return try await sendRefresh(request, transport: transport, now: now)
    }

    private static func sendRefresh(
        _ request: URLRequest,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
        now: Date
    ) async throws -> OAuthTokens {
        let (data, response) = try await HTTPRetryAfter.perform(request, transport: transport)
        guard let http = response as? HTTPURLResponse else {
            throw UsageFetchError.badResponse("non-HTTP response")
        }
        let status = http.statusCode
        if !(200..<300).contains(status) {
            switch status {
            case 400, 401, 403:
                throw UsageFetchError.tokenExpired
            case 429:
                let retryAfter = HTTPRetryAfter.parseRetryAfter(
                    http.value(forHTTPHeaderField: "Retry-After"),
                    now: now
                )
                throw UsageFetchError.rateLimited(retryAfter: retryAfter)
            default:
                throw UsageFetchError.badResponse("HTTP \(status)")
            }
        }
        do {
            return try parseTokenJSON(data, now: now)
        } catch let error as OAuthLoginError {
            switch error {
            case .badResponse(let message):
                throw UsageFetchError.badResponse(message)
            case .network(let message):
                throw UsageFetchError.network(message)
            default:
                throw UsageFetchError.badResponse(String(describing: error))
            }
        }
    }
}
