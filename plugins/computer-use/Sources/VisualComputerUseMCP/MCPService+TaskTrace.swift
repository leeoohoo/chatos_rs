import Foundation
import MCP

// A continuation has no authority to send input. Only the actual ordinary
// tool calls in this process can advance it across a checkpoint.
struct TaskProgress: Sendable {
    let token = UUID().uuidString
    let started = ContinuousClock.now
    let template: WorkflowTemplate
    let index: Int
    let binding: String
    let source: WorkflowView
    let checkpoint: Bool
    var last: ObservedDesktop
    var count = 0
    var pending: [TaskEvent] { checkpoint ? template.rules[index].events : [] }

    static func key(_ fields: TaskValues) -> String {
        workflowDigest(fields.fields.keys.sorted().flatMap { [$0, workflowDigest([fields.fields[$0] ?? ""])] })
    }

    func accepts(_ event: TaskSample) -> Bool {
        guard pending.indices.contains(count), pending[count].kind == event.kind, event.before.desktop == last,
              source.movement == event.before.movement, count > 0 || source.sameFrame(event.before),
              started.duration(to: .now) < .seconds(180) else { return false }
        if count == 0, let target {
            guard event.target == target.text else { return false }
            if let point = event.hit, !target.rect.insetBy(dx: -3, dy: -3).contains(point) { return false }
            if template.rules[index].mode == .field && event.field == nil { return false }
        }
        if let slot = pending[count].slot {
            guard let text = event.input, valueDigests[slot] == workflowDigest([text]) else { return false }
        }
        return true
    }

    let through: Int
    let target: WorkflowLine?
    let valueDigests: [String: String]
}

extension MCPService {
    func trackedCall(_ name: String, _ args: WorkflowArgs, operation: () async throws -> CallTool.Result) async throws -> CallTool.Result {
        if workflow.draft == nil, workflow.progress == nil, workflow.ticket == nil {
            return try await automaticCall(name, args, operation: operation)
        }
        if name == "observe_screen", let expected = args["wait_for_text"]?.stringValue,
           let last = workflow.draft?.trace?.samples.indices.last {
            let result = try await operation()
            if !needsObservation, result.structuredContent?.objectValue?["visualResponse"]?.objectValue?["state"] == "text_visible" {
                workflow.draft?.trace?.samples[last].expected = expected
            }
            return result
        }
        guard let kind = TaskEvent.Kind(rawValue: name), workflow.draft?.trace != nil || workflow.progress != nil
        else { return try await operation() }
        guard !needsObservation, let observationID, args["observation_id"]?.stringValue == observationID,
              args["capture_after"] != false, (workflow.draft?.trace?.samples.count ?? 0) < 64 else {
            throw WorkflowError("Learning and checkpoints require the latest observation_id, verified input and capture enabled. No new input sent.")
        }
        let before = try await workflowIO.teachingView()
        guard before.desktop == observedDesktop else { throw WorkflowError.interrupted }
        try workflow.draft?.trace?.check(before)
        var cursor = lastCursor
        if kind == .click, case .revisit(let point) = try NavigationClick.parse(args) { cursor = point }
        let event = try TaskSample(kind, args: args, view: before, cursor: cursor)
        if let progress = workflow.progress, !progress.accepts(event) {
            throw WorkflowError("Checkpoint mismatch. No new input sent. Observe and reconcile the current task.")
        }
        // Never turn a completed input into a retryable error just because
        // recording failed. Preserve the original image and receipt.
        let result = try await operation()
        guard result.isError != true, let after = observedDesktop,
              event.field == nil || !needsObservation,
              (try? event.check(after, visual: lastVisualSteps)) != nil else {
            if workflow.draft != nil { workflow.interruptTeaching() }
            workflow.progress = nil
            var content = result.content
            content.insert(.text(text: "Task tracking stopped. Input may have been sent. Do not repeat. Inspect the result.",
                                 annotations: nil, _meta: nil), at: 0)
            return .init(content: content, structuredContent: result.structuredContent, isError: result.isError)
        }
        workflow.draft?.trace?.samples.append(event)
        workflow.draft?.trace?.last = after
        workflow.progress?.count += 1
        workflow.progress?.last = after
        return result
    }

    func beginTask(_ args: WorkflowArgs, draft: WorkflowDraft) async throws -> CallTool.Result {
        guard Set(args.keys).isSubset(of: ["action", "kind", "id", "revision", "observation_id", "context"]) else {
            throw WorkflowError.invalid
        }
        let before = try await workflowTarget(args)
        let context = try args.line("context")
        let initial = try await workflowIO.sample(recognize: false)
        var runner = WorkflowRunner(io: workflowIO, initial: before, bundle: initial.bundle)
        let view = try await runner.start()
        var task = draft
        task.trace = try TaskTrace(context: context, entry: view)
        let result = try await workflowResult(view, "learning task; demonstrate ordinary tools with observation_id", runner)
        workflow.draft = task
        return result
    }

    func endTask(_ action: String, _ args: WorkflowArgs, draft: WorkflowDraft) async throws -> CallTool.Result {
        guard ["review", "finish"].contains(action), !draft.interrupted, let trace = draft.trace,
              !trace.samples.isEmpty, draft.started.duration(to: .now) < .seconds(600),
              Set(args.keys).isSubset(of: ["action", "id", "observation_id", "expect_text", "variables", "reversible"])
        else { throw WorkflowError("Missing or interrupted demonstration. Discard the draft.") }
        var outcome = args
        if outcome["expect_text"] == nil { outcome["expect_text"] = trace.samples.last?.expected.map(Value.string) }
        let terminal = try outcome.line("expect_text")
        let before = try await workflowTarget(args)
        let list = args["reversible"] ?? .array([])
        guard let numbers = list.arrayValue, numbers.count <= 64 else { throw WorkflowError.invalid }
        var reversible = Set(numbers.compactMap(\.intValue))
        guard reversible.count == numbers.count else { throw WorkflowError.invalid }
        // Review proposes candidates. Only finish can promote a reviewed
        // ordinary click. The preview alone grants no execution rights.
        if action == "review", args["reversible"] == nil { reversible = Set(1...trace.samples.count) }
        let current = try await workflowIO.sample(recognize: false)
        var runner = WorkflowRunner(io: workflowIO, initial: before, bundle: current.bundle)
        let view = try await runner.start()
        let old = try workflows.read().items[draft.id]?.current
        let template = try trace.compile(id: draft.id, final: view, terminal: terminal, variables: args["variables"],
                                         reversible: reversible, prior: old)
        let saving = action == "finish"
        if saving {
            guard try await workflowIO.sample(recognize: false).sameFrame(view) else { throw WorkflowError.interrupted }
            try workflows.transaction { try $0.install(template, replacing: draft.replacing) }
            workflow.draft = nil
            workflow.releaseDesktop = true
        }
        return try Self.jsonResult([
            saving ? "saved" : "review": Value.string(draft.id), "persistent": .bool(workflows.persistent),
            "actions": .int(trace.samples.count), "steps": .array(template.taskSummary()),
            "variables": .array(template.slots.sorted().map(Value.string)),
            "localSteps": .int(template.rules.filter { $0.mode != .checkpoint }.count)
        ])
    }
}
