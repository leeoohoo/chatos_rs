import ChatOSCore
import Foundation

/// Fixed, read-only Git evidence tools for CodeMaintainerRead.
///
/// The model never supplies Git arguments or refs. A diff path must match a change in a fresh
/// snapshot, and the model-visible payload deliberately omits repository and absolute paths.
enum NativeMCPProjectGitReadTools {
    static let toolNames: Set<String> = ["project_git_snapshot", "project_git_diff"]
    private static let maximumModelDiffBytes = 256 * 1_024
    private static let maximumModelChanges = 250
    private static let maximumModelBranches = 100
    private static let maximumModelRemotes = 100
    private static let maximumRecentCommits = 40

    static var toolDefinitions: [NativeJSONValue] {
        [
            definition(
                name: "project_git_snapshot",
                description: "读取当前项目的受限 Git 快照，包括 HEAD、最近本地提交、分支、upstream、脱敏远端和工作区变更。不会访问网络或修改仓库。",
                properties: [:],
                required: []
            ),
            definition(
                name: "project_git_diff",
                description: "读取当前 Git 快照中一个变更文件的受限 diff。path 必须精确来自 project_git_snapshot；不接受任意 Git 参数、ref 或命令。",
                properties: [
                    "path": .object([
                        "type": .string("string"),
                        "minLength": .number(1),
                        "maxLength": .number(16 * 1_024),
                    ]),
                    "staged": .object([
                        "type": .string("boolean"),
                        "description": .string("true 读取 index diff；false 读取工作区或 untracked diff。"),
                    ]),
                ],
                required: ["path", "staged"]
            ),
        ]
    }

    static func call(
        service: NativeProjectGitService,
        name: String,
        arguments: [String: NativeJSONValue],
        projectRoot: URL
    ) async throws -> NativeJSONValue {
        switch name {
        case "project_git_snapshot":
            guard arguments.isEmpty else { throw NativeMCPProjectGitReadError.invalidArguments }
            return snapshotPayload(try await service.snapshot(projectRoot: projectRoot.path))
        case "project_git_diff":
            guard arguments.count == 2,
                  let path = arguments["path"]?.jsonString,
                  let staged = arguments["staged"]?.jsonBool,
                  !path.isEmpty else {
                throw NativeMCPProjectGitReadError.invalidArguments
            }
            let snapshot = try await service.snapshot(projectRoot: projectRoot.path)
            guard snapshot.isRepository,
                  let change = snapshot.changes.first(where: { $0.path == path }),
                  staged ? change.hasStagedChanges : change.hasWorkingTreeChanges else {
                throw NativeMCPProjectGitReadError.changeNotInSnapshot
            }
            let diff = try await service.diff(
                projectRoot: projectRoot.path,
                change: change,
                staged: staged
            )
            let bounded = boundedUTF8(diff.content, maximumBytes: maximumModelDiffBytes)
            return .object([
                "path": .string(diff.path),
                "staged": .bool(diff.isStaged),
                "content": .string(bounded.value),
                "truncated": .bool(bounded.truncated),
                "content_bytes": .number(Double(diff.content.utf8.count)),
            ])
        default:
            throw NativeMCPProjectGitReadError.unsupportedTool
        }
    }

    private static func snapshotPayload(_ snapshot: ProjectGitSnapshot) -> NativeJSONValue {
        let truncated = snapshot.changes.count > maximumModelChanges
            || snapshot.branches.count > maximumModelBranches
            || snapshot.remotes.count > maximumModelRemotes
            || snapshot.commits.count > maximumRecentCommits
        return .object([
            "is_repository": .bool(snapshot.isRepository),
            "current_branch": optional(snapshot.currentBranch),
            "detached_commit": optional(snapshot.detachedCommit),
            "head_commit": optional(snapshot.headCommit),
            "recent_commits": .array(snapshot.commits.prefix(maximumRecentCommits).map { commit in
                let subject = boundedUTF8(commit.subject, maximumBytes: 512)
                return .object([
                    "id": .string(commit.id),
                    "subject": .string(subject.value),
                    "subject_truncated": .bool(subject.truncated),
                ])
            }),
            "upstream": optional(snapshot.upstream),
            "ahead_count": .number(Double(snapshot.aheadCount)),
            "behind_count": .number(Double(snapshot.behindCount)),
            "has_head": .bool(snapshot.hasHead),
            "changes": .array(snapshot.changes.prefix(maximumModelChanges).map { change in
                .object([
                    "path": .string(change.path),
                    "original_path": optional(change.originalPath),
                    "index_status": .string(change.indexStatus),
                    "work_tree_status": .string(change.workTreeStatus),
                    "kind": .string(change.kind.rawValue),
                    "has_staged_changes": .bool(change.hasStagedChanges),
                    "has_working_tree_changes": .bool(change.hasWorkingTreeChanges),
                ])
            }),
            "branches": .array(snapshot.branches.prefix(maximumModelBranches).map { branch in
                .object([
                    "name": .string(branch.name),
                    "is_current": .bool(branch.isCurrent),
                    "upstream": optional(branch.upstream),
                ])
            }),
            "remotes": .array(snapshot.remotes.prefix(maximumModelRemotes).map { remote in
                let sanitized = sanitizeRemoteURL(remote.url)
                return .object([
                    "name": .string(remote.name),
                    "url": .string(sanitized.value),
                    "url_is_redacted": .bool(sanitized.redacted),
                ])
            }),
            "truncated": .bool(truncated),
        ])
    }

    static func sanitizeRemoteURL(_ value: String) -> (value: String, redacted: Bool) {
        guard !value.isEmpty else { return ("", false) }
        guard value.utf8.count <= 16 * 1_024,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return ("[remote URL redacted]", true)
        }
        let prefix = value.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let withoutSuffix = String(prefix)
        if let schemeRange = withoutSuffix.range(of: "://") {
            let scheme = String(withoutSuffix[..<schemeRange.lowerBound])
            if scheme.lowercased() == "file" { return ("[local remote URL redacted]", true) }
            let remainder = String(withoutSuffix[schemeRange.upperBound...])
            let slash = remainder.firstIndex(of: "/") ?? remainder.endIndex
            let authority = String(remainder[..<slash])
            let host = authority.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? authority
            let result = "\(scheme)://\(host)\(remainder[slash...])"
            return (result, result != value)
        }
        if let at = withoutSuffix.firstIndex(of: "@") {
            let userInfo = String(withoutSuffix[..<at])
            let location = String(withoutSuffix[withoutSuffix.index(after: at)...])
            if let colon = userInfo.firstIndex(of: ":") {
                let user = String(userInfo[..<colon])
                let result = user.isEmpty ? location : "\(user)@\(location)"
                return (result, true)
            }
        }
        if withoutSuffix.hasPrefix("/") || withoutSuffix.hasPrefix("~")
            || (withoutSuffix.utf8.count > 1 && withoutSuffix[withoutSuffix.index(after: withoutSuffix.startIndex)] == ":") {
            return ("[local remote URL redacted]", true)
        }
        return (withoutSuffix, withoutSuffix != value)
    }

    private static func boundedUTF8(_ value: String, maximumBytes: Int) -> (value: String, truncated: Bool) {
        guard value.utf8.count > maximumBytes else { return (value, false) }
        let end = value.utf8.index(value.utf8.startIndex, offsetBy: maximumBytes)
        return (String(decoding: value.utf8[..<end], as: UTF8.self), true)
    }

    private static func optional(_ value: String?) -> NativeJSONValue {
        value.map(NativeJSONValue.string) ?? .null
    }

    private static func definition(
        name: String,
        description: String,
        properties: [String: NativeJSONValue],
        required: [String]
    ) -> NativeJSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required.map(NativeJSONValue.string)),
                "additionalProperties": .bool(false),
            ]),
        ])
    }
}

enum NativeMCPProjectGitReadError: LocalizedError {
    case invalidArguments
    case changeNotInSnapshot
    case unsupportedTool

    var errorDescription: String? {
        switch self {
        case .invalidArguments: "Git read arguments are invalid."
        case .changeNotInSnapshot: "The requested path and stage are not present in the current Git snapshot."
        case .unsupportedTool: "Unsupported Git read tool."
        }
    }
}
