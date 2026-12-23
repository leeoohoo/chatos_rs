import Foundation
import MCP

extension MCPService {
    func workflowCall(_ name: String, _ args: WorkflowArgs) async throws -> CallTool.Result {
        guard let schema = WorkflowTools.tools.first(where: { $0.name == name })?.inputSchema.objectValue,
              let fields = schema["properties"]?.objectValue, Set(args.keys).isSubset(of: Set(fields.keys)),
              schema["required"]?.arrayValue?.allSatisfy({ args[$0.stringValue ?? ""] != nil }) == true else {
            throw WorkflowError.invalid
        }
        let id = try args["id"].map { _ in try args.line("id") } ?? ""
        if args["id"] != nil && !WorkflowTemplate.validID(id) { throw WorkflowError.invalid }
        if let revision = args["revision"], (revision.intValue ?? 0) < 1 { throw WorkflowError.invalid }
        if let kind = args["kind"], WorkflowKind(rawValue: kind.stringValue ?? "") == nil { throw WorkflowError.invalid }
        switch name {
        case "workflow_find":
            let state = try workflows.read()
            let matches = state.items.filter { entry in
                (id.isEmpty || entry.key == id) &&
                (args["kind"] == nil || entry.value.current.kind.rawValue == args["kind"]?.stringValue)
            }
            let items: [Value] = try matches.keys.sorted().map { key in
                guard let history = matches[key] else { throw WorkflowError.invalid }
                let t = history.current
                return .object([
                    "id": .string(key), "enabled": .bool(history.enabled), "kind": .string(t.kind.rawValue),
                    "bundle": .string(t.bundle), "revision": .int(t.revision),
                    "versions": .array(history.versions.map { .int($0.revision) }),
                    "steps": t.kind == .task ? .array(t.taskSummary()) : try Value(t.steps),
                    "variables": .array(t.slots.sorted().map(Value.string)), "verifiedRuns": .int(history.verifiedRuns),
                    "interruptions": .int(history.interruptions)
                ])
            }
            return try Self.jsonResult(["templates": Value.array(items), "persistent": .bool(workflows.persistent),
                "pending": .int(state.journal.values.filter { $0.phase != .verified }.count),
                "externalAvailable": .bool(externalWorkflowHost),
                "autoLearn": .bool(workflow.autoEnabled), "tracking": .bool(workflow.automatic != nil),
                "learning": .string(workflow.draft?.id ?? "")])
        case "workflow_manage":
            guard workflow.draft == nil else { throw WorkflowError("Finish or discard the draft first.") }
            try workflows.transaction { try $0.manage(id, action: args.line("action"), revision: args["revision"]?.intValue) }
            return try Self.jsonResult(["managed": id])
        case "workflow_learn": return try await learnWorkflow(id, args)
        default: break
        }

        let before = try await workflowTarget(args)
        needsObservation = true
        observationID = nil
        do {
            let result: CallTool.Result
            switch name {
            case "workflow_run": result = try await runWorkflow(id, args, before)
            case "workflow_upload", "workflow_commit": result = try await externalWorkflow(name, args, before)
            case "workflow_verify": result = try await verifyWorkflow(args, before)
            default: throw WorkflowError.invalid
            }
            if workflow.draft == nil, workflow.releaseDesktop, name != "workflow_verify",
               args["inspect_only"] != true, args["through"] == nil {
                updateWorkflowStats(workflow.matchedID ?? id, success: true)
            }
            return result
        } catch {
            if workflow.draft == nil, name != "workflow_verify", args["inspect_only"] != true {
                updateWorkflowStats(workflow.matchedID ?? id, success: false)
            }
            observationID = nil
            needsObservation = true
            let guidance = workflow.attemptedInput ? "Input may have been sent. Observe first. Never replay." : "No input sent."
            throw WorkflowError("\(error.localizedDescription) Stopped. \(guidance)")
        }
    }

    private func updateWorkflowStats(_ id: String, success: Bool) {
        guard !id.isEmpty else { return }
        // Counters are informational. A telemetry failure cannot invalidate a verified receipt.
        try? workflows.transaction { state in
            if success { state.items[id]?.verifiedRuns &+= 1 } else { state.items[id]?.interruptions &+= 1 }
        }
    }

    func workflowTarget(_ args: WorkflowArgs) async throws -> ObservedDesktop {
        guard !needsObservation, picker == nil, let before = observedDesktop, let id = observationID,
              args["observation_id"]?.stringValue == id, before.sharingDisabled == false,
              !(await controller.hasPendingReceipt) else { throw WorkflowError.interrupted }
        try before.validate(try await workflowIO.workflowTarget())
        return before
    }

    private func learnWorkflow(_ id: String, _ args: WorkflowArgs) async throws -> CallTool.Result {
        let action = try args.line("action")
        if action == "start" {
            guard workflow.draft == nil, let kind = WorkflowKind(rawValue: args["kind"]?.stringValue ?? "task"),
                  try workflows.read().items[id]?.current.revision == args["revision"]?.intValue else {
                throw WorkflowError("Draft already active, invalid kind or revision conflict.")
            }
            var draft = WorkflowDraft(id: id, kind: kind, replacing: args["revision"]?.intValue)
            if kind == .task { return try await beginTask(args, draft: draft) }
            guard args["variables"] == nil, args["reversible"] == nil, args["expect_text"] == nil else { throw WorkflowError.invalid }
            if kind == .visual {
                let before = try await workflowTarget(args)
                let context = try args.line("context")
                guard let app = await controller.activeApplication().bundleIdentifier else { throw WorkflowError.invalid }
                var runner = WorkflowRunner(io: workflowIO, initial: before, bundle: app)
                let view = try await runner.start()
                _ = try view.unique([context])
                draft.template = .init(id: id, kind: kind, bundle: app, scope: workflowDigest([context]), steps: [])
                draft.target = before
                let result = try await workflowResult(view, "learning visual; demonstrate run_visual_steps", runner)
                workflow.draft = draft
                return result
            }
            workflow.draft = draft
            return try Self.jsonResult(["learning": id, "next": "workflow_run"])
        }
        guard let draft = workflow.draft, draft.id == id else { throw WorkflowError.invalid }
        if draft.kind == .task && action != "discard" { return try await endTask(action, args, draft: draft) }
        guard args.count == 2 else { throw WorkflowError.invalid }
        if action == "discard" {
            workflow.draft = nil
            workflow.releaseDesktop = true
            return try Self.jsonResult(["discarded": id])
        }
        guard action == "finish", !draft.interrupted, let t = draft.template, !t.steps.isEmpty,
              !needsObservation, let target = draft.target, target == observedDesktop,
              target == (try await workflowIO.workflowTarget()) else {
            throw WorkflowError("No uninterrupted verified terminal evidence. Discard this draft.")
        }
        try workflows.transaction { try $0.install(t, replacing: draft.replacing) }
        workflow.draft = nil
        workflow.releaseDesktop = true
        return try Self.jsonResult(["saved": Value.string(id), "persistent": .bool(workflows.persistent),
                                    "verifiedSteps": .int(t.steps.count)])
    }

    func runWorkflow(_ id: String, _ args: WorkflowArgs, _ before: ObservedDesktop,
                     teaching: WorkflowKind? = nil) async throws -> CallTool.Result {
        guard args["inspect_only"] == nil || args["inspect_only"]?.boolValue != nil else { throw WorkflowError.invalid }
        let state = try workflows.read()
        if id.isEmpty {
            guard workflow.draft == nil, workflow.progress == nil else { throw WorkflowError.invalid }
            return try await matchWorkflow(args, before, state)
        }
        let kind: WorkflowKind
        let template: WorkflowTemplate?
        if let teaching {
            guard state.items[id] == nil, state.forgotten?.contains(id) != true,
                  teaching == .release || teaching == .obsidian else { throw WorkflowError.invalid }
            kind = teaching
            template = nil
        } else if let draft = workflow.draft {
            guard draft.id == id, !draft.interrupted, draft.kind != .visual, draft.kind != .task, draft.template == nil else {
                throw WorkflowError.invalid
            }
            kind = draft.kind
            template = nil
        } else {
            guard let history = state.items[id], history.enabled else { throw WorkflowError.invalid }
            template = history.current
            kind = history.current.kind
        }
        let inspect = args["inspect_only"] == true
        let bindings = Set(args.keys).subtracting(["id", "observation_id", "inspect_only"])
        let bundle = template?.bundle ?? (kind == .obsidian ? "md.obsidian" : "com.google.Chrome")
        var runner = WorkflowRunner(io: workflowIO, initial: before, bundle: bundle)
        switch kind {
        case .task:
            guard let template else { throw WorkflowError.invalid }
            return try await runTask(template, args, before)
        case .visual:
            guard let template, bindings == ["context", "destinations"],
                  let destinations = args["destinations"]?.arrayValue,
                  destinations.count == template.steps.count else { throw WorkflowError.invalid }
            let context = try args.line("context")
            guard workflowDigest([context]) == template.scope else { throw WorkflowError.invalid }
            // Validate the complete route before the first event.
            let route = try zip(template.steps, destinations).map { node, fields in
                try node.bind(fields.objectValue ?? [:], observation: "preflight")
            }
            let view = try await runner.start()
            _ = try view.unique([context])
            var result = try await workflowResult(view, inspect ? "entry verified; no input" : "entry verified", runner)
            if !inspect {
                for var bound in route {
                    guard let observationID, let target = observedDesktop, before.sameDestination(as: target),
                          !needsObservation else { throw WorkflowError.interrupted }
                    bound["observation_id"] = .string(observationID)
                    workflow.attemptedInput = true
                    result = try await dispatch(name: "run_visual_steps", arguments: bound)
                    guard !needsObservation else { throw WorkflowError.evidence }
                }
            }
            workflow.releaseDesktop = true
            return result

        case .obsidian:
            guard bindings == ["notes"] else { throw WorkflowError.invalid }
            let note = try WorkflowNote(args["notes"]?.objectValue ?? [:])
            guard template == nil || template?.scope == note.scope else { throw WorkflowError.invalid }
            if inspect {
                let view = try await runner.start()
                _ = try view.noteTarget(note, folder: true)
                workflow.releaseDesktop = true
                return try await workflowResult(view, "vault and folder verified; no input", runner)
            }
            workflow.attemptedInput = true
            let view = try await runner.openNote(note, allowed: template?.steps)
            try workflow.finishTyped(id, kind: kind, scope: note.scope, view: view, steps: runner.steps)
            let result = try await workflowResult(view, "note and section verified", runner)
            if teaching != nil {
                return rememberTyped(id, kind, note.scope, runner.steps, result)
            }
            return result

        case .release:
            guard bindings == ["build", "goal"], let goal = WorkflowGoal(rawValue: try args.line("goal")) else {
                throw WorkflowError.invalid
            }
            let build = try WorkflowBuild(args["build"]?.objectValue ?? [:])
            guard template == nil || (template?.scope == build.scope && template?.permits(goal) == true) else {
                throw WorkflowError("Target or goal exceeds learned coverage. Do not continue.")
            }
            if inspect {
                let view = try await runner.start()
                if (try? view.catalog(build)) == nil { _ = try view.form(build, selected: false) }
                workflow.releaseDesktop = true
                return try await workflowResult(view, "entry verified; no input", runner)
            }
            guard state.journal[build.conflict] == nil else { throw WorkflowError.blocked }
            if goal == .publish { try requireVersionCheck(build) }
            try build.checkArtifact()
            let view: WorkflowView
            do {
                view = try await runner.select(build, allowed: template?.steps)
                workflow.attemptedInput = true
            } catch {
                workflow.attemptedInput = runner.posted > 0
                let stage = runner.steps.last?.role.rawValue ?? "entry"
                throw WorkflowError("Selection stopped after \(runner.posted) attempted actions, \(runner.samples) samples, last verified=\(stage). \(error.localizedDescription)")
            }
            if goal == .select {
                try workflow.finishTyped(id, kind: kind, scope: build.scope, view: view, steps: runner.steps)
                let result = try await workflowResult(view, "selected; no upload", runner)
                if teaching != nil {
                    return rememberTyped(id, kind, build.scope, runner.steps, result)
                }
                return result
            }
            workflow.ticket = .init(id: id, revision: template?.revision, build: build, goal: goal,
                                    action: "workflow_upload", desktop: view.desktop, digest: view.digest, steps: runner.steps,
                                    movement: view.movement)
            workflow.ticket?.automatic = teaching != nil
            let result = try await workflowResult(view, "selected; check target before upload", runner)
            if teaching != nil { return autoReport(result, "awaiting_approval", extra: "id=\(id)") }
            return result
        }
    }

    func workflowResult(_ view: WorkflowView, _ status: String, _ runner: WorkflowRunner,
                        reportProgress: Bool = true) async throws -> CallTool.Result {
        let observation = try await workflowIO.workflowResult(view)
        let result = try Self.observationResult(observation)
        var content = result.content
        let next = workflow.ticket.map { " next=\($0.action) ticket=\($0.token)" } ?? ""
        let continuation = reportProgress ? workflow.progress : nil
        let resume = continuation.map { " resume=\($0.token)" } ?? ""
        let summary = "workflow=\(status) actions=\(runner.posted) samples=\(runner.samples)\(next)\(resume)"
        content[0] = .text(text: summary + "\n" + observation.metadata.modelSummary, annotations: nil, _meta: nil)
        var fields = result.structuredContent?.objectValue ?? [:]
        fields["workflow"] = .string(summary)
        fields["workflowReport"] = .object([
            "status": .string(status), "actions": .int(runner.posted), "samples": .int(runner.samples),
            "pathEvidence": runner.pathProof.map { .string($0.rawValue) } ?? .null,
            "verified": .array(runner.steps.map { .string($0.role.rawValue) }),
            "next": workflow.ticket.map { .string($0.action) } ?? .null,
            "resume": continuation.map { .string($0.token) } ?? .null,
            "pending": .array((continuation?.pending ?? []).map { .string($0.kind.rawValue) }),
            "ticket": workflow.ticket.map { .string($0.token) } ?? .null
        ])
        record(observation)
        needsObservation = false
        return .init(content: content, structuredContent: .some(.object(fields)), isError: false)
    }
}

extension MCPService {
    var externalWorkflowHost: Bool {
        let environment = ProcessInfo.processInfo.environment
        return workflows.persistent && environment["CHATOS_PLUGIN_COMPONENT_KEY"] == "computer-use" &&
            environment["CHATOS_PLUGIN_RUNTIME_SESSION_ID"]?.isEmpty == false
    }

    private func requireVersionCheck(_ build: WorkflowBuild) throws {
        guard let check = workflow.checked, check.binding == build.binding,
              check.time.duration(to: .now) < .seconds(240) else {
            throw WorkflowError("Inspect the complete version list and run workflow_verify precheck for this build.")
        }
    }

    private func externalWorkflow(_ name: String, _ args: WorkflowArgs, _ before: ObservedDesktop) async throws -> CallTool.Result {
        guard externalWorkflowHost, let checkpoint = workflow.ticket, checkpoint.desktop == before,
              checkpoint.action == name else { throw WorkflowError("Managed ChatOS approval and a fresh checkpoint required.") }
        workflow.ticket = nil
        let build = checkpoint.build
        let uploading = name == "workflow_upload"
        if checkpoint.goal == .publish { try requireVersionCheck(build) }
        if uploading { try build.checkArtifact() }
        var runner = WorkflowRunner(io: workflowIO, initial: before, bundle: "com.google.Chrome")
        let view = try await runner.start()
        try checkpoint.matches(args, name: name, current: view)
        if uploading { _ = try view.form(build, selected: true) }
        else {
            guard checkpoint.steps.suffix(2).map(\.role) == [.upload, .preview] else { throw WorkflowError.invalid }
            _ = try view.previewDecision(build)
        }
        // Fail closed if persistence fails. A crash after this point must not
        // authorize another event, even when no receipt reached the model.
        try workflows.transaction { try $0.claim(checkpoint) }
        let result: WorkflowView
        do {
            workflow.attemptedInput = true
            result = uploading ? try await runner.upload(build) : try await runner.commit(build)
            try workflows.transaction { try $0.resolve(build, published: !uploading) }
        } catch {
            throw WorkflowError("External action unresolved. Use workflow_verify on the matching preview or release only.")
        }
        let steps = checkpoint.steps + runner.steps
        if uploading && checkpoint.goal == .publish {
            workflow.ticket = .init(id: checkpoint.id, revision: checkpoint.revision, build: build, goal: .publish,
                                    action: "workflow_commit", desktop: result.desktop, digest: result.digest, steps: steps,
                                    movement: result.movement, automatic: checkpoint.automatic)
        } else {
            try workflow.finishTyped(checkpoint.id, kind: .release, scope: build.scope, view: result, steps: steps)
        }
        let output = try await workflowResult(result, uploading ? "preview verified; not published" : "release verified", runner)
        if checkpoint.automatic {
            if workflow.ticket != nil { return autoReport(output, "awaiting_approval", extra: "id=\(checkpoint.id)") }
            return rememberTyped(checkpoint.id, .release, build.scope, steps, output)
        }
        return output
    }

    private func verifyWorkflow(_ args: WorkflowArgs, _ before: ObservedDesktop) async throws -> CallTool.Result {
        let mode = try args.line("mode")
        let build = try WorkflowBuild(args["build"]?.objectValue ?? [:], verifyOnly: true)
        var runner = WorkflowRunner(io: workflowIO, initial: before, bundle: "com.google.Chrome")
        let view = try await runner.start()
        workflow.releaseDesktop = true
        workflow.checked = nil
        if mode == "preview" {
            _ = try view.preview(build)
            try workflows.transaction { try $0.resolve(build, published: false) }
            return try await workflowResult(view, "preview verified only; no new commit authority", runner)
        }
        guard mode == "receipt" || mode == "precheck" else { throw WorkflowError.invalid }
        if try view.releaseRow(build) != nil {
            try workflows.transaction { try $0.resolve(build, published: true) }
            return try await workflowResult(view, "release already verified; do not resubmit", runner)
        }
        guard mode == "precheck", try workflows.read().journal[build.conflict] == nil else { throw WorkflowError.blocked }
        try view.requireVersionList()
        workflow.checked = (build.binding, .now)
        return try await workflowResult(view, "version not seen; confirm the complete list before proceeding", runner)
    }
}
