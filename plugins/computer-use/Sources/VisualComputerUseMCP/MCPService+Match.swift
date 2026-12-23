import Foundation
import MCP

extension MCPService {
    // The worker cannot see the conversation. Require the caller's current
    // intent and values, then prove the entry on the live desktop.
    func matchWorkflow(_ args: WorkflowArgs, _ before: ObservedDesktop,
                       _ library: WorkflowLibrary) async throws -> CallTool.Result {
        if args["build"] != nil || args["notes"] != nil {
            return try await matchTyped(args, before, library)
        }
        guard Set(args.keys).isSubset(of: ["observation_id", "context", "expect_text", "variables", "inspect_only", "field"]),
              let app = before.bundle else { throw WorkflowError.invalid }
        let context = try args.line("context")
        let terminal = try args.line("expect_text")
        let values = try TaskValues(args["variables"])
        let scope = workflowDigest([context])
        let expected = try TextExpectation(terminal)
        guard !AutomaticTrace.sensitive(context), !AutomaticTrace.sensitive(terminal),
              !values.fields.values.contains(where: AutomaticTrace.sensitive) else { throw WorkflowError.invalid }
        var runner = WorkflowRunner(io: workflowIO, initial: before, bundle: app)
        let view = try await runner.start()
        try AutomaticTrace.check(view)
        _ = try view.unique([context])
        guard !view.lines.contains(where: { expected.matches($0.text) }) else {
            throw WorkflowError("Requested outcome already visible. Verify without replay.")
        }
        let matches = library.items.values.filter { item in
            let t = item.current
            return t.kind == .task && t.bundle == app && t.scope == scope &&
                t.rules.last?.receipt.matches(terminal, values) == true
        }
        guard matches.count <= 1 else {
            throw WorkflowError("Ambiguous workflows. Inspect workflow_find and current authority.")
        }
        if let match = matches.first {
            let template = match.current
            guard match.enabled else { throw WorkflowError("Workflow disabled.") }
            guard template.slots == Set(values.fields.keys) else {
                throw WorkflowError("Check current bindings for slots \(template.slots.sorted()).")
            }
            var bound = args
            bound["expect_text"] = nil
            bound["id"] = .string(template.id)
            workflow.matchedID = template.id
            let result = try await runTask(template, bound, before, verified: runner)
            return autoReport(result, "matched", template)
        }

        // A differently named or missing binding must not accidentally create
        // a rival version of the same outcome or revive a forgotten route.
        let pattern = TaskPattern(terminal, values: values)
        let id = WorkflowTemplate.automaticID(.task, app, scope, [pattern.fingerprint, String(pattern.slots.count)])
        guard library.items[id] == nil, library.forgotten?.contains(id) != true else {
            throw WorkflowError("Workflow forgotten or different bindings required. Inspect workflow_find.")
        }
        let learn = workflow.autoEnabled && args["inspect_only"] != true
        let status = learn ? "no match; demonstrate ordinary tools for this goal" : "no match; no input or learning"
        let result = try await workflowResult(view, status, runner)
        if learn {
            workflow.autoSuspended = false
            workflow.automatic = try AutomaticTrace(entry: view, context: context, goal: terminal, variables: args["variables"])
        } else {
            workflow.releaseDesktop = true
        }
        return autoReport(result, learn ? "demonstrate" : "no_match")
    }

    private func matchTyped(_ args: WorkflowArgs, _ before: ObservedDesktop,
                            _ library: WorkflowLibrary) async throws -> CallTool.Result {
        let kind: WorkflowKind
        let scope: String
        let app: String
        if let fields = args["build"]?.objectValue {
            kind = .release
            scope = try WorkflowBuild(fields).scope
            app = "com.google.Chrome"
            guard args["goal"] == "select" || externalWorkflowHost || args["inspect_only"] == true else {
                throw WorkflowError("Standalone workers can only select. External effects require managed approval.")
            }
        } else {
            kind = .obsidian
            scope = try WorkflowNote(args["notes"]?.objectValue ?? [:]).scope
            app = "md.obsidian"
        }
        let candidates = library.items.values.filter {
            $0.current.kind == kind && $0.current.scope == scope && $0.current.bundle == app
        }
        guard candidates.count <= 1, before.bundle == app else { throw WorkflowError.evidence }
        if let candidate = candidates.first {
            guard candidate.enabled else { throw WorkflowError("Workflow disabled.") }
            let template = candidate.current
            workflow.matchedID = template.id
            let result = try await runWorkflow(template.id, args, before)
            return autoReport(result, "matched", template)
        }
        guard workflow.autoEnabled || args["inspect_only"] == true else { throw WorkflowError.invalid }
        let id = WorkflowTemplate.automaticID(kind, app, scope)
        let result = try await runWorkflow(id, args, before, teaching: kind)
        return args["inspect_only"] == true ? autoReport(result, "no_match") : result
    }

    func rememberTyped(_ id: String, _ kind: WorkflowKind, _ scope: String, _ steps: [WorkflowStep],
                       _ result: CallTool.Result) -> CallTool.Result {
        guard let bundle = observedDesktop?.bundle, steps.contains(where: { $0.role == .note || $0.role == .package }),
              !Task.isCancelled else { return autoReport(result, "insufficient_evidence") }
        let template = WorkflowTemplate(id: id, kind: kind, bundle: bundle, scope: scope, steps: steps)
        return rememberVerified(template, result)
    }
}
