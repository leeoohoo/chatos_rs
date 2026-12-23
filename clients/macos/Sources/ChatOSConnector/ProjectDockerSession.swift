import Darwin
import Foundation

/// One private Docker endpoint per project shell. Only the CLI executable and
/// this socket enter the sandbox. The engine socket and user config stay outside.
final class ProjectDockerSession: Sendable {
    let cli: String
    let socketPath: String
    private let listener: DispatchSourceRead

    static func local(project: URL) -> ProjectDockerSession? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let binaries = ["/Applications/Docker.app/Contents/Resources/bin/docker",
                        "/opt/homebrew/bin/docker", "/usr/local/bin/docker"]
        let engines = [home + "/.docker/run/docker.sock", "/var/run/docker.sock"]
        guard let cli = binaries.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
              let engine = engines.first(where: { path in
                  var info = stat()
                  return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
              }) else { return nil }
        let api = ProjectDockerAPI(project: project, engine: engine)
        return try? ProjectDockerSession(cli: cli, api: api)
    }

    init(cli: String, api: ProjectDockerAPI) throws {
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
        source.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            Self.serve(client, api: api)
        }
        source.resume()
    }

    func configure(_ environment: inout [String: String]) {
        for key in environment.keys where key.hasPrefix("DOCKER_") { environment[key] = nil }
        environment["DOCKER_HOST"] = "unix://" + socketPath
        environment["DOCKER_CONFIG"] = (environment["HOME"] ?? "") + "/.docker"
        environment["PATH"] = (cli as NSString).deletingLastPathComponent + ":" + (environment["PATH"] ?? "")
    }

    func stop() { listener.cancel() }
    deinit { listener.cancel() }

    // Read only the request line. Never relay request headers, bodies, host,
    // URLs or methods to Docker. Close after one response, including on error.
    private static func serve(_ fd: Int32, api: ProjectDockerAPI) {
        var on: Int32 = 1
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0 else { return }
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
        let line = String(decoding: request.prefix(while: { $0 != 13 }), as: UTF8.self)
        let tokens = line.split(separator: " ")
        guard tokens.count == 3 else { return }
        let method = String(tokens[0])
        let response = api.respond(method: method, target: String(tokens[1]))
        var header = "HTTP/1.1 \(response.status)\r\nConnection: close\r\n"
        header += "Content-Length: \(response.body.count)\r\nContent-Type: \(response.contentType)\r\n"
        if let version = response.apiVersion { header += "API-Version: \(version)\r\n" }
        if let fileStat = response.fileStat { header += "X-Docker-Container-Path-Stat: \(fileStat)\r\n" }
        guard send(Data((header + "\r\n").utf8), to: fd), method != "HEAD" else { return }
        _ = send(response.body, to: fd)
    }

    private static func send(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, start.advanced(by: offset), bytes.count - offset)
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}
