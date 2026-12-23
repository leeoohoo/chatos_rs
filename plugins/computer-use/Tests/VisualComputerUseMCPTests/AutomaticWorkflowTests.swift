import CryptoKit
import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

private func tempLibrary() throws -> URL {
    let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
}

private let heading = "Constellation Atlas"

private func views(_ key: String = "ZW-178", app: String = "org.observatory.lab",
                   x: CGFloat = 92, risky: Bool = false) -> [WorkflowView] {
    let sequence = ["Projects", "Survey \(key)", risky ? "Publish" : "Details", "Map of \(key)"]
    return sequence.enumerated().map { n, value in
        workflowView([line(heading, 15, 12), line(value, x, 200 + CGFloat(n * 25))],
                     digest: n + 1, clicks: UInt64(n), bundle: app)
    }
}

private func worker(_ fake: FixtureDesktop, _ dir: URL) async throws -> MCPService {
    let service = MCPService(workflowIO: fake, workflowDataRoot: dir.path)
    await service.record(try await fake.workflowResult(fake.teachingView()))
    return service
}

private func goal(_ service: MCPService, key: String, slot: String = "ref_1",
                  inspect: Bool = false) async throws -> CallTool.Result {
    let args: WorkflowArgs = [
        "observation_id": .string(try #require(await service.observationID)), "context": .string(heading),
        "expect_text": .string("Map of \(key)"), "variables": .object([slot: .string(key)]), "inspect_only": .bool(inspect)]
    return await service.call(name: "workflow_run", arguments: args)
}

private func report(_ result: CallTool.Result) -> WorkflowArgs {
    result.structuredContent?.objectValue?["autoWorkflow"]?.objectValue ?? [:]
}

@discardableResult
private func perform(_ service: MCPService, _ fake: FixtureDesktop, _ index: Int,
                     wait: Bool = false, key: String = "ZW-178", pending: Bool = false) async throws -> CallTool.Result {
    let view = await fake.teachingView()
    let point = try view.hit(view.lines[1])
    try await service.demonstrate("move_mouse", on: fake, at: point)
    var args: WorkflowArgs = [:]
    if index == 1 { args["remember_navigation"] = true }
    if wait { args["wait_for_text"] = .string("Map of \(key)") }
    return try await service.demonstrate("click", args, on: fake, pending: pending,
                                         response: pending ? .textPending : wait ? .textVisible : .changedStable)
}

@Test func workflowAutomaticOrdinaryReceiptSurvivesRestartWithNewLayoutAndData() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    let app = "org.research.\(UUID().uuidString)"
    do {
        let fake = FixtureDesktop(views(app: app))
        let service = try await worker(fake, dir)
        for i in 0..<2 {
            let result = try await perform(service, fake, i)
            #expect(report(result)["state"] == "tracking")
            #expect(try WorkflowStore(root: dir.path).read().items.isEmpty)
        }
        let saved = try await perform(service, fake, 2, wait: true)
        #expect(saved.isError == false)
        #expect(report(saved)["state"] == "saved")
        #expect(report(saved)["persistent"] == true)
        #expect(report(saved)["variables"] == ["ref_1"])
        #expect(report(saved)["localSteps"] == 3)
        guard case .text(let text, _, _) = saved.content.first else { Issue.record("no summary"); return }
        #expect(text.contains("autoWorkflow=saved") && text.contains("observationID"))
        #expect(saved.content.count == 2)
    }
    let serialized = try String(contentsOf: dir.appendingPathComponent("workflows/v1/library.json"), encoding: .utf8)
    for value in ["ZW-178", heading, "Map of", "Survey", "Projects", "imageData", "observationID", "x\":92"] {
        #expect(!serialized.contains(value))
    }
    let replay = FixtureDesktop(views("ER-256", app: app, x: 234))
    let other = try await worker(replay, dir)
    let hint = try await other.demonstrate("observe_screen", on: replay)
    #expect(report(hint)["state"] == "candidates")
    #expect(await replay.posted.isEmpty)
    let matched = try await goal(other, key: "ER-256")
    #expect(report(matched)["state"] == "matched")
    #expect(matched.structuredContent?.objectValue?["workflowReport"]?.objectValue?["actions"] == 3)
    #expect(await replay.points.map(\.x) == [269, 269, 269])
    let state = try WorkflowStore(root: dir.path).read()
    #expect(state.items.count == 1 && state.items.first?.value.verifiedRuns == 1)
}

@Test func workflowAutomaticMissDemonstratesAndChecksDangerBeforeResume() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    let first = FixtureDesktop(views(risky: true))
    let service = try await worker(first, dir)
    let inspect = try await goal(service, key: "ZW-178", slot: "survey", inspect: true)
    #expect(report(inspect)["state"] == "no_match")
    #expect(await service.workflow.automatic == nil)
    let start = try await goal(service, key: "ZW-178", slot: "survey")
    #expect(report(start)["state"] == "demonstrate")
    #expect(await first.posted.isEmpty)
    for i in 0..<2 { try await perform(service, first, i) }
    let saved = try await perform(service, first, 2)
    #expect(report(saved)["state"] == "saved")
    #expect(report(saved)["variables"] == ["survey"])
    #expect(report(saved)["localSteps"] == 2)
    let second = FixtureDesktop(views("NT-22", x: 222, risky: true))
    let next = try await worker(second, dir)
    let pause = try await goal(next, key: "NT-22", slot: "survey")
    #expect(report(pause)["state"] == "matched")
    let data = try #require(pause.structuredContent?.objectValue?["workflowReport"]?.objectValue)
    #expect(data["pending"] == ["click"])
    #expect(await second.posted == ["click", "click"])
    try await perform(next, second, 2)
    let finish = await next.call(name: "workflow_run", arguments: [
        "id": try #require(report(pause)["id"]), "variables": ["survey": "NT-22"],
        "resume": try #require(data["resume"]), "observation_id": .string(try #require(await next.observationID))])
    #expect(finish.isError == false)
    #expect(await second.posted.count == 3)
}

@Test func workflowAutomaticWaitsForReadOnlyConfirmationAndDeduplicates() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    for i in 0...2 {
        let fake = FixtureDesktop(views())
        let service = try await worker(fake, dir)
        for n in 0..<2 { try await perform(service, fake, n) }
        let click = try await perform(service, fake, 2, wait: i == 0, pending: i == 0)
        #expect(report(click)["state"] == (i == 0 ? "awaiting_verification" : "tracking"))
        if i == 0 { #expect(try WorkflowStore(root: dir.path).read().items.isEmpty) }
        let outcome = try await service.demonstrate("observe_screen", i == 0 ? [:] : ["wait_for_text": "Map of ZW-178"],
                                                    on: fake, response: .textVisible)
        #expect(report(outcome)["state"] == (i == 0 ? "saved" : "already_saved"))
        #expect(await fake.posted.count == 3)
    }
    let items = try WorkflowStore(root: dir.path).read().items
    #expect(items.count == 1 && items.first?.value.versions.count == 1)
}

@Test func workflowAutomaticNoStorageFailureCanTurnPostedInputIntoRetry() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data("not a directory".utf8).write(to: dir.appendingPathComponent("workflows"))
    let fake = FixtureDesktop(views())
    let service = try await worker(fake, dir)
    for i in 0..<2 { try await perform(service, fake, i) }
    let result = try await perform(service, fake, 2, wait: true)
    #expect(report(result)["state"] == "save_failed")
    #expect(result.isError == false)
    #expect(result.structuredContent?.objectValue?["visualResponse"]?.objectValue?["state"] == "text_visible")
    #expect(await fake.posted.count == 3)
}

@Test func workflowAutomaticManagedAndStandaloneRootsStaySeparate() throws {
    #expect(WorkflowStore.root(for: [:])?.hasSuffix("/Library/Application Support/Visual Computer Use") == true)
    #expect(WorkflowStore.root(for: ["COMPUTER_USE_WORKFLOW_DIR": "/explicit"]) == "/explicit")
    #expect(WorkflowStore.root(for: ["COMPUTER_USE_WORKFLOW_DIR": "/private", "CHATOS_PLUGIN_RUNTIME_SESSION_ID": "s"]) == nil)
    #expect(WorkflowStore.root(for: ["CHATOS_PLUGIN_RUNTIME_SESSION_ID": "s", "CHATOS_PLUGIN_DATA_DIR": "/isolated"]) == "/isolated")
    #expect(!WorkflowStore(root: WorkflowStore.root(for: ["COMPUTER_USE_WORKFLOW_DIR": ""])).persistent)
}

@Test func workflowAutomaticNoLearningFromEchoOldOrAmbiguousResults() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    for variant in 0..<10 {
        var sequence = views()
        switch variant {
        case 0: sequence[0] = sequence[0].change { $0.append(line("Password", 520, 460)) }
        case 1: sequence[0] = sequence[0].change { $0.append(line("Map of ZW-178", 500, 420)) }
        case 2: sequence[3] = sequence[3].change { $0.append(line("Map of ZW-178", 500, 420)) }
        case 3: sequence[3] = sequence[3].change { $0.append(line("Sign in", 245, 520)) }
        case 4: sequence[3].movement = 2
        case 5: sequence[3] = sequence[3].change { $0[1] = line("Map of another", 600, 420) }
        case 6: sequence[2] = sequence[2].change { $0.append(line("Error", 520, 460)) }
        case 7: sequence[3] = workflowView(sequence[3].lines, digest: 5, clicks: 5, bundle: sequence[0].bundle)
        default: break
        }
        let fake = FixtureDesktop(sequence)
        let isolated = dir.appendingPathComponent(String(variant))
        let service = try await worker(fake, isolated)
        if variant == 8 { try await service.demonstrate("observe_screen", ["auto_learn": false], on: fake) }
        for i in 0..<3 { try await perform(service, fake, i, wait: i == 2 && variant != 9) }
        #expect(try WorkflowStore(root: isolated.path).read().items.isEmpty, "variant \(variant)")
        #expect(await fake.posted.count == 3)
    }
    let echo = FixtureDesktop([workflowView([line(heading, 10, 10)]),
                               workflowView([line(heading, 10, 10), line("Value  X239", 20, 280)], digest: 2)])
    let service = try await worker(echo, dir)
    try await service.demonstrate("type_text", ["text": "Value X239", "wait_for_text": "Value  X239"],
                                  on: echo, response: .textVisible)
    #expect(try WorkflowStore(root: dir.path).read().items.isEmpty)
}

@Test func workflowAutomaticDisabledDeletedAndAmbiguousMatchesSendNothing() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    let original = FixtureDesktop(views())
    let service = try await worker(original, dir)
    for i in 0..<3 { try await perform(service, original, i, wait: i == 2) }
    let store = WorkflowStore(root: dir.path)
    let template = try #require(store.read().items.first?.value.current)
    let duplicate = WorkflowTemplate(id: "another", kind: .task, bundle: template.bundle, scope: template.scope, steps: template.steps)
    try store.transaction { try $0.install(duplicate, replacing: nil) }
    for mode in ["ambiguous", "disable", "delete"] {
        if mode == "disable" { try store.transaction { try $0.manage("another", action: "delete", revision: nil) } }
        if mode != "ambiguous" { try store.transaction { try $0.manage(template.id, action: mode, revision: nil) } }
        let fake = FixtureDesktop(views())
        let next = try await worker(fake, dir)
        let denied = try await goal(next, key: "ZW-178")
        #expect(denied.isError == true)
        #expect(await fake.posted.isEmpty)
        if mode != "ambiguous" {
            let another = try await worker(fake, dir)
            for i in 0..<2 { try await perform(another, fake, i) }
            let result = try await perform(another, fake, 2, wait: true)
            #expect(report(result)["state"] == (mode == "disable" ? "disabled" : "forgotten"))
        }
    }
    #expect(try store.read().items.isEmpty)
}

@Test func workflowAutomaticRevalidatesScopeAreaAndEachStep() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    let original = FixtureDesktop(views())
    let service = try await worker(original, dir)
    for i in 0..<3 { try await perform(service, original, i, wait: i == 2) }
    for variant in 0..<5 {
        var screens = views()
        switch variant {
        case 0: screens[0] = screens[0].change { $0.append(line(heading, 300, 400)) }
        case 1: screens[0] = screens[0].change { $0[1] = line("Projects", 700, 450) }
        case 2: screens[0] = screens[0].change { $0.append(line("Map of ZW-178", 400, 300)) }
        case 3: screens[1] = screens[1].change { $0.append(line("Error", 300, 220)) }
        default: screens[1].movement = 20
        }
        let desktop = FixtureDesktop(screens)
        let next = try await worker(desktop, dir)
        let outcome = try await goal(next, key: "ZW-178")
        #expect(outcome.isError == true)
        #expect(await desktop.posted.count == (variant < 3 ? 0 : 1))
    }
}

@Test func workflowAutomaticReleaseSelectionNeedsNoIDAndNeverUploads() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    for n in 0...1 {
        var args = sampleBuild("2.4.\(n)")
        let file = dir.appendingPathComponent("fixture-2.4.\(n).tgz")
        let bytes = Data("package \(n)".utf8)
        try bytes.write(to: file)
        args["path"] = .string(file.path)
        args["sha256"] = .string(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        let build = try WorkflowBuild(args)
        let fake = FixtureDesktop(releaseScreens(build, swapped: n > 0))
        let service = try await worker(fake, dir)
        let result = await service.call(name: "workflow_run", arguments: [
            "observation_id": .string(try #require(await service.observationID)), "build": .object(args), "goal": "select"])
        #expect(result.isError == false)
        #expect(report(result)["state"] == (n == 0 ? "saved" : "matched"))
        #expect(await fake.posted == ["click", "click", "slash", "path", "return", "click"])
        #expect(await service.workflow.ticket == nil)
        let library = try WorkflowStore(root: dir.path).read()
        #expect(library.items.count == 1)
        #expect(library.items.first?.value.current.permits(.select) == true)
        #expect(library.items.first?.value.current.permits(.publish) == false)
        #expect(library.journal.isEmpty)
        let text = try String(contentsOf: dir.appendingPathComponent("workflows/v1/library.json"), encoding: .utf8)
        for privateData in [build.file, file.path, build.account, build.sha256, build.version] {
            #expect(!text.contains(privateData))
        }
    }
}

@Test func workflowAutomaticUnregisteredClicksAndReceiptLearnWithoutPresetLabels() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    let app = "org.tools.\(UUID().uuidString)"
    let labels = (1...3).map { _ in UUID().uuidString }
    for (item, x) in [("Saffron", 330), ("Indigo", 840)] {
        let rows = (labels + [item, "Report for \(item)"]).enumerated().map { i, value in
            workflowView([line(heading, 30, 50), line(value, CGFloat(x), 240)], digest: i + 1, clicks: UInt64(i), bundle: app)
        }
        let fake = FixtureDesktop(rows)
        let service = try await worker(fake, dir)
        if x == 330 {
            for row in rows.dropLast() {
                try await service.demonstrate("move_mouse", on: fake, at: row.hit(row.lines[1]))
                try await service.demonstrate("click", ["remember_navigation": true], on: fake, response: .changedStable)
            }
            let result = try await service.demonstrate("observe_screen", ["wait_for_text": .string("Report for \(item)")],
                                                       on: fake, response: .textVisible)
            #expect(report(result)["state"] == "saved")
            #expect(report(result)["variables"] == ["item_1"])
        } else {
            let done = await service.call(name: "workflow_run", arguments: [
                "observation_id": .string(try #require(await service.observationID)), "context": .string(heading),
                "expect_text": .string("Report for \(item)"), "variables": ["item_1": .string(item)]])
            #expect(report(done)["state"] == "matched")
            #expect(await fake.points.map(\.x) == [875, 875, 875, 875])
        }
    }
}

@Test func workflowAutomaticPrivateModeAndLateEventsNeverSave() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WorkflowStore(root: dir.path)
    #expect(try store.read().items.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("workflows").path))
    var session = WorkflowSession()
    var trace = try AutomaticTrace(entry: views()[0], context: heading)
    trace.lastActivity = .now - .seconds(91)
    session.automatic = trace
    session.willCall("click")
    #expect(session.automatic == nil && session.autoSuspended)
    let fake = FixtureDesktop(views())
    let service = try await worker(fake, dir)
    try await perform(service, fake, 0)
    try await service.demonstrate("observe_screen", ["auto_learn": false], on: fake)
    let status = await service.call(name: "workflow_find", arguments: [:])
    #expect(status.structuredContent?.objectValue?["autoLearn"] == false)
    #expect(status.structuredContent?.objectValue?["tracking"] == false)
    for i in 1..<3 { try await perform(service, fake, i, wait: i == 2) }
    #expect(try store.read().items.isEmpty)
}

@Test func workflowAutomaticDoesNotShadowDisabledNamedWorkflow() async throws {
    let dir = try tempLibrary()
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = FixtureDesktop(views())
    let service = try await worker(fake, dir)
    for i in 0..<3 { try await perform(service, fake, i, wait: i == 2) }
    let store = WorkflowStore(root: dir.path)
    let value = try #require(store.read().items.first?.value.current)
    let named = WorkflowTemplate(id: "manual", kind: .task, bundle: value.bundle, scope: value.scope, steps: value.steps)
    var library = WorkflowLibrary()
    try library.install(named, replacing: nil)
    #expect(try library.remember(value) == "conflict")
    try library.manage(named.id, action: "disable", revision: nil)
    #expect(try library.remember(value) == "disabled")
    #expect(library.items.count == 1)
    #expect(TaskRule.risky("校验并预览"))
    #expect(TaskRule.risky("Open"))
}
