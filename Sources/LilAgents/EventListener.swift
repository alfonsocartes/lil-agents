import Foundation
import Network
import Synchronization

/// A tiny loopback HTTP server that receives `POST /event` from installed CLI
/// hooks and forwards decoded `HookEvent`s to the SessionStore on the main actor.
///
/// Wire contract — the forwarder script POSTs JSON like:
///   { "tool":"claude", "event":"Stop", "session_id":"…",
///     "cwd":"/path", "tty":"/dev/ttys003", "notification_type":"idle_prompt" }
/// with header `X-LilAgents-Token: <per-install bearer token>`.
///
/// Any local process can otherwise reach 127.0.0.1:54173, so every request must:
///   1. be `POST /event` (anything else → 404/405), and
///   2. carry the correct bearer token (else → 401)
/// before its body is even decoded. Buffering is bounded throughout so a
/// malformed or hostile request can't grow memory unboundedly or crash the
/// process — see `maxHeaderBytes`/`maxBodyBytes`/`maxConnections` below.
final class EventListener: Sendable {
    /// Header block (everything before `\r\n\r\n`) larger than this is refused.
    /// A real request's headers are well under 1 KB.
    private static let maxHeaderBytes = 8 * 1024
    /// A real HookEvent JSON body is under 4 KB; this is a generous cap against
    /// a malicious or runaway Content-Length.
    private static let maxBodyBytes = 64 * 1024
    /// Caps concurrent in-flight connections so a flood of opens can't grow
    /// unbounded per-connection state.
    private static let maxConnections = 16
    /// Maximum time an accepted connection has to send a complete HTTP request
    /// and receive its response before being cancelled and evicted.
    private static let defaultReadTimeout: TimeInterval = 5

    /// Stored exclusively inside `activeConnections` (`Mutex`); `DispatchWorkItem.cancel()`
    /// is thread-safe and the item executes on `queue`.
    private struct TrackedConnection: @unchecked Sendable {
        let connection: NWConnection
        let timeout: DispatchWorkItem
    }

    // `Sendable` is checked, not asserted: every stored property is an
    // immutable `let` of a Sendable type (`SessionStore` is @MainActor-
    // isolated, hence Sendable; the mutable pieces of state live inside
    // `Mutex`es). NWListener/NWConnection handlers are `@Sendable` closures
    // running on `queue`, so `self` must legitimately cross isolation here.
    private let lifecycle: SessionLifecycleCoordinator
    private let processResolver: any ProcessIdentityResolving
    private let token: String
    private let readTimeout: TimeInterval
    /// Retains the live NWListener while tracking is on. Mutex-wrapped so
    /// start/stop from the main actor and the listener queue stay concurrency-
    /// safe. `nil` means stopped.
    private let listener = Mutex<NWListener?>(nil)
    /// Bumped by every `start()`/`stop()` so in-flight bind retries from a
    /// previous generation cannot resurrect a listener after disable.
    private let bindGeneration = Mutex(UInt64(0))
    private let queue = DispatchQueue(label: "lilagents.listener")
    /// Tracked in-flight connections keyed by `ObjectIdentifier` so each
    /// connection is removed (and its slot freed) at most once across normal
    /// completion, failure, cancellation, timeout, or `stop()`.
    private let activeConnections = Mutex<[ObjectIdentifier: TrackedConnection]>([:])

    init(
        lifecycle: SessionLifecycleCoordinator,
        processResolver: any ProcessIdentityResolving,
        token: String,
        readTimeout: TimeInterval = EventListener.defaultReadTimeout
    ) {
        self.lifecycle = lifecycle
        self.processResolver = processResolver
        self.token = token
        self.readTimeout = readTimeout
    }

    /// True while a listener is retained. Tests use this instead of racing
    /// a TCP connect; production only cares that start/stop flip it.
    var isRunning: Bool {
        listener.withLock { $0 != nil }
    }

    /// Number of currently tracked in-flight connections. Exposed internally
    /// for unit tests verifying timeout and `stop()` cleanup.
    internal var activeConnectionCount: Int {
        activeConnections.withLock { $0.count }
    }

    func start() {
        let alreadyRunning = listener.withLock { $0 != nil }
        guard !alreadyRunning else { return }
        let generation = bindGeneration.withLock { value -> UInt64 in
            value += 1
            return value
        }
        queue.async { [weak self] in
            self?.bind(generation: generation, attempt: 0)
        }
    }

    /// Unbinds port 54173. No-op if already stopped. Invalidates in-flight
    /// bind retries so a disable cannot lose a race to a delayed `start()`,
    /// and cancels any tracked in-flight connections.
    func stop() {
        bindGeneration.withLock { $0 += 1 }
        let existing = listener.withLock { slot -> NWListener? in
            let current = slot
            slot = nil
            return current
        }
        let tracked = activeConnections.withLock { connections -> [TrackedConnection] in
            let current = Array(connections.values)
            connections.removeAll()
            return current
        }
        for entry in tracked {
            entry.timeout.cancel()
            entry.connection.cancel()
        }
        guard let existing else { return }
        existing.cancel()
        NSLog("lil agents listener stopped")
    }

    private func bind(generation: UInt64, attempt: Int) {
        guard bindGeneration.withLock({ $0 == generation }) else { return }
        guard listener.withLock({ $0 == nil }) else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: "127.0.0.1",
                port: NWEndpoint.Port(rawValue: LilAgents.port)!
            )
            let newListener = try NWListener(using: params)
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    NSLog("lil agents listening on 127.0.0.1:\(LilAgents.port)")
                case .failed(let err):
                    // Bind failure (most commonly EADDRINUSE) used to be logged
                    // and silently swallowed, leaving the forwarder posting hook
                    // events — now including the bearer token — at whatever else
                    // is squatting on the port. Make this loud instead.
                    NSLog("lil agents: ⚠️ FAILED to bind 127.0.0.1:\(LilAgents.port) — \(err). Another process may already be bound to this port and intercepting hook events; lil agents will not receive session updates until this is resolved.")
                    self.drop(newListener)
                    newListener.cancel()
                    self.scheduleRetry(generation: generation, attempt: attempt + 1)
                default:
                    break
                }
            }
            // Publish the listener before start() so a re-entrant `.failed`
            // can drop this object instead of leaving a dead one in the slot
            // after we return. Re-check generation under the slot lock so
            // stop() that already bumped the generation cannot lose the race.
            let keep = bindGeneration.withLock { current -> Bool in
                guard current == generation else { return false }
                listener.withLock { $0 = newListener }
                return true
            }
            if !keep {
                newListener.cancel()
                return
            }
            newListener.start(queue: queue)
            if bindGeneration.withLock({ $0 != generation }) {
                drop(newListener)
                newListener.cancel()
            }
        } catch {
            NSLog("lil agents could not start listener: \(error)")
            scheduleRetry(generation: generation, attempt: attempt + 1)
        }
    }

    private func drop(_ candidate: NWListener) {
        listener.withLock { slot in
            if slot === candidate { slot = nil }
        }
    }

    private func scheduleRetry(generation: UInt64, attempt: Int) {
        guard attempt < 8 else { return }
        guard bindGeneration.withLock({ $0 == generation }) else { return }
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.bind(generation: generation, attempt: attempt)
        }
    }

    private func handle(_ conn: NWConnection) {
        guard isRunning else {
            conn.cancel()
            return
        }
        let id = ObjectIdentifier(conn)
        let timeout = DispatchWorkItem { [weak self] in
            self?.releaseConnection(conn, cancel: true)
        }
        let accepted = activeConnections.withLock { connections -> Bool in
            guard connections.count < Self.maxConnections else { return false }
            connections[id] = TrackedConnection(connection: conn, timeout: timeout)
            return true
        }
        guard accepted else {
            // Over the concurrent-connection cap — refuse outright rather than
            // accept and let per-connection buffers pile up.
            conn.cancel()
            return
        }
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.releaseConnection(conn, cancel: false)
            default:
                break
            }
        }
        queue.asyncAfter(deadline: .now() + readTimeout, execute: timeout)
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func releaseConnection(_ conn: NWConnection, cancel: Bool) {
        let id = ObjectIdentifier(conn)
        let removed = activeConnections.withLock { $0.removeValue(forKey: id) }
        removed?.timeout.cancel()
        if cancel {
            conn.cancel()
        }
    }

    /// Accumulate bytes until we have headers + full body (per Content-Length),
    /// or hit a bound/validation failure.
    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }

            switch self.evaluate(buffer) {
            case .ready(let body):
                self.dispatch(body)
                self.respond(conn, status: "200 OK")
                return
            case .badRequest:
                self.respond(conn, status: "400 Bad Request")
                return
            case .notFound:
                self.respond(conn, status: "404 Not Found")
                return
            case .methodNotAllowed:
                self.respond(conn, status: "405 Method Not Allowed")
                return
            case .unauthorized:
                self.respond(conn, status: "401 Unauthorized")
                return
            case .needsMore:
                break
            }

            if error != nil {
                self.releaseConnection(conn, cancel: true)
                return
            }
            if isComplete {
                self.respond(conn, status: "400 Bad Request")
                return
            }
            self.receive(conn, buffer: buffer)
        }
    }

    private enum Evaluation {
        case needsMore
        case badRequest
        case notFound
        case methodNotAllowed
        case unauthorized
        case ready(Data)
    }

    /// Parses as much of `buffer` as is available and decides what to do next.
    /// Order matches the design: request line (method/path) → auth → body.
    private func evaluate(_ buffer: Data) -> Evaluation {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = buffer.range(of: sep) else {
            // No header terminator yet — bound how long we'll keep buffering
            // while waiting for one.
            return buffer.count > Self.maxHeaderBytes ? .badRequest : .needsMore
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
        guard headerData.count <= Self.maxHeaderBytes else { return .badRequest }
        let header = String(decoding: headerData, as: UTF8.self)

        guard let requestLine = header.components(separatedBy: "\r\n").first else { return .badRequest }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .badRequest }
        let method = String(parts[0])
        let path = String(parts[1])

        guard path == "/event" else { return .notFound }
        guard method == "POST" else { return .methodNotAllowed }

        guard let providedToken = Self.headerValue(header, name: "x-lilagents-token"),
              LilAgents.constantTimeEquals(providedToken, token)
        else { return .unauthorized }

        // Content-Length: must be present and a well-formed, non-negative,
        // bounded integer. A missing/unparseable/negative/huge value is a 400
        // rather than ever being coerced (e.g. via `?? 0`) into an unsafe
        // `subdata(in:)` range.
        guard let contentLengthRaw = Self.headerValue(header, name: "content-length"),
              let length = Int(contentLengthRaw),
              length >= 0, length <= Self.maxBodyBytes
        else { return .badRequest }

        let bodyStart = range.upperBound
        let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
        guard available >= length else { return .needsMore }
        return .ready(buffer.subdata(in: bodyStart..<buffer.index(bodyStart, offsetBy: length)))
    }

    private static func headerValue(_ header: String, name: String) -> String? {
        for line in header.split(separator: "\r\n") {
            let fields = line.split(separator: ":", maxSplits: 1)
            if fields.count == 2, fields[0].lowercased().trimmingCharacters(in: .whitespaces) == name {
                return fields[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private func dispatch(_ body: Data) {
        guard let event = try? JSONDecoder().decode(HookEvent.self, from: body) else {
            NSLog("lil agents: undecodable event body")
            return
        }

        // Resolve while still on the listener queue, before the HTTP response
        // lets a rapidly closing CLI disappear. The start-time fingerprint is
        // then carried to the main actor with the event.
        let processLookup = event.agent_pid.flatMap { pid in
            pid > 1 ? processResolver.identity(for: pid) : nil
        }
        let generation = bindGeneration.withLock { $0 }
        guard isRunning else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.bindGeneration.withLock({ $0 == generation }), self.isRunning else { return }
                self.lifecycle.receive(event, processLookup: processLookup)
            }
        }
    }

    private func respond(_ conn: NWConnection, status: String) {
        let response = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            if let self {
                self.releaseConnection(conn, cancel: true)
            } else {
                conn.cancel()
            }
        })
    }
}
