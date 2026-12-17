import ChatOSCodeReadWorkerProtocol
import CryptoKit
import Darwin
import Foundation

enum RipgrepSearch {
    static func search(
        executable: URL,
        pattern: String,
        start: URL,
        root: URL,
        maximumResults: Int,
        caseInsensitive: Bool,
        maximumLineCharacters: Int,
        partialOnTimeout: Bool,
        deadlineUnixMilliseconds: Int64
    ) throws -> (results: [CodeReadWorkerJSONValue], truncated: Bool) {
        let relativePath = relative(start, to: root)
        let rg = Process()
        rg.executableURL = executable
        rg.currentDirectoryURL = root
        rg.arguments = [
            "--json", "--fixed-strings", "--hidden", "--no-messages",
            "--max-filesize", String(ChatOSCodeReadWorkerEngine.maximumReadBytes),
            "--max-columns", String(max(1_000, maximumLineCharacters)),
            "--max-columns-preview",
        ] + (caseInsensitive ? ["--ignore-case"] : [])
            + ChatOSCodeReadWorkerEngine.ignoredGlobs.flatMap { ["--glob", $0] }
            + ["--", pattern, relativePath]
        let limiter = Process()
        limiter.executableURL = URL(fileURLWithPath: "/usr/bin/head")
        limiter.arguments = ["-n", String(maximumResults * 4 + 100)]
        let bridge = Pipe()
        let output = Pipe()
        rg.standardInput = FileHandle.nullDevice
        rg.standardOutput = bridge
        rg.standardError = FileHandle.nullDevice
        limiter.standardInput = bridge
        limiter.standardOutput = output
        limiter.standardError = FileHandle.nullDevice
        let capture = BoundedCapture(maximumBytes: 8 * 1_024 * 1_024)
        output.fileHandleForReading.readabilityHandler = { handle in
            capture.append(handle.availableData)
        }
        do {
            try limiter.run()
            try rg.run()
        } catch {
            if limiter.isRunning { _ = Darwin.kill(limiter.processIdentifier, SIGKILL) }
            output.fileHandleForReading.readabilityHandler = nil
            throw CodeReadWorkerCoreError.searchFailed("无法启动项目文本搜索进程")
        }
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            try? output.fileHandleForReading.close()
            if rg.isRunning { _ = Darwin.kill(rg.processIdentifier, SIGKILL) }
            if limiter.isRunning { _ = Darwin.kill(limiter.processIdentifier, SIGKILL) }
        }
        var timedOut = false
        while limiter.isRunning {
            if Int64(Date().timeIntervalSince1970 * 1_000) >= deadlineUnixMilliseconds {
                _ = Darwin.kill(rg.processIdentifier, SIGTERM)
                _ = Darwin.kill(limiter.processIdentifier, SIGTERM)
                timedOut = true
                break
            }
            usleep(5_000)
        }
        if timedOut, !partialOnTimeout {
            throw CodeReadWorkerCoreError.deadlineExceeded
        }
        let rgDeadline = Date().addingTimeInterval(0.5)
        while rg.isRunning, Date() < rgDeadline { usleep(5_000) }
        if rg.isRunning { _ = Darwin.kill(rg.processIdentifier, SIGKILL) }
        capture.append(output.fileHandleForReading.readDataToEndOfFile())
        let snapshot = capture.snapshot
        var matches: [CodeReadWorkerJSONValue] = []
        for line in String(decoding: snapshot.data, as: UTF8.self).split(separator: "\n") {
            guard matches.count < maximumResults,
                  let json = try? JSONDecoder().decode(
                    CodeReadWorkerJSONValue.self,
                    from: Data(line.utf8)
                  ),
                  case let .object(rootObject) = json,
                  rootObject.stringValue("type") == "match",
                  case let .object(data)? = rootObject["data"],
                  case let .object(path)? = data["path"],
                  let rawPath = path.stringValue("text"),
                  let lineNumber = data.numberValue("line_number"),
                  case let .object(lines)? = data["lines"] else { continue }
            let text = (lines.stringValue("text") ?? "").trimmingCharacters(in: .newlines)
            let normalizedPath = rawPath.hasPrefix("./") ? String(rawPath.dropFirst(2)) : rawPath
            let column = firstMatchColumn(data: data, text: text)
            matches.append(.object([
                "path": .string(normalizedPath),
                "line": .number(lineNumber),
                "column": .number(Double(column)),
                "text": .string(String(text.prefix(maximumLineCharacters))),
            ]))
        }
        return (
            matches,
            snapshot.discarded || matches.count >= maximumResults || timedOut
        )
    }

    static func relative(_ url: URL, to root: URL) -> String {
        if url.path == root.path { return "." }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : "."
    }

    private static func firstMatchColumn(
        data: [String: CodeReadWorkerJSONValue],
        text: String
    ) -> Int {
        guard case let .array(submatches)? = data["submatches"],
              case let .object(first)? = submatches.first,
              let byteOffset = first.numberValue("start"), byteOffset >= 0 else { return 1 }
        let prefix = text.utf8.prefix(Int(byteOffset))
        return String(decoding: prefix, as: UTF8.self).count + 1
    }
}

private final class BoundedCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int
    var data = Data()
    private var discarded = false

    init(maximumBytes: Int) { self.maximumBytes = maximumBytes }

    func append(_ value: Data) {
        guard !value.isEmpty else { return }
        lock.withLock {
            let available = max(0, maximumBytes - data.count)
            data.append(value.prefix(available))
            if value.count > available { discarded = true }
        }
    }

    var snapshot: (data: Data, discarded: Bool) {
        lock.withLock { (data, discarded) }
    }
}
