import Foundation

public struct AntigravityOAuthStart: Equatable, Sendable {
    public var authorizationURL: URL
    public var redirectURI: String
    public var pkce: PKCE

    public init(authorizationURL: URL, redirectURI: String, pkce: PKCE) {
        self.authorizationURL = authorizationURL
        self.redirectURI = redirectURI
        self.pkce = pkce
    }
}

public enum AntigravityOAuth {
    public static var clientSecret: String? {
        OAuthClients.antigravityClientSecret
    }

    public static var hasClientSecret: Bool {
        OAuthClients.antigravityClientSecret != nil
    }

    public static func start(redirectURI: String, pkce: PKCE = .generate()) -> AntigravityOAuthStart {
        var components = URLComponents(url: OAuthClients.antigravityAuthorize, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: OAuthClients.antigravityID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "scope", value: OAuthClients.antigravityScopes),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: pkce.state),
        ]
        return AntigravityOAuthStart(
            authorizationURL: components.url!,
            redirectURI: redirectURI,
            pkce: pkce
        )
    }

    public static func extractCode(from callbackURLOrCode: String, expectedState: String) throws -> String {
        let trimmed = callbackURLOrCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OAuthLoginError.badResponse("empty code")
        }

        if let components = URLComponents(string: trimmed),
           let queryItems = components.queryItems,
           !queryItems.isEmpty {
            if let error = queryItems.first(where: { $0.name == "error" })?.value, !error.isEmpty {
                throw OAuthLoginError.denied(error)
            }
            if let state = queryItems.first(where: { $0.name == "state" })?.value, state != expectedState {
                throw OAuthLoginError.denied("State mismatch")
            }
            guard let code = queryItems.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
                throw OAuthLoginError.badResponse("missing code")
            }
            return code
        }

        return trimmed
    }

    public static func exchange(
        code: String,
        redirectURI: String,
        pkce: PKCE,
        clientSecret: String? = AntigravityOAuth.clientSecret,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
        now: Date = Date()
    ) async throws -> OAuthTokens {
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCode.isEmpty else {
            throw OAuthLoginError.badResponse("empty code")
        }
        guard let secret = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty else {
            throw OAuthLoginError.denied("Missing Antigravity OAuth client secret")
        }

        var request = URLRequest(url: OAuthClients.antigravityToken)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = FormURLEncoder.encode([
            ("grant_type", "authorization_code"),
            ("code", trimmedCode),
            ("redirect_uri", redirectURI),
            ("client_id", OAuthClients.antigravityID),
            ("client_secret", secret),
            ("code_verifier", pkce.verifier),
        ])

        let (data, http) = try await OAuthHTTP.send(request, transport: transport)
        guard (200..<300).contains(http.statusCode) else {
            throw OAuthLoginError.badResponse("HTTP \(http.statusCode)")
        }
        return try parseTokenJSON(data, now: now)
    }
}
