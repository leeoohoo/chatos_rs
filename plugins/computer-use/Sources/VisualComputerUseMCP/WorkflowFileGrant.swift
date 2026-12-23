import Darwin
import Foundation

/// ChatOS file grants belong to one adapter session. There is no model-supplied
/// directory, descriptor path, validity period or alternative search path.
struct WorkflowFileGrant: Equatable, Sendable {
    private struct Descriptor: Decodable {
        let path: String
        let expires_at_unix_ms: Int64
        let size: Int64
        let sha256: String
    }
    let id: String
    let path: String
    private let expiry: Int64
    private let size: Int64
    private let device: dev_t
    private let inode: ino_t
    private let modified: Int
    private let nanoseconds: Int
    private let root: String

    init(id: String, expected: String, root: String? = ProcessInfo.processInfo.environment["CHATOS_PLUGIN_FILE_GRANT_DIR"],
         now: Date = Date()) throws {
        let error = WorkflowError("Missing, stale or mismatched file grant. Use a current host-authorized package.")
        guard let root, root.hasPrefix("/"), root != "/",
              id.wholeMatch(of: /[a-zA-Z0-9_-]{1,120}/) != nil else { throw error }
        let url = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(id + ".json")
        var grant = stat()
        guard lstat(url.path, &grant) == 0, grant.st_mode & S_IFMT == S_IFREG, (1...16384).contains(grant.st_size),
              let data = try? Data(contentsOf: url),
              let info = try? JSONDecoder().decode(Descriptor.self, from: data),
              info.sha256 == expected, info.expires_at_unix_ms > Int64(now.timeIntervalSince1970 * 1000),
              (1...536_870_912).contains(info.size), info.path.hasPrefix("/"),
              !info.path.utf8.contains(0) else { throw error }
        var file = stat()
        guard lstat(info.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
              file.st_size == info.size,
              (file.st_ctimespec.tv_sec, file.st_ctimespec.tv_nsec) <= (grant.st_mtimespec.tv_sec, grant.st_mtimespec.tv_nsec)
        else { throw error }
        self.root = root
        self.id = id
        path = info.path
        expiry = info.expires_at_unix_ms
        size = info.size
        device = file.st_dev
        inode = file.st_ino
        modified = file.st_mtimespec.tv_sec
        nanoseconds = file.st_mtimespec.tv_nsec
    }

    func revalidate(expected: String) throws {
        guard try self == Self(id: id, expected: expected, root: root) else { throw WorkflowError.interrupted }
    }
}
