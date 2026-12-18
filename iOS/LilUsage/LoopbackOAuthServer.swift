import Foundation
import Network
import Synchronization

/// Ephemeral IPv4 loopback HTTP listener for OAuth desktop redirect callbacks
/// (`http://127.0.0.1:<port>/oauth-callback`).
final class LoopbackOAuthServer: Sendable {
    enum ServerError: Error, Sendable {
        case listenerFailed(String)
        case missingPort
    }

    private struct StartState: Sendable {
        var continuation: CheckedContinuation<UInt16, any Error>?
        var pendingResult: Result<UInt16, any Error>?
        var finished = false
    }

    private struct CallbackState: Sendable {
        var continuation: CheckedContinuation<URL, any Error>?
        var pendingResult: Result<URL, any Error>?
        var finished = false
    }

    private static let maxRequestBytes = 8192
    private static let callbackPath = "/oauth-callback"

    private let listener: Mutex<NWListener?>
    private let queue: DispatchQueue
    private let portStorage = Mutex<UInt16>(0)
    private let startState = Mutex(StartState())
    private let callbackState = Mutex(CallbackState())

    var port: UInt16 {
        portStorage.withLock { $0 }
    }

    var redirectURI: String {
        "http://127.0.0.1:\(port)\(Self.callbackPath)"
    }

    private init(listener: NWListener, queue: DispatchQueue) {
        self.listener = Mutex(listener)
        self.queue = queue
    }

    static func start() async throws -> LoopbackOAuthServer {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "lilusage.oauth.loopback")
        let server = LoopbackOAuthServer(listener: listener, queue: queue)

        listener.newConnectionHandler = { [weak server] connection in
            server?.handle(connection)
        }
        listener.stateUpdateHandler = { [weak server] state in
            server?.handleListenerState(state)
        }

        _ = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
                let immediate = server.startState.withLock { state -> Result<UInt16, any Error>? in
                    if state.finished {
                        return state.pendingResult ?? .failure(CancellationError())
                    }
                    state.continuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                    return
                }
                listener.start(queue: queue)
            }
        } onCancel: {
            server.stop()
        }

        return server
    }

    func waitForCallback() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
                let immediate = callbackState.withLock { state -> Result<URL, any Error>? in
                    if state.finished {
                        return state.pendingResult ?? .failure(CancellationError())
                    }
                    state.continuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    func stop() {
        stopListener()
        finishStart(.failure(CancellationError()))
        finishCallback(.failure(CancellationError()))
    }

    private func stopListener() {
        let existing = listener.withLock { slot -> NWListener? in
            let current = slot
            slot = nil
            return current
        }
        guard let existing else { return }
        existing.newConnectionHandler = nil
        existing.stateUpdateHandler = nil
        existing.cancel()
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            let rawPort = listener.withLock { $0?.port?.rawValue }
            guard let rawPort, rawPort != 0 else {
                stopListener()
                finishStart(.failure(ServerError.missingPort))
                return
            }
            portStorage.withLock { $0 = rawPort }
            finishStart(.success(rawPort))
        case .failed(let error):
            stopListener()
            let err = ServerError.listenerFailed(error.localizedDescription)
            finishStart(.failure(err))
            finishCallback(.failure(err))
        case .cancelled:
            finishStart(.failure(CancellationError()))
            finishCallback(.failure(CancellationError()))
        default:
            break
        }
    }

    private func finishStart(_ result: Result<UInt16, any Error>) {
        let continuation = startState.withLock { state -> CheckedContinuation<UInt16, any Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            if let cont = state.continuation {
                state.continuation = nil
                return cont
            }
            state.pendingResult = result
            return nil
        }
        continuation?.resume(with: result)
    }

    private func finishCallback(_ result: Result<URL, any Error>) {
        let continuation = callbackState.withLock { state -> CheckedContinuation<URL, any Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            if let cont = state.continuation {
                state.continuation = nil
                return cont
            }
            state.pendingResult = result
            return nil
        }
        continuation?.resume(with: result)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestBytes) { [weak self] data, _, _, _ in
            guard let self, let data, !data.isEmpty else {
                connection.cancel()
                return
            }
            guard let target = Self.parseCallbackTarget(from: data),
                  let url = URL(string: "http://127.0.0.1:\(self.port)\(target)")
            else {
                Self.sendNotFound(on: connection)
                return
            }

            let html = """
            <!doctype html>
            <meta charset="utf-8">
            <title>lil usage</title>
            <p>Signed in to lil usage. You can close this page.</p>
            """
            let body = Data(html.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var response = Data(header.utf8)
            response.append(body)

            connection.send(content: response, completion: .contentProcessed { [weak self] _ in
                connection.cancel()
                guard let self else { return }
                self.finishCallback(.success(url))
                self.stopListener()
            })
        }
    }

    private static func sendNotFound(on connection: NWConnection) {
        let response = Data(
            "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found".utf8
        )
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func parseCallbackTarget(from data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let line: String
        if let lineEnd = text.firstIndex(where: { $0 == "\r" || $0 == "\n" }) {
            line = String(text[..<lineEnd])
        } else {
            line = text
        }
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "GET" else { return nil }
        let target = String(parts[1])
        guard target == callbackPath || target.hasPrefix("\(callbackPath)?") else { return nil }
        return target
    }
}
