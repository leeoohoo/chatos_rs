import ChatOSCodeReadWorkerProtocol
import CryptoKit
import Darwin
import Foundation

struct CodeReadWorkerContext {
    struct TextFile {
        let byteCount: Int
        let content: String
        let sha256: String
        let version: String
    }

    let root: URL
    let deadlineUnixMilliseconds: Int64
    let requestCWD: String?
    let defaultToolRoot: String?
    let ripgrepURL: URL?

    func readFile(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        let path = try normalizedToolPath(requiredString(arguments, "path"))
        let file = try readTextFile(url: resolveExisting(path))
        return rawFileResponse(file, path: path, arguments: arguments)
    }

    func readVersionedFile(
        _ request: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        let operation = try requiredString(request, "read_operation")
        guard ["read_file_raw", "read_file_range", "read_file"].contains(operation),
              case let .object(arguments)? = request["read_arguments"] else {
            throw CodeReadWorkerCoreError.invalidRequest("任务文件读取参数无效")
        }
        let path = try normalizedToolPath(requiredString(arguments, "path"))
        let isRange = operation == "read_file_range"
            || (operation == "read_file" && (arguments.numberValue("start_line") != nil
                || arguments.numberValue("end_line") != nil))
        let range = isRange ? try readBounds(arguments) : nil
        let knownVersion = request.stringValue("known_version")
        guard let file = try readTextFile(url: resolveExisting(path), unlessVersion: knownVersion) else {
            return .object(["unchanged": .bool(true)])
        }
        let output = if let range {
            fileRangeResponse(file, path: path, bounds: range, arguments: arguments)
        } else {
            rawFileResponse(file, path: path, arguments: arguments)
        }
        return .object(["file_version": .string(file.version), "output": output])
    }

    private func rawFileResponse(
        _ file: TextFile, path: String, arguments: [String: CodeReadWorkerJSONValue]
    ) -> CodeReadWorkerJSONValue {
        let lines = normalizedLines(file.content)
        var payload: [String: CodeReadWorkerJSONValue] = [
            "path": .string(path),
            "size_bytes": .number(Double(file.byteCount)),
            "sha256": .string(file.sha256),
            "line_count": .number(Double(lines.count)),
            "ends_with_newline": .bool(file.content.hasSuffix("\n")),
            "content": .string(file.content),
        ]
        if arguments.boolValue("with_line_numbers") ?? true {
            payload["numbered_lines"] = .array(lines.enumerated().map { index, line in
                .object(["line": .number(Double(index + 1)), "text": .string(line)])
            })
        }
        return .object(payload)
    }

    func readRange(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        let path = try normalizedToolPath(requiredString(arguments, "path"))
        let bounds = try readBounds(arguments)
        let file = try readTextFile(url: resolveExisting(path))
        return fileRangeResponse(file, path: path, bounds: bounds, arguments: arguments)
    }

    private func readBounds(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> (start: Int, end: Int) {
        (
            max(1, Int(try requiredNumber(arguments, "start_line"))),
            max(1, Int(try requiredNumber(arguments, "end_line")))
        )
    }

    private func fileRangeResponse(
        _ file: TextFile, path: String, bounds: (start: Int, end: Int),
        arguments: [String: CodeReadWorkerJSONValue]
    ) -> CodeReadWorkerJSONValue {
        let start = bounds.start
        let lines = normalizedLines(file.content)
        let end = min(bounds.end, max(1, lines.count))
        let selected: [String]
        if start <= end {
            selected = (start...end).map { lineNumber in
                let text = lines[lineNumber - 1]
                return arguments.boolValue("with_line_numbers") == true
                    ? "\(lineNumber): \(text)"
                    : text
            }
        } else {
            selected = []
        }
        return .object([
            "path": .string(path),
            "size_bytes": .number(Double(file.byteCount)),
            "sha256": .string(file.sha256),
            "start_line": .number(Double(start)),
            "end_line": .number(Double(end)),
            "total_lines": .number(Double(lines.count)),
            "content": .string(selected.joined(separator: "\n")),
        ])
    }

    func resolvePetFile(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        try checkDeadline()
        let path = try normalizedToolPath(requiredString(arguments, "path"))
        let url = try resolveExisting(path)
        let descriptor = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw CodeReadWorkerCoreError.notFile }
        defer { _ = Darwin.close(descriptor) }
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG else {
            throw CodeReadWorkerCoreError.notFile
        }
        let mode = arguments.stringValue("mode") ?? "preview"
        guard mode == "preview" || mode == "edit" else {
            throw CodeReadWorkerCoreError.invalidRequest("mode 必须是 preview 或 edit")
        }
        let line: CodeReadWorkerJSONValue
        if let rawLine = arguments.numberValue("line") {
            guard rawLine.isFinite, rawLine >= 1, rawLine.rounded() == rawLine,
                  rawLine <= 9_007_199_254_740_991 else {
                throw CodeReadWorkerCoreError.invalidRequest("line 必须是正整数")
            }
            line = .number(rawLine)
        } else {
            line = .null
        }
        return .object([
            "relative_path": .string(relativePath(url)),
            "line": line,
            "mode": .string(mode),
        ])
    }

    func verifyFileIdentity(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        try checkDeadline()
        let name = try requiredString(arguments, "name")
        let expectedBytesValue = try requiredNumber(arguments, "byte_size")
        let expectedDigest = try requiredString(arguments, "sha256").lowercased()
        guard !name.contains("/"), !name.contains("\\"), name != ".", name != "..",
              name.utf8.count <= 255,
              expectedBytesValue.isFinite,
              expectedBytesValue.rounded() == expectedBytesValue,
              expectedBytesValue > 0,
              expectedBytesValue <= 20 * 1_024 * 1_024,
              expectedDigest.utf8.count == 64,
              expectedDigest.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }) else {
            throw CodeReadWorkerCoreError.invalidRequest("文件身份校验参数无效")
        }
        let expectedBytes = Int64(expectedBytesValue)
        let rootDescriptor = root.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard rootDescriptor >= 0 else { throw CodeReadWorkerCoreError.notDirectory }
        defer { _ = Darwin.close(rootDescriptor) }
        let descriptor = name.withCString {
            Darwin.openat(rootDescriptor, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw CodeReadWorkerCoreError.notFile }
        defer { _ = Darwin.close(descriptor) }

        var before = stat()
        guard Darwin.fstat(descriptor, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG,
              before.st_uid == geteuid(),
              before.st_size == expectedBytes,
              Darwin.lseek(descriptor, 0, SEEK_SET) == 0 else {
            throw CodeReadWorkerCoreError.attachmentIntegrityMismatch
        }
        var hasher = SHA256()
        var total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while total < expectedBytes {
            try checkDeadline()
            let requested = min(buffer.count, Int(expectedBytes - total))
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, requested)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                throw CodeReadWorkerCoreError.attachmentIntegrityMismatch
            }
            buffer.withUnsafeBytes { bytes in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(
                    rebasing: bytes.prefix(count)
                ))
            }
            total += Int64(count)
        }
        var trailingByte: UInt8 = 0
        while true {
            let trailingCount = Darwin.read(descriptor, &trailingByte, 1)
            if trailingCount == 0 { break }
            if trailingCount < 0, errno == EINTR { continue }
            throw CodeReadWorkerCoreError.attachmentIntegrityMismatch
        }
        var after = stat()
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard Darwin.fstat(descriptor, &after) == 0,
              before.st_dev == after.st_dev,
              before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              digest == expectedDigest else {
            throw CodeReadWorkerCoreError.attachmentIntegrityMismatch
        }
        return .object([
            "device": .string(String(after.st_dev)),
            "inode": .string(String(after.st_ino)),
            "byte_count": .number(Double(after.st_size)),
            "modified_seconds": .string(String(after.st_mtimespec.tv_sec)),
            "modified_nanoseconds": .string(String(after.st_mtimespec.tv_nsec)),
        ])
    }

    func normalizedToolPath(_ rawPath: String) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        var path = try projectRelativePath(trimmed.isEmpty ? "." : trimmed)
        if let defaultRoot = defaultToolRoot?
            .trimmingCharacters(in: .whitespacesAndNewlines), !defaultRoot.isEmpty {
            let normalizedDefaultRoot = try projectRelativePath(defaultRoot)
            guard normalizedDefaultRoot != "." else { return path }
            if path == "." { path = normalizedDefaultRoot }
            else if path != normalizedDefaultRoot, !path.hasPrefix(normalizedDefaultRoot + "/") {
                path = normalizedDefaultRoot + "/" + path
            }
        }
        _ = try normalizedComponents(path)
        return path
    }

    private func projectRelativePath(_ rawPath: String) throws -> String {
        var path = rawPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard !path.isEmpty, !path.contains("\0"), !looksLikeWindowsAbsolute(path) else {
            throw CodeReadWorkerCoreError.pathOutsideProject
        }
        if path.hasPrefix("/") {
            let requested = URL(fileURLWithPath: path).standardizedFileURL
                .resolvingSymlinksInPath()
            let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            guard requested.path == root.path || requested.path.hasPrefix(prefix) else {
                throw CodeReadWorkerCoreError.pathOutsideProject
            }
            path = requested.path == root.path
                ? "."
                : String(requested.path.dropFirst(prefix.count))
        } else if let cwd = normalizedRequestCWD {
            if path == cwd { path = "." }
            else if path.hasPrefix(cwd + "/") {
                path = String(path.dropFirst(cwd.count + 1))
            }
        }
        return path
    }

    private var normalizedRequestCWD: String? {
        requestCWD?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .nilIfEmpty
            .flatMap { $0 == "." ? nil : $0 }
    }

    func resolveExisting(_ path: String) throws -> URL {
        let components = try normalizedComponents(path)
        let candidate = components.reduce(root) { $0.appendingPathComponent($1) }
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw CodeReadWorkerCoreError.notFound
        }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard contains(resolved) else { throw CodeReadWorkerCoreError.pathOutsideProject }
        return resolved
    }

    private func normalizedComponents(_ path: String) throws -> [String] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasPrefix("/"), !trimmed.contains("\0") else {
            throw CodeReadWorkerCoreError.pathOutsideProject
        }
        var result: [String] = []
        for component in trimmed.split(separator: "/", omittingEmptySubsequences: true) {
            let value = String(component)
            if value == "." { continue }
            guard value != ".." else { throw CodeReadWorkerCoreError.pathOutsideProject }
            result.append(value)
        }
        return result
    }

    func readTextFile(url: URL) throws -> TextFile {
        guard let file = try readTextFile(url: url, unlessVersion: nil) else {
            throw CodeReadWorkerCoreError.invalidRequest("文件读取结果缺失")
        }
        return file
    }

    private func readTextFile(url: URL, unlessVersion knownVersion: String?) throws -> TextFile? {
        try checkDeadline()
        let descriptor = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw CodeReadWorkerCoreError.notFile }
        defer { _ = Darwin.close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG else {
            throw CodeReadWorkerCoreError.notFile
        }
        guard before.st_size <= ChatOSCodeReadWorkerEngine.maximumReadBytes else {
            throw CodeReadWorkerCoreError.fileTooLarge(Int(before.st_size))
        }
        let version = fileVersion(before)
        if knownVersion == version { return nil }
        var data = Data()
        data.reserveCapacity(Int(before.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            try checkDeadline()
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0, errno == EINTR { continue }
            guard count > 0,
                  data.count <= ChatOSCodeReadWorkerEngine.maximumReadBytes - count else {
                throw CodeReadWorkerCoreError.fileTooLarge(
                    max(Int(before.st_size), ChatOSCodeReadWorkerEngine.maximumReadBytes + 1)
                )
            }
            data.append(contentsOf: buffer[0..<count])
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0,
              version == fileVersion(after) else {
            throw CodeReadWorkerCoreError.invalidRequest("读取期间文件身份发生变化")
        }
        guard !data.prefix(8_000).contains(0),
              let content = String(data: data, encoding: .utf8) else {
            throw CodeReadWorkerCoreError.binaryFile
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return TextFile(byteCount: data.count, content: content, sha256: digest, version: version)
    }

    private func fileVersion(_ file: stat) -> String {
        "\(file.st_dev):\(file.st_ino):\(file.st_size):"
            + "\(file.st_mtimespec.tv_sec):\(file.st_mtimespec.tv_nsec):"
            + "\(file.st_ctimespec.tv_sec):\(file.st_ctimespec.tv_nsec)"
    }

    func checkDeadline(_ deadline: Int64? = nil) throws {
        if deadlinePassed(deadline ?? deadlineUnixMilliseconds) {
            throw CodeReadWorkerCoreError.deadlineExceeded
        }
    }

    func deadlinePassed(_ deadline: Int64) -> Bool {
        Int64(Date().timeIntervalSince1970 * 1_000) >= deadline
    }

    func operationDeadline(
        _ arguments: [String: CodeReadWorkerJSONValue],
        defaultDurationMilliseconds: Int? = nil
    ) -> Int64 {
        let duration = arguments.numberValue("timeout_ms").map {
            min(max(Int64($0), 50), 60_000)
        } ?? defaultDurationMilliseconds.map(Int64.init)
        guard let duration else { return deadlineUnixMilliseconds }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        return min(deadlineUnixMilliseconds, now + duration)
    }

    func contains(_ url: URL) -> Bool {
        url.path == root.path
            || url.path.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/")
    }

    func relativePath(_ url: URL) -> String {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        if resolved.path == root.path { return "." }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return resolved.path.hasPrefix(prefix) ? String(resolved.path.dropFirst(prefix.count)) : "."
    }

    func shouldSkip(_ url: URL) -> Bool {
        [".git", ".build", ".cache", ".next", ".idea", ".vscode", "node_modules",
         "DerivedData", "Pods", "target", "dist", "build", "vendor"]
            .contains(url.lastPathComponent)
    }

    func normalizedLines(_ content: String) -> [String] {
        // Swift treats CRLF as one Character, distinct from LF.
        content.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
    }

    func requiredString(
        _ arguments: [String: CodeReadWorkerJSONValue],
        _ key: String
    ) throws -> String {
        guard let value = arguments.stringValue(key)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            throw CodeReadWorkerCoreError.invalidRequest("缺少参数：\(key)")
        }
        return value
    }

    private func requiredNumber(
        _ arguments: [String: CodeReadWorkerJSONValue],
        _ key: String
    ) throws -> Double {
        guard let value = arguments.numberValue(key) else {
            throw CodeReadWorkerCoreError.invalidRequest("缺少参数：\(key)")
        }
        return value
    }

    private func looksLikeWindowsAbsolute(_ path: String) -> Bool {
        path.utf8.dropFirst().first == Character(":").asciiValue
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
