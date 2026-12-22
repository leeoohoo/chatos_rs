import CryptoKit
import Darwin
import Foundation

/// A relative path is portable across root grants only if it still refers to
/// the directory we observed through the original, live root grant.
struct RootProjectIdentity: Equatable, Sendable {
    let digest: String

    init?(workspaceRoot: String, directory: URL) {
        let path = directory.standardizedFileURL.resolvingSymlinksInPath()
        guard workspaceRoot == "/", path.path != "/",
              let volume = try? path.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
              !volume.isEmpty else { return nil }
        var info = stat()
        guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_ino != 0 else { return nil }
        let birth = info.st_birthtimespec
        let identity = [volume, String(info.st_ino), String(birth.tv_sec), String(birth.tv_nsec), path.path]
        digest = Data(SHA256.hash(data: Data(identity.joined(separator: "\u{0}").utf8))).base64EncodedString()
    }
}
