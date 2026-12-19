import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum CrossProcessLockError: Error, Equatable, Sendable {
    case openFailed(Int32)
    case lockFailed(Int32)
    case timedOut
}

/// POSIX `flock`-based exclusive lock safe to use from Swift concurrency.
/// Polls `LOCK_EX | LOCK_NB` with `Task.sleep` so it never blocks a cooperative
/// thread and honors task cancellation while waiting.
public struct CrossProcessLock: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func withLock<T: Sendable>(
        timeout: TimeInterval = 30,
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let fd = open(url.path, O_CREAT | O_RDWR, mode_t(0o600))
        guard fd >= 0 else {
            throw CrossProcessLockError.openFailed(errno)
        }

        var locked = false
        defer {
            if locked {
                _ = flock(fd, LOCK_UN)
            }
            _ = close(fd)
        }

        let deadline = ContinuousClock.now + .seconds(max(0, timeout))
        while true {
            try Task.checkCancellation()
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                locked = true
                break
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err != EWOULDBLOCK && err != EAGAIN {
                throw CrossProcessLockError.lockFailed(err)
            }
            if ContinuousClock.now >= deadline {
                throw CrossProcessLockError.timedOut
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        return try await body()
    }
}
