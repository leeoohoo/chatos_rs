import Darwin
import Foundation

/// One private Docker endpoint per project shell. The CLI, installed plugin
/// executables and this socket enter the sandbox. The engine socket and user config stay outside.
final class ProjectDockerSession: Sendable {
    let cli: String
    let composePath: String?
    let buildxPath: String?
    let socketPath: String?
    private let listener: DispatchSourceRead?
    private let clients = Clients()

    private final class Clients: @unchecked Sendable {
        private let lock = NSLock()
        private var active = Set<Int32>()
        private var stopped = false

        func start(_ fd: Int32) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !stopped else { close(fd); return false }
            active.insert(fd)
            return true
        }

        func finish(_ fd: Int32) {
            lock.lock()
            active.remove(fd)
            close(fd)
            lock.unlock()
        }

        func stop() {
            lock.lock()
            stopped = true
            for fd in active { shutdown(fd, SHUT_RDWR) }
            lock.unlock()
        }
    }

    static var localCLI: String? {
        let binaries = ["/Applications/Docker.app/Contents/Resources/bin/docker",
                        "/opt/homebrew/bin/docker", "/usr/local/bin/docker"]
        return binaries.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    static func localEndpoint() -> (cli: String, engine: String)? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let engines = [home + "/.docker/run/docker.sock", "/var/run/docker.sock"]
        guard let cli = localCLI,
              let engine = engines.first(where: { path in
                  var info = stat()
                  return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
              }) else { return nil }
        return (cli, engine)
    }

    static func local(project: URL, writable: Bool = false, peers: [String] = [],
                      cleanup: ProjectDockerCleanup = .init()) -> ProjectDockerSession? {
        guard let (cli, engine) = localEndpoint() else {
            return localCLI.map { ProjectDockerSession(offlineCLI: $0) }
        }
        let api = ProjectDockerAPI(project: project, engine: engine, writable: writable, peers: peers)
        let compose = ProjectCompose(root: api.root, peers: peers, cli: cli, engine: engine, writable: writable, cleanup: cleanup)
        return try? ProjectDockerSession(cli: cli, api: api, compose: compose)
    }

    // The project has its own DOCKER_CONFIG, so CLI discovery cannot depend on
    // symlinks or plugin directories from the user's Docker configuration.
    private static func pluginPath(_ name: String) -> String? {
        let directories = ["/Applications/Docker.app/Contents/Resources/cli-plugins",
                           "/opt/homebrew/bin", "/usr/local/bin",
                           "/opt/homebrew/lib/docker/cli-plugins", "/usr/local/lib/docker/cli-plugins"]
        return directories.lazy.map { $0 + "/" + name }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map(NativePluginSandboxProfile.canonicalPath)
    }

    // Client-side checks still work before Docker Desktop has created its socket.
    // No proxy or engine connection is provisioned in this mode.
    init(offlineCLI: String) {
        cli = NativePluginSandboxProfile.canonicalPath(offlineCLI)
        composePath = Self.pluginPath("docker-compose")
        buildxPath = Self.pluginPath("docker-buildx")
        socketPath = nil
        listener = nil
    }

    init(cli: String, api: ProjectDockerAPI, compose: ProjectCompose? = nil) throws {
        composePath = compose == nil ? nil : Self.pluginPath("docker-compose")
        buildxPath = Self.pluginPath("docker-buildx")
        self.cli = NativePluginSandboxProfile.canonicalPath(cli)
        // A standard macOS TMPDIR plus a UUID can exceed sockaddr_un.sun_path.
        let directory = "/private/tmp/chatos-docker-" + UUID().uuidString
        let path = directory + "/engine.sock"
        socketPath = path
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
        let queue = DispatchQueue(label: "com.chatos.project-docker", qos: .utility)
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
            guard clients.start(client) else { return }
            // A follow stream must not block other commands on this endpoint.
            DispatchQueue.global(qos: .utility).async {
                defer { clients.finish(client) }
                Self.serve(client, api: api, compose: compose)
            }
        }
        source.resume()
    }

    func configure(_ environment: inout [String: String]) {
        for key in environment.keys where key.hasPrefix("DOCKER_") { environment[key] = nil }
        // Only the wrapper needs the private socket. Keep the default
        // context free of remote overrides for project preflight checks.
        environment["DOCKER_CONFIG"] = (environment["HOME"] ?? "") + "/.docker"
        environment["PATH"] = (cli as NSString).deletingLastPathComponent + ":" + (environment["PATH"] ?? "")
    }

    func stop() {
        listener?.cancel()
        clients.stop()
    }
    deinit { stop() }

    // No generic relay. The local Compose RPC accepts only a validated project model.
    private static func serve(_ fd: Int32, api: ProjectDockerAPI, compose: ProjectCompose?) {
        var on: Int32 = 1
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0 else { return }
        var request = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let end = Data("\r\n\r\n".utf8)
        let deadline = ContinuousClock.now + .seconds(5)
        while request.range(of: end) == nil {
            guard request.count < 16_384, ContinuousClock.now < deadline else { return }
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return }
            request.append(contentsOf: chunk.prefix(count))
        }
        guard let split = request.range(of: end) else { return }
        let line = String(decoding: request.prefix(while: { $0 != 13 }), as: UTF8.self)
        let tokens = line.split(separator: " ")
        guard tokens.count == 3 else { return }
        let method = String(tokens[0])
        let headers = String(decoding: request[..<split.lowerBound], as: UTF8.self)
            .lowercased().components(separatedBy: "\r\n")
        if method == "POST", tokens[1] == "/chatos/project-cli", let compose {
            let lengths = headers.filter { $0.hasPrefix("content-length:") }
            guard lengths.count == 1, let size = Int(lengths[0].dropFirst(15).trimmingCharacters(in: .whitespaces)),
                  size > 0, !headers.contains(where: { $0.hasPrefix("transfer-encoding:") }) else { return }
            guard let body = try? readRequest(fd, size: size, initial: request[split.upperBound...]) else { return }
            let live = headers.contains("upgrade: chatos-stdio")
            if live {
                // The client waits for this handshake before forwarding any
                // stdin. Its write half can close independently of stdout.
                timeout.tv_sec = 0
                guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                      send(Data("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: chatos-stdio\r\n\r\n".utf8), to: fd) else { return }
            } else {
                guard send(Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8), to: fd) else { return }
            }
            let reply: ProjectCompose.CommandResult
            do {
                reply = try compose.execute(body, socket: fd, api: api, liveInput: live)
            } catch let error as ProjectCompose.Rejected {
                reply = .failure(error.message)
            } catch ProjectDockerAPI.Failure.rejected(let reason) {
                reply = .failure(reason)
            } catch ProjectDockerAPI.Failure.denied {
                reply = .failure("Docker operation outside the selected project.")
            } catch { reply = .failure("Cannot run the project Docker command. Check the local engine and configuration.") }
            do {
                try frame(1, reply.output, to: fd)
                try frame(2, reply.errors, to: fd)
                _ = send(Data("0 \(reply.status)\n".utf8), to: fd)
            } catch { return }
            return
        }
        // Native stats and Compose discovery need a narrower list than ps.
        // This client hint only hides rows, never grants extra permissions.
        let response = api.respond(method: method, target: String(tokens[1]), projectOnly: headers.contains("x-chatos-view: project"))
        if let path = response.upload, let compose {
            let sizes = headers.filter { $0.hasPrefix("content-length:") }
            let encodings = headers.filter { $0.hasPrefix("transfer-encoding:") }
            let length: Int?
            if sizes.isEmpty, encodings == ["transfer-encoding: chunked"] {
                length = nil
            } else if encodings.isEmpty, sizes.count == 1,
                      let value = Int(sizes[0].dropFirst(15).trimmingCharacters(in: .whitespaces)), value > 0 {
                length = value
            } else { return }
            if headers.contains("expect: 100-continue") {
                guard send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), to: fd) else { return }
            }
            guard let data = try? readRequest(fd, size: length, initial: request[split.upperBound...]) else { return }
            try? compose.stream(path, head: false, socket: fd, upload: data)
            return
        }
        if let events = response.eventStream, let compose, method == "GET" {
            try? compose.followEvents(events, api: api, socket: fd)
            return
        }
        if let path = response.stream, let compose {
            try? compose.stream(path, head: method == "HEAD", socket: fd)
            return
        }
        var header = "HTTP/1.1 \(response.status)\r\nConnection: close\r\n"
        header += "Content-Length: \(response.body.count)\r\nContent-Type: \(response.contentType)\r\n"
        if let version = response.apiVersion { header += "API-Version: \(version)\r\n" }
        guard send(Data((header + "\r\n").utf8), to: fd), method != "HEAD" else { return }
        guard send(response.body, to: fd), method == "PUT", response.upload == nil else { return }
        // Closing while Docker is sending a tar stream can mask the denial
        // with EPIPE. Finish the response, then discard in-flight bytes only.
        shutdown(fd, SHUT_WR)
        let drainUntil = ContinuousClock.now + .milliseconds(500)
        var input = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while ContinuousClock.now < drainUntil, poll(&input, 1, 50) > 0 {
            if read(fd, &chunk, chunk.count) <= 0 { break }
        }
    }

    // Spool large stdin privately, without trusting Content-Length for an
    // allocation. Only argv and the JSON model need decoding in memory.
    private static func readRequest(_ fd: Int32, size: Int?, initial: Data) throws -> Data {
        if let size {
            guard initial.count <= size else { throw POSIXError(.EINVAL) }
            if initial.count == size { return initial }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chatos-rpc-" + UUID().uuidString)
        let file = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw POSIXError(.EIO) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close(); unlink(url.path) }
        var pending = initial
        var buffer = [UInt8](repeating: 0, count: 65536)
        func receive() throws {
            var count: Int
            repeat { count = read(fd, &buffer, buffer.count) } while count < 0 && errno == EINTR
            guard count > 0 else { throw POSIXError(.EIO) }
            pending.append(contentsOf: buffer.prefix(count))
        }
        func transfer(_ bytes: Int) throws {
            var remaining = bytes
            while remaining > 0 {
                if pending.isEmpty { try receive() }
                let n = min(pending.count, remaining)
                try handle.write(contentsOf: pending.prefix(n))
                pending.removeFirst(n)
                remaining -= n
            }
        }
        if let size {
            try transfer(size)
        } else {
            // Docker cp sends an HTTP chunked tar body. Only forward the
            // decoded bytes, never the client's HTTP framing or trailers.
            let crlf = Data([13,10])
            func line() throws -> Data {
                while pending.range(of: crlf) == nil {
                    guard pending.count < 8192 else { throw POSIXError(.EINVAL) }
                    try receive()
                }
                guard let end = pending.range(of: crlf) else { throw POSIXError(.EINVAL) }
                let value = pending[..<end.lowerBound]
                pending.removeSubrange(..<end.upperBound)
                return value
            }
            while true {
                let token = try line()
                guard let length = Int(String(decoding: token, as: UTF8.self), radix: 16), length >= 0 else {
                    throw POSIXError(.EINVAL)
                }
                try transfer(length)
                guard try line().isEmpty else { throw POSIXError(.EINVAL) }
                if length == 0 { break }
            }
        }
        guard pending.isEmpty else { throw POSIXError(.EINVAL) }
        return try Data(contentsOf: url, options: .alwaysMapped)
    }

    static func frame(_ channel: Int, _ bytes: Data, to fd: Int32) throws {
        guard !bytes.isEmpty else { return }
        guard send(Data("\(channel) \(bytes.count)\n".utf8), to: fd), send(bytes, to: fd) else {
            throw ProjectCompose.Rejected("Docker client disconnected.")
        }
    }

    static func send(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, start.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}
