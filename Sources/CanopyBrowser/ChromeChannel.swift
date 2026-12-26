import CryptoKit
import Darwin
import Foundation

/// One ephemeral, same-user Unix socket. Chrome Native Messaging frames
/// use a little-endian 32-bit byte count on supported Macs.
@MainActor
final class ChromeChannel {
    private let exchange: ChromeExchange
    private let finished: (String) -> Void
    private let path: String
    private var source: DispatchSourceRead?
    private var expiry: Task<Void, Never>?
    private var buffer = Data()
    private var listening = false

    init(_ exchange: ChromeExchange, directory: URL = FileManager.default.homeDirectoryForCurrentUser,
         finished: @escaping (String) -> Void) throws {
        self.exchange = exchange
        self.finished = finished
        let identifier = SHA256.hash(data: Data(exchange.code.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        path = directory.appending(path: ".canopy-tab-" + identifier).path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let error = BrowserControllerError.unavailable("Could not start a private Chrome connection.")
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw error }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw error }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { close(fd); throw error }
        guard chmod(path, 0o600) == 0, Darwin.listen(fd, 1) == 0, monitor(fd, listener: true) else {
            unlink(path)
            close(fd)
            throw error
        }
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: exchange.expires, clock: .continuous) } catch { return }
            self?.stop()
        }
    }

    private func monitor(_ fd: Int32, listener: Bool) -> Bool {
        var one: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
        else { return false }
        let next = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        next.setCancelHandler { close(fd) }
        next.setEventHandler { [weak self] in
            guard let self, self.source?.handle == UInt(fd) else { return }
            if listener { self.connect(fd) } else { self.readFrame(fd) }
        }
        listening = listener
        source = next
        next.resume()
        return true
    }

    private func connect(_ fd: Int32) {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { stop(); return }
        var user: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(client, &user, &group) == 0, user == geteuid(),
              let listener = source, monitor(client, listener: false) else {
            close(client)
            stop()
            return
        }
        unlink(path)
        listener.cancel()
    }

    private func readFrame(_ fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: 16384)
        let count = Darwin.read(fd, &bytes, bytes.count)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { stop(); return }
        buffer.append(contentsOf: bytes.prefix(count))
        guard buffer.count >= 4 else { return }
        let length = buffer.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard (1...16384).contains(length), buffer.count <= length + 4 else { stop(); return }
        guard buffer.count == length + 4 else { return }
        guard let message = try? JSONDecoder().decode(ChromeExchange.Message.self, from: buffer.dropFirst(4)),
              let reply = exchange.receive(message),
              let encoded = try? JSONEncoder().encode(reply) else { stop(); return }
        buffer.removeAll()
        var frame = withUnsafeBytes(of: UInt32(encoded.count).littleEndian) { Data($0) }
        frame.append(encoded)
        let sent = frame.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if sent != frame.count || reply.phase == "done" { stop() }
    }

    func stop() {
        guard let active = source else { return }
        source = nil
        expiry?.cancel()
        exchange.stop()
        if listening { unlink(path) }
        active.cancel()
        finished(exchange.outcome ?? (exchange.dispatched
            ? "No verified result. Check Chrome for any action already sent."
            : "Stopped, expired or unavailable. No browser action approved."))
    }
}
