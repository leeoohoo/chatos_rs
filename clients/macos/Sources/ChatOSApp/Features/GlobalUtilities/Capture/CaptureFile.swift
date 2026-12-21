import Darwin
import Foundation

enum CaptureFile {
    /// Publish a completed file without a check-then-rename race between concurrent saves.
    static func install(_ source: URL, as requested: URL) throws -> URL {
        var candidate = requested
        var suffix = 1
        var staged: URL?
        defer {
            if let staged { try? FileManager.default.removeItem(at: staged) }
        }
        while true {
            let failure = (staged ?? source).withUnsafeFileSystemRepresentation { from in
                candidate.withUnsafeFileSystemRepresentation { to -> Int32 in
                    guard let from, let to else { return EINVAL }
                    return renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
                }
            }
            switch failure {
            case 0:
                if staged != nil { try? FileManager.default.removeItem(at: source) }
                return candidate
            case EEXIST:
                suffix += 1
                let base = requested.deletingPathExtension()
                candidate = base.deletingLastPathComponent()
                    .appendingPathComponent("\(base.lastPathComponent) \(suffix)")
                    .appendingPathExtension(requested.pathExtension)
            case EXDEV where staged == nil:
                let temporary = requested.deletingLastPathComponent().appendingPathComponent(".\(UUID()).partial")
                staged = temporary
                try FileManager.default.copyItem(at: source, to: temporary)
            default:
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
        }
    }
}
