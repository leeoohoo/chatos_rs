import Foundation
import MCP

/// A goal may be known at entry or supplied later by a verified text receipt.
/// Neither an idle timeout nor a change in pixels is a task boundary.
struct AutomaticTrace: Sendable {
    var trace: TaskTrace
    let goal: String?
    let variables: Value?
    var lastActivity = ContinuousClock.now

    var deadline: ContinuousClock.Instant {
        min(trace.started + .seconds(600), lastActivity + .seconds(90))
    }

    init(entry: WorkflowView, context: String, goal: String? = nil, variables: Value? = nil) throws {
        try Self.check(entry)
        guard !Self.sensitive(context), goal.map({ !Self.sensitive($0) }) ?? true else { throw WorkflowError.evidence }
        trace = try TaskTrace(context: context, entry: entry)
        self.goal = goal
        self.variables = variables
    }

    static func sensitive(_ text: String) -> Bool {
        let folded = text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        return ["password", "passcode", "one-time code", "security code", "verification code", "secret key",
                "recovery phrase", "api key", "access token", "sign in", "log in", "登录", "密码", "口令",
                "验证码", "密钥", "令牌", "助记词", "银行卡号"].contains(where: folded.contains)
    }

    static func check(_ view: WorkflowView) throws {
        try view.safe()
        guard view.lines.count <= 1024, view.desktop.bundle == view.bundle,
              !view.lines.contains(where: { sensitive($0.text) }) else { throw WorkflowError.evidence }
    }

    // Without a declared workspace, require an unambiguous heading above
    // the content. Never choose a button, a path, or an arbitrary OCR line.
    static func heading(_ sample: TaskSample) throws -> String {
        let view = sample.before
        let choices = view.lines.filter { line in
            let s = line.text
            return line.rect.midY < min(160, view.window.height * 0.20) &&
                line.confidence >= 0.9 && (2...96).contains(s.utf16.count) && s.contains(where: \.isLetter) &&
                !s.contains("@") && !s.contains("/") && !s.contains("\\") && !s.contains("?") &&
                s != sample.target && s != sample.input && !LabelNavigation.labels.contains(s) &&
                !TaskRule.risky(s)
        }
        guard choices.count == 1, let heading = choices.first else { throw WorkflowError.evidence }
        return heading.text
    }

    mutating func append(_ event: TaskSample, after: ObservedDesktop, visual: VisualStepsReport?) throws {
        try Self.check(event.before)
        try trace.check(event.before)
        try event.check(after, visual: visual)
        if goal == nil { _ = try event.before.unique([trace.context]) }
        guard deadline > .now, trace.samples.count < 64,
              event.kind != .type_text || event.input != nil,
              event.input.map({ !Self.sensitive($0) }) ?? true,
              event.kind != .activate_application,
              event.before.desktop.sameDestination(as: after) ||
                (goal != nil && event.before.bundle == after.bundle && event.before.desktop.pid == after.pid)
        else { throw WorkflowError.interrupted }
        trace.samples.append(event)
        trace.last = after
        lastActivity = .now
    }

    func compile(_ terminal: String, final: WorkflowView) throws -> WorkflowTemplate {
        try Self.check(final)
        let receipt = try TextExpectation(terminal)
        guard !Self.sensitive(terminal), deadline > .now,
              !trace.samples.contains(where: { sample in
                  sample.input.map(receipt.matches) == true ||
                      sample.before.lines.contains { receipt.matches($0.text) }
              }), final.lines.filter({ receipt.matches($0.text) }).count == 1 else { throw WorkflowError.evidence }
        let navigation = trace.samples.enumerated().compactMap { i, event -> Int? in
            guard event.kind == .click, event.rowAnchor == nil, let label = event.target,
                  let line = try? event.before.unique([label]), TaskRule.navigationArea(line, in: event.before)
            else { return nil }
            return i + 1
        }
        let draft = try trace.compile(id: "auto-draft", final: final, terminal: terminal, variables: variables,
                                      reversible: Set(navigation), automatic: true)
        guard let outcome = draft.rules.last?.receipt else { throw WorkflowError.evidence }
        // The result shape, not values or coordinates, identifies the task.
        // Do not create a competing route when a demonstration drifts.
        let id = WorkflowTemplate.automaticID(.task, draft.bundle, draft.scope,
                                              [outcome.fingerprint, String(outcome.slots.count)])
        return .init(id: id, kind: .task, bundle: draft.bundle, scope: draft.scope, steps: draft.steps)
    }
}

extension WorkflowTemplate {
    static func automaticID(_ kind: WorkflowKind, _ bundle: String, _ scope: String, _ extra: [String] = []) -> String {
        "auto-" + workflowDigest([kind.rawValue, bundle, scope] + extra).prefix(32)
    }
}

extension WorkflowLibrary {
    // Automatic learning is insert-only, including across worker processes.
    // Conflicting demonstrations require explicit review and revision.
    mutating func remember(_ template: WorkflowTemplate) throws -> String {
        let id = template.id
        guard forgotten?.contains(id) != true else { return "forgotten" }
        if let item = items[id] {
            guard item.enabled else { return "disabled" }
            var current = item.current
            current.revision = 0
            return current == template ? "already_saved" : "conflict"
        }
        // A named or disabled route must not quietly acquire an automatic
        // twin with different slot names. Match the shape without user data.
        for item in items.values {
            let t = item.current
            guard t.bundle == template.bundle, t.kind == template.kind, t.scope == template.scope else { continue }
            if t.kind == .task {
                guard let old = t.rules.last?.receipt, let new = template.rules.last?.receipt,
                      old.fingerprint == new.fingerprint, old.slots.count == new.slots.count else { continue }
            }
            return item.enabled ? "conflict" : "disabled"
        }
        guard items.count < 128 else { return "library_full" }
        try install(template, replacing: nil)
        return "saved"
    }
}
