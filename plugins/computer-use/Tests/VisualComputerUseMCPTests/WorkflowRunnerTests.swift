import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

@Test func workflowLearnsReleaseThenRebindsThirtyBuilds() async throws {
    var allowed: [WorkflowStep]?
    var first: WorkflowTemplate?
    for n in 1...31 {
        var args = sampleBuild("1.0.\(n)", channel: n.isMultiple(of: 2) ? "beta" : "stable")
        args["sha256"] = .string(String(format: "%064x", n))
        let build = try WorkflowBuild(args)
        let screens = releaseScreens(build, swapped: n.isMultiple(of: 2))
        let desktop = FixtureDesktop(screens)
        var runner = WorkflowRunner(io: desktop, initial: screens[0].desktop, bundle: screens[0].bundle)
        let selection = try await runner.select(build, allowed: allowed)
        #expect(selection == screens[6])
        #expect(await desktop.posted == ["click", "click", "slash", "path", "return", "click"])
        let preview = try await runner.upload(build)
        #expect(preview == screens[7])
        #expect(await desktop.posted.count == 7)
        let receipt = try await runner.commit(build)
        #expect(receipt == screens[8])
        #expect(await desktop.posted.count == 8)
        var session = WorkflowSession()
        session.draft = .init(id: "update", kind: .release, replacing: nil)
        try session.finishTyped("update", kind: .release, scope: build.scope, view: receipt, steps: runner.steps)
        let learned = try #require(session.draft?.template)
        if let first { #expect(first == learned) } else { first = learned }
        allowed = learned.steps
        let text = String(decoding: try JSONEncoder().encode(learned), as: UTF8.self)
        for value in [build.path ?? "", build.version, build.sha256, build.channel, build.account, build.publisher] {
            #expect(!text.contains(value))
        }
    }
}

@Test func workflowDoesNotOverlearnAPartialRun() async throws {
    let build = try WorkflowBuild(sampleBuild())
    let views = releaseScreens(build)
    var runner = WorkflowRunner(io: FixtureDesktop(views), initial: views[0].desktop, bundle: views[0].bundle)
    _ = try await runner.select(build, allowed: nil)
    let onlySelect = WorkflowTemplate(id: "select", kind: .release, bundle: views[0].bundle,
                                      scope: build.scope, steps: runner.steps)
    try onlySelect.validate()
    #expect(onlySelect.permits(.select))
    #expect(!onlySelect.permits(.preview))
    #expect(!onlySelect.permits(.publish))
    _ = try await runner.upload(build)
    let preview = WorkflowTemplate(id: "preview", kind: .release, bundle: views[0].bundle,
                                   scope: build.scope, steps: runner.steps)
    try preview.validate()
    #expect(preview.permits(.preview))
    #expect(!preview.permits(.publish))
    let invalid = WorkflowTemplate(id: "bad", kind: .release, bundle: views[0].bundle,
                                   scope: build.scope, steps: runner.steps + [.init(.commit)])
    #expect(throws: WorkflowError.self) { try invalid.validate() }
}

@Test func workflowStopsOnBadFramesWithoutExtraInput() async throws {
    let build = try WorkflowBuild(sampleBuild())
    let screens = releaseScreens(build)
    var cases = [(Int, WorkflowView)]()
    cases.append((0, screens[0].change { $0[0] = line("evil.test/admin.jgoool.com/plugins/catalog", 110, 45) }))
    cases.append((1, screens[1].change { $0.append(line("点击或拖入 npm pack 生成的 .tgz 文件", 550, 399)) }))
    cases.append((1, screens[1].change { $0.append(line("other.tgz", 560, 412)) }))
    cases.append((2, workflowView(screens[2].lines, id: 102, frame: screens[2].window, clicks: 3)))
    cases.append((3, screens[3].change { $0.removeAll() }))
    cases.append((4, screens[4].change { $0[1] = line("/wrong/" + build.file, 11, 9) }))
    cases.append((4, screens[4].change { $0.append(line(build.file, 111, 111)) }))
    cases.append((5, screens[5].change { $0[2] = line(build.file, 185, 200, false) }))
    cases.append((6, screens[6].change { $0.removeLast() }))
    cases.append((7, screens[7].change { $0.append(line("new.permission", 732, 463)) }))
    cases.append((7, screens[7].change { $0.removeAll { $0.text == build.sha256 }
        $0.append(line(String(build.sha256.dropLast()) + "f", 325, 510)) }))
    cases.append((7, screens[7].change { $0.removeAll { $0.text == build.publisher } }))
    cases.append((7, screens[7].change { $0.append(line("确认发布", 1000, 928)) }))
    cases.append((8, screens[8].change { $0.removeAll { $0.text == "有效" } }))
    cases.append((8, screens[8].change { $0.removeAll { $0.text == build.sha256 }
        $0.append(line(build.sha256, 480, 400)) }))
    cases.append((8, screens[7])) // Lost receipt.
    for (index, problem) in cases {
        var sequence = screens
        sequence[index] = problem
        let desktop = FixtureDesktop(sequence)
        var runner = WorkflowRunner(io: desktop, initial: screens[0].desktop, bundle: screens[0].bundle)
        do {
            _ = try await runner.select(build, allowed: nil)
            _ = try await runner.upload(build)
            _ = try await runner.commit(build)
            Issue.record("Unexpected completion \(index)")
        } catch {}
        #expect(await desktop.posted.count == index)
    }
}

@Test func workflowRechecksPixelsAndStopsAtForeignSession() async throws {
    let build = try WorkflowBuild(sampleBuild())
    let views = releaseScreens(build)
    for n in [2, 3, 6, 7] {
        let desktop = FixtureDesktop(views, changeOn: n)
        var runner = WorkflowRunner(io: desktop, initial: views[0].desktop, bundle: views[0].bundle)
        await #expect(throws: WorkflowError.self) { try await runner.select(build, allowed: nil) }
        #expect(await desktop.posted.count == (n <= 3 ? 0 : 1))
    }
    let desktop = FixtureDesktop([views[0], workflowView(views[1].lines, clicks: 1, session: 2)])
    var run = WorkflowRunner(io: desktop, initial: views[0].desktop, bundle: views[0].bundle)
    await #expect(throws: WorkflowError.self) { try await run.select(build, allowed: nil) }
    #expect(await desktop.posted.count == 1)
}

@Test func workflowDifferentNotesShareOneVerifiedSequence() async throws {
    var saved: WorkflowTemplate?
    for title in ["Note one", "Note two"] {
        let values = try WorkflowNote(["vault": "Personal", "folder": "Folder", "note": .string(title), "section": "Overview"])
        let sidebar = [line("Personal", 50, 962), line("Folder", 50, 105)]
        let open = sidebar + [line(title, 71, 142)]
        let page = open + [line(title, 525, 230), line("Overview", 525, 321)]
        let screens = [sidebar, open, page].enumerated().map { i, lines in
            workflowView(lines, digest: i, clicks: UInt64(i), bundle: "md.obsidian")
        }
        let desktop = FixtureDesktop(screens)
        var runner = WorkflowRunner(io: desktop, initial: screens[0].desktop, bundle: "md.obsidian")
        let end = try await runner.openNote(values, allowed: saved?.steps)
        #expect(end == screens[2])
        #expect(await desktop.posted == ["click", "click"])
        let template = WorkflowTemplate(id: "read-note", kind: .obsidian, bundle: end.bundle, scope: values.scope, steps: runner.steps)
        try template.validate()
        if let saved { #expect(saved == template) } else { saved = template }
        let text = String(decoding: try JSONEncoder().encode(template), as: UTF8.self)
        for secret in [title, "Personal", "Overview", "Folder"] { #expect(!text.contains(secret)) }
        let duplicate = screens[1].change { $0.append(line(title, 77, 188)) }
        #expect(throws: WorkflowError.self) { try duplicate.noteTarget(values, folder: false) }
        let wrong = screens[1].change { $0.append(line("Another folder", 50, 125)) }
        #expect(throws: WorkflowError.self) { try wrong.noteTarget(values, folder: false) }
    }
}

@Test func workflowUsesVerifiedPreviewScrollAndExactReleaseDetail() async throws {
    let build = try WorkflowBuild(sampleBuild())
    let screens = releaseScreens(build)
    let top = screens[7].change { $0.removeAll { $0.rect.minY > 650 } }
    let bottom = workflowView(screens[7].lines.filter { $0.rect.minY > 405 || $0.rect.minY < 180 },
                              digest: 202, clicks: 5, keys: 2)
    var table = screens[8].lines.filter { $0.text != build.sha256 }
    table.append(contentsOf: [line("aaaa…aaaa", 480, 330), line("查看", 1010, 330), line("撤销", 1110, 330)])
    let compact = workflowView(table, digest: 203, clicks: 6, keys: 2)
    let detail = workflowView(table + [line("\(build.version) · Release 详情", 330, 430),
        line("\"version\": \"\(build.version)\",", 420, 513),
        line("\"release_channel\": \"\(build.channel)\",", 400, 557),
        line("\"artifact_sha256\": \"\(build.sha256)\",", 340, 625)], digest: 204, clicks: 7, keys: 2)
    #expect(throws: WorkflowError.self) { try compact.releaseRow(build) }
    #expect(throws: WorkflowError.self) { try bottom.previewPackage(build) }
    let desktop = FixtureDesktop([screens[6], top, bottom, compact, detail])
    var runner = WorkflowRunner(io: desktop, initial: screens[6].desktop, bundle: screens[6].bundle)
    _ = try await runner.start()
    let preview = try await runner.upload(build)
    #expect(preview == bottom)
    let end = try await runner.commit(build)
    #expect(end == detail)
    #expect(await desktop.posted == ["click", "scroll", "click", "click"])
    let danger = compact.change { $0.append(line("查看", 1088, 331)) }
    #expect(throws: WorkflowError.self) { try danger.releaseDetailsButton(build) }
}

@Test func workflowMouseMovementStopsBeforeNextEvent() async throws {
    let build = try WorkflowBuild(sampleBuild())
    var screens = releaseScreens(build)
    screens[1].movement = 1
    let desktop = FixtureDesktop(screens)
    var runner = WorkflowRunner(io: desktop, initial: screens[0].desktop, bundle: screens[0].bundle)
    await #expect(throws: WorkflowError.self) { try await runner.select(build, allowed: nil) }
    #expect(await desktop.posted.count == 1)
}

@Test func workflowPrecheckDoesNotAcceptRevokedUnknownOrCrossChannelRows() throws {
    let build = try WorkflowBuild(sampleBuild())
    let view = releaseScreens(build)[8]
    let beta = try WorkflowBuild(sampleBuild(channel: "beta"))
    #expect(throws: WorkflowError.self) { try view.releaseRow(beta) }
    try view.requireVersionList()
    let revoked = view.change { $0.append(line("已撤销", 923, 381)) }
    #expect(throws: WorkflowError.self) { try revoked.safe() }
    let missing = view.change { $0.removeAll { $0.text == build.version } }
    #expect(throws: WorkflowError.self) { try missing.requireVersionList() }
    let badSite = view.change { $0[0] = line("admin.jgoool.com/plugins/releases?plugin_id=wrong", 140, 46) }
    #expect(throws: WorkflowError.self) { try badSite.releaseRow(build) }
}

@Test func workflowCatalogMatchesSameNameAcrossColumnsAndWrappedValues() throws {
    var args = sampleBuild()
    args["publisher"] = "open-computer-use"
    args["plugin"] = "open-computer-use"
    args["path"] = "/tmp/open-computer-use-0.9.3.tgz"
    args["marketplace"] = "chatos-marketplace"
    args["account"] = "System Admin (super_admin)"
    let build = try WorkflowBuild(args)
    let catalog = workflowView([
        line("admin.jgoool.com/plugins/catalog", 172, 45),
        line("System Admin", 1000, 124), line("(super_admin)", 1000, 143),
        line("插件目录", 256, 148), line(build.plugin, 230, 410),
        line("chatos-", 402, 398), line("marketplace", 402, 418),
        line(build.publisher, 635, 404), line("上传并发布 Plugin", 992, 207)
    ])
    #expect(try catalog.catalog(build).text == "上传并发布 Plugin")
    for invalid in [
        catalog.change { $0[2] = line("(wrong_account)", 1000, 143) },
        catalog.change { $0[2] = line("(super_admin)", 1100, 143) },
        catalog.change { $0[6] = line("marketplace", 402, 470) },
        catalog.change { $0[6].confidence = 0.5 },
        catalog.change { $0[7] = line(build.publisher, 333, 404) },
        catalog.change { $0[7] = line(build.publisher, 635, 514) },
        catalog.change { $0.append(line(build.plugin, 502, 532)) }
    ] {
        #expect(throws: WorkflowError.self) { try invalid.catalog(build) }
    }
    let preview = releaseScreens(build)[7].change { lines in
        lines.removeAll { $0.text == build.plugin && $0.rect.minY == 385 }
        lines += [line("open-computer-", 325, 375), line("use", 325, 395)]
    }
    _ = try preview.preview(build)
    let tampered = preview.change { $0.append(line("unexpected permission", 674, 466)) }
    #expect(throws: WorkflowError.self) { try tampered.preview(build) }
}

@Test func workflowReleaseFormRequiresIndependentAccountAndExactSelectors() throws {
    let name = "System Admin (super_admin)"
    #expect(WorkflowLine.accountBesideIcon("A System Admin （super_admin）", "& " + name, name))
    for alternate in ["Other Admin (super_admin)", "Admin (super_admin)", "System Admin (viewer)"] {
        #expect(!WorkflowLine.accountBesideIcon("A " + name, "& " + name, alternate))
        #expect(!WorkflowLine.accountBesideIcon("A " + name, "& " + alternate, name))
        #expect(!WorkflowLine.accountBesideIcon("A " + alternate, "& " + name, name))
    }
    #expect(!WorkflowLine.accountBesideIcon("New " + name, "& " + name, name))
    #expect(!WorkflowLine.accountBesideIcon("A " + name, "A " + name, name))
    #expect(WorkflowLine.formCaption("* npm Package （.tgz）") == "npm Package (.tgz)")
    #expect(WorkflowLine.formCaption("* 所属市场") == "所属市场")
    #expect(WorkflowLine.formCaption("*evil.tgz") == "*evil.tgz")
    let build = try WorkflowBuild(sampleBuild())
    let base = releaseScreens(build)[1]
    for sep in [" • ", "・", " · "] {
        let duplicated = base.change { rows in
            rows[4] = line(build.marketplace + sep + build.marketplace, 255, 266)
        }
        _ = try duplicated.form(build, selected: false)
    }
    let wrong = base.change { $0[4] = line("project-market • wrong", 255, 266) }
    #expect(throws: WorkflowError.self) { try wrong.form(build, selected: false) }
    let wrongAccount = base.change { $0[1] = line("other " + build.account, 1060, 124) }
    #expect(throws: WorkflowError.self) { try wrongAccount.form(build, selected: false) }
    let wrongHost = base.change { $0[0] = line("other.test/admin.jgoool.com/plugins/catalog", 170, 45) }
    #expect(throws: WorkflowError.self) { try wrongHost.form(build, selected: false) }
    let wrongFile = releaseScreens(build)[6].change { $0[$0.count - 1] = line("other.tgz", 292, 460) }
    #expect(throws: WorkflowError.self) { try wrongFile.form(build, selected: true) }
}

@Test func workflowAcceptsOnlyCentredWiderOpenPanel() {
    let browser = RectDTO(x: 113, y: 88, width: 1713, height: 988)
    func valid(_ x: Double, _ y: Double, _ width: Double) -> Bool {
        WorkflowRunner.pickerFrame(RectDTO(x: x, y: y, width: width, height: 852), over: browser)
    }
    #expect(valid(30, 171, 1880))
    #expect(!valid(65, 171, 1880))
    #expect(!valid(30, 60, 1880))
    #expect(!valid(30, 280, 1880))
    #expect(!valid(-60, 171, 2060))
}

@Test func unexpectedInputOrUnstableSheetDoesNotTypePath() async throws {
    let build = try WorkflowBuild(sampleBuild())
    let frames = releaseScreens(build)
    let sheet = frames[3]
    for problem in [
        workflowView(sheet.lines, id: 103, frame: sheet.window, clicks: 3, keys: 1),
        workflowView(sheet.lines, id: 103, frame: sheet.window, clicks: 2, keys: 2),
        workflowView(sheet.lines, id: 103, frame: sheet.window, clicks: 2, keys: 1, session: 2),
        workflowView(sheet.lines, id: 103, frame: .init(x: 300, y: 150, width: 480, height: 190), clicks: 2, keys: 1)
    ] {
        let desktop = FixtureDesktop([frames[2], problem])
        var runner = WorkflowRunner(io: desktop, initial: frames[2].desktop, bundle: frames[2].bundle)
        let panel = try await runner.start()
        await #expect(throws: WorkflowError.self) {
            try await runner.selectFile(FilePickerEvidence(build.path!), in: panel)
        }
        #expect(await desktop.posted == ["slash"])
    }
}
