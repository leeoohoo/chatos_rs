import Foundation
import MCP

extension MCPService {
    func runTask(_ template: WorkflowTemplate, _ args: WorkflowArgs, _ before: ObservedDesktop,
                 verified: WorkflowRunner? = nil) async throws -> CallTool.Result {
        let rules = template.rules
        let values = try TaskValues(args["variables"])
        if args["context"] != nil, try workflowDigest([args.line("context")]) != template.scope {
            throw WorkflowError.invalid
        }
        func requireContext(_ view: WorkflowView) throws {
            guard let line = view.lines.first(where: { workflowDigest([$0.text]) == template.scope }) else {
                throw WorkflowError.evidence
            }
            _ = try view.unique([line.text])
        }
        let limit = args["through"] ?? .int(rules.count)
        guard Set(args.keys).isSubset(of: ["id", "observation_id", "context", "variables", "inspect_only", "through", "resume", "field"]),
              let end = limit.intValue, (1...rules.count).contains(end),
              Set(values.fields.keys) == Set(rules.prefix(end).flatMap(\.slots)) else {
            throw WorkflowError("Incorrect task scope, limit or bindings. Inspect workflow_find.")
        }
        let inspect = args["inspect_only"] == true
        let binding = TaskProgress.key(values)
        var index = 0
        let progress = workflow.progress
        workflow.progress = nil
        let app: String
        if let progress {
            guard !inspect, args["resume"]?.stringValue == progress.token, progress.template == template,
                  progress.binding == binding, progress.last == before, progress.count == progress.pending.count,
                  progress.index < end, progress.through == end, progress.started.duration(to: .now) < .seconds(180)
            else { throw WorkflowError("Expired, incomplete or mismatched checkpoint. Verify without replay.") }
            index = progress.index
            app = progress.checkpoint ? rules[index].destination : rules[index].bundle
        } else {
            guard args["resume"] == nil else { throw WorkflowError.interrupted }
            app = template.bundle
        }
        var runner = verified ?? WorkflowRunner(io: workflowIO, initial: before, bundle: app)
        var view: WorkflowView
        if let initial = verified?.last {
            guard progress == nil, initial.desktop == before, initial.bundle == app else { throw WorkflowError.interrupted }
            view = initial
        } else { view = try await runner.start() }
        if let progress {
            if progress.checkpoint {
                guard view.movement == progress.source.movement,
                      !rules[index].sameWindow || view.desktop.sameDestination(as: progress.source.desktop) else {
                    throw WorkflowError.interrupted
                }
                _ = try rules[index].receipt.unique(in: view, values)
                index += 1
            } else if !progress.source.sameFrame(view) { throw WorkflowError.interrupted }
        } else {
            try requireContext(view)
        }

        var field = try args["field"].map { raw in
            guard index < end, !inspect else { throw WorkflowError.invalid }
            return try taskField(raw, observation: args["observation_id"], rule: rules[index], values: values, view: view)
        }
        while index < end {
            let rule = rules[index]
            guard rule.bundle == view.bundle, !rule.receipt.present(in: view, values),
                  index == end - 1 || !rules[end - 1].receipt.present(in: view, values) else {
                throw WorkflowError("Unexpected app or outcome already visible. Inspect without replay.")
            }
            if rule.requiresContext && index > 0 { try requireContext(view) }
            if index > 0 { _ = try rules[index - 1].receipt.unique(in: view, values) }
            let label = try rule.resolve(in: view, values: values)
            if let label, rule.mode != .checkpoint, TaskRule.risky(label.text) || (try? view.picker()) != nil ||
                (rule.navigationAreaOnly == true && !TaskRule.navigationArea(label, in: view)) {
                throw WorkflowError("Unsafe target. No automatic action at this step.")
            }
            if inspect {
                workflow.releaseDesktop = true
                return try await workflowResult(view, "entry verified; no input", runner)
            }
            // Yield *before* a step, never between sending it and checking
            // its outcome. A caller cannot provide an arbitrary restart index.
            let checkpoint = rule.mode == .checkpoint || (rule.mode == .field && field == nil)
            if checkpoint || runner.posted >= 8 || runner.samples >= 48 || runner.started.duration(to: .now) > .seconds(8) {
                let next = TaskProgress(template: template, index: index, binding: binding, source: view,
                                        checkpoint: checkpoint, last: view.desktop, through: end,
                                        target: label,
                                        valueDigests: values.fields.mapValues { workflowDigest([$0]) })
                workflow.progress = next
                let events = next.pending.map { $0.kind.rawValue }.joined(separator: ",")
                let status = checkpoint
                    ? "checkpoint step=\(index + 1) verify authority and perform ordinary tools once: \(events)"
                    : "segment verified through step=\(index); continue with resume"
                return try await workflowResult(view, status, runner)
            }
            guard let label else { throw WorkflowError.evidence }
            let point = try view.hit(label)
            let action: WorkflowInput
            switch rule.mode {
            case .field:
                guard let current = field else { throw WorkflowError.invalid }
                action = .field(current)
                field = nil
            case .navigate: action = .click(point)
            case .scroll:
                guard let delta = rule.delta, let pixels = Int32(exactly: delta) else { throw WorkflowError.invalid }
                action = .scrollBy(point, pixels)
            case .checkpoint: throw WorkflowError.invalid
            }
            workflow.attemptedInput = true
            view = try await runner.perform(action, receipt: rule.receipt, values: values, step: template.steps[index])
            index += 1
        }
        workflow.releaseDesktop = true
        let status = end == rules.count ? "task receipt verified" : "requested prefix verified"
        return try await workflowResult(view, "\(status) steps=\(end)/\(rules.count)", runner)
    }
}
