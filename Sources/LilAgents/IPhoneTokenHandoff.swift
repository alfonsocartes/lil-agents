import Foundation
import Observation
import Security
import Synchronization

/// Copies CLI credential blobs into the same iCloud Keychain items the
/// iPhone app reads. Opt-in via Settings. Strings must match
/// `UsageCore.KeychainTokenStore`.
enum IPhoneTokenHandoff {
    /// Wandity Ltd team + the iOS keychain-access-groups suffix.
    static let accessGroup = "S74M2P6469.group.com.wandity.lilagents"

    /// Observable state holder so SwiftUI views (e.g. `SettingsView`) re-render
    /// reactively when a background handoff sync updates `lastError`.
    @MainActor
    @Observable
    final class State {
        var lastError: String?
    }

    @MainActor static let state = State()

    @MainActor static var lastError: String? {
        get { state.lastError }
        set { state.lastError = newValue }
    }

    private static let syncGenerationStorage = Mutex<UInt64>(0)

    private static func currentGeneration() -> UInt64 {
        syncGenerationStorage.withLock { $0 }
    }

    private static func advanceGeneration() -> UInt64 {
        syncGenerationStorage.withLock { value in
            value &+= 1
            return value
        }
    }

    enum SyncAction: Equatable, Sendable {
        case skip
        case upsert(String)
    }

    static func service(_ name: String) -> String {
        "com.wandity.lilagents.token.\(name)"
    }

    /// iPhone sign-in uses these same items; disable/uninstall must not wipe them.
    static func action(enabled: Bool, cliBlob: String?) -> SyncAction {
        guard enabled, let cliBlob, !cliBlob.isEmpty else { return .skip }
        return .upsert(cliBlob)
    }

    @MainActor
    static func sync(enabled: Bool) {
        let generation = advanceGeneration()
        state.lastError = nil

        // Short-circuit BEFORE reading any CLI credentials or spawning
        // `/usr/bin/security`, so disabling the toggle or running Uninstaller
        // never touches credentials or launches a subprocess.
        guard enabled else { return }

        Task.detached(priority: .utility) {
            let errorMessage = performSync(
                enabled: true,
                shouldContinue: { currentGeneration() == generation }
            )
            await MainActor.run {
                guard currentGeneration() == generation else { return }
                state.lastError = errorMessage
            }
        }
    }

    /// Synchronous handoff pass executed off the main actor. Exposed internally
    /// with injectable seams so unit tests can verify the disabled
    /// short-circuit and mid-sync cancellation without touching disk or Keychain.
    internal static func performSync(
        enabled: Bool,
        shouldContinue: () -> Bool = { true },
        readBlob: (String) -> String? = readCLIBlob,
        saveBlob: (String, String) throws -> Void = save
    ) -> String? {
        guard enabled, shouldContinue() else { return nil }
        var errorMessage: String?
        for name in ["claude", "grok", "codex", "antigravity"] {
            guard shouldContinue() else { return nil }
            let blob = readBlob(name)
            guard shouldContinue() else { return nil }
            switch action(enabled: enabled, cliBlob: blob) {
            case .skip:
                continue
            case .upsert(let raw):
                guard shouldContinue() else { return nil }
                do {
                    try saveBlob(name, raw)
                } catch {
                    errorMessage = "Couldn’t write to iCloud Keychain. Use a signed lil agents build (not `swift run`) and turn on iCloud Keychain for this Mac."
                }
            }
        }
        return errorMessage
    }

    private static func readCLIBlob(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch name {
        case "claude":
            let file = home.appendingPathComponent(".claude/.credentials.json")
            if let data = try? Data(contentsOf: file),
               let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return text
            }
            return claudeKeychainBlob()
        case "grok":
            let url = GrokCLIHome.resolve(homeDirectory: home).appendingPathComponent("auth.json")
            return stringContents(url)
        case "codex":
            let url = home.appendingPathComponent(".codex/auth.json")
            return stringContents(url)
        case "antigravity":
            let url = home.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
            return stringContents(url)
        default:
            return nil
        }
    }

    private static func stringContents(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return nil }
        return text
    }

    private static func claudeKeychainBlob() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-w", "-s", "Claude Code-credentials"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }

        // Watchdog: bound the wait so a hung `security` subprocess can never
        // deadlock the background handoff task.
        let timedOut = Mutex(false)
        let timeout = DispatchWorkItem {
            if process.isRunning {
                timedOut.withLock { $0 = true }
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }

        // Drain stdout BEFORE waitUntilExit() so a >64KB blob cannot fill the
        // pipe buffer and deadlock the child.
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard !timedOut.withLock({ $0 }), process.terminationStatus == 0 else { return nil }
        return decodeKeychainOutput(data)
    }

    /// Parses stdout from `security find-generic-password -w`, hex-decoding
    /// when `security` falls back to a hex dump for non-printable payloads
    /// (matching `ClaudeUsageFetcher.defaultKeychainRead()`).
    internal static func decodeKeychainOutput(_ data: Data) -> String? {
        let trimmed = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        if !trimmed.hasPrefix("{"), trimmed.allSatisfy({ $0.isHexDigit }) {
            guard let decoded = hexDecode(trimmed),
                  let text = String(data: decoded, encoding: .utf8)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty
            else { return nil }
            return text
        }
        return trimmed
    }

    private static func hexDecode(_ hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let nextIndex = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<nextIndex], radix: 16) else { return nil }
            data.append(byte)
            index = nextIndex
        }
        return data
    }

    private static func save(_ name: String, raw: String) throws {
        let query = baseQuery(name)
        let attributes: [String: Any] = [kSecValueData as String: Data(raw.utf8)]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return }
        // A failed add after delete-first used to leave the iPhone item gone.
        guard updated == errSecItemNotFound else { throw KeychainWriteError(status: updated) }
        var add = query
        add[kSecValueData as String] = Data(raw.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainWriteError(status: added) }
    }

    private static func baseQuery(_ name: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service(name),
            kSecAttrAccount as String: name,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: true,
        ]
    }
}

private struct KeychainWriteError: Error {
    var status: OSStatus
}
