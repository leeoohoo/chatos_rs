import Foundation
import MCP

struct WorkflowSession: Sendable {
    struct Checkpoint: Sendable {
        let id: String
        let revision: Int?
        let build: WorkflowBuild
        let goal: WorkflowGoal
        let action: String
        let desktop: ObservedDesktop
        let digest: Int
        let steps: [WorkflowStep]
        var movement: UInt32 = 0
        var automatic = false
        let token = UUID().uuidString
        let issued = ContinuousClock.now

        func matches(_ args: WorkflowArgs, name: String, current: WorkflowView, now: ContinuousClock.Instant = .now) throws {
            guard args["ticket"]?.stringValue == token, args["id"]?.stringValue == id, action == name,
                  let values = args["build"]?.objectValue, try WorkflowBuild(values) == build,
                  desktop == current.desktop, digest == current.digest, movement == current.movement, issued.duration(to: now) < .seconds(90),
                  action == "workflow_upload" ? goal != .select : goal == .publish else {
                throw WorkflowError("Missing, stale or mismatched approval checkpoint. Do not repeat the action.")
            }
        }
    }

    var automatic: AutomaticTrace?
    var autoEnabled = ProcessInfo.processInfo.environment["COMPUTER_USE_AUTO_LEARN"] != "0"
    var autoSuspended = false
    var capture: LearningCapture?
    var matchedID: String?
    var draft: WorkflowDraft?
    var progress: TaskProgress?
    var ticket: Checkpoint?
    var checked: (binding: String, time: ContinuousClock.Instant)?
    var releaseDesktop = false
    var attemptedInput = false

    var deadline: ContinuousClock.Instant? {
        if let ticket { return ticket.issued + .seconds(90) }
        if let progress { return progress.started + .seconds(180) }
        if let draft, draft.trace != nil { return draft.started + .seconds(600) }
        return automatic?.deadline
    }

    mutating func willCall(_ name: String) {
        attemptedInput = false
        matchedID = nil
        if name.hasPrefix("workflow_") && name != "workflow_find" || name == "request_permissions" ||
            name == "activate_application" || automatic.map({ $0.deadline <= .now }) == true {
            if automatic != nil { autoSuspended = true }
            automatic = nil
        }
        if let draft, draft.started.duration(to: .now) > .seconds(600) { self.draft = nil }
        if let ticket, ticket.issued.duration(to: .now) >= .seconds(90) { self.ticket = nil }
        if !WorkflowTools.external.contains(name), !["workflow_find", "check_permissions"].contains(name) { ticket = nil }
        if let progress, progress.started.duration(to: .now) > .seconds(180) ||
            (name.hasPrefix("workflow_") && !["workflow_find", "workflow_run"].contains(name)) {
            self.progress = nil
        }
        if draft?.kind == .task {
            if WorkflowTools.desktop.contains(name) || name == "request_permissions" { interruptTeaching() }
            return
        }
        if name == "workflow_verify", draft?.template != nil { draft?.interrupted = true }
        if !name.hasPrefix("workflow_"), !["observe_screen", "check_permissions", "active_application", "list_shortcuts",
                                           "run_visual_steps"].contains(name) {
            draft?.interrupted = true
        }
        if name == "run_visual_steps", draft?.kind != .visual { draft?.interrupted = true }
    }

    mutating func interruptTeaching() {
        draft?.interrupted = true
        draft?.trace = nil
    }

    mutating func failed(_ name: String) {
        if automatic != nil || TaskEvent.Kind(rawValue: name) != nil { autoSuspended = true }
        automatic = nil
        if draft?.kind == .task, !name.hasPrefix("workflow_") { interruptTeaching() }
        if name != "workflow_find" { progress = nil }
        if WorkflowTools.desktop.contains(name) || (name == "run_visual_steps" && draft != nil) {
            ticket = nil
            draft?.interrupted = true
            releaseDesktop = true
        }
    }

    mutating func learnVisual(_ steps: VisualSteps, before: ObservedDesktop, observation: ComputerController.CapturedObservation) {
        guard let template = draft?.template, template.kind == .visual else { return }
        draft?.record(steps, report: observation.metadata.visualSteps,
                      bundle: observation.metadata.activeApplication.bundleIdentifier ?? "",
                      before: before, after: observation.desktop, scope: template.scope)
    }

    mutating func finishTyped(_ id: String, kind: WorkflowKind, scope: String, view: WorkflowView,
                              steps: [WorkflowStep]) throws {
        releaseDesktop = true
        guard var draft, draft.id == id, draft.kind == kind, !draft.interrupted else { return }
        let template = WorkflowTemplate(id: id, kind: kind, bundle: view.bundle, scope: scope, steps: steps)
        // Already at the destination is a valid run, but no proof of an unobserved click.
        if steps.contains(where: { $0.role == .note || $0.role == .package }) {
            try template.validate()
            draft.template = template
            draft.target = view.desktop
        }
        self.draft = draft
    }
}

extension WorkflowLibrary {
    mutating func claim(_ checkpoint: WorkflowSession.Checkpoint) throws {
        let key = checkpoint.build.conflict
        guard journal[key] == nil else { throw WorkflowError.blocked }
        if checkpoint.automatic, items[checkpoint.id] != nil || forgotten?.contains(checkpoint.id) == true {
            throw WorkflowError.blocked
        }
        if let rev = checkpoint.revision {
            guard let history = items[checkpoint.id], history.enabled, history.current.revision == rev,
                  history.current.scope == checkpoint.build.scope, history.current.permits(checkpoint.goal)
            else { throw WorkflowError.invalid }
        }
        journal[key] = .init(phase: checkpoint.action == "workflow_upload" ? .uploading : .committing,
                             binding: checkpoint.build.binding)
    }

    mutating func resolve(_ build: WorkflowBuild, published: Bool) throws {
        let key = build.conflict
        guard let entry = journal[key] else { return }
        guard entry.binding == build.binding else { throw WorkflowError.blocked }
        if published {
            journal[key] = .init(phase: .verified, binding: entry.binding)
        } else {
            guard entry.phase == .uploading else { throw WorkflowError.blocked }
            journal[key] = nil
        }
    }
}
