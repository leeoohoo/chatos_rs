import CryptoKit
import Darwin
import Foundation

struct WorkflowError: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    static let invalid = Self("Invalid workflow or missing binding. Check the schema and current task.")
    static let interrupted = Self("Workflow interrupted: window, input or current pixels changed. Observe again. Never replay uncertain input.")
    static let evidence = Self("Required visual evidence is missing, conflicting or ambiguous. Inspect the current screen.")
    static let blocked = Self("This version already has a result or unresolved action. Verify it read-only. Do not submit again.")
    static let storage = Self("Workflow storage unavailable or incompatible. Do not repeat any external action.")
}

func workflowDigest(_ values: [String]) -> String {
    // Length prefixes prevent two different tuples from sharing a journal key.
    var digest = SHA256()
    for value in values {
        digest.update(data: Data("\(value.utf8.count):\(value)".utf8))
    }
    let digits = Array("0123456789abcdef".utf8)
    var bytes: [UInt8] = []
    bytes.reserveCapacity(64)
    for byte in digest.finalize() {
        bytes.append(digits[Int(byte >> 4)])
        bytes.append(digits[Int(byte & 15)])
    }
    return String(decoding: bytes, as: UTF8.self)
}

enum WorkflowKind: String, Codable, Sendable { case task, visual, obsidian, release }
enum WorkflowGoal: String, Codable, Sendable, CaseIterable { case select, preview, publish }

// Only allowlisted legacy navigation labels can be stored verbatim.
struct WorkflowStep: Codable, Equatable, Sendable {
    enum Role: String, Codable, Sendable {
        case navigate, scroll, folder, note, section, catalog, package, path, candidate, selection, fileEcho
        case upload, preview, commit, receipt, learned
    }
    let role: Role
    var labels: [String] = []
    var delta: Int?
    var limit: Int?
    var failureLine = false
    var rule: TaskRule?

    init(_ role: Role) { self.role = role }

    func validate() throws {
        if role != .learned && rule != nil { throw WorkflowError.invalid }
        switch role {
        case .learned:
            guard labels.isEmpty, delta == nil, limit == nil, !failureLine, let rule else { throw WorkflowError.invalid }
            try rule.validate()
        case .navigate:
            guard (1...4).contains(labels.count), Set(labels).count == labels.count,
                  labels.allSatisfy(LabelNavigation.labels.contains), delta == nil, limit == nil else { throw WorkflowError.invalid }
        case .scroll:
            guard labels.isEmpty, let delta, (-500 ... -80).contains(delta) || (80...500).contains(delta),
                  let limit, (1...5).contains(limit) else { throw WorkflowError.invalid }
        default:
            guard self == Self(role) else { throw WorkflowError.invalid }
        }
    }
}

struct WorkflowTemplate: Codable, Equatable, Sendable {
    let id: String
    let kind: WorkflowKind
    let bundle: String
    let scope: String
    let steps: [WorkflowStep]
    var revision = 0

    static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: /[a-z][a-z0-9_-]{1,47}/) != nil
    }

    func validate() throws {
        guard Self.validID(id), (1...(kind == .task ? 64 : 16)).contains(steps.count),
              bundle.wholeMatch(of: /[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+)+/) != nil,
              scope.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw WorkflowError.invalid }
        for step in steps { try step.validate() }
        let roles = steps.map(\.role)
        switch kind {
        case .task:
            try validateTask()
        case .visual:
            guard steps.count <= 4, roles.allSatisfy({ $0 == .navigate || $0 == .scroll }) else { throw WorkflowError.invalid }
        case .obsidian:
            guard bundle == "md.obsidian", roles == [.folder, .note, .section] || roles == [.note, .section]
            else { throw WorkflowError.invalid }
        case .release:
            var sequence: [WorkflowStep.Role] = [.package, .path, .candidate, .selection, .fileEcho]
            if roles.first == .catalog { sequence.insert(.catalog, at: 0) }
            guard bundle == "com.google.Chrome",
                  [sequence, sequence + [.upload, .preview], sequence + [.upload, .preview, .commit, .receipt]].contains(roles)
            else { throw WorkflowError.invalid }
        }
    }

    func permits(_ goal: WorkflowGoal) -> Bool {
        switch goal {
        case .select: steps.contains { $0.role == .fileEcho }
        case .preview: steps.contains { $0.role == .preview }
        case .publish: steps.contains { $0.role == .receipt }
        }
    }
}

struct WorkflowLibrary: Codable, Sendable {
    struct History: Codable, Sendable {
        var versions: [WorkflowTemplate]
        var active: Int
        var enabled = true
        var verifiedRuns = 0
        var interruptions = 0
        var current: WorkflowTemplate { versions[active] }
    }

    struct Entry: Codable, Sendable {
        enum Phase: String, Codable, Sendable { case uploading, committing, verified }
        var phase: Phase
        let binding: String
    }

    var format = 1
    var items: [String: History] = [:]
    var journal: [String: Entry] = [:]
    // Optional for libraries created before automatic learning. Forgetting
    // an automatic template prevents silently creating it again.
    var forgotten: Set<String>?

    func validate() throws {
        guard format == 1, items.count <= 128, journal.count <= 4096 else { throw WorkflowError.storage }
        if let forgotten {
            guard forgotten.count <= 4096, forgotten.allSatisfy(WorkflowTemplate.validID) else { throw WorkflowError.storage }
        }
        for (id, item) in items {
            guard item.versions.indices.contains(item.active), item.versions.count <= 8 else { throw WorkflowError.storage }
            for t in item.versions {
                try t.validate()
                guard id == t.id, t.kind == item.current.kind, t.bundle == item.current.bundle,
                      t.scope == item.current.scope, t.revision > 0 else { throw WorkflowError.storage }
            }
        }
    }

    mutating func install(_ template: WorkflowTemplate, replacing: Int?) throws {
        try template.validate()
        var t = template
        guard items[t.id]?.current.revision == replacing else {
            throw WorkflowError("Template changed or already exists. Inspect it before revising.")
        }
        if var item = items[t.id] {
            guard item.current.scope == t.scope, item.current.kind == t.kind, item.current.bundle == t.bundle else {
                throw WorkflowError("Different target. Use a separate workflow ID.")
            }
            t.revision = (item.versions.last?.revision ?? 0) + 1
            item.versions.append(t)
            if item.versions.count > 8 { item.versions.removeFirst() }
            item.active = item.versions.count - 1
            items[t.id] = item
        } else {
            t.revision = 1
            items[t.id] = History(versions: [t], active: 0)
        }
    }

    mutating func manage(_ id: String, action: String, revision: Int?) throws {
        guard var item = items[id] else { throw WorkflowError.invalid }
        switch action {
        case "enable", "disable": item.enabled = action == "enable"
        case "delete":
            if id.hasPrefix("auto-") { forgotten = (forgotten ?? []).union([id]) }
            items[id] = nil
            return // Does not erase unresolved actions.
        case "rollback":
            guard let i = item.versions.firstIndex(where: { $0.revision == revision }) else { throw WorkflowError.invalid }
            item.active = i
        default: throw WorkflowError.invalid
        }
        items[id] = item
    }
}

/// The service owns a single instance. A second ChatOS worker must read the
/// latest version under the same lock before every mutation, including claims.
final class WorkflowStore {
    private let directory: URL?
    private var memory = WorkflowLibrary()
    var persistent: Bool { directory != nil }

    static var configuredRoot: String? {
        root(for: ProcessInfo.processInfo.environment)
    }

    static func root(for env: [String: String]) -> String? {
        // A managed worker must never read the standalone user's library.
        if env["CHATOS_PLUGIN_RUNTIME_SESSION_ID"] != nil || env["CHATOS_PLUGIN_COMPONENT_KEY"] != nil {
            return env["CHATOS_PLUGIN_DATA_DIR"]
        }
        if let configured = env["CHATOS_PLUGIN_DATA_DIR"] ?? env["COMPUTER_USE_WORKFLOW_DIR"] {
            return configured
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("Visual Computer Use", isDirectory: true).path
    }

    init(root: String? = WorkflowStore.configuredRoot) {
        if let root, root.hasPrefix("/"), root != "/" {
            directory = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("workflows/v1")
        } else { directory = nil }
    }

    func read() throws -> WorkflowLibrary {
        // Read-only observations should not create directories or a lock file
        // for a user who has never saved a workflow.
        if let directory {
            var info = stat()
            if lstat(directory.path, &info) != 0, errno == ENOENT {
                let parent = directory.deletingLastPathComponent()
                if lstat(parent.path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR { throw WorkflowError.storage }
                return WorkflowLibrary()
            }
        }
        return try transaction(write: false) { $0 }
    }

    @discardableResult
    func transaction<T>(write: Bool = true, _ operation: (inout WorkflowLibrary) throws -> T) throws -> T {
        guard let directory else {
            var work = memory
            let result = try operation(&work)
            try work.validate()
            if write { memory = work }
            return result
        }
        do {
            let manager = FileManager.default
            for dir in [directory.deletingLastPathComponent(), directory] {
                try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let values = try dir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { throw WorkflowError.storage }
            }
            let lock = open(directory.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw WorkflowError.storage }
            defer { close(lock) }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw WorkflowError.storage }
            let file = directory.appendingPathComponent("library.json")
            var library = WorkflowLibrary()
            var info = stat()
            if lstat(file.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_size < 8_388_608 else { throw WorkflowError.storage }
                library = try JSONDecoder().decode(WorkflowLibrary.self, from: Data(contentsOf: file))
                try library.validate()
            } else if errno != ENOENT { throw WorkflowError.storage }
            let result = try operation(&library)
            if write {
                try library.validate()
                let bytes = try JSONEncoder().encode(library)
                guard bytes.count < 8_388_608 else { throw WorkflowError.storage }
                let temp = directory.appendingPathComponent(UUID().uuidString)
                let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw WorkflowError.storage }
                defer { close(fd); unlink(temp.path) }
                let output = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                try output.write(contentsOf: bytes)
                try output.synchronize()
                guard rename(temp.path, file.path) == 0 else { throw WorkflowError.storage }
            }
            return result
        } catch let error as WorkflowError { throw error }
        catch { throw WorkflowError.storage }
    }
}
