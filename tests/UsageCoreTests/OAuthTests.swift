import Foundation
import Testing
@testable import UsageCore

@Suite struct PKCETests {
    @Test func challengeIsS256OfVerifier() {
        let pkce = PKCE.generate()
        #expect(!pkce.verifier.isEmpty)
        #expect(!pkce.challenge.contains("+"))
        #expect(!pkce.challenge.contains("/"))
        #expect(!pkce.challenge.contains("="))
        #expect(pkce.state != pkce.verifier)
        #expect(pkce.verifier.count == 43)
        #expect(pkce.challenge.count == 43)
        #expect(pkce.state.count == 43)
    }
}

@Suite struct ClaudeOAuthTests {
    @Test func startURLUsesHostedCallbackAndPKCE() {
        let pkce = PKCE(verifier: "ver", challenge: "chal", state: "st")
        let start = ClaudeOAuth.start(pkce: pkce)
        let items = URLComponents(url: start.authorizationURL, resolvingAgainstBaseURL: false)!.queryItems!
        let map = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(start.authorizationURL.host == "claude.com")
        #expect(map["client_id"] == "9d1c250a-e61b-44d9-88ed-5944d1962f5e")
        #expect(map["redirect_uri"] == "https://platform.claude.com/oauth/code/callback")
        #expect(map["code"] == "true")
        #expect(map["code_challenge"] == "chal")
        #expect(map["state"] == "st")
        #expect(map["scope"] == "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload")
    }

    @Test func exchangeSplitsCodeHashStateAndPostsJSON() async throws {
        let pkce = PKCE(verifier: "ver", challenge: "chal", state: "st")
        let body = #"{"access_token":"tok","refresh_token":"ref","expires_in":3600}"#
        let spy = TransportSpy([.success(status: 200, body: Data(body.utf8))])
        let tokens = try await ClaudeOAuth.exchange(
            pasted: "AUTHCODE#st",
            pkce: pkce,
            transport: spy.handle,
            now: fixedNow
        )
        #expect(tokens.accessToken == "tok")
        #expect(tokens.refreshToken == "ref")
        #expect(tokens.expiresAt == fixedNow.addingTimeInterval(3600))
        let sent = spy.requests.first!
        #expect(sent.url?.absoluteString == "https://platform.claude.com/v1/oauth/token")
        let json = try JSONSerialization.jsonObject(with: sent.httpBody!) as! [String: String]
        #expect(json["code"] == "AUTHCODE")
        #expect(json["code_verifier"] == "ver")
        #expect(json["state"] == "st")
        #expect(json["redirect_uri"] == "https://platform.claude.com/oauth/code/callback")
    }
}

@Suite struct CodexDeviceAuthTests {
    @Test func startParsesUserCode() async throws {
        let body = #"{"device_auth_id":"dev1","user_code":"ABCD-1234","interval":"5"}"#
        let spy = TransportSpy([.success(status: 200, body: Data(body.utf8))])
        let pending = try await CodexDeviceAuth.start(transport: spy.handle)
        #expect(pending.userCode == "ABCD-1234")
        #expect(pending.deviceAuthID == "dev1")
        #expect(pending.verificationURL.absoluteString == "https://auth.openai.com/codex/device")
        let sent = spy.requests.first!
        #expect(sent.url?.absoluteString == "https://auth.openai.com/api/accounts/deviceauth/usercode")
    }

    @Test func start404MeansDeviceCodeDisabled() async {
        let spy = TransportSpy([.success(status: 404, body: Data())])
        do {
            _ = try await CodexDeviceAuth.start(transport: spy.handle)
            Issue.record("expected denied")
        } catch let error as OAuthLoginError {
            guard case .denied = error else {
                Issue.record("expected .denied, got \(error)")
                return
            }
        } catch {
            Issue.record("wrong error \(error)")
        }
    }

    @Test func pollThenExchange() async throws {
        let pending = CodexDeviceAuth.Pending(
            userCode: "ABCD-1234",
            verificationURL: URL(string: "https://auth.openai.com/codex/device")!,
            deviceAuthID: "dev1",
            interval: 0
        )
        let poll = #"{"authorization_code":"ac","code_verifier":"cv","code_challenge":"cc"}"#
        let token = #"{"access_token":"atok","refresh_token":"rtok","id_token":"x.e30.x"}"#
        let spy = TransportSpy([
            .success(status: 403, body: Data()),
            .success(status: 200, body: Data(poll.utf8)),
            .success(status: 200, body: Data(token.utf8)),
        ])
        let tokens = try await CodexDeviceAuth.poll(
            pending: pending,
            transport: spy.handle,
            sleep: { _ in },
            now: { fixedNow },
            maxWait: 60
        )
        #expect(tokens.accessToken == "atok")
        #expect(tokens.refreshToken == "rtok")
        #expect(spy.callCount == 3)
        #expect(spy.requests[2].url?.absoluteString == "https://auth.openai.com/oauth/token")
    }
}

@Suite struct GrokDeviceAuthTests {
    @Test func startAndPollRFC8628() async throws {
        let startBody = #"{"device_code":"dc","user_code":"WDJB-MJHT","verification_uri":"https://accounts.x.ai/oauth2/device","expires_in":900,"interval":1}"#
        let pendingSpy = TransportSpy([.success(status: 200, body: Data(startBody.utf8))])
        let pending = try await GrokDeviceAuth.start(transport: pendingSpy.handle)
        #expect(pending.userCode == "WDJB-MJHT")
        #expect(pending.deviceCode == "dc")

        let waiting = #"{"error":"authorization_pending"}"#
        let token = #"{"access_token":"gkey","refresh_token":"gref","expires_in":3600}"#
        let spy = TransportSpy([
            .success(status: 400, body: Data(waiting.utf8)),
            .success(status: 200, body: Data(token.utf8)),
        ])
        let tokens = try await GrokDeviceAuth.poll(
            pending: pending,
            transport: spy.handle,
            sleep: { _ in },
            now: { fixedNow }
        )
        #expect(tokens.accessToken == "gkey")
        #expect(tokens.refreshToken == "gref")
    }
}

@Suite struct AntigravityOAuthTests {
    @Test func startURLUsesGoogleAuthorizeAndPKCE() {
        let pkce = PKCE(verifier: "ver", challenge: "chal", state: "st")
        let redirect = "http://127.0.0.1:51121/oauth-callback"
        let start = AntigravityOAuth.start(redirectURI: redirect, pkce: pkce)
        let items = URLComponents(url: start.authorizationURL, resolvingAgainstBaseURL: false)!.queryItems!
        let map = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(start.authorizationURL.host == "accounts.google.com")
        #expect(start.redirectURI == redirect)
        #expect(map["client_id"] == "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com")
        #expect(map["redirect_uri"] == redirect)
        #expect(map["response_type"] == "code")
        #expect(map["access_type"] == "offline")
        #expect(map["prompt"] == "consent")
        #expect(map["code_challenge"] == "chal")
        #expect(map["code_challenge_method"] == "S256")
        #expect(map["state"] == "st")
        #expect(map["scope"]?.contains("cloud-platform") == true)
    }

    @Test func extractCodeHandlesCallbackURLBareCodeAndErrors() throws {
        let url = "http://127.0.0.1:51121/oauth-callback?code=4%2F0abc&state=st"
        #expect(try AntigravityOAuth.extractCode(from: url, expectedState: "st") == "4/0abc")
        #expect(try AntigravityOAuth.extractCode(from: "  4/0bare  ", expectedState: "st") == "4/0bare")

        do {
            _ = try AntigravityOAuth.extractCode(
                from: "http://127.0.0.1:51121/oauth-callback?code=abc&state=wrong",
                expectedState: "st"
            )
            Issue.record("expected state mismatch")
        } catch let error as OAuthLoginError {
            #expect(error == .denied("State mismatch"))
        }

        do {
            _ = try AntigravityOAuth.extractCode(
                from: "http://127.0.0.1:51121/oauth-callback?error=access_denied&state=st",
                expectedState: "st"
            )
            Issue.record("expected denied")
        } catch let error as OAuthLoginError {
            #expect(error == .denied("access_denied"))
        }

        do {
            _ = try AntigravityOAuth.extractCode(from: "   ", expectedState: "st")
            Issue.record("expected badResponse")
        } catch let error as OAuthLoginError {
            #expect(error == .badResponse("empty code"))
        }
    }

    @Test func exchangePostsFormEncodedTokenRequest() async throws {
        let pkce = PKCE(verifier: "ver", challenge: "chal", state: "st")
        let redirect = "http://127.0.0.1:51121/oauth-callback"
        let body = #"{"access_token":"ya29.tok","refresh_token":"1//ref","expires_in":3600}"#
        let spy = TransportSpy([.success(status: 200, body: Data(body.utf8))])
        let tokens = try await AntigravityOAuth.exchange(
            code: "AUTHCODE",
            redirectURI: redirect,
            pkce: pkce,
            clientSecret: "test-secret",
            transport: spy.handle,
            now: fixedNow
        )
        #expect(tokens.accessToken == "ya29.tok")
        #expect(tokens.refreshToken == "1//ref")
        #expect(tokens.expiresAt == fixedNow.addingTimeInterval(3600))

        let sent = spy.requests.first!
        #expect(sent.url?.absoluteString == "https://oauth2.googleapis.com/token")
        #expect(sent.httpMethod == "POST")
        #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let form = String(decoding: sent.httpBody!, as: UTF8.self)
        #expect(form.contains("grant_type=authorization_code"))
        #expect(form.contains("code=AUTHCODE"))
        #expect(form.contains("client_secret=test-secret"))
        #expect(form.contains("code_verifier=ver"))
    }

    @Test func exchangeWithoutClientSecretFailsDeniedWithoutNetwork() async {
        let pkce = PKCE(verifier: "ver", challenge: "chal", state: "st")
        let spy = TransportSpy([.success(status: 200, body: Data())])
        do {
            _ = try await AntigravityOAuth.exchange(
                code: "AUTHCODE",
                redirectURI: "http://127.0.0.1:51121/oauth-callback",
                pkce: pkce,
                clientSecret: nil,
                transport: spy.handle,
                now: fixedNow
            )
            Issue.record("expected .denied")
        } catch let error as OAuthLoginError {
            #expect(error == .denied("Missing Antigravity OAuth client secret"))
        } catch {
            Issue.record("wrong error \(error)")
        }
        #expect(spy.callCount == 0)
    }
}

@Suite struct CredentialBlobTests {
    @Test func claudeBlobRoundTripsThroughTokenParsing() throws {
        let blob = CredentialBlob.claude(OAuthTokens(accessToken: "a", refreshToken: "r", expiresAt: fixedNow))
        let creds = try TokenParsing.claude(blob)
        #expect(creds.accessToken == "a")
    }

    @Test func tokenRefreshReadsRefreshTokenFromClaudeJSON() throws {
        let blob = CredentialBlob.claude(OAuthTokens(accessToken: "a", refreshToken: "r", expiresAt: fixedNow))
        let session = try TokenRefresh.refreshable(kind: .claude, raw: blob)
        #expect(session.refreshToken == "r")
        #expect(TokenRefresh.needsRefresh(kind: .claude, raw: blob, now: fixedNow.addingTimeInterval(1)))
    }

    @Test func grokMapBlobYieldsRefreshToken() throws {
        let expires = fixedNow.addingTimeInterval(3600)
        let blob = CredentialBlob.grok(OAuthTokens(accessToken: "a", refreshToken: "gref", expiresAt: expires))
        let session = try TokenRefresh.refreshable(kind: .grok, raw: blob)
        #expect(session.refreshToken == "gref")
        #expect(TokenRefresh.needsRefresh(kind: .grok, raw: blob, now: expires))
    }

    @Test func grokMapUnexpiredEntryWinsForRefreshToken() throws {
        let raw = """
        {
          "https://auth.x.ai::old": {"key": "old", "expires_at": "2023-01-01T00:00:00Z", "refresh_token": "r-old"},
          "https://auth.x.ai::fresh": {"key": "fresh", "expires_at": "2024-01-01T00:00:00Z", "refresh_token": "r-fresh"}
        }
        """
        let session = try TokenRefresh.refreshable(kind: .grok, raw: raw, now: fixedNow)
        #expect(session.refreshToken == "r-fresh")
    }

    @Test func antigravityBlobRoundTripsThroughTokenParsingAndRefreshable() throws {
        let expires = fixedNow.addingTimeInterval(3600)
        let blob = CredentialBlob.encode(
            OAuthTokens(accessToken: "ya29.a", refreshToken: "1//r", expiresAt: expires),
            kind: .antigravity
        )
        let creds = try TokenParsing.antigravity(blob)
        #expect(creds.accessToken == "ya29.a")
        #expect(creds.expiresAt == expires)

        let session = try TokenRefresh.refreshable(kind: .antigravity, raw: blob)
        #expect(session.refreshToken == "1//r")
        #expect(session.expiresAt == expires)
        #expect(TokenRefresh.needsRefresh(kind: .antigravity, raw: blob, now: expires))
    }

    @Test func antigravityNanosecondExpiryTriggersNeedsRefresh() throws {
        let raw = """
        {
          "auth_method": "consumer",
          "token": {
            "access_token": "ya29.old",
            "refresh_token": "1//keep-me",
            "expiry": "2023-11-14T22:13:50.401313738Z"
          }
        }
        """
        #expect(TokenRefresh.needsRefresh(kind: .antigravity, raw: raw, now: fixedNow))
    }

    @Test func antigravityRefreshPreservesRefreshTokenWhenGoogleOmitsIt() async throws {
        let raw = CredentialBlob.antigravity(
            OAuthTokens(accessToken: "ya29.old", refreshToken: "1//keep-me", expiresAt: fixedNow)
        )
        let spy = TransportSpy([
            .success(status: 200, body: Data(#"{"access_token":"ya29.new","expires_in":3600}"#.utf8)),
        ])
        let updated = try await TokenRefresh.refresh(
            kind: .antigravity,
            raw: raw,
            transport: spy.handle,
            now: fixedNow,
            antigravityClientSecret: "test-secret"
        )
        let updatedBlob = try #require(updated)
        let creds = try TokenParsing.antigravity(updatedBlob)
        #expect(creds.accessToken == "ya29.new")
        #expect(creds.expiresAt == fixedNow.addingTimeInterval(3600))

        let session = try TokenRefresh.refreshable(kind: .antigravity, raw: updatedBlob)
        #expect(session.refreshToken == "1//keep-me")

        let sent = spy.requests.first!
        #expect(sent.url?.absoluteString == "https://oauth2.googleapis.com/token")
        let form = String(decoding: sent.httpBody!, as: UTF8.self)
        #expect(form.contains("grant_type=refresh_token"))
        #expect(form.contains("client_secret=test-secret"))
    }

    @Test func antigravityRefreshWithoutClientSecretReturnsNilWithoutNetwork() async throws {
        let raw = CredentialBlob.antigravity(
            OAuthTokens(accessToken: "ya29.old", refreshToken: "1//keep-me", expiresAt: fixedNow)
        )
        let spy = TransportSpy([.success(status: 200, body: Data())])
        let updated = try await TokenRefresh.refresh(
            kind: .antigravity,
            raw: raw,
            transport: spy.handle,
            now: fixedNow,
            antigravityClientSecret: nil
        )
        #expect(updated == nil)
        #expect(spy.callCount == 0)
    }
}
