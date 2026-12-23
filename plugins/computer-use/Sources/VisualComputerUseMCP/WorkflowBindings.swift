import CryptoKit
import Darwin
import Foundation
import MCP

typealias WorkflowArgs = [String: Value]

extension Dictionary where Key == String, Value == MCP.Value {
    func line(_ key: String) throws -> String {
        guard let text = self[key]?.stringValue, (1...128).contains(text.utf16.count),
              text.trimmingCharacters(in: .whitespacesAndNewlines) == text,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl })
        else { throw WorkflowError.invalid }
        return text
    }

    func strings(_ key: String) throws -> [String] {
        guard let values = self[key]?.arrayValue, values.count <= 24 else { throw WorkflowError.invalid }
        return try values.map { try ["item": $0].line("item") }
    }
}

struct WorkflowBuild: Equatable, Sendable {
    let plugin: String
    let version: String
    let sha256: String
    let marketplace: String
    let publisher: String
    let channel: String
    let permissions: [String]
    let path: String?
    let grant: WorkflowFileGrant?
    let account: String

    static let origin = "admin.jgoool.com"
    var file: String { "\(plugin)-\(version).tgz" }
    var scope: String { workflowDigest([Self.origin, marketplace, plugin, publisher, account, "macos-arm64"] + permissions) }
    // The marketplace rejects a second release even on a different channel.
    var conflict: String { workflowDigest([Self.origin, marketplace, plugin, version]) }
    var binding: String { workflowDigest([scope, conflict, sha256, channel]) }

    init(_ args: WorkflowArgs, verifyOnly: Bool = false) throws {
        guard Set(args.keys).isSubset(of: ["plugin", "version", "sha256", "marketplace", "publisher",
                                         "channel", "permissions", "path", "file_grant_id", "platform", "account"]) else { throw WorkflowError.invalid }
        plugin = try args.line("plugin")
        version = try args.line("version")
        sha256 = try args.line("sha256")
        marketplace = try args.line("marketplace")
        publisher = try args.line("publisher")
        account = try args.line("account")
        channel = try args.line("channel")
        permissions = try args.strings("permissions").sorted()
        if args["file_grant_id"] != nil {
            guard args["path"] == nil else { throw WorkflowError.invalid }
            grant = try WorkflowFileGrant(id: args.line("file_grant_id"), expected: sha256)
            path = grant?.path
        } else {
            grant = nil
            path = try args["path"].map { _ in try args.line("path") }
        }
        guard [plugin, marketplace, publisher].allSatisfy({ $0.wholeMatch(of: /[a-z0-9]+(-[a-z0-9]+)*/) != nil }),
              version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?/) != nil,
              args["platform"] == "macos-arm64", ["stable", "beta", "canary"].contains(channel),
              sha256.wholeMatch(of: /[a-f0-9]{64}/) != nil, Set(permissions).count == permissions.count,
              !permissions.isEmpty, permissions.allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9.-]+( · required)?/) != nil })
        else { throw WorkflowError.invalid }
        if let path {
            let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            guard path.hasPrefix("/"), path.utf16.count <= 128, !path.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl || (0xF700...0xF8FF).contains($0.value)
            }), parts.last.map(String.init) == file,
                  !parts.contains(where: { ["", ".", ".."].contains($0) }) else { throw WorkflowError.invalid }
        } else if !verifyOnly { throw WorkflowError.invalid }
    }

    // Only a live host grant can supply the digest if the sandbox denies reading bytes.
    func checkArtifact() throws {
        let failure = WorkflowError("Cannot verify the exact authorized local .tgz. Stop before upload.")
        guard let path, let resolved = realpath(path, nil) else { throw failure }
        defer { free(resolved) }
        let canonical = String(cString: resolved)
        guard canonical == path || ((path.hasPrefix("/tmp/") || path.hasPrefix("/var/")) &&
            canonical == "/private" + path) else { throw failure }
        try grant?.revalidate(expected: sha256)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == EACCES || errno == EPERM, let grant {
            try grant.revalidate(expected: sha256)
            return
        }
        guard fd >= 0 else { throw failure }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...536_870_912).contains(info.st_size) else { throw failure }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var hash = SHA256()
        var count = 0
        do {
            while let data = try handle.read(upToCount: 262144), !data.isEmpty {
                try Task.checkCancellation()
                count += data.count
                guard count <= info.st_size else { throw failure }
                hash.update(data: data)
            }
        } catch { throw failure }
        guard count == info.st_size, hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256
        else { throw failure }
    }
}

struct WorkflowNote: Sendable {
    let vault: String
    let folder: String
    let note: String
    let section: String
    var scope: String { workflowDigest([vault]) }

    init(_ args: WorkflowArgs) throws {
        guard Set(args.keys) == ["vault", "folder", "note", "section"] else { throw WorkflowError.invalid }
        vault = try args.line("vault")
        folder = try args.line("folder")
        note = try args.line("note")
        section = try args.line("section")
        guard Set([vault, folder, note, section]).count == 4 else { throw WorkflowError.invalid }
    }
}

struct WorkflowDraft: Sendable {
    let id: String
    let kind: WorkflowKind
    let replacing: Int?
    var template: WorkflowTemplate?
    var target: ObservedDesktop?
    let started = ContinuousClock.now
    var interrupted = false
    var trace: TaskTrace?

    mutating func record(_ step: VisualSteps, report: VisualStepsReport?, bundle: String, before: ObservedDesktop,
                         after: ObservedDesktop, scope: String) {
        guard !interrupted, kind == .visual, report?.reason == .verified, let posted = report?.actionsPosted,
              posted > 0, before.sameDestination(as: after), target == before,
              bundle == template?.bundle, scope == template?.scope, var steps = template?.steps, steps.count < 4 else {
            interrupted = true
            return
        }
        var node: WorkflowStep
        switch step.route {
        case .navigate(let labels):
            guard labels.count == posted else { interrupted = true; return }
            node = WorkflowStep(.navigate)
            node.labels = labels
        case .scroll(let delta, let limit):
            node = WorkflowStep(.scroll)
            node.delta = Int(delta)
            node.limit = limit
        }
        node.failureLine = step.stop != nil
        steps.append(node)
        template = WorkflowTemplate(id: id, kind: kind, bundle: bundle, scope: scope, steps: steps)
        target = after
    }
}

extension WorkflowStep {
    func bind(_ args: WorkflowArgs, observation: String) throws -> WorkflowArgs {
        guard Set(args.keys) == (failureLine ? ["expect_text", "stop_on_text"] : ["expect_text"]) else {
            throw WorkflowError.invalid
        }
        var bound = args
        bound["observation_id"] = .string(observation)
        switch role {
        case .navigate: bound["navigation_labels"] = .array(labels.map(Value.string))
        case .scroll:
            guard let delta, let limit else { throw WorkflowError.invalid }
            bound["scroll_y"] = .int(delta)
            bound["max_scrolls"] = .int(limit)
        default: throw WorkflowError.invalid
        }
        _ = try VisualSteps(bound)
        return bound
    }
}
