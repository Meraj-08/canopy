import Foundation

/// The one brain process this app launched. Signals go only to that child, never to a name or a port.
///
/// The child's standard input is a pipe whose other end stays open while the app lives. macOS closes it
/// however the app ends, and the brain exits when it sees that, so a crash or force quit leaves nothing behind.
final class BrainChild: @unchecked Sendable {
    static let lifelineVariable = "CANOPY_STOP_WITH_APP"

    private let lock = NSLock()
    private var process: Process?
    private var lifeline: Pipe?
    private var closed = false

    var isRunning: Bool { lock.withLock { process?.isRunning ?? false } }
    var processIdentifier: pid_t? { lock.withLock { process?.processIdentifier } }

    func matchesCredential(_ account: String, value: String?) -> Bool {
        lock.withLock {
            guard let process, process.isRunning else { return false }
            // Compare the bytes supplied at launch, without retaining a second copy.
            switch (process.environment?[account], value) {
            case (nil, nil): return true
            case let (old?, new?): return old.utf8.elementsEqual(new.utf8)
            default: return false
            }
        }
    }

    func launch(_ process: Process) throws {
        try lock.withLock {
            guard !closed else { throw BrainProcessError.shuttingDown }
            let pipe = Pipe()
            // Another child holding a copy of the write end would keep the brain alive after the app.
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
            process.standardInput = pipe
            process.environment = (process.environment ?? [:]).merging([Self.lifelineVariable: "1"]) { $1 }
            try process.run()
            self.process = process
            lifeline = pipe
        }
    }

    /// Asks the child to exit, then kills that same child if it has not gone in time. Blocks until then.
    @discardableResult
    func stop(permanently: Bool = false, grace: TimeInterval = 2.5) -> Bool {
        let (process, lifeline) = lock.withLock {
            defer { self.process = nil; self.lifeline = nil }
            if permanently { closed = true }
            return (self.process, self.lifeline)
        }
        guard let process else { return true }
        try? lifeline?.fileHandleForWriting.close()
        guard process.isRunning else { return true }
        process.terminate()
        if Self.exited(process, within: grace) { return true }
        kill(process.processIdentifier, SIGKILL)
        return Self.exited(process, within: 1)
    }

    private static func exited(_ process: Process, within seconds: TimeInterval) -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while process.isRunning {
            guard ContinuousClock.now < deadline else { return false }
            usleep(10_000)
        }
        return true
    }
}

enum LoopbackPort {
    /// Whether the brain could listen here, tested by binding exactly as it does.
    static func isFree(_ port: Int, host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "\(port)", &hints, &list) == 0 else { return true }
        defer { freeaddrinfo(list) }
        for entry in sequence(first: list, next: { $0?.pointee.ai_next }) {
            guard let info = entry?.pointee else { break }
            let descriptor = socket(info.ai_family, SOCK_STREAM, 0)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            var reuse: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            if bind(descriptor, info.ai_addr, info.ai_addrlen) != 0, errno == EADDRINUSE { return false }
        }
        return true
    }

    /// A port macOS says is unused on 127.0.0.1.
    static func unused() -> Int? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        return bound ? Int(in_port_t(bigEndian: address.sin_port)) : nil
    }
}
