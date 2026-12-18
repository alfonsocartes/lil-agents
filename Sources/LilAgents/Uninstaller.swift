import AppKit
import Darwin
import ServiceManagement
import Synchronization

/// Fully reverses lil agents' footprint on the machine: CLI hooks, the
/// launch-at-login registration, the stay-awake sudoers rule (and the
/// disablesleep flag if it's on), and the app's support directory. Triggered
/// from the Uninstall action in Settings after a native confirmation dialog
/// (the confirmation is SwiftUI's, so this
/// runs only once the user has already confirmed). Never crashes — every step
/// is best-effort and logs/surfaces failures without aborting the remaining
/// steps, so a partially-broken install can still be cleaned up.
@MainActor
enum Uninstaller {
    private struct ProcessResult: Sendable {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private static var isRunning = false
    private static let processQueue = DispatchQueue(
        label: "com.lilagents.uninstaller-process",
        qos: .utility
    )

    private static let pmsetPath = "/usr/bin/pmset"
    private static let sudoersPath = "/etc/sudoers.d/lilagents"
    /// Pre-rename path of the same rule. Removed here too — a machine that
    /// upgraded but never re-enabled stay-awake still has it, and leaving a
    /// root-owned NOPASSWD rule behind on uninstall is a security problem.
    private static let legacySudoersPath = "/etc/sudoers.d/agentdeck"

    // MARK: - Entry point

    /// Performs the full uninstall and terminates the app. The confirmation is
    /// owned by SwiftUI now (a `.confirmationDialog` in Settings), so this is
    /// only ever called after the user has confirmed.
    static func performUninstall() {
        guard !isRunning else { return }
        isRunning = true
        Task { @MainActor in
            defer { isRunning = false }
            await performUninstallAsync()
        }
    }

    private static func performUninstallAsync() async {
        var issues: [String] = []

        IPhoneTokenHandoff.sync(enabled: false)

        do {
            try HookInstaller.uninstall()
        } catch {
            let message = "Failed to remove CLI hooks: \(error.localizedDescription)"
            NSLog("Uninstaller: \(message)")
            issues.append(message)
        }

        do {
            // Only `.enabled`/`.requiresApproval` have anything to remove.
            // `.notRegistered` is already clean, and `.notFound` means we're
            // running unbundled — unregistering either would just throw and
            // report a failure that isn't one.
            let status = SMAppService.mainApp.status
            if status == .enabled || status == .requiresApproval {
                try await SMAppService.mainApp.unregister()
            }
        } catch {
            let message = "Failed to remove login item: \(error.localizedDescription)"
            NSLog("Uninstaller: \(message)")
            issues.append(message)
        }

        if let message = await revertStayAwake() {
            NSLog("Uninstaller: \(message)")
            issues.append(message)
        }

        do {
            if FileManager.default.fileExists(atPath: LilAgents.supportDir.path) {
                try FileManager.default.removeItem(at: LilAgents.supportDir)
            }
            // Normally already gone — launch migrates it into the directory
            // above — but a migration that failed must not leave the old
            // directory (token included) behind on a full uninstall.
            if FileManager.default.fileExists(atPath: LilAgents.legacySupportDir.path) {
                try FileManager.default.removeItem(at: LilAgents.legacySupportDir)
            }
        } catch {
            let message = "Failed to remove support files: \(error.localizedDescription)"
            NSLog("Uninstaller: \(message)")
            issues.append(message)
        }

        // So a later reinstall is treated as a fresh first launch and shows
        // the "start at login?" prompt again — otherwise the flag survives in
        // Preferences (it's not under LilAgents.supportDir) and the prompt
        // never fires.
        LoginItemController.forgetFirstLaunchPrompt()

        if !issues.isEmpty {
            showIssuesAlert(issues)
        }

        showFinalAlertAndQuit()
    }

    /// Turns off `disablesleep` if currently on, and removes the sudoers
    /// NOPASSWD rule StayAwakeController installed — under either its current
    /// or its pre-rename path — mirroring its install mechanism (a single
    /// AppleScript "with administrator privileges" prompt covering all of it).
    /// Idempotent: does nothing (and prompts nothing) if none is present.
    /// Returns a non-nil message on failure.
    private static func revertStayAwake() async -> String? {
        let existingSudoersPaths = [sudoersPath, legacySudoersPath].filter {
            FileManager.default.fileExists(atPath: $0)
        }
        let isAwake = await readSleepDisabled()
        guard !existingSudoersPaths.isEmpty || isAwake else { return nil }

        var commands: [String] = []
        if isAwake { commands.append("\(pmsetPath) -a disablesleep 0") }
        if !existingSudoersPaths.isEmpty {
            commands.append("/bin/rm -f \(existingSudoersPaths.joined(separator: " "))")
        }

        let shellCommand = commands.joined(separator: " && ")
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"

        let result = await runProcessAsync("/usr/bin/osascript", ["-e", script])
        guard result.status == 0 else {
            return "Failed to revert stay-awake settings: \(result.stderr.isEmpty ? "cancelled or failed" : result.stderr)"
        }
        return nil
    }

    // MARK: - Alerts

    private static func showIssuesAlert(_ issues: [String]) {
        let alert = NSAlert()
        alert.messageText = "Some cleanup steps failed"
        alert.informativeText = issues.joined(separator: "\n")
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Continue")
        alert.runModal()
    }

    private static func showFinalAlertAndQuit() {
        let alert = NSAlert()
        alert.messageText = "lil agents is ready to be removed"
        alert.informativeText = "The app will now quit and reveal itself in Finder — drag it to the Trash to finish."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()

        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        NSApp.terminate(nil)
    }

    // MARK: - State + process helpers (mirrors StayAwakeController's mechanism)

    /// Parses `pmset -g` for a `SleepDisabled  1` (or `0`/absent) line.
    private static func readSleepDisabled() async -> Bool {
        let result = await runProcessAsync(pmsetPath, ["-g"])
        guard result.status == 0 else { return false }
        for line in result.stdout.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("SleepDisabled") {
                return trimmed.hasSuffix("1")
            }
        }
        return false
    }

    private static func runProcessAsync(_ path: String, _ args: [String]) async -> ProcessResult {
        await withCheckedContinuation { continuation in
            processQueue.async {
                continuation.resume(returning: runProcess(path, args))
            }
        }
    }

    nonisolated private static func runProcess(_ path: String, _ args: [String]) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription)
        }

        let errFD = errPipe.fileHandleForReading.fileDescriptor
        let errBox = Mutex<Data>(Data())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = readAll(fd: errFD)
            errBox.withLock { $0 = data }
            group.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        let errData = withExtendedLifetime(errPipe) {
            errBox.withLock { $0 }
        }

        return ProcessResult(
            status: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }

    nonisolated private static func readAll(fd: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                data.append(buffer, count: n)
            } else if n == -1 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        return data
    }
}
