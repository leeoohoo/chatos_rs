import Foundation
import MCP

// One plugin action, never a global event recorder. The next preflight (or
// finish) supplies the outcome, including any intervening read-only rechecks.
struct TaskSample: Sendable {
    let before: WorkflowView
    let kind: TaskEvent.Kind
    let target: String?
    var rowAnchor: WorkflowLine?
    var hit: CGPoint?
    var field: TaskField?
    let input: String?
    var expected: String?
    let reviewedNavigation: Bool
    let delta: Int?
    let pointerEvents: Int
    let eligible: Bool

    init(_ kind: TaskEvent.Kind, args: WorkflowArgs, view: WorkflowView, cursor: PointDTO?) throws {
        self.kind = kind
        before = view
        expected = (args["wait_for_text"] ?? args["expect_text"])?.stringValue
        reviewedNavigation = args["remember_navigation"] == true || args["navigation_label"] != nil
        // Long or multi-line text stays an opaque manual checkpoint.
        switch kind {
        case .type_text: input = try? args.line("text")
        case .enter_file_path, .select_file: input = try args.line("path")
        default: input = nil
        }
        if kind == .type_text, args["verify_field"] == true, let input, let region = try MCPService.requestedRegion(args) {
            let candidate = TaskField(region: region, value: input)
            target = try? candidate.label(in: view)
            if target != nil { field = candidate }
        } else if let label = args["navigation_label"]?.stringValue {
            target = try view.unique([label]).text
        } else if let cursor, kind == .click || kind == .scroll {
            let point = CGPoint(x: cursor.x - view.window.x, y: cursor.y - view.window.y)
            hit = point
            let candidates = view.lines.filter { $0.rect.insetBy(dx: -3, dy: -3).contains(point) }
            if candidates.count == 1, let line = candidates.first, line.confidence >= 0.90,
               line.text.utf16.count <= 128, line.rect.height >= 7, line.rect.width >= 4 {
                if (try? view.unique([line.text])) == nil {
                    rowAnchor = TaskRow.neighbour(of: line, in: view)
                    target = rowAnchor == nil ? nil : line.text
                } else { target = line.text }
            } else { target = nil }
        } else { target = nil }
        delta = args["delta_y"]?.intValue
        if kind == .scroll {
            let timing = try MCPService.motionTiming(.scroll, args)
            let x = try Self.scrollParts(args["delta_x"]?.intValue ?? 0, steps: timing.steps)
            let y = try Self.scrollParts(delta ?? 0, steps: timing.steps)
            pointerEvents = zip(x, y).filter { $0 != 0 || $1 != 0 }.count
            eligible = x.allSatisfy { $0 == 0 } && (80...500).contains((delta ?? 0).magnitude)
        } else {
            let count = args["count"]?.intValue ?? 1
            guard (1...3).contains(count) else { throw WorkflowError.invalid }
            pointerEvents = count + (args["navigation_next"] == nil ? 0 : 1)
            eligible = kind == .click && pointerEvents == 1 && args["navigation_target"] == nil &&
                (args["button"] ?? "left") == "left"
        }
    }

    private static func scrollParts(_ value: Int, steps: Int) throws -> [Int32] {
        guard let value = Int32(exactly: value), (-1200...1200).contains(value) else { throw WorkflowError.invalid }
        return ComputerController.smoothScrollDeltas(total: value, steps: steps)
    }

    func check(_ after: ObservedDesktop, visual: VisualStepsReport?) throws {
        let old = before.desktop
        guard old.displays == after.displays, after.sharingDisabled == false, after.window != nil,
              kind == .activate_application || (old.pid == after.pid && old.revision.session == after.revision.session)
        else { throw WorkflowError.interrupted }
        let clicks = after.revision.pointer &- old.revision.pointer
        let keys = after.revision.input &- old.revision.input
        switch kind {
        case .scroll, .click:
            guard keys == 0, pointerEvents > 0, clicks == UInt64(pointerEvents) else { throw WorkflowError.interrupted }
        case .run_visual_steps:
            guard let visual, visual.reason == .verified, keys == 0, visual.actionsPosted > 0,
                  clicks == UInt64(visual.actionsPosted) else { throw WorkflowError.interrupted }
        case .select_file:
            guard old.sameDestination(as: after), clicks == 0, keys == 2 else { throw WorkflowError.interrupted }
        case .key_press:
            guard clicks == 0, keys <= 1 else { throw WorkflowError.interrupted }
        default:
            guard clicks == 0, keys == 0 else { throw WorkflowError.interrupted }
        }
    }
}

struct TaskTrace: Sendable {
    let context: String
    let entry: WorkflowView
    var samples: [TaskSample] = []
    var last: ObservedDesktop
    let started = ContinuousClock.now

    init(context: String, entry: WorkflowView) throws {
        _ = try entry.unique([context])
        self.context = context
        self.entry = entry
        last = entry.desktop
    }

    func check(_ view: WorkflowView) throws {
        guard last == view.desktop, view.movement == entry.movement, view.window == view.desktop.frame,
              view.lines.count <= 1024, view.desktop.pid != nil, view.desktop.window != nil,
              view.desktop.sharingDisabled == false, started.duration(to: .now) < .seconds(600)
        else { throw WorkflowError.interrupted }
        try view.safe()
        if samples.isEmpty {
            guard view.bundle == entry.bundle else { throw WorkflowError.interrupted }
            _ = try view.unique([context])
        }
    }

    // Prefer the exact requested outcome and the next demonstrated target.
    // Never guess among unrelated new strings. Inconclusive actions stay
    // together at a checkpoint until a real, new witness is available.
    func witness(at i: Int, after: WorkflowView, terminal: String) throws -> String? {
        let sample = samples[i]
        let final = i == samples.count - 1
        let prior = Set(sample.before.lines.map(\.text))
        func fresh(_ text: String) -> Bool {
            !prior.contains(text) && text.utf16.count <= 128 && (try? after.unique([text])) != nil
        }
        if let expected = sample.expected, !fresh(expected) { throw WorkflowError.evidence }
        if final {
            guard fresh(terminal), !entry.lines.contains(where: { $0.text == terminal }),
                  !samples.contains(where: { $0.input == terminal || $0.before.lines.contains { $0.text == terminal } }) else {
                throw WorkflowError("Need a unique new terminal receipt, independent of a typed echo.")
            }
            return terminal
        }
        if let expected = sample.expected { return expected }
        if let input = sample.input, sample.field != nil, fresh(input) { return input }
        if let next = samples[i + 1].rowAnchor?.text ?? samples[i + 1].target, fresh(next) { return next }
        if let input = sample.input, fresh(input) { return input }
        let additions = after.lines.filter { fresh($0.text) }
        return additions.count == 1 ? additions.first?.text : nil
    }

    func compile(id: String, final: WorkflowView, terminal: String, variables: Value?,
                 reversible: Set<Int>, prior: WorkflowTemplate? = nil, automatic: Bool = false) throws -> WorkflowTemplate {
        try check(final)
        guard (1...64).contains(samples.count), reversible.allSatisfy({ (1...samples.count).contains($0) }) else {
            throw WorkflowError.invalid
        }
        let outcomes = samples.dropFirst().map(\.before) + [final]
        let witnesses = try outcomes.enumerated().map { try witness(at: $0.offset, after: $0.element, terminal: terminal) }
        var values = try TaskValues(variables)
        let events = try samples.map { sample -> TaskEvent in
            let prefix = [.enter_file_path, .select_file].contains(sample.kind) ? "path" : "input"
            let key = try sample.input.map { try values.slot($0, prefix: prefix) }
            return TaskEvent(kind: sample.kind, slot: key)
        }
        try inferTargets(&values, events: events, witnesses: witnesses, prior: prior)
        var steps: [WorkflowStep] = []
        var start = 0
        for (i, after) in outcomes.enumerated() {
            guard let witness = witnesses[i] else { continue }
            let source = samples[start]
            let before = source.before
            guard !before.lines.contains(where: { $0.text == witness }) else {
                if i == samples.count - 1 { throw WorkflowError.evidence }
                continue
            }
            let same = before.desktop.sameDestination(as: after.desktop)
            let single = start == i && same && source.eligible && (try? before.picker()) == nil
            let target = source.target.map { TaskPattern($0, values: values) }
            let row = source.rowAnchor.map { anchor in
                TaskRow(anchor: TaskPattern(anchor.text, values: values), left: anchor.rect.midX < (source.hit?.x ?? 0))
            }
            var mode = TaskRule.Mode.checkpoint
            if single, let label = source.target, !TaskRule.risky(label) {
                if source.kind == .scroll { mode = .scroll }
                if source.kind == .click, reversible.contains(i + 1) || source.reviewedNavigation { mode = .navigate }
            }
            if start == i, same, let field = source.field, field.value == witness, field.hasEcho(in: after),
               target?.slots.isEmpty == true { mode = .field }
            var rule = TaskRule(mode: mode, events: Array(events[start...i]), bundle: before.bundle,
                                destination: after.bundle, sameWindow: same,
                                requiresContext: (try? before.unique([context])) != nil,
                                target: target, row: row, receipt: TaskPattern(witness, values: values),
                                delta: mode == .scroll ? source.delta : nil)
            if let line = try rule.resolve(in: before, values: values), automatic, mode == .navigate,
               !source.reviewedNavigation || LabelNavigation.labels.contains(line.text) {
                guard TaskRule.navigationArea(line, in: before) else { throw WorkflowError.evidence }
                rule.navigationAreaOnly = true
            }
            var step = WorkflowStep(.learned)
            step.rule = rule
            steps.append(step)
            start = i + 1
        }
        let template = WorkflowTemplate(id: id, kind: .task, bundle: entry.bundle,
                                        scope: workflowDigest([context]), steps: steps)
        try template.validate()
        guard start == samples.count, template.slots == Set(values.fields.keys) else {
            throw WorkflowError("Unused variable or missing evidence. Only bind values used in targets, inputs or receipts.")
        }
        return template
    }

    // A selected item echoed inside a later receipt supplies a data flow
    // even without typing. On retraining, align equal event chains and
    // generalize a changed target only if its surrounding witnesses agree.
    private func inferTargets(_ values: inout TaskValues, events: [TaskEvent], witnesses: [String?],
                              prior: WorkflowTemplate?) throws {
        let old = prior?.rules ?? []
        let aligned = old.count == samples.count && old.flatMap(\.events) == events &&
            old.map(\.bundle) == samples.map(\.before.bundle) && prior?.scope == workflowDigest([context])
        for (i, sample) in samples.enumerated() {
            guard i == 0 || witnesses[i - 1] != nil,
                  let text = sample.rowAnchor?.text ?? sample.target, sample.kind == .click, sample.eligible,
                  text.count >= 2, text != context, !TaskRule.risky(text),
                  TaskPattern(text, values: values).slots.isEmpty else { continue }
            let evidence = witnesses[i...].compactMap { $0 }
            // Recognize references shared by differently worded labels,
            // e.g. a version, date or order number. Never infer from an
            // uncorrelated number on screen (counters and clocks drift).
            let tokens = text.matches(of: /[A-Za-z0-9]+(?:[-.][A-Za-z0-9]+)*/).map { String($0.output) }
            let ids = tokens.filter { $0 != text && $0.count >= 2 && $0.contains(where: \.isNumber) }
            if ids.count == 1, let ref = ids.first, evidence.contains(where: { $0 != text && $0.contains(ref) }) {
                var proposal = values
                let key = try proposal.slot(ref, prefix: "ref")
                if TaskPattern(text, values: proposal).slots.contains(key),
                   evidence.contains(where: { $0 != text && TaskPattern($0, values: proposal).slots.contains(key) }) {
                    values = proposal
                    continue
                }
            }
            let echo = evidence.contains { $0 != text && $0.contains(text) }
            let changed = aligned && old[i].mode == .navigate &&
                (old[i].row?.anchor ?? old[i].target) != TaskPattern(text, values: values) &&
                witnesses[i].map { old[i].receipt.matches($0, values) } == true
            if echo || changed {
                var proposal = values
                let key = try proposal.slot(text, prefix: "item")
                if changed || evidence.contains(where: {
                    $0 != text && TaskPattern($0, values: proposal).slots.contains(key)
                }) { values = proposal }
            }
        }
    }
}
