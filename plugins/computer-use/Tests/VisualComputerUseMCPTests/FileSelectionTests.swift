import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

private let report = "/private/tmp/project-files/summary-2026.pdf"

func openPanelSequence(path: String, clipped: Bool, x: CGFloat = 180) -> [WorkflowView] {
    let dialog = RectDTO(x: 100, y: 120, width: 1000, height: 640)
    let sheet = RectDTO(x: 370, y: 172, width: 460, height: 345)
    let name = String(path.split(separator: "/").last ?? "")
    let row = clipped ? path.dropFirst().components(separatedBy: "/").joined(separator: " › ") : name
    let controls = [line("Open", 870, 580), line("Cancel", 740, 580)]
    let go = [line("Go to:", 15, 42)]
    return [
        workflowView(controls, id: 201, frame: dialog, bundle: "org.example.reader"),
        workflowView(go, digest: 2, id: 202, frame: sheet, keys: 1, bundle: "org.example.reader"),
        workflowView(go + [line(clipped ? String(path.dropFirst(4)) : path, 12, 10), line(row, 30, 72, true)],
                     digest: 3, id: 202, frame: sheet, keys: 1, bundle: "org.example.reader"),
        workflowView(controls + [line(name, x, 164, true)], digest: 4, id: 201, frame: dialog,
                     keys: 2, bundle: "org.example.reader")
    ]
}

private func serviceForPicker(_ desktop: FixtureDesktop) async throws -> MCPService {
    let service = MCPService(workflowIO: desktop, workflowDataRoot: nil)
    await service.record(try await desktop.workflowResult(desktop.teachingView()))
    return service
}

@Test func selectFileStopsBeforeOpenInAnyAppAndConsumesObservation() async throws {
    let tool = try #require(MCPService.tools.first { $0.name == "select_file" })
    #expect(tool.inputSchema.objectValue?["required"]?.arrayValue == ["path", "observation_id"])
    #expect(tool._meta?["chatos/skillGate"]?.objectValue?["allOf"]?.arrayValue?.contains("visual-pointer-keyboard") == true)
    for (path, clipped) in [(report, true), ("/tmp/报告 03.csv", false)] {
        let desktop = FixtureDesktop(openPanelSequence(path: path, clipped: clipped))
        let service = try await serviceForPicker(desktop)
        let token = try #require(await service.observationID)
        let args: WorkflowArgs = ["path": .string(path), "observation_id": .string(token)]
        let result = await service.call(name: "select_file", arguments: args)
        #expect(result.isError == false)
        let summary = try #require(result.structuredContent?.objectValue?["workflowReport"]?.objectValue)
        #expect(summary["actions"] == 3 && summary["verified"]?.arrayValue == ["path", "candidate", "selection"])
        #expect(summary["pathEvidence"] == (clipped ? "file_path_breadcrumb" : "file_path_visible"))
        #expect(result._meta?["chatos/timing"]?.objectValue?["processingMS"]?.intValue != nil)
        #expect(await service.observationID != token)
        #expect(await service.call(name: "select_file", arguments: args).isError == true)
        #expect(await desktop.posted == ["slash", "path", "return"])
    }
}

@Test func selectFileRejectsInvalidEntryOrAmbiguityWithoutReplay() async throws {
    let screens = openPanelSequence(path: report, clipped: true)
    var changed = screens[2]
    changed.movement = 7
    let tests: [(Int, WorkflowView)] = [
        (0, screens[0].change { $0.removeLast() }),
        (0, screens[0].change { $0.append(line("summary-2026.pdf", 150, 200, true)) }),
        (1, screens[1].change { $0[0] = line("Search", 15, 42) }),
        (2, changed),
        (2, screens[2].change { $0[2].selected = false }),
        (2, screens[2].change { $0[2] = line("wrong › tmp › project-files › summary-2026.pdf", 30, 72, true) }),
        (2, screens[2].change { $0.append(line("Different.pdf", 30, 110)) }),
        (3, screens[3].change { $0[2].selected = false }),
        (3, screens[3].change { $0.append(line("Different.pdf", 160, 230, true)) }),
        (3, workflowView(screens[3].lines, digest: 4, id: 207, frame: screens[3].window,
                         keys: 2, bundle: "org.example.reader"))
    ]
    for (index, replacement) in tests {
        var sequence = screens
        sequence[index] = replacement
        let desktop = FixtureDesktop(sequence)
        let service = try await serviceForPicker(desktop)
        let args: WorkflowArgs = ["path": .string(report), "observation_id": .string(try #require(await service.observationID))]
        let result = await service.call(name: "select_file", arguments: args)
        #expect(result.isError == true)
        #expect(await service.needsObservation)
        #expect(await service.call(name: "select_file", arguments: args).isError == true)
        #expect(await desktop.posted.count == index)
        #expect(!String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("summary-2026"))
    }
    // Candidate changed after OCR. Return cannot be authorized by an older frame.
    let desktop = FixtureDesktop(screens, changeOn: 8)
    let service = try await serviceForPicker(desktop)
    let id = try #require(await service.observationID)
    for args: WorkflowArgs in [["path": .string(report)], ["observation_id": .string(id), "path": "/tmp/../foo.doc"],
                               ["observation_id": .string(id), "path": .string(report), "open": true]] {
        #expect(await service.call(name: "select_file", arguments: args).isError == true)
        #expect(await desktop.posted.isEmpty)
    }
    let args: WorkflowArgs = ["path": .string(report), "observation_id": .string(id)]
    #expect(await service.call(name: "select_file", arguments: args).isError == true)
    #expect(await desktop.posted == ["slash", "path"])
}

@Test func selectFileOpenButtonIsNeverLearnedAsReversibleNavigation() throws {
    let panel = openPanelSequence(path: report, clipped: true)[3]
    let opened = workflowView([line("File loaded", 240, 260)], digest: 5, id: 201,
                              frame: panel.window, clicks: 1, keys: 2, bundle: panel.bundle)
    var trace = try TaskTrace(context: "Cancel", entry: panel)
    let cursor = try panel.hit(panel.picker())
    trace.samples = [try TaskSample(.click, args: [:], view: panel, cursor: cursor)]
    trace.last = opened.desktop
    let template = try trace.compile(id: "choose-file", final: opened, terminal: "File loaded",
                                     variables: nil, reversible: [1])
    #expect(template.rules.first?.mode == .checkpoint)
}
