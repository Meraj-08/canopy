import Darwin
import Foundation

/// The writer owns the descriptor until it finishes. Revocation shuts down the
/// stream without closing a descriptor that the writer might still be using.
final class LocalGoalReply: @unchecked Sendable {
    private let socket: FileHandle
    private let lock = NSLock()
    private var open = true

    init(_ socket: FileHandle) {
        self.socket = socket
        var suppressSignal: Int32 = 1
        setsockopt(socket.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &suppressSignal,
                   socklen_t(MemoryLayout.size(ofValue: suppressSignal)))
    }

    func cancel() {
        lock.withLock {
            guard open else { return }
            _ = shutdown(socket.fileDescriptor, SHUT_RDWR)
        }
    }

    func send(_ data: Data, complete: @escaping @Sendable () -> Void = {}) {
        DispatchQueue.global(qos: .utility).async { [self] in
            defer {
                lock.withLock {
                    open = false
                    try? socket.close()
                }
                complete()
            }
            let fd = socket.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                             socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else { return }
            let deadline = ContinuousClock.now + .milliseconds(500)
            data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var sent = 0
                while sent < buffer.count, ContinuousClock.now < deadline {
                    let count = Darwin.send(fd, base.advanced(by: sent), buffer.count - sent, 0)
                    if count > 0 {
                        sent += count
                        continue
                    }
                    if count < 0, errno == EINTR { continue }
                    guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK else { return }
                    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&descriptor, 1, 25)
                    if ready < 0 && errno != EINTR { return }
                    if ready > 0 && descriptor.revents & Int16(POLLOUT) == 0 { return }
                }
            }
        }
    }
}
