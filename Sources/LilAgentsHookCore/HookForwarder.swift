import Darwin
import Foundation

/// Native hook forwarder for lil agents.
///
/// Replaces the bash + `ps` + `python3` + `curl` pipeline in `forward-event.sh`
/// with a single fast binary (zero subprocesses outside tmux).
///
/// Usage: `lilagents-hook <tool> <event> <port> <token_path>`
public enum HookForwarder {
    static let maxStdinBytes = 1_048_576
    static let maxAncestorDepth = 32

    static let untrustedKeys: [String] = [
        "agent_pid", "headless", "tty",
        "terminal", "wezterm_pane", "wezterm_socket", "wezterm_exe",
        "tmux_pane", "tmux_socket", "tmux_host", "host_tty",
    ]

    static let keepKeys: Set<String> = [
        "tool", "event", "session_id", "cwd", "tty",
        "notification_type", "reason", "agent_pid", "headless",
        "terminal", "wezterm_pane", "wezterm_socket", "wezterm_exe",
        "tmux_pane", "tmux_socket", "tmux_host", "host_tty",
    ]

    public struct Ownership: Equatable, Sendable {
        public var agentPID: Int32?
        public var tty: String?
        public var headless: Bool

        public init(agentPID: Int32? = nil, tty: String? = nil, headless: Bool = false) {
            self.agentPID = agentPID
            self.tty = tty
            self.headless = headless
        }
    }

    public struct TerminalInfo: Equatable, Sendable {
        public var terminal: String?
        public var weztermPane: String?
        public var weztermSocket: String?
        public var weztermExe: String?
        public var tmuxPane: String?
        public var tmuxSocket: String?
        public var tmuxHost: String?
        public var hostTTY: String?

        public init(
            terminal: String? = nil,
            weztermPane: String? = nil,
            weztermSocket: String? = nil,
            weztermExe: String? = nil,
            tmuxPane: String? = nil,
            tmuxSocket: String? = nil,
            tmuxHost: String? = nil,
            hostTTY: String? = nil
        ) {
            self.terminal = terminal
            self.weztermPane = weztermPane
            self.weztermSocket = weztermSocket
            self.weztermExe = weztermExe
            self.tmuxPane = tmuxPane
            self.tmuxSocket = tmuxSocket
            self.tmuxHost = tmuxHost
            self.hostTTY = hostTTY
        }
    }

    public static func main() {
        let args = CommandLine.arguments
        guard args.count >= 5 else {
            fputs("usage: lilagents-hook <tool> <event> <port> <token_path>\n", stderr)
            exit(1)
        }

        var tool = args[1]
        let event = args[2]
        guard let port = UInt16(args[3]), port > 0 else {
            exit(0)
        }
        let tokenPath = args[4]

        // Drain stdin BEFORE any work so a payload larger than the 64KB pipe
        // buffer never blocks the calling CLI's write(). If stdin is an
        // interactive terminal, treat stdin as empty (matching forward-event.sh)
        // instead of blocking or failing.
        let stdinData = readStdinIfPiped(limit: maxStdinBytes)

        // Antigravity expects a protojson response on stdout for lifecycle hooks.
        if let response = antigravityStdout(tool: tool, event: event) {
            fputs(response, stdout)
            fflush(stdout)
        }

        // Grok dual-fires Claude-compat hooks. Retag via GROK_HOOK_EVENT, not
        // GROK_SESSION_ID (a nested `claude` spawned from Grok might inherit it).
        if !envValue("GROK_HOOK_EVENT").isEmpty {
            tool = "grok"
        }

        let ownership = resolveOwnership(for: tool)
        let terminalInfo = detectTerminal()

        guard let payload = buildPayload(
            stdinData: stdinData,
            tool: tool,
            event: event,
            ownership: ownership,
            terminalInfo: terminalInfo
        ) else {
            exit(0)
        }

        let token = readToken(atPath: tokenPath)
        _ = postEvent(payload: payload, port: port, token: token)
        exit(0)
    }

    // MARK: - Stdin & Antigravity response

    static func antigravityStdout(tool: String, event: String) -> String? {
        guard tool == "antigravity" else { return nil }
        switch event {
        case "Stop":
            return "{\"decision\":\"\"}\n"
        case "PreToolUse":
            return nil
        default:
            return "{}\n"
        }
    }

    static func readStdinIfPiped(
        fd: Int32 = STDIN_FILENO,
        limit: Int = maxStdinBytes,
        isTTY: (Int32) -> Bool = { Darwin.isatty($0) != 0 }
    ) -> Data {
        if isTTY(fd) {
            return Data()
        }
        return readFD(fd, limit: limit)
    }

    static func readFD(_ fd: Int32, limit: Int) -> Data {
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                let remaining = limit - result.count
                if remaining > 0 {
                    result.append(chunk, count: min(n, remaining))
                }
                // Continue draining past `limit` so the caller never gets SIGPIPE.
            } else if n == -1 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        return result
    }

    // MARK: - libproc / sysctl process inspection

    static func bsdInfo(pid: Int32) -> proc_bsdinfo? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expected)
        guard got == expected else { return nil }
        return info
    }

    /// Reads the process's `argv[0]` via `KERN_PROCARGS2`, preserving the
    /// launch symlink name (e.g. `~/.local/bin/claude` rather than the
    /// resolved `.../versions/2.1.347` binary path that `proc_pidpath` returns).
    static func processArgv0(pid: Int32) -> String? {
        guard pid > 1 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard Darwin.sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard Darwin.sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return nil
        }
        return parseArgv0(fromProcArgs2: Array(buffer.prefix(size)))
    }

    /// Parses `argv[0]` from a raw `KERN_PROCARGS2` buffer:
    /// `[4-byte argc][exec_path\0][padding \0...][argv[0]\0]...`
    static func parseArgv0(fromProcArgs2 bytes: [UInt8]) -> String? {
        let headerSize = MemoryLayout<Int32>.size
        guard bytes.count > headerSize else { return nil }
        let argc = bytes.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc > 0 else { return nil }

        var index = headerSize
        // Skip null-terminated exec_path.
        while index < bytes.count && bytes[index] != 0 {
            index += 1
        }
        guard index < bytes.count else { return nil }

        // Skip one or more null padding bytes between exec_path and argv[0].
        while index < bytes.count && bytes[index] == 0 {
            index += 1
        }
        guard index < bytes.count else { return nil }

        let start = index
        while index < bytes.count && bytes[index] != 0 {
            index += 1
        }
        guard index > start else { return nil }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    static func processPath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(len)).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    static func processComm(from info: proc_bsdinfo) -> String {
        withUnsafeBytes(of: info.pbi_comm) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    static func basename(of path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if let slash = trimmed.lastIndex(of: "/") {
            return String(trimmed[trimmed.index(after: slash)...])
        }
        return trimmed
    }

    static func processBasename(pid: Int32, info: proc_bsdinfo) -> String {
        if let argv0 = processArgv0(pid: pid), !argv0.isEmpty {
            return basename(of: argv0)
        }
        if let path = processPath(pid: pid), !path.isEmpty {
            return basename(of: path)
        }
        return processComm(from: info)
    }

    /// Candidate basenames for a process, ordered `argv[0]` first so symlinked
    /// CLIs (e.g. `~/.local/bin/claude`, Homebrew `codex`) match by launch name,
    /// followed by `proc_pidpath` basename, falling back to `pbi_comm`.
    static func processCandidateBasenames(pid: Int32, info: proc_bsdinfo) -> [String] {
        var names: [String] = []
        if let argv0 = processArgv0(pid: pid), !argv0.isEmpty {
            names.append(basename(of: argv0))
        }
        if let path = processPath(pid: pid), !path.isEmpty {
            let pathBase = basename(of: path)
            if !names.contains(pathBase) {
                names.append(pathBase)
            }
        }
        if names.isEmpty {
            let comm = processComm(from: info)
            if !comm.isEmpty {
                names.append(comm)
            }
        }
        return names
    }

    private static func controllingTTY(from info: proc_bsdinfo) -> (tty: String?, headless: Bool) {
        let tdev = dev_t(bitPattern: info.e_tdev)
        if tdev == -1 {
            return (nil, true)
        }
        guard let cName = devname(tdev, mode_t(S_IFCHR)) else {
            return (nil, false)
        }
        let name = String(cString: cName)
        if name.isEmpty || name == "??" {
            return (nil, true)
        }
        return (name.hasPrefix("/dev/") ? name : "/dev/\(name)", false)
    }

    // MARK: - Ownership resolution

    static func ownerMatchName(for tool: String) -> String? {
        switch tool {
        case "claude": return "claude"
        case "codex": return "codex"
        case "grok": return "grok"
        case "antigravity": return "agy"
        default: return nil
        }
    }

    static func isMatchingOwner(basename: String, ownerMatch: String) -> Bool {
        basename == ownerMatch || basename == "node" || basename == "bun" || basename == "deno"
    }

    static func resolveOwnership(for tool: String) -> Ownership {
        let ownerMatch = ownerMatchName(for: tool)

        if let ownerMatch {
            var pid = Darwin.getppid()
            var depth = 0
            while pid > 1 && depth < maxAncestorDepth {
                guard let info = bsdInfo(pid: pid) else { break }
                let candidates = processCandidateBasenames(pid: pid, info: info)
                if candidates.contains(where: { isMatchingOwner(basename: $0, ownerMatch: ownerMatch) }) {
                    let (tty, headless) = controllingTTY(from: info)
                    return Ownership(agentPID: pid, tty: tty, headless: headless)
                }
                let nextPID = Int32(bitPattern: info.pbi_ppid)
                if nextPID == pid { break }
                pid = nextPID
                depth += 1
            }
        }

        // Owner unidentified: report first ancestor's controlling TTY without
        // claiming agent_pid or headless.
        var pid = Darwin.getppid()
        var depth = 0
        while pid > 1 && depth < maxAncestorDepth {
            guard let info = bsdInfo(pid: pid) else { break }
            let (tty, _) = controllingTTY(from: info)
            if let tty {
                return Ownership(agentPID: nil, tty: tty, headless: false)
            }
            let nextPID = Int32(bitPattern: info.pbi_ppid)
            if nextPID == pid { break }
            pid = nextPID
            depth += 1
        }

        return Ownership()
    }

    // MARK: - Terminal detection

    private static func envValue(_ name: String) -> String {
        guard let ptr = getenv(name) else { return "" }
        return String(cString: ptr)
    }

    private static func nonEmpty(_ value: String) -> String? {
        value.isEmpty ? nil : value
    }

    private static func detectTerminal() -> TerminalInfo {
        var info = TerminalInfo()
        let tmux = envValue("TMUX")

        if !tmux.isEmpty {
            info.terminal = "tmux"
            if let comma = tmux.firstIndex(of: ",") {
                info.tmuxSocket = nonEmpty(String(tmux[..<comma]))
            } else {
                info.tmuxSocket = tmux
            }
            let tmuxPane = envValue("TMUX_PANE")
            info.tmuxPane = nonEmpty(tmuxPane)

            var sessionID = ""
            if !tmuxPane.isEmpty {
                sessionID = runTmux(["display-message", "-p", "-t", tmuxPane, "#{session_id}"])
            }
            let listArgs: [String] = sessionID.isEmpty
                ? ["list-clients", "-F", "#{client_pid} #{client_tty} #{client_termname}"]
                : ["list-clients", "-t", sessionID, "-F", "#{client_pid} #{client_tty} #{client_termname}"]
            let clientsOut = runTmux(listArgs)
            if let firstLine = clientsOut.split(separator: "\n").first {
                let parts = firstLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
                let clientPIDStr = parts.count > 0 ? String(parts[0]) : ""
                let clientTTYRaw = parts.count > 1 ? String(parts[1]) : ""
                let clientTermname = parts.count > 2 ? String(parts[2]) : ""

                if let clientPID = Int32(clientPIDStr), clientPID > 1 {
                    info.tmuxHost = detectTmuxHost(startingAt: clientPID)
                }
                if info.tmuxHost == nil {
                    switch clientTermname {
                    case "xterm-ghostty": info.tmuxHost = "ghostty"
                    case "wezterm": info.tmuxHost = "wezterm"
                    default: break
                    }
                }
                if info.tmuxHost == "iterm2" || info.tmuxHost == "apple_terminal" {
                    if !clientTTYRaw.isEmpty && clientTTYRaw != "??" {
                        info.hostTTY = clientTTYRaw.hasPrefix("/dev/") ? clientTTYRaw : "/dev/\(clientTTYRaw)"
                    }
                }
            }
            return info
        }

        let termProgram = envValue("TERM_PROGRAM")
        switch termProgram {
        case "iTerm.app":
            info.terminal = "iterm2"
        case "Apple_Terminal":
            info.terminal = "apple_terminal"
        case "WezTerm":
            info.terminal = "wezterm"
            info.weztermPane = nonEmpty(envValue("WEZTERM_PANE"))
            info.weztermSocket = nonEmpty(envValue("WEZTERM_UNIX_SOCKET"))
            info.weztermExe = nonEmpty(envValue("WEZTERM_EXECUTABLE"))
        case "ghostty":
            info.terminal = "ghostty"
        default:
            if !envValue("GHOSTTY_RESOURCES_DIR").isEmpty {
                info.terminal = "ghostty"
            } else if !envValue("WEZTERM_PANE").isEmpty {
                info.terminal = "wezterm"
                info.weztermPane = nonEmpty(envValue("WEZTERM_PANE"))
                info.weztermSocket = nonEmpty(envValue("WEZTERM_UNIX_SOCKET"))
                info.weztermExe = nonEmpty(envValue("WEZTERM_EXECUTABLE"))
            }
        }
        return info
    }

    private static func detectTmuxHost(startingAt startPID: Int32) -> String? {
        var pid = startPID
        var depth = 0
        while pid > 1 && depth < maxAncestorDepth {
            guard let info = bsdInfo(pid: pid) else { break }
            let comm = processPath(pid: pid) ?? processArgv0(pid: pid) ?? processComm(from: info)
            if comm.contains("iTerm2") || comm.contains("iTerm") {
                return "iterm2"
            }
            if comm.contains("Terminal") {
                return "apple_terminal"
            }
            if comm.contains("WezTerm") || comm.contains("wezterm") {
                return "wezterm"
            }
            if comm.contains("Ghostty") || comm.contains("ghostty") {
                return "ghostty"
            }
            let nextPID = Int32(bitPattern: info.pbi_ppid)
            if nextPID == pid { break }
            pid = nextPID
            depth += 1
        }
        return nil
    }

    private static func runTmux(_ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["tmux"] + arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ""
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return "" }
        return (String(data: data, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - JSON merge & filter

    static func buildPayload(
        stdinData: Data,
        tool: String,
        event: String,
        ownership: Ownership,
        terminalInfo: TerminalInfo
    ) -> Data? {
        var data: [String: Any] = [:]
        if !stdinData.isEmpty,
           let parsed = try? JSONSerialization.jsonObject(with: stdinData) as? [String: Any] {
            data = parsed
        }

        // Strip untrusted fields before mapping/overlaying.
        for key in untrustedKeys {
            data.removeValue(forKey: key)
        }

        // Grok camelCase aliases (do not overwrite existing snake_case).
        if data["session_id"] == nil, let value = data["sessionId"] {
            data["session_id"] = value
        }
        if data["notification_type"] == nil, let value = data["notificationType"] {
            data["notification_type"] = value
        }

        // Antigravity camelCase aliases (do not overwrite existing snake_case).
        if data["session_id"] == nil, let value = data["conversationId"] {
            data["session_id"] = value
        }
        let hasCwd = (data["cwd"] as? String).map { !$0.isEmpty } ?? (data["cwd"] != nil && !(data["cwd"] is NSNull))
        if !hasCwd,
           let paths = data["workspacePaths"] as? [Any],
           let first = paths.first as? String {
            data["cwd"] = first
        }
        if data["reason"] == nil, let value = data["terminationReason"] {
            data["reason"] = value
        }

        data["tool"] = tool
        data["event"] = event
        if let tty = ownership.tty, !tty.isEmpty {
            data["tty"] = tty
        }
        if let pid = ownership.agentPID, pid > 1 {
            data["agent_pid"] = Int(pid)
        }
        if ownership.headless {
            data["headless"] = true
        }

        if let v = terminalInfo.terminal { data["terminal"] = v }
        if let v = terminalInfo.weztermPane { data["wezterm_pane"] = v }
        if let v = terminalInfo.weztermSocket { data["wezterm_socket"] = v }
        if let v = terminalInfo.weztermExe { data["wezterm_exe"] = v }
        if let v = terminalInfo.tmuxPane { data["tmux_pane"] = v }
        if let v = terminalInfo.tmuxSocket { data["tmux_socket"] = v }
        if let v = terminalInfo.tmuxHost { data["tmux_host"] = v }
        if let v = terminalInfo.hostTTY { data["host_tty"] = v }

        let filtered = data.filter { keepKeys.contains($0.key) }
        return try? JSONSerialization.data(withJSONObject: filtered, options: [])
    }

    // MARK: - Token & HTTP POST over loopback socket

    static func readToken(atPath path: String) -> String {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            return ""
        }
        var trimmed = raw
        while let last = trimmed.last, last == "\n" || last == "\r" {
            trimmed.removeLast()
        }
        return trimmed
    }

    @discardableResult
    static func postEvent(payload: Data, port: UInt16, token: String) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) == 1 else { return false }

        let flags = Darwin.fcntl(fd, F_GETFL)
        guard flags != -1, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
            return false
        }

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { return false }
            let deadline = ProcessInfo.processInfo.systemUptime + 2.0
            while true {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                let remainingMs = Int32(max(0, min(2000, ceil(remaining * 1000))))
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pollResult = Darwin.poll(&pfd, 1, remainingMs)
                if pollResult == -1 && errno == EINTR {
                    if remainingMs == 0 { return false }
                    continue
                }
                guard pollResult > 0 else { return false }
                break
            }
            var soErr: Int32 = 0
            var soErrLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soErrLen) == 0,
                  soErr == 0 else {
                return false
            }
        }

        guard Darwin.fcntl(fd, F_SETFL, flags) != -1 else { return false }

        let header =
            "POST /event HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "Content-Type: application/json\r\n" +
            "X-LilAgents-Token: \(token)\r\n" +
            "Content-Length: \(payload.count)\r\n" +
            "Connection: close\r\n" +
            "\r\n"

        var request = Data(header.utf8)
        request.append(payload)

        let sent = request.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            var offset = 0
            while offset < rawBuffer.count {
                let n = Darwin.send(fd, base.advanced(by: offset), rawBuffer.count - offset, 0)
                if n > 0 {
                    offset += n
                } else if n == -1 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard sent else { return false }

        var responseBuffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let n = Darwin.recv(fd, &responseBuffer, responseBuffer.count, 0)
            if n > 0 { continue }
            if n == -1 && errno == EINTR { continue }
            break
        }
        return true
    }
}
