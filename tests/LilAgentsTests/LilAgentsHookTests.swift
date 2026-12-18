import Darwin
import Foundation
import Synchronization
import Testing
@testable import LilAgentsHookCore

@Suite struct LilAgentsHookTests {
    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func buildPayloadFiltersToKeepKeysAndStripsUntrustedFields() throws {
        let stdin = try JSONSerialization.data(withJSONObject: [
            "session_id": "sess-1",
            "cwd": "/tmp/project",
            "notification_type": "idle_prompt",
            "reason": "done",
            "tool_input": ["command": "echo hi"],
            "prompt": "very long prompt",
            "agent_pid": 99999,
            "headless": true,
            "tty": "/dev/ttys999",
            "terminal": "wezterm",
            "wezterm_pane": "9",
            "wezterm_socket": "/tmp/evil.sock",
            "wezterm_exe": "/tmp/evil",
            "tmux_pane": "%9",
            "tmux_socket": "/tmp/evil-tmux",
            "tmux_host": "iterm2",
            "host_tty": "/dev/ttys888",
        ])

        let payloadData = try #require(HookForwarder.buildPayload(
            stdinData: stdin,
            tool: "claude",
            event: "PreToolUse",
            ownership: HookForwarder.Ownership(agentPID: 4242, tty: "/dev/ttys003", headless: false),
            terminalInfo: HookForwarder.TerminalInfo(terminal: "ghostty")
        ))
        let payload = try decodeJSON(payloadData)

        #expect(payload["tool"] as? String == "claude")
        #expect(payload["event"] as? String == "PreToolUse")
        #expect(payload["session_id"] as? String == "sess-1")
        #expect(payload["cwd"] as? String == "/tmp/project")
        #expect(payload["notification_type"] as? String == "idle_prompt")
        #expect(payload["reason"] as? String == "done")
        #expect(payload["agent_pid"] as? Int == 4242)
        #expect(payload["tty"] as? String == "/dev/ttys003")
        #expect(payload["headless"] == nil)
        #expect(payload["terminal"] as? String == "ghostty")
        #expect(payload["wezterm_pane"] == nil)
        #expect(payload["wezterm_socket"] == nil)
        #expect(payload["wezterm_exe"] == nil)
        #expect(payload["tmux_pane"] == nil)
        #expect(payload["tmux_socket"] == nil)
        #expect(payload["tmux_host"] == nil)
        #expect(payload["host_tty"] == nil)
        #expect(payload["tool_input"] == nil)
        #expect(payload["prompt"] == nil)
    }

    @Test func buildPayloadMapsGrokAndAntigravityCamelCaseAliasesWithoutOverwritingSnakeCase() throws {
        let grokStdin = try JSONSerialization.data(withJSONObject: [
            "sessionId": "grok-1",
            "notificationType": "permission_prompt",
        ])
        let grokPayload = try decodeJSON(try #require(HookForwarder.buildPayload(
            stdinData: grokStdin,
            tool: "grok",
            event: "Notification",
            ownership: HookForwarder.Ownership(),
            terminalInfo: HookForwarder.TerminalInfo()
        )))
        #expect(grokPayload["session_id"] as? String == "grok-1")
        #expect(grokPayload["notification_type"] as? String == "permission_prompt")
        #expect(grokPayload["sessionId"] == nil)
        #expect(grokPayload["notificationType"] == nil)

        let agyStdin = try JSONSerialization.data(withJSONObject: [
            "conversationId": "conv-42",
            "workspacePaths": ["/Users/dev/app", "/Users/dev/other"],
            "terminationReason": "completed",
        ])
        let agyPayload = try decodeJSON(try #require(HookForwarder.buildPayload(
            stdinData: agyStdin,
            tool: "antigravity",
            event: "Stop",
            ownership: HookForwarder.Ownership(agentPID: 777, tty: nil, headless: true),
            terminalInfo: HookForwarder.TerminalInfo()
        )))
        #expect(agyPayload["session_id"] as? String == "conv-42")
        #expect(agyPayload["cwd"] as? String == "/Users/dev/app")
        #expect(agyPayload["reason"] as? String == "completed")
        #expect(agyPayload["headless"] as? Bool == true)
        #expect(agyPayload["conversationId"] == nil)

        let preservedStdin = try JSONSerialization.data(withJSONObject: [
            "session_id": "explicit-id",
            "sessionId": "ignored-grok",
            "conversationId": "ignored-agy",
            "cwd": "/explicit/cwd",
            "workspacePaths": ["/ignored/cwd"],
            "reason": "explicit-reason",
            "terminationReason": "ignored-reason",
            "notification_type": "explicit-notif",
            "notificationType": "ignored-notif",
        ])
        let preserved = try decodeJSON(try #require(HookForwarder.buildPayload(
            stdinData: preservedStdin,
            tool: "antigravity",
            event: "Stop",
            ownership: HookForwarder.Ownership(),
            terminalInfo: HookForwarder.TerminalInfo()
        )))
        #expect(preserved["session_id"] as? String == "explicit-id")
        #expect(preserved["cwd"] as? String == "/explicit/cwd")
        #expect(preserved["reason"] as? String == "explicit-reason")
        #expect(preserved["notification_type"] as? String == "explicit-notif")
    }

    @Test func buildPayloadHandlesEmptyAndInvalidStdin() throws {
        let emptyPayload = try decodeJSON(try #require(HookForwarder.buildPayload(
            stdinData: Data(),
            tool: "claude",
            event: "SessionStart",
            ownership: HookForwarder.Ownership(),
            terminalInfo: HookForwarder.TerminalInfo()
        )))
        #expect(emptyPayload["tool"] as? String == "claude")
        #expect(emptyPayload["event"] as? String == "SessionStart")

        let invalidPayload = try decodeJSON(try #require(HookForwarder.buildPayload(
            stdinData: Data("not-json".utf8),
            tool: "codex",
            event: "Stop",
            ownership: HookForwarder.Ownership(),
            terminalInfo: HookForwarder.TerminalInfo()
        )))
        #expect(invalidPayload["tool"] as? String == "codex")
        #expect(invalidPayload["event"] as? String == "Stop")
    }

    @Test func ttyStdinReturnsEmptyWithoutBlockingAndAntigravityStdoutStillEmits() throws {
        // Keep the write end open so any read() would block forever if isTTY were ignored.
        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        let ttyData = HookForwarder.readStdinIfPiped(
            fd: pipe.fileHandleForReading.fileDescriptor,
            limit: 1024,
            isTTY: { _ in true }
        )
        #expect(ttyData.isEmpty)

        // Non-TTY pipe drains normally and honors limit without SIGPIPE on excess input.
        let dataPipe = Pipe()
        let content = Data("abcdefghij".utf8)
        try dataPipe.fileHandleForWriting.write(content)
        try dataPipe.fileHandleForWriting.close()
        let limited = HookForwarder.readStdinIfPiped(
            fd: dataPipe.fileHandleForReading.fileDescriptor,
            limit: 4,
            isTTY: { _ in false }
        )
        #expect(limited == Data("abcd".utf8))

        // Antigravity protojson responses are emitted regardless of empty/TTY stdin.
        #expect(HookForwarder.antigravityStdout(tool: "antigravity", event: "Stop") == "{\"decision\":\"\"}\n")
        #expect(HookForwarder.antigravityStdout(tool: "antigravity", event: "PreToolUse") == nil)
        #expect(HookForwarder.antigravityStdout(tool: "antigravity", event: "SessionStart") == "{}\n")
        #expect(HookForwarder.antigravityStdout(tool: "claude", event: "Stop") == nil)
    }

    @Test func ownerMatchNameAndMatchingRules() {
        #expect(HookForwarder.ownerMatchName(for: "claude") == "claude")
        #expect(HookForwarder.ownerMatchName(for: "codex") == "codex")
        #expect(HookForwarder.ownerMatchName(for: "grok") == "grok")
        #expect(HookForwarder.ownerMatchName(for: "antigravity") == "agy")
        #expect(HookForwarder.ownerMatchName(for: "unknown") == nil)

        #expect(HookForwarder.isMatchingOwner(basename: "claude", ownerMatch: "claude"))
        #expect(HookForwarder.isMatchingOwner(basename: "node", ownerMatch: "claude"))
        #expect(HookForwarder.isMatchingOwner(basename: "bun", ownerMatch: "codex"))
        #expect(HookForwarder.isMatchingOwner(basename: "deno", ownerMatch: "grok"))
        #expect(!HookForwarder.isMatchingOwner(basename: "codex-code-mode-host", ownerMatch: "codex"))
        #expect(!HookForwarder.isMatchingOwner(basename: "2.1.347", ownerMatch: "claude"))
    }

    @Test func parseArgv0HandlesKernProcArgs2LayoutAndEdgeCases() {
        // Build synthetic KERN_PROCARGS2: [argc=2][exec_path\0][padding \0\0\0][argv[0]\0][argv[1]\0]
        var bytes = [UInt8]()
        var argc: Int32 = 2
        withUnsafeBytes(of: &argc) { bytes.append(contentsOf: $0) }
        bytes.append(contentsOf: "/Users/dev/.local/share/claude/versions/2.1.347".utf8)
        bytes.append(contentsOf: [0, 0, 0, 0])
        bytes.append(contentsOf: "/Users/dev/.local/bin/claude".utf8)
        bytes.append(0)
        bytes.append(contentsOf: "--version".utf8)
        bytes.append(0)

        let argv0 = HookForwarder.parseArgv0(fromProcArgs2: bytes)
        #expect(argv0 == "/Users/dev/.local/bin/claude")
        #expect(HookForwarder.basename(of: argv0 ?? "") == "claude")

        // argc == 0 returns nil.
        var zeroArgc = [UInt8](repeating: 0, count: 16)
        zeroArgc[4] = UInt8(ascii: "a")
        #expect(HookForwarder.parseArgv0(fromProcArgs2: zeroArgc) == nil)

        // Truncated buffer returns nil.
        #expect(HookForwarder.parseArgv0(fromProcArgs2: [1, 0]) == nil)
    }

    @Test func processBasenamePreservesSymlinkedLaunchNameViaKernProcArgs2() throws {
        let dir = makeTempDir()
        defer { cleanup(dir) }

        let symlinkURL = dir.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(
            at: symlinkURL,
            withDestinationURL: URL(fileURLWithPath: "/bin/sleep")
        )

        let process = Process()
        process.executableURL = symlinkURL
        process.arguments = ["10"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
        }

        let pid = process.processIdentifier
        let info = try #require(HookForwarder.bsdInfo(pid: pid))
        let resolvedPath = try #require(HookForwarder.processPath(pid: pid))
        #expect(HookForwarder.basename(of: resolvedPath) == "sleep")

        let argv0 = try #require(HookForwarder.processArgv0(pid: pid))
        #expect(HookForwarder.basename(of: argv0) == "claude")
        #expect(HookForwarder.processBasename(pid: pid, info: info) == "claude")

        let candidates = HookForwarder.processCandidateBasenames(pid: pid, info: info)
        #expect(candidates.first == "claude")
        #expect(candidates.contains("sleep"))
    }

    @Test func postEventSucceedsAgainstLiveSocketAndFailsFastOnRefusedPort() throws {
        // 1. Live loopback TCP socket receives the POST request and returns 200.
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var reuse: Int32 = 1
        _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        try #require(inet_pton(AF_INET, "127.0.0.1", &bindAddr.sin_addr) == 1)

        let bindResult = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bindResult == 0)
        try #require(Darwin.listen(listenFD, 1) == 0)

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(listenFD, sa, &boundLen)
            }
        }
        try #require(nameResult == 0)
        let livePort = UInt16(bigEndian: boundAddr.sin_port)

        let payload = Data(#"{"tool":"claude","event":"Stop"}"#.utf8)
        let received = Mutex<Data>(Data())
        let serverDone = DispatchSemaphore(value: 0)
        let expectedBodyLength = payload.count

        DispatchQueue.global(qos: .userInitiated).async {
            defer { serverDone.signal() }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { Darwin.close(clientFD) }

            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            var buf = [UInt8](repeating: 0, count: 4096)
            var requestData = Data()
            let separator = Data("\r\n\r\n".utf8)
            while true {
                let n = Darwin.recv(clientFD, &buf, buf.count, 0)
                if n > 0 {
                    requestData.append(buf, count: n)
                    if let headerEnd = requestData.range(of: separator)?.upperBound,
                       requestData.count - headerEnd >= expectedBodyLength {
                        break
                    }
                } else if n == -1 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            received.withLock { $0 = requestData }

            let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            _ = response.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = Darwin.send(clientFD, base, raw.count, 0)
            }
        }

        let posted = HookForwarder.postEvent(payload: payload, port: livePort, token: "secret-tok")
        #expect(posted)
        #expect(serverDone.wait(timeout: .now() + 2) == .success)

        let requestText = String(data: received.withLock { $0 }, encoding: .utf8) ?? ""
        #expect(requestText.contains("POST /event HTTP/1.1\r\n"))
        #expect(requestText.contains("X-LilAgents-Token: secret-tok\r\n"))
        #expect(requestText.hasSuffix(#"{"tool":"claude","event":"Stop"}"#))

        // 2. Refused port fails fast.
        let closedFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(closedFD >= 0)
        var closedAddr = sockaddr_in()
        closedAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        closedAddr.sin_family = sa_family_t(AF_INET)
        closedAddr.sin_port = 0
        try #require(inet_pton(AF_INET, "127.0.0.1", &closedAddr.sin_addr) == 1)
        let closedBind = withUnsafePointer(to: &closedAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(closedFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(closedBind == 0)
        var resolvedClosed = sockaddr_in()
        var resolvedClosedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let closedName = withUnsafeMutablePointer(to: &resolvedClosed) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(closedFD, sa, &resolvedClosedLen)
            }
        }
        try #require(closedName == 0)
        let closedPort = UInt16(bigEndian: resolvedClosed.sin_port)
        Darwin.close(closedFD)

        let start = ProcessInfo.processInfo.systemUptime
        let refusedResult = HookForwarder.postEvent(payload: payload, port: closedPort, token: "secret-tok")
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(!refusedResult)
        #expect(elapsed < 1.5)
    }
}
