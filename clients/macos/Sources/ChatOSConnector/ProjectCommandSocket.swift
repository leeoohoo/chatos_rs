import Darwin
import Foundation

/// A private Unix socket scoped to one sandbox launch. Closing it revokes the
/// endpoint, interrupts pending reads and cancels associated child processes.
final class ProjectCommandSocket: Sendable {
    let path: String
    private let listener: DispatchSourceRead
    private let clients = Clients()

    private final class Clients: @unchecked Sendable {
        private let lock = NSLock()
        private var active = [Int32: NativeProcessController]()
        private var stopped = false

        func start(_ fd: Int32, _ controller: NativeProcessController) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !stopped else { close(fd); return false }
            active[fd] = controller
            return true
        }

        func finish(_ fd: Int32) {
            lock.lock()
            active[fd] = nil
            close(fd)
            lock.unlock()
        }

        func stop() {
            lock.lock()
            stopped = true
            for (fd, controller) in active {
                shutdown(fd, SHUT_RDWR)
                controller.cancel()
            }
            lock.unlock()
        }
    }

    init(name: String, serve: @escaping @Sendable (Int32, NativeProcessController) -> Void) throws {
        // A standard macOS TMPDIR plus a UUID can exceed sockaddr_un.sun_path.
        let directory = "/private/tmp/chatos-" + name + "-" + UUID().uuidString
        let path = directory + "/engine.sock"
        self.path = path
        guard mkdir(directory, 0o700) == 0 else { throw POSIXError(.EACCES) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(length)
        let bound = withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            guard path.utf8.count < bytes.count else { return false }
            bytes.copyBytes(from: path.utf8)
            return true
        }
        guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              bound, withUnsafePointer(to: &address, { pointer in
                  pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
              }) == 0, listen(fd, 8) == 0 else {
            if fd >= 0 { close(fd) }
            unlink(path)
            rmdir(directory)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        let queue = DispatchQueue(label: "com.chatos.project-\(name)", qos: .utility)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        listener = source
        source.setCancelHandler {
            close(fd)
            unlink(path)
            rmdir(directory)
        }
        source.setEventHandler { [clients] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard fcntl(client, F_SETFD, FD_CLOEXEC) == 0 else { close(client); return }
            let controller = NativeProcessController()
            guard clients.start(client, controller) else { return }
            // A follow stream must not block other commands on this endpoint.
            DispatchQueue.global(qos: .utility).async {
                defer { clients.finish(client) }
                serve(client, controller)
            }
        }
        source.resume()
    }

    func stop() {
        listener.cancel()
        clients.stop()
    }
    deinit { stop() }
}
