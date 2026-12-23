import Foundation

/// One bounded segment. Only the final, freshly checked view may leave the worker.
struct WorkflowRunner: Sendable {
    let io: any WorkflowDesktop
    let initial: ObservedDesktop
    let bundle: String
    var steps: [WorkflowStep] = []
    var posted = 0
    var samples = 0
    let started = ContinuousClock.now
    var last: WorkflowView?
    var pathProof: VisualResponse.State?
    // Selection involves two different system sheets and several large
    // bilingual frames. Give recognition time without adding any sleep.
    var selectingPackage = false

    private enum Transition {
        case same
        case picker
        case sheet
        case returning(ObservedDesktop)
    }

    private func fresh() throws {
        try Task.checkCancellation()
        guard started.duration(to: .now) < .seconds(selectingPackage ? 25 : 12), posted <= 10, samples < 60 else {
            throw WorkflowError("Local segment budget reached. Inspect current state without replay.")
        }
    }

    private mutating func read(_ recognize: Bool) async throws -> WorkflowView {
        try fresh()
        samples += 1
        let result = try await io.sample(recognize: recognize)
        guard result.bundle == bundle, result.desktop.pid != nil, result.desktop.pid == initial.pid else {
            throw WorkflowError("Foreground application changed during sampling.")
        }
        guard result.desktop.window != nil, result.desktop.sharingDisabled == false,
              result.window == result.desktop.frame else { throw WorkflowError("Foreground window unavailable or resized.") }
        guard result.desktop.displays == initial.displays, result.desktop.revision.session == initial.revision.session else {
            throw WorkflowError("Display layout or desktop session changed.")
        }
        return result
    }

    // The recognizer can finish after the UI has changed. Recheck the entire
    // window after two independent reads, then repeat just before dispatch.
    mutating func start() async throws -> WorkflowView {
        let first = try await read(true)
        guard initial == first.desktop else { throw WorkflowError.interrupted }
        return try await confirm(first)
    }

    private mutating func confirm(_ first: WorkflowView) async throws -> WorkflowView {
        try first.safe()
        try await io.delay(90)
        let second = try await read(true)
        try first.requireSameFrame(second)
        guard second == first else { throw WorkflowError("Repeated visual readings disagree. Inspect the current window.") }
        let latest = try await read(false)
        try second.requireSameFrame(latest)
        try fresh()
        last = second
        return second
    }

    private func arrived(_ view: WorkflowView, after source: WorkflowView, action: WorkflowInput,
                         transition: Transition) throws -> Bool {
        guard source.movement == view.movement else { throw WorkflowError("Pointer moved during transition.") }
        let old = source.desktop, new = view.desktop
        let diff = new.revision.pointer &- old.revision.pointer
        let keys = new.revision.input &- old.revision.input
        switch action {
        case .click, .scroll, .scrollBy:
            guard keys == 0, diff <= 1 else { throw WorkflowError.interrupted }
            if diff == 0 { return false }
        case .path, .field:
            guard keys == 0, diff == 0 else { throw WorkflowError.interrupted }
        case .slash, .acceptCandidate:
            guard keys <= 1, diff == 0 else { throw WorkflowError("Unexpected key or pointer events during sheet transition.") }
            if keys == 0 { return false }
        }
        if new.sameDestination(as: old) {
            guard case .same = transition else { return false }
            return view.digest != source.digest
        }
        switch transition {
        case .same: throw WorkflowError.interrupted
        case .picker:
            guard old.window != new.window, Self.pickerFrame(view.window, over: source.window),
                  view.window.width >= 500, view.window.height >= 280 else { throw WorkflowError.interrupted }
        case .sheet:
            guard FilePickerSheet(parent: old, sheet: new) != nil else {
                throw WorkflowError("Go to Folder does not match the current Open panel.")
            }
        case .returning(let expected):
            guard expected.sameDestination(as: new) else { throw WorkflowError.interrupted }
        }
        return true
    }

    // AppKit remembers the Open panel width. It can overhang a narrow
    // browser on both sides. Require the same centre, vertical enclosure
    // and bounded overhang. The foreground, display and controls are
    // checked independently, including on the return from Go to Folder.
    static func pickerFrame(_ panel: RectDTO, over parent: RectDTO) -> Bool {
        if ComputerController.contains(parent, panel) { return true }
        let extra = panel.width - parent.width
        return extra > 0 && extra <= min(320, parent.width * 0.20) &&
            abs(panel.x + panel.width / 2 - parent.x - parent.width / 2) <= 2 &&
            panel.y > parent.y && panel.y + panel.height <= parent.y + parent.height
    }

    private mutating func advance(_ action: WorkflowInput, transition: Transition = .same,
                                  until accepts: @Sendable (WorkflowView) -> Bool) async throws -> WorkflowView {
        try fresh()
        guard let source = last, posted < 10 else { throw WorkflowError.interrupted }
        last = nil
        posted += 1 // Conservative even if the system throws during posting.
        let receipt = try await io.send(action, on: source)
        if case .path(let entry) = action {
            guard let candidate = receipt, let proof = candidate.pathReceipt,
                  proof.state == .filePathVisible || proof.state == .filePathBreadcrumb,
                  proof.samples >= 2, accepts(candidate),
                  try arrived(candidate, after: source, action: action, transition: transition) else { throw WorkflowError.interrupted }
            // Check both when accepting the receipt and again at dispatch.
            try await io.checkCandidate(entry, on: candidate)
            samples += proof.samples + 1
            pathProof = proof.state
            try fresh()
            last = candidate
            return candidate
        }
        let deadline = ContinuousClock.now + .milliseconds(selectingPackage ? 6500 : 3500)
        // AppKit advertises a sheet while still moving its window between
        // animation frames. Avoid binding the first strict read to that
        // transient frame. All input counters must still match the source.
        var settledSheet: ObservedDesktop?
        switch transition {
        case .picker: try await io.delay(430)
        case .sheet: settledSheet = try await waitForSheet(over: source.desktop)
        case .returning: try await io.delay(280)
        case .same: break
        }
        var seen: Int?
        while ContinuousClock.now < deadline {
            try await io.delay(seen == nil ? 100 : 180)
            let probe = try await read(false)
            guard ContinuousClock.now < deadline else { break }
            guard try arrived(probe, after: source, action: action, transition: transition), probe.digest != seen else { continue }
            if case .sheet = transition {
                if let settledSheet, settledSheet != probe.desktop { throw WorkflowError.interrupted }
                return try await confirmSheet(probe, deadline: deadline, accepts: accepts)
            }
            let view = try await read(true)
            guard try arrived(view, after: source, action: action, transition: transition) else { continue }
            seen = view.digest
            if view.lines.contains(where: { VisualSteps.loadingLine($0.text) }) { continue }
            try view.safe()
            if accepts(view) {
                let confirmed = try await confirm(view)
                guard ContinuousClock.now < deadline else { throw WorkflowError.interrupted }
                return confirmed
            }
        }
        if case .picker = transition, seen != nil {
            throw WorkflowError("Cannot verify Open and Cancel in the picker. Check for obstruction before continuing.")
        }
        throw WorkflowError("Action may have been sent. No verified outcome. Observe without repeating input.")
    }

    // A blinking caret can straddle a read. Discard the whole pair, never
    // mask field pixels or repeat the slash. Require the exact same sheet,
    // session and input counters throughout, plus a fresh pair and recheck.
    private mutating func confirmSheet(_ probe: WorkflowView, deadline: ContinuousClock.Instant,
                                      accepts: @Sendable (WorkflowView) -> Bool) async throws -> WorkflowView {
        for _ in 0..<4 where ContinuousClock.now < deadline {
            let first = try await read(true)
            guard first.desktop == probe.desktop, first.movement == probe.movement else { throw WorkflowError.interrupted }
            try first.safe()
            try await io.delay(60)
            let second = try await read(true)
            guard second.desktop == probe.desktop, second.movement == probe.movement else { throw WorkflowError.interrupted }
            try second.safe()
            if first.digest != second.digest { continue }
            guard first == second, accepts(second) else { throw WorkflowError("Cannot verify Go to Folder label.") }
            let latest = try await read(false)
            guard latest.desktop == probe.desktop, latest.movement == probe.movement else { throw WorkflowError.interrupted }
            if !second.sameFrame(latest) { continue }
            try fresh()
            guard ContinuousClock.now < deadline else { break }
            last = second
            return second
        }
        throw WorkflowError("Go to Folder did not return matching frames. Path not sent.")
    }

    mutating func perform(_ action: WorkflowInput, receipt: TaskPattern, values: TaskValues,
                          step: WorkflowStep) async throws -> WorkflowView {
        let view = try await advance(action) { view in
            if case .field(let field) = action, !field.hasEcho(in: view) { return false }
            return (try? receipt.unique(in: view, values)) != nil
        }
        steps.append(step)
        return view
    }

    mutating func openNote(_ values: WorkflowNote, allowed: [WorkflowStep]?) async throws -> WorkflowView {
        var view = try await start()
        let parent = try view.noteTarget(values, folder: true)
        if !view.lines.contains(where: { $0.text == values.note && $0.rect.midX < min(view.window.width * 0.36, 340) }) {
            guard allowed == nil || allowed?.first?.role == .folder else { throw WorkflowError.evidence }
            view = try await advance(.click(view.hit(parent))) { (try? $0.noteTarget(values, folder: false)) != nil }
            steps.append(.init(.folder))
        }
        let child = try view.noteTarget(values, folder: false)
        if (try? view.noteReceipt(values, section: false)) == nil {
            view = try await advance(.click(view.hit(child))) { (try? $0.noteReceipt(values, section: false)) != nil }
            steps.append(.init(.note))
        }
        try view.noteReceipt(values, section: true)
        steps.append(.init(.section))
        return view
    }

    mutating func select(_ build: WorkflowBuild, allowed: [WorkflowStep]?) async throws -> WorkflowView {
        selectingPackage = true
        defer { selectingPackage = false }
        var browser = try await start()
        if (try? browser.form(build, selected: false)) == nil {
            guard allowed == nil || allowed?.first?.role == .catalog else { throw WorkflowError.evidence }
            let open = try browser.catalog(build)
            browser = try await advance(.click(browser.hit(open))) { (try? $0.form(build, selected: false)) != nil }
            steps.append(.init(.catalog))
        }
        let parent = browser.desktop
        let drop = try browser.form(build, selected: false).drop
        let picker = try await advance(.click(browser.hit(drop)), transition: .picker) { (try? $0.picker()) != nil }
        steps.append(.init(.package))
        guard let path = build.path else { throw WorkflowError.evidence }
        let selected = try await selectFile(try FilePickerEvidence(path), in: picker)
        let button = try selected.picker(build.file)
        let result = try await advance(.click(selected.hit(button)), transition: .returning(parent)) {
            (try? $0.form(build, selected: true)) != nil
        }
        steps.append(.init(.fileEcho))
        return result
    }

    mutating func selectFile(_ file: FilePickerEvidence, in picker: WorkflowView) async throws -> WorkflowView {
        guard picker == last, picker.window.width >= 500, picker.window.height >= 280,
              file.filename.contains("."), !file.filename.hasPrefix("."),
              !picker.lines.contains(where: { $0.selected && $0.text == file.filename }) else { throw WorkflowError.evidence }
        _ = try picker.picker()
        let sheet = try await advance(.slash, transition: .sheet) { view in
            view.lines.filter { $0.rect.midY >= 38 && $0.rect.midY < 65 && $0.rect.minX < 50 &&
                FilePickerPath.isPickerLabel([$0.text]) }.count == 1
        }
        guard let target = FilePickerSheet(parent: picker.desktop, sheet: sheet.desktop) else { throw WorkflowError.evidence }
        let path = try FilePickerPath(file.path, sheet: target, requireSelection: true)
        _ = try await advance(.path(path)) { $0.pathReceipt != nil }
        steps += [.init(.path), .init(.candidate)]
        let selected = try await advance(.acceptCandidate(path), transition: .returning(picker.desktop)) {
            (try? $0.picker(file.filename)) != nil
        }
        steps.append(.init(.selection))
        return selected
    }

    mutating func upload(_ build: WorkflowBuild) async throws -> WorkflowView {
        guard let view = last else { throw WorkflowError.interrupted }
        let button = try view.form(build, selected: true).upload
        var result = try await advance(.click(view.hit(button))) { (try? $0.previewPackage(build)) != nil }
        let hash = try result.previewPackage(build)
        if (try? result.previewDecision(build)) == nil {
            // A missing policy or conflicting value must never be fixed by scrolling
            // it out of sight. Scroll only to reveal offscreen controls.
            guard !result.lines.contains(where: { $0.text == "确认发布" }), hash.rect.minY > 365 else {
                throw WorkflowError.evidence
            }
            result = try await advance(.scroll(result.hit(hash))) { (try? $0.previewDecision(build)) != nil }
        }
        steps += [.init(.upload), .init(.preview)]
        return result
    }

    mutating func commit(_ build: WorkflowBuild) async throws -> WorkflowView {
        guard let view = last else { throw WorkflowError.interrupted }
        let button = try view.previewDecision(build)
        var result = try await advance(.click(view.hit(button))) {
            (try? $0.releaseRow(build)) != nil || (try? $0.releaseDetailsButton(build)) != nil
        }
        if (try? result.releaseRow(build)) == nil {
            let detail = try result.releaseDetailsButton(build)
            result = try await advance(.click(result.hit(detail))) { (try? $0.releaseRow(build)) != nil }
        }
        steps += [.init(.commit), .init(.receipt)]
        return result
    }
}
