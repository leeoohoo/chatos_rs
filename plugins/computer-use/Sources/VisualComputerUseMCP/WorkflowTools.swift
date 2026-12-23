import Foundation
import MCP

enum WorkflowTools {
    static let desktop: Set<String> = ["workflow_run", "workflow_verify", "workflow_upload", "workflow_commit"]
    static let external: Set<String> = ["workflow_upload", "workflow_commit"]

    private static let text: Value = .object(["type": "string", "minLength": 1, "maxLength": 128])
    private static let version: Value = .object(["type": "integer", "minimum": 1])
    private static let id: Value = .object(["type": "string", "pattern": "^[a-z][a-z0-9_-]{1,47}$",
                                            "description": "Public non-sensitive workflow slug, not a note, path or account."])
    private static let coordinate: Value = .object(["type": "number"])
    private static let variables: Value = .object(["type": "object", "maxProperties": 32, "additionalProperties": text])
    private static let kind = choices(["task", "visual", "obsidian", "release"])
    private static func choices(_ strings: [String]) -> Value {
        .object(["type": "string", "enum": .array(strings.map(Value.string))])
    }

    private static func schema(_ fields: WorkflowArgs, _ required: [String]) -> Value {
        .object(["type": "object", "additionalProperties": false,
                 "properties": .object(fields), "required": .array(required.map(Value.string))])
    }

    private static let build = schema([
        "plugin": text, "version": text, "sha256": text, "marketplace": text, "publisher": text,
        "platform": choices(["macos-arm64"]), "account": text, "channel": choices(["stable", "beta", "canary"]),
        "file_grant_id": text, "path": text, "permissions": .object(["type": "array", "items": text, "minItems": 1, "maxItems": 24])
    ], ["plugin", "version", "sha256", "marketplace", "publisher", "platform", "account", "channel", "permissions"])
    private static let approval: WorkflowArgs = ["observation_id": text, "id": id, "ticket": text, "build": build]

    private static func tool(_ name: String, _ description: String, _ fields: WorkflowArgs, _ required: [String],
                             read: Bool = false) -> Tool {
        let effect = external.contains(name)
        var policy: WorkflowArgs = [:]
        if effect {
            policy["chatos/approvalMode"] = "per_call"
            policy["chatos/riskLevel"] = "high"
        }
        if desktop.contains(name) || name == "workflow_learn" { policy["chatos/requiredPermissions"] = ["computer.control"] }
        return Tool(name: name, description: description, inputSchema: schema(fields, required),
                    annotations: .init(readOnlyHint: read, destructiveHint: effect || name == "workflow_run", idempotentHint: read,
                                       openWorldHint: desktop.contains(name)),
                    _meta: Metadata(additionalFields: policy))
    }

    static let tools: [Tool] = [
        tool("workflow_find", "List or inspect local workflow templates, version history, binding roles and storage. No screen access.",
             ["id": id, "kind": kind], [], read: true),
        tool("workflow_learn", """
             Only with permission to remember this task. For ANY new task start with id, kind=task (default), observation_id,
             and a unique public context line. Demonstrate ordinary tools with latest observation_id, no macros.
             review or finish with observation_id, expect_text (new terminal line), optional variables mapping semantic names
             to demonstrated values, and reversible (1-based ordinary action numbers for reviewed reversible clicks only,
             excluding moves and observations). The plugin infers slots, targets and receipts. Uncertain actions stay manual.
             For visual, include observation_id and one visible context line, then demonstrate verified run_visual_steps.
             For obsidian or release, use workflow_run in the draft. Finish only on verified success, or discard.
             To revise, include the active revision when starting. Never demonstrate secrets.
             """, ["action": choices(["start", "review", "finish", "discard"]), "id": id, "kind": kind,
                    "revision": version, "observation_id": text, "context": text, "expect_text": text,
                    "variables": variables, "reversible": .object(["type": "array", "items": version, "maxItems": 64])], ["action", "id"]),
        tool("workflow_manage", "Manage a named template. Deletion does not clear pending effects. Supply revision for rollback.",
             ["id": id, "action": choices(["enable", "disable", "delete", "rollback"]), "revision": version], ["id", "action"]),
        tool("workflow_run", """
             Prefer one call without id: supply observation_id, a unique visible workspace context, exact new expected
             result line expect_text and current variables. A unique match runs now. On demonstrate, use ordinary
             tools. The verified goal saves automatically. For notes or build+goal omit id, context and expect_text.
             With id, run a learned segment or teach a typed recipe. Rebind every value.
             Task: variables by slot. Entry context is visually matched. Optional through limits the last step. At a checkpoint check current
             authority and complete the indicated ordinary actions once, then pass resume with unchanged bindings and limit.
             Only for a field step at entry, supply field from the latest image after checking empty, focused, non-sensitive input.
             Visual: context and one destinations object per recorded segment. Obsidian: notes in visible sidebar.
             Release: trusted build with session file_grant_id (standalone: authorized path) and explicit goal, on the Chinese ChatOS catalog in Chrome.
             A publish goal needs workflow_verify precheck first. Stops BEFORE upload or commit. inspect_only sends no input.
             Never restart an uncertain action.
             """, [
                 "observation_id": text, "id": id, "context": text, "inspect_only": .object(["type": "boolean"]),
                 "field": schema(["x": coordinate, "y": coordinate, "width": coordinate, "height": coordinate],
                                 ["x", "y", "width", "height"]),
                 "expect_text": text, "variables": variables, "resume": text, "through": version,
                 "destinations": .object(["type": "array", "minItems": 1, "maxItems": 4,
                                           "items": schema(["expect_text": text, "stop_on_text": text], ["expect_text"])]),
                 "notes": schema(["vault": text, "folder": text, "note": text, "section": text], ["vault", "folder", "note", "section"]),
                 "build": build, "goal": choices(["select", "preview", "publish"])
             ], ["observation_id"]),
        tool("workflow_upload", """
             Upload this exact file once for analysis. Requires current upload authority, a fresh selection ticket
             and identical build values. Persists a server artifact. Inspect the verified preview before proceeding.
             """, approval, approval.keys.sorted()),
        tool("workflow_commit", """
             Irreversibly publish exactly once. Only on current explicit release authority, after checking all preview fields,
             policy and scope. Requires the fresh upload ticket and identical build. On uncertainty verify only.
             """, approval, approval.keys.sorted()),
        tool("workflow_verify", """
             Check the visible releases list (mode precheck or receipt) or recover a pending upload on its preview (preview).
             Read-only desktop. A missing visible version is NOT proof of absence. Never retry a pending action.
             """, ["observation_id": text, "mode": choices(["precheck", "receipt", "preview"]), "build": build],
             ["observation_id", "mode", "build"])
    ]
}
