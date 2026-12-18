import Foundation
import Testing
@testable import LilAgents

@Suite struct IPhoneTokenHandoffTests {
    @Test func itemIdentityMatchesUsageCore() {
        #expect(IPhoneTokenHandoff.accessGroup == "S74M2P6469.group.com.wandity.lilagents")
        #expect(IPhoneTokenHandoff.service("claude") == "com.wandity.lilagents.token.claude")
        #expect(IPhoneTokenHandoff.service("grok") == "com.wandity.lilagents.token.grok")
        #expect(IPhoneTokenHandoff.service("codex") == "com.wandity.lilagents.token.codex")
        #expect(IPhoneTokenHandoff.service("antigravity") == "com.wandity.lilagents.token.antigravity")
    }

    @Test func disableDoesNotDelete() {
        #expect(IPhoneTokenHandoff.action(enabled: false, cliBlob: "x") == .skip)
    }

    @Test func missingCLIBlobDoesNotDelete() {
        #expect(IPhoneTokenHandoff.action(enabled: true, cliBlob: nil) == .skip)
        #expect(IPhoneTokenHandoff.action(enabled: true, cliBlob: "") == .skip)
    }

    @Test func presentCLIBlobUpserts() {
        #expect(IPhoneTokenHandoff.action(enabled: true, cliBlob: "{\"a\":1}") == .upsert("{\"a\":1}"))
    }

    @Test func disabledShortCircuitsBeforeReadingOrSaving() {
        var readCount = 0
        var saveCount = 0
        let error = IPhoneTokenHandoff.performSync(
            enabled: false,
            readBlob: { _ in
                readCount += 1
                return "{\"token\":\"secret\"}"
            },
            saveBlob: { _, _ in
                saveCount += 1
            }
        )
        #expect(error == nil)
        #expect(readCount == 0)
        #expect(saveCount == 0)
    }

    @Test func midSyncDisableAbortsBeforeKeychainWrite() {
        var stillCurrent = true
        var readNames: [String] = []
        var savedNames: [String] = []
        let error = IPhoneTokenHandoff.performSync(
            enabled: true,
            shouldContinue: { stillCurrent },
            readBlob: { name in
                readNames.append(name)
                // Simulate the user turning handoff off while reading the first provider.
                stillCurrent = false
                return "{\"token\":\"secret\"}"
            },
            saveBlob: { name, _ in
                savedNames.append(name)
            }
        )
        #expect(error == nil)
        #expect(readNames == ["claude"])
        #expect(savedNames.isEmpty)
    }

    @Test func decodeKeychainOutputDecodesHexPayload() {
        let json = "{\"claudeAiOauth\":{\"accessToken\":\"abc\"}}"
        let hex = Data(json.utf8).map { String(format: "%02x", $0) }.joined()
        #expect(IPhoneTokenHandoff.decodeKeychainOutput(Data(hex.utf8)) == json)
        #expect(IPhoneTokenHandoff.decodeKeychainOutput(Data(json.utf8)) == json)
    }
}
