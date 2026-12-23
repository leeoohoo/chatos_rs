import Foundation
import MCP

extension MCPService {
    // This hook never executes a workflow. Only workflow_run can initiate
    // a replay. The original command is dispatched exactly once.
    func automaticCall(_ name: String, _ args: WorkflowArgs,
                       operation: () async throws -> CallTool.Result) async throws -> CallTool.Result {
        if name == "observe_screen", let raw = args["auto_learn"] {
            guard let enabled = raw.boolValue else { throw WorkflowError.invalid }
            workflow.automatic = nil
            workflow.autoEnabled = enabled && ProcessInfo.processInfo.environment["COMPUTER_USE_AUTO_LEARN"] != "0"
        }
        guard workflow.autoEnabled else { return try await operation() }
        let kind = TaskEvent.Kind(rawValue: name)
        let observing = name == "observe_screen"
        let moving = name == "move_mouse"
        guard kind != nil || observing || moving else { return try await operation() }
        // Activation provides a fresh entry for a new task. Do not record
        // the app switch as a step, or discard the first click after it.
        if kind == .activate_application {
            let result = try await operation()
            workflow.autoSuspended = result.isError == true || needsObservation
            return result
        }
        if workflow.autoSuspended {
            if observing && !needsObservation && args["wait_for_text"] == nil { workflow.autoSuspended = false }
            else { return try await operation() }
        }
        let previous = observedDesktop
        let cursor = lastCursor
        let declared = workflow.automatic?.goal != nil
        let continuing = workflow.automatic != nil
        let pending = needsObservation
        if kind != nil {
            guard !pending, let observationID, args["observation_id"]?.stringValue == observationID,
                  args["capture_after"] != false else {
                workflow.automatic = nil
                workflow.autoSuspended = true
                return try await operation()
            }
        }

        var preflight: WorkflowView?
        let native = workflowIO === controller
        if let previous, !moving, kind != nil || continuing {
            let special = kind == .select_file || kind == .enter_file_path || args["region"] != nil
            // A declared workflow already has full-window scope. A passive
            // demonstration never expands an ordinary requested crop.
            if kind != nil, !native || (declared && special) {
                preflight = try? await workflowIO.teachingView()
            }
            if native { workflow.capture = LearningCapture(previous, goal: declared || kind == .run_visual_steps) }
        }
        defer {
            workflow.capture?.cancel()
            workflow.capture = nil
        }
        let result = try await operation()
        guard result.isError != true, let after = observedDesktop, after.sharingDisabled == false,
              observationID != nil, !Task.isCancelled else {
            workflow.automatic = nil
            workflow.autoSuspended = true
            return result
        }
        if observing || moving {
            if let trace = workflow.automatic, after != trace.trace.last {
                workflow.automatic = nil
                workflow.autoSuspended = true
                return autoReport(result, "interrupted")
            }
            if moving { return result }
            if !continuing {
                return suggestedWorkflows(result, desktop: after)
            }
        }

        let response = result.structuredContent?.objectValue?["visualResponse"]?.objectValue?["state"]?.stringValue
        do {
            if let kind {
                if preflight == nil { preflight = await workflow.capture?.read(final: false) }
                guard let view = preflight, view.desktop == previous, after != previous || kind != .click,
                      response != "text_echo", response != "field_unconfirmed", response != "file_path_unconfirmed"
                else { throw WorkflowError.interrupted }
                var point = cursor
                if kind == .click, case .revisit(let target) = try NavigationClick.parse(args) { point = target }
                let event = try TaskSample(kind, args: args, view: view, cursor: point)
                if !continuing {
                    workflow.automatic = try AutomaticTrace(entry: view, context: AutomaticTrace.heading(event))
                }
                try workflow.automatic?.append(event, after: after, visual: lastVisualSteps)
            }
            guard var automatic = workflow.automatic, !automatic.trace.samples.isEmpty else { return result }
            guard !needsObservation else {
                if response == "text_echo" { throw WorkflowError.evidence }
                return autoReport(result, "awaiting_verification")
            }

            let last = automatic.trace.samples.count - 1
            if observing, response == "text_visible", let expected = args["wait_for_text"]?.stringValue {
                automatic.trace.samples[last].expected = expected
                workflow.automatic = automatic
            }
            let expected = automatic.trace.samples[last].expected
            let verifiedText = response == "text_visible" && (kind != nil || pending || args["wait_for_text"] != nil)
            let visual = kind == .run_visual_steps && lastVisualSteps?.reason == .verified
            guard let terminal = automatic.goal ?? ((verifiedText || visual) ? expected : nil) else {
                return autoReport(result, "tracking")
            }

            var final = await workflow.capture?.read(final: true)
            if final == nil && (declared || !native) { final = try await workflowIO.teachingView() }
            guard let final, final.desktop == after, final.movement == automatic.trace.entry.movement else {
                throw WorkflowError.interrupted
            }
            try AutomaticTrace.check(final)
            if !final.lines.contains(where: { $0.text == terminal }), declared && !(verifiedText && expected == terminal) {
                return autoReport(result, "tracking")
            }
            // A declared outcome not already checked twice by the ordinary
            // receipt monitor needs two independent, identical reads.
            var proof = final
            if !(verifiedText || visual) || expected != terminal {
                try await workflowIO.delay(90)
                let verified = try await workflowIO.teachingView()
                guard verified.desktop == after, verified.movement == final.movement else { throw WorkflowError.interrupted }
                _ = try final.unique([terminal])
                _ = try verified.unique([terminal])
                proof = verified
            }
            let template = try automatic.compile(terminal, final: proof)
            guard try await workflowIO.workflowTarget() == after, !Task.isCancelled,
                  workflow.capture.map({ $0.movement == LearningCapture.mouse }) ?? true else {
                throw WorkflowError.interrupted
            }
            workflow.automatic = nil
            return rememberVerified(template, result)
        } catch {
            workflow.automatic = nil
            workflow.autoSuspended = true
            return autoReport(result, continuing ? "interrupted" : "insufficient_evidence")
        }
    }

    func rememberVerified(_ template: WorkflowTemplate, _ result: CallTool.Result) -> CallTool.Result {
        do {
            let state = try workflows.transaction { try $0.remember(template) }
            return autoReport(result, state, template)
        } catch {
            return autoReport(result, "save_failed", template)
        }
    }

    private func suggestedWorkflows(_ result: CallTool.Result, desktop: ObservedDesktop) -> CallTool.Result {
        guard let app = desktop.bundle, let library = try? workflows.read() else { return result }
        let candidates = library.items.values.filter { $0.enabled && $0.current.bundle == app }.map(\.current)
        guard !candidates.isEmpty else { return result }
        let suggestions = candidates.sorted { $0.id < $1.id }.prefix(5).map {
            "\($0.kind.rawValue)(\($0.slots.sorted().joined(separator: ",")))"
        }
        return autoReport(result, "candidates", extra: "sameApp=\(suggestions.joined(separator: " ")) verify goal with workflow_run")
    }

    func autoReport(_ result: CallTool.Result, _ state: String, _ template: WorkflowTemplate? = nil,
                    extra: String = "") -> CallTool.Result {
        var fields = result.structuredContent?.objectValue ?? [:]
        var info: WorkflowArgs = ["state": .string(state), "persistent": .bool(workflows.persistent)]
        var message = "autoWorkflow=\(state) persistent=\(workflows.persistent)"
        if let template {
            let slots = template.slots.sorted()
            let local = template.kind == .task ? template.rules.filter { $0.mode != .checkpoint }.count : template.steps.count
            info["id"] = .string(template.id)
            info["variables"] = .array(slots.map(Value.string))
            info["localSteps"] = .int(local)
            info["steps"] = .int(template.steps.count)
            message += " id=\(template.id) variables=[\(slots.joined(separator: ","))] localSteps=\(local)/\(template.steps.count)"
        }
        if state == "awaiting_approval", let ticket = workflow.ticket {
            info["id"] = .string(ticket.id)
        }
        if state == "tracking" && workflow.automatic?.goal == nil {
            message += " verify final receipt via wait_for_text"
        }
        if !extra.isEmpty { message += " " + extra }
        fields["autoWorkflow"] = .object(info)
        var content = result.content
        if case .text(let text, let annotations, let meta) = content.first {
            content[0] = .text(text: text + "\n" + message, annotations: annotations, _meta: meta)
        }
        return .init(content: content, structuredContent: .some(.object(fields)), isError: result.isError, _meta: result._meta)
    }
}
