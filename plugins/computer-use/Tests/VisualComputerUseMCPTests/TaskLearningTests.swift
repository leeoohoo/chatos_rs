import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

extension MCPService {
    // Keep the production recording hook, session and tool handlers. Substitute
    // an in-memory delivery only at the ordinary CoreGraphics dispatch boundary.
    @discardableResult
    func demonstrate(_ name: String, _ args: WorkflowArgs = [:], on fake: FixtureDesktop,
                     at point: PointDTO? = nil, pending: Bool = false,
                     response: VisualResponse.State? = nil) async throws -> CallTool.Result {
        workflow.willCall(name)
        var args = args
        args["observation_id"] = .string(try #require(observationID))
        return try await trackedCall(name, args) {
            let view = await fake.teachingView()
            if name != "move_mouse" && name != "observe_screen" {
                try await fake.send(.click(lastCursor ?? PointDTO(x: 0, y: 0)), on: view)
            }
            let observation = try await fake.observation(fake.teachingView(), response: response)
            record(observation)
            if let point { lastCursor = point }
            needsObservation = pending
            return try Self.observationResult(observation)
        }
    }
}

private func start(_ fake: FixtureDesktop, directory: URL, id: String, context: String,
                   revision: Int? = nil) async throws -> MCPService {
    let service = MCPService(workflowIO: fake, workflowDataRoot: directory.path)
    let initial = try await fake.workflowResult(fake.teachingView())
    await service.record(initial)
    var args: WorkflowArgs = ["action": "start", "id": .string(id), "context": .string(context),
                              "observation_id": .string(initial.metadata.observationID)]
    args["revision"] = revision.map(Value.int)
    let result = await service.call(name: "workflow_learn", arguments: args)
    try #require(result.isError == false)
    return service
}

private func finish(_ service: MCPService, id: String, expect: String, reversible: [Int],
                    variables: Value? = nil, review: Bool = false) async throws -> CallTool.Result {
    var args: WorkflowArgs = ["action": review ? "review" : "finish", "id": .string(id),
                              "observation_id": .string(try #require(await service.observationID)), "expect_text": .string(expect),
                              "reversible": .array(reversible.map(Value.int))]
    args["variables"] = variables
    return await service.call(name: "workflow_learn", arguments: args)
}

private func run(_ service: MCPService, _ id: String, _ context: String, _ variables: Value,
                 resume: Value? = nil, through: Int? = nil) async throws -> CallTool.Result {
    var args: WorkflowArgs = ["id": .string(id), "observation_id": .string(try #require(await service.observationID)),
                              "context": .string(context), "variables": variables]
    args["resume"] = resume
    args["through"] = through.map(Value.int)
    return await service.call(name: "workflow_run", arguments: args)
}

private func fresh(_ fake: FixtureDesktop, _ directory: URL) async throws -> MCPService {
    let service = MCPService(workflowIO: fake, workflowDataRoot: directory.path)
    await service.record(try await fake.workflowResult(fake.teachingView()))
    return service
}

private func click(_ service: MCPService, _ fake: FixtureDesktop, _ label: String, pending: Bool = false) async throws {
    let view = await fake.teachingView()
    let point = try view.hit(view.unique([label]))
    try await service.demonstrate("move_mouse", on: fake, at: point)
    try await service.demonstrate("click", on: fake, pending: pending)
    if pending { try await service.demonstrate("observe_screen", on: fake) }
}

private func taskDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    return dir
}

@Test func workflowArbitraryTasksLearnOrdinaryCallsAndRebindAfterRestart() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    for n in 0..<5 {
        let id = "any-\(n)"
        let app = "org.app.\(UUID().uuidString)"
        let context = "Workspace \(UUID().uuidString)"
        let captions = (0...n).map { _ in UUID().uuidString }
        func screens(_ item: String, _ x: CGFloat) -> [WorkflowView] {
            (captions + [item, "Record for \(item)"]).enumerated().map { i, caption in
                workflowView([line(context, 12, 12), line(caption, x, 220)], digest: i + 1, clicks: UInt64(i), bundle: app)
            }
        }
        let item = "A-2345"
        let fake = FixtureDesktop(screens(item, 148))
        let service = try await start(fake, directory: dir, id: id, context: context)
        for caption in captions + [item] { try await click(service, fake, caption, pending: true) }
        let numbers = Array(1...(captions.count + 1))
        let result = try await finish(service, id: id, expect: "Record for \(item)", reversible: numbers)
        let report = try #require(result.structuredContent?.objectValue)
        #expect(report["localSteps"] == .int(numbers.count))
        #expect(report["variables"] == ["item_1"])
        let text = try String(contentsOf: dir.appendingPathComponent("workflows/v1/library.json"), encoding: .utf8)
        for forbidden in captions + [context, item, "Record for", "observationID", "virtualCursor", "point", "imageData"] {
            #expect(!text.contains(forbidden))
        }
        let repeatDesktop = FixtureDesktop(screens("Z-9137", 830))
        let restarted = try await fresh(repeatDesktop, dir)
        let summary = await restarted.call(name: "workflow_find", arguments: ["kind": "task", "id": .string(id)])
        let found = try #require(summary.structuredContent?.objectValue?["templates"]?.arrayValue?.first?.objectValue)
        #expect(found["variables"] == ["item_1"])
        let outcome = try await run(restarted, id, context, ["item_1": "Z-9137"])
        #expect(outcome.structuredContent?.objectValue?["workflow"]?.stringValue?.contains("task receipt verified") == true)
        let points = await repeatDesktop.points
        #expect(points.count == numbers.count)
        #expect(points.allSatisfy { $0.x == 865 })
    }
}

@Test func workflowInputAndReviewBindEveryOccurrence() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let app = "org.test.warehouse"
    func screens(_ code: String) -> [WorkflowView] {
        ["筛选条件", code, "库存明细", "仓库 \(code) 的库存"].enumerated().map { index, title in
            var lines = [line("物资看板", 160, 90), line(title, 100, 200)]
            if index == 1 { lines.append(line("查看 \(code)", 280, 320)) }
            return workflowView(lines, digest: index + 1, clicks: UInt64(max(index - 1, 0)), bundle: app)
        }
    }
    let fake = FixtureDesktop(screens("X100"))
    let service = try await start(fake, directory: dir, id: "stock", context: "物资看板")
    try await service.demonstrate("type_text", ["text": "X100"], on: fake)
    try await click(service, fake, "查看 X100")
    try await click(service, fake, "库存明细")
    let review = try await finish(service, id: "stock", expect: "仓库 X100 的库存", reversible: [2, 3], review: true)
    #expect(review.structuredContent?.objectValue?["variables"] == ["input_1"])
    #expect(try WorkflowStore(root: dir.path).read().items.isEmpty)
    let saved = try await finish(service, id: "stock", expect: "仓库 X100 的库存", reversible: [2, 3], variables: ["sku": "X100"])
    #expect(saved.structuredContent?.objectValue?["variables"] == ["sku"])
    let file = try String(contentsOf: dir.appendingPathComponent("workflows/v1/library.json"), encoding: .utf8)
    #expect(!file.contains("X100") && !file.contains("库存"))
    let next = FixtureDesktop(screens("M210"))
    let worker = try await fresh(next, dir)
    let paused = try await run(worker, "stock", "物资看板", ["sku": "M210"])
    let token = try #require(paused.structuredContent?.objectValue?["workflowReport"]?.objectValue?["resume"])
    #expect(await next.posted.isEmpty)
    await #expect(throws: WorkflowError.self) { try await worker.demonstrate("type_text", ["text": "X100"], on: next) }
    #expect(await next.posted.isEmpty)
    try await worker.demonstrate("type_text", ["text": "M210"], on: next)
    let done = try await run(worker, "stock", "物资看板", ["sku": "M210"], resume: token)
    #expect(done.structuredContent?.objectValue?["workflowReport"]?.objectValue?["actions"] == 2)
    #expect(await next.posted.count == 3)
}

@Test func workflowRiskIsAlwaysACheckpointAndCannotBeSkipped() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    func screens(_ name: String) -> [WorkflowView] {
        ["跨组预约", "发送邀请", "\(name) 已邀请", "与 \(name) 的日程"].enumerated().map { i, title in
            workflowView([line("日历中心", 30, 20), line(title, 120, 240)], digest: i + 1, clicks: UInt64(i), bundle: "local.calendar")
        }
    }
    let fake = FixtureDesktop(screens("Alice"))
    let service = try await start(fake, directory: dir, id: "calendar", context: "日历中心")
    for caption in ["跨组预约", "发送邀请", "Alice 已邀请"] { try await click(service, fake, caption) }
    let saved = try await finish(service, id: "calendar", expect: "与 Alice 的日程", reversible: [1, 2, 3], variables: ["person": "Alice"])
    #expect(saved.structuredContent?.objectValue?["localSteps"] == 1)
    for skip in [true, false] {
        let next = FixtureDesktop(screens("Lucy"))
        let worker = try await fresh(next, dir)
        let paused = try await run(worker, "calendar", "日历中心", ["person": "Lucy"])
        let token = try #require(paused.structuredContent?.objectValue?["workflowReport"]?.objectValue?["resume"])
        #expect(await next.posted.count == 1)
        if !skip { try await click(worker, next, "发送邀请") }
        let result = try await run(worker, "calendar", "日历中心", ["person": "Lucy"], resume: token)
        #expect(result.isError == skip)
        #expect(await next.posted.count == (skip ? 1 : 2))
    }
}

@Test func workflowLearnsRowRelationAndRefusesAmbiguity() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    func screens(_ ref: String, _ y: CGFloat) -> [WorkflowView] {
        let base = [line("出库队列", 40, 30)]
        let table = base + [line("R-101", 60, 130), line("查看", 710, 130), line(ref, 60, y), line("查看", 710, y)]
        return [workflowView(table), workflowView(base + [line("明细 \(ref)", 80, 180)], digest: 2, clicks: 1)]
    }
    let fake = FixtureDesktop(screens("R-567", 200))
    let service = try await start(fake, directory: dir, id: "detail", context: "出库队列")
    try await service.demonstrate("move_mouse", on: fake, at: PointDTO(x: 723, y: 211))
    try await service.demonstrate("click", on: fake)
    let saved = try await finish(service, id: "detail", expect: "明细 R-567", reversible: [1])
    #expect(saved.structuredContent?.objectValue?["variables"] == ["item_1"])
    let good = screens("R-883", 462)
    let next = FixtureDesktop(good)
    let done = try await run(fresh(next, dir), "detail", "出库队列", ["item_1": "R-883"])
    #expect(done.isError == false)
    #expect(await next.points == [PointDTO(x: 745, y: 469.5)])
    for invalid in [
        good[0].change { $0.append(line("查看", 850, 462)) },
        good[0].change { $0.append(line("R-883", 90, 512)) },
        good[0].change { $0.removeLast() },
        good[0].change { $0.append(line("明细 R-883", 600, 140)) }
    ] {
        let conflict = FixtureDesktop([invalid, good[1]])
        let result = try await run(fresh(conflict, dir), "detail", "出库队列", ["item_1": "R-883"])
        #expect(result.isError == true)
        #expect(await conflict.posted.isEmpty)
    }
}

@Test func workflowRefusesStaleOrMistakenReceiptAndRebinding() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let first = workflowView([line("Forecast", 20, 50), line("Zone 45", 60, 210)])
    let after = workflowView([line("Totals 45", 160, 235)], digest: 2, clicks: 1)
    let fake = FixtureDesktop([first, after])
    let service = try await start(fake, directory: dir, id: "forecast", context: "Forecast")
    try await click(service, fake, "Zone 45")
    for wrong in ["Forecast", "Totals 46"] {
        let bad = try await finish(service, id: "forecast", expect: wrong, reversible: [1])
        #expect(bad.isError == true)
        #expect(try WorkflowStore(root: dir.path).read().items.isEmpty)
    }
    let saved = try await finish(service, id: "forecast", expect: "Totals 45", reversible: [1], variables: ["zone": "45"])
    #expect(saved.isError == false)
    let new = first.change { $0[1] = line("Zone 32", 200, 400) }
    for values: Value in [.object([:]), ["zone": "3"], ["zone": "32", "extra": "another"]] {
        let next = FixtureDesktop([new, after])
        #expect(try await run(fresh(next, dir), "forecast", "Forecast", values).isError == true)
        #expect(await next.posted.isEmpty)
    }
    let wrong = FixtureDesktop([new, after])
    let worker = try await fresh(wrong, dir)
    let stale = await worker.call(name: "workflow_run", arguments: ["observation_id": "stale", "id": "forecast",
                                                                  "context": "Forecast", "variables": ["zone": "32"]])
    #expect(stale.isError == true)
    #expect(await wrong.posted.isEmpty)
    let result = try await run(worker, "forecast", "Forecast", ["zone": "32"])
    #expect(result.isError == true)
    #expect(await wrong.posted.count == 1)
    #expect(await worker.needsObservation)
}

@Test func workflowRetrainingDiscoversVaryingUnlabelledItem() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    for (i, value) in ["青岛", "上海", "北京"].enumerated() {
        let desktop = FixtureDesktop([workflowView([line("本地站点", 15, 60), line(value, 180, 240)]),
                                      workflowView([line("近七日天气", 12, 70)], digest: 2, clicks: 1)])
        if i < 2 {
            let service = try await start(desktop, directory: dir, id: "cities", context: "本地站点", revision: i == 0 ? nil : 1)
            try await click(service, desktop, value)
            let saved = try await finish(service, id: "cities", expect: "近七日天气", reversible: [1])
            #expect(saved.structuredContent?.objectValue?["variables"] == (i == 0 ? [] : ["item_1"]))
        } else {
            let done = try await run(fresh(desktop, dir), "cities", "本地站点", ["item_1": .string(value)])
            #expect(done.isError == false)
            #expect(await desktop.posted == ["click"])
        }
    }
}

@Test func workflowCrossApplicationCheckpointAndBoundedScroll() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let screens = [
        workflowView([line("数据源", 20, 20)], bundle: "org.source"),
        workflowView([line("分类列表", 150, 260)], id: 102, bundle: "org.viewer", session: 2),
        workflowView([line("折线图", 250, 420)], digest: 2, id: 102, clicks: 8, bundle: "org.viewer", session: 2),
        workflowView([line("季度趋势", 330, 240)], digest: 3, id: 102, clicks: 9, bundle: "org.viewer", session: 2)
    ]
    let fake = FixtureDesktop(screens)
    let service = try await start(fake, directory: dir, id: "trends", context: "数据源")
    try await service.demonstrate("activate_application", ["bundle_identifier": "org.viewer"], on: fake)
    try await service.demonstrate("move_mouse", on: fake, at: PointDTO(x: 175, y: 265))
    try await service.demonstrate("scroll", ["delta_y": -240], on: fake)
    try await click(service, fake, "折线图")
    let saved = try await finish(service, id: "trends", expect: "季度趋势", reversible: [3])
    #expect(saved.structuredContent?.objectValue?["localSteps"] == 2)
    let other = FixtureDesktop([screens[0], screens[1],
        workflowView(screens[2].lines, digest: 2, id: 102, clicks: 1, bundle: "org.viewer", session: 2),
        workflowView(screens[3].lines, digest: 3, id: 102, clicks: 2, bundle: "org.viewer", session: 2)])
    let worker = try await fresh(other, dir)
    let paused = try await run(worker, "trends", "数据源", [:])
    let token = try #require(paused.structuredContent?.objectValue?["workflowReport"]?.objectValue?["resume"])
    try await worker.demonstrate("activate_application", ["bundle_identifier": "org.viewer"], on: other)
    let done = try await run(worker, "trends", "数据源", [:], resume: token)
    #expect(done.isError == false)
    #expect(await other.posted == ["click", "scroll", "click"])
}


@Test func workflowLearnsVerifiedFieldButRequiresCurrentLocation() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    func views(_ text: String, y: CGFloat) -> [WorkflowView] {
        let base = [line("路线规划", 20, 50), line("目的地", 60, y)]
        return [workflowView(base), workflowView(base + [line(text, 185, y), line("附近车站", 60, 510)], digest: 2),
                workflowView([line("\(text) 周边车站", 220, 260)], digest: 3, clicks: 1)]
    }
    let field: Value = ["x": 165, "y": 195, "width": 200, "height": 30]
    let fake = FixtureDesktop(views("深圳", y: 200))
    let service = try await start(fake, directory: dir, id: "stations", context: "路线规划")
    try await service.demonstrate("type_text", ["text": "深圳", "verify_field": true, "region": field], on: fake)
    try await click(service, fake, "附近车站")
    let saved = try await finish(service, id: "stations", expect: "深圳 周边车站", reversible: [2])
    #expect(saved.structuredContent?.objectValue?["localSteps"] == 2)
    for test in 0...3 {
        var screens = views("杭州", y: 360)
        if test == 1 { screens[0] = screens[0].change { $0.append(line("旧输入", 185, 360)) } }
        if test == 2 { screens[1] = screens[1].change { $0[2] = line("杭州", 185, 560) } }
        let next = FixtureDesktop(screens)
        let worker = try await fresh(next, dir)
        let box: Value = test == 0 ? field : ["x": 165, "y": 355, "width": 200, "height": 30]
        let result = await worker.call(name: "workflow_run", arguments: [
            "id": "stations", "observation_id": .string(try #require(await worker.observationID)), "context": "路线规划",
            "variables": ["input_1": "杭州"], "field": box
        ])
        #expect(result.isError == (test != 3))
        let expected: [String] = test == 3 ? ["杭州", "click"] : test == 2 ? ["杭州"] : []
        #expect(await next.posted == expected)
    }
}

@Test func workflowDerivesReferenceAndBasenameWithoutLearningLiteralData() async throws {
    let values = try TaskValues(["artifact": "/private/tmp/report-1.pdf"])
    let evidence = TaskPattern("Loaded report-1.pdf", values: values)
    #expect(evidence.slots == ["artifact"])
    let latest = try TaskValues(["artifact": "/user/elsewhere/second.pdf"])
    #expect(evidence.matches("Loaded second.pdf", latest))
    #expect(!evidence.matches("Loaded report-1.pdf", latest))
    #expect(!evidence.matches("Loaded /user/elsewhere/second.pdf", latest))

    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    func views(_ code: String) -> [WorkflowView] {
        [workflowView([line("区域数据", 80, 50), line("片区 \(code)", 280, 130)]),
         workflowView([line("报表 \(code)", 220, 375)], digest: 2, clicks: 1)]
    }
    let fake = FixtureDesktop(views("23-18"))
    let service = try await start(fake, directory: dir, id: "district", context: "区域数据")
    try await service.demonstrate("move_mouse", on: fake, at: PointDTO(x: 305, y: 140))
    try await service.demonstrate("click", ["wait_for_text": "报表 23-18"], on: fake)
    let result = await service.call(name: "workflow_learn", arguments: [
        "id": "district", "action": "finish", "reversible": [1],
        "observation_id": .string(try #require(await service.observationID))
    ])
    #expect(result.structuredContent?.objectValue?["variables"] == ["ref_1"])
    let other = FixtureDesktop(views("35-12"))
    let worker = try await fresh(other, dir)
    let done = await worker.call(name: "workflow_run", arguments: [
        "id": "district", "observation_id": .string(try #require(await worker.observationID)), "variables": ["ref_1": "35-12"]
    ])
    #expect(done.isError == false)
    #expect(await other.posted == ["click"])
}

@Test func workflowLongTaskUsesOneTimeBoundedContinuation() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let screens = (0...12).map { i in
        workflowView([line("Library", 40, 20), line("Chapter \(i)", 200, 200)], digest: i + 1, clicks: UInt64(i))
    }
    let fake = FixtureDesktop(screens)
    let service = try await start(fake, directory: dir, id: "book", context: "Library")
    for index in 0..<12 { try await click(service, fake, "Chapter \(index)") }
    let saved = try await finish(service, id: "book", expect: "Chapter 12", reversible: Array(1...12))
    #expect(saved.structuredContent?.objectValue?["localSteps"] == 12)
    let partial = FixtureDesktop(screens)
    let prefix = try await run(fresh(partial, dir), "book", "Library", [:], through: 4)
    #expect(prefix.isError == false && prefix.structuredContent?.objectValue?["workflow"]?.stringValue?.contains("prefix") == true)
    #expect(await partial.posted.count == 4)
    let next = FixtureDesktop(screens)
    let worker = try await fresh(next, dir)
    let step = try await run(worker, "book", "Library", [:])
    let token = try #require(step.structuredContent?.objectValue?["workflowReport"]?.objectValue?["resume"])
    #expect(await next.posted.count == 8)
    #expect(try await run(worker, "book", "Library", [:], resume: token).isError == false)
    #expect(await next.posted.count == 12)
    #expect(try await run(worker, "book", "Library", [:], resume: token).isError == true)
    #expect(await next.posted.count == 12)
}

@Test func workflowLearnsFileSelectionAsBoundCheckpointAfterRestart() async throws {
    let dir = try taskDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let original = "/tmp/summary.pdf"
    let replacement = "/private/tmp/project-files/updated-2027.pdf"
    func choose(_ service: MCPService, _ path: String) async throws -> CallTool.Result {
        await service.call(name: "select_file", arguments: [
            "path": .string(path), "observation_id": .string(try #require(await service.observationID))
        ])
    }
    let fake = FixtureDesktop(openPanelSequence(path: original, clipped: false))
    let service = try await start(fake, directory: dir, id: "select-report", context: "Cancel")
    #expect(try await choose(service, original).isError == false)
    let saved = try await finish(service, id: "select-report", expect: "summary.pdf", reversible: [1])
    #expect(saved.isError == false)
    let record = try #require(try WorkflowStore(root: dir.path).read().items["select-report"]?.current)
    #expect(record.rules.first?.mode == .checkpoint && record.slots == ["path_1"])
    #expect(!String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains("summary.pdf"))

    for wrong in [true, false] {
        let next = FixtureDesktop(openPanelSequence(path: replacement, clipped: true, x: 420))
        let worker = try await fresh(next, dir)
        let variables: Value = ["path_1": .string(replacement)]
        let paused = try await run(worker, "select-report", "Cancel", variables)
        let token = try #require(paused.structuredContent?.objectValue?["workflowReport"]?.objectValue?["resume"])
        #expect(await next.posted.isEmpty)
        if wrong {
            #expect(try await choose(worker, original).isError == true)
            #expect(await next.posted.isEmpty)
        } else {
            #expect(try await choose(worker, replacement).isError == false)
            let done = try await run(worker, "select-report", "Cancel", variables, resume: token)
            #expect(done.isError == false)
            #expect(await next.posted == ["slash", "path", "return"])
        }
    }
}
