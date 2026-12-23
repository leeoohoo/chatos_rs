import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

let workflowWindow = RectDTO(x: 0, y: 0, width: 1280, height: 1000)

func workflowView(_ lines: [WorkflowLine], digest: Int = 1, id: UInt32 = 101,
                  frame: RectDTO = workflowWindow, clicks: UInt64 = 0, keys: UInt64 = 0,
                  bundle: String = "com.google.Chrome", session: UInt64 = 1) -> WorkflowView {
    let app = ActiveApplicationDTO(name: "Fixture", bundleIdentifier: bundle, processIdentifier: 901,
                                   windowID: id, windowFrame: frame, windowSharingDisabled: false, windowTitle: nil)
    let display = DisplayDTO(id: 1, isMain: true, frame: workflowWindow, nativePixelWidth: 1280,
                             nativePixelHeight: 1000, nativePixelsPerPointX: 1, nativePixelsPerPointY: 1)
    let desktop = ObservedDesktop(app: app, displays: [display],
                                  revision: DesktopRevision(session: session, input: keys, pointer: clicks))
    return WorkflowView(desktop: desktop, bundle: bundle, window: frame, digest: digest, lines: lines)
}

func line(_ text: String, _ x: CGFloat, _ y: CGFloat, _ selected: Bool = false) -> WorkflowLine {
    WorkflowLine(text: text, rect: CGRect(x: x, y: y, width: 70, height: 15), selected: selected)
}

func sampleBuild(_ version: String = "0.9.3", channel: String = "stable") -> WorkflowArgs {
    ["plugin": "fixture", "version": .string(version), "sha256": .string(String(repeating: "a", count: 64)),
     "path": .string("/private/tmp/fixture-\(version).tgz"), "marketplace": "project-market", "platform": "macos-arm64",
     "channel": .string(channel), "publisher": "fixture-owner", "account": "test-account",
     "permissions": ["computer.control · required", "process.spawn · required"]]
}

func releaseScreens(_ build: WorkflowBuild, swapped: Bool = false) -> [WorkflowView] {
    let site = [line("admin.jgoool.com/plugins/catalog", 170, 45), line(build.account, 1060, 124)]
    let catalog = site + [line("插件目录", 260, 144), line(build.plugin, 255, 416), line(build.marketplace, 395, 403),
                          line(build.publisher, 530, 415), line("上传并发布 Plugin", 990, 205)]
    let form = site + [line("上传标准 npm .tgz 包", 254, 170), line("所属市场", 253, 226),
                       line(build.marketplace, 255, 266), line("npm Package (.tgz)", 270, swapped ? 530 : 301),
                       line("点击或拖入 npm pack 生成的 .tgz 文件", 600, swapped ? 600 : 376),
                       line("Plugin Manifest（可选）", 276, swapped ? 310 : 530), line("校验并预览", 993, 845)]
    let outer = RectDTO(x: 140, y: 110, width: 1000, height: 600)
    let inner = RectDTO(x: 400, y: 150, width: 480, height: 190)
    let picker = [line("Open", 870, 545), line("Cancel", 770, 545)]
    let sheet = [line("Go to:", 10, 42)]
    let preview = site + [
        line(build.marketplace, 250, 222), line("发布预览", 240, 321),
        line("插件内部名称", 215, 385), line(build.plugin, 325, 385),
        line("版本", 704, 385), line(build.version, 830, 385),
        line("npm 包名", 215, 424), line(build.plugin, 325, 424),
        line("权限声明", 215, 463), line(build.permissions[0], 325, 463), line(build.permissions[1], 620, 463),
        line("Artifact SHA-256", 215, 510), line(build.sha256, 325, 510),
        line("将复用当前市场中已审核的发布者", 270, 640), line("发布者 ID", 215, 686),
        line(build.publisher, 230, 719), line("发布通道", 745, 686), line(build.channel, 756, 719),
        line("这是已有 Plugin 的新 Release。可见性、精选状态和已审核许可将沿用目录当前设置，不会被发布表单重置。", 251, 803),
        line("确认发布", 910, 925)
    ]
    let release = [line("admin.jgoool.com/plugins/releases?plugin_id=ed2242de-44de-4ba3-862e-d8a16bad5ea8", 139, 45),
                   line(build.account, 1060, 124), line("插件发布", 260, 144), line("Fixture (\(build.plugin))", 262, 222),
                   line("Artifact SHA-256", 480, 270), line(build.version, 200, 330), line(build.channel, 305, 330),
                   line("有效", 938, 330), line(build.sha256, 480, 330)]
    return [
        workflowView(catalog), workflowView(form, digest: 2, clicks: 1),
        workflowView(picker, digest: 3, id: 102, frame: outer, clicks: 2),
        workflowView(sheet, digest: 4, id: 103, frame: inner, clicks: 2, keys: 1),
        workflowView(sheet + [line(build.path ?? "", 13, 9), line(build.file, 20, 72, true)],
                     digest: 5, id: 103, frame: inner, clicks: 2, keys: 1),
        workflowView(picker + [line(build.file, 185, 200, true)], digest: 6, id: 102, frame: outer, clicks: 2, keys: 2),
        workflowView(form + [line(build.file, 292, swapped ? 680 : 460)], digest: 7, clicks: 3, keys: 2),
        workflowView(preview, digest: 8, clicks: 4, keys: 2), workflowView(release, digest: 9, clicks: 5, keys: 2)
    ]
}

extension WorkflowView {
    func change(_ transform: (inout [WorkflowLine]) -> Void) -> WorkflowView {
        var lines = lines
        transform(&lines)
        return .init(desktop: desktop, bundle: bundle, window: window, digest: digest + 100, lines: lines)
    }
}

/// A deterministic desktop that cannot call CoreGraphics or post any input.
actor FixtureDesktop: WorkflowDesktop {
    let screens: [WorkflowView]
    var index = 0
    var scans = 0
    var posted: [String] = []
    var points: [PointDTO] = []
    let changeOn: Int?
    init(_ screens: [WorkflowView], changeOn: Int? = nil) { self.screens = screens; self.changeOn = changeOn }
    func delay(_ ms: Int) {}
    func sample(recognize: Bool) throws -> WorkflowView {
        scans += 1
        if scans == changeOn { return screens[index].change { $0.append(line("Error", 200, 300)) } }
        return screens[index]
    }
    @discardableResult func send(_ action: WorkflowInput, on view: WorkflowView) throws -> WorkflowView? {
        guard view.sameFrame(screens[index]) else { throw WorkflowError.interrupted }
        if let p = action.point { points.append(p) }
        switch action {
        case .field(let field): posted.append(field.value)
        case .click: posted.append("click")
        case .scroll, .scrollBy: posted.append("scroll")
        case .slash: posted.append("slash")
        case .path: posted.append("path")
        case .acceptCandidate: posted.append("return")
        }
        if index + 1 < screens.count { index += 1 }
        guard case .path(let path) = action else { return nil }
        var candidate = screens[index]
        let field = candidate.lines.filter { $0.rect.maxY < 39 }
        let rows = candidate.lines.filter { $0.rect.midY >= 64 }
        guard path.requireSelection, field.count == 1, rows.count == 1, rows[0].rect.midY < 95,
              let proof = path.file.receipt(field: field[0].text, row: rows[0].text, highlighted: rows[0].selected)
        else { throw WorkflowError.evidence }
        candidate.pathReceipt = VisualResponse(state: proof, samples: 2, elapsedMS: 200)
        return candidate
    }
}

extension FixtureDesktop: WorkflowGateway {
    func teachingView() -> WorkflowView { screens[index] }
    func workflowTarget() -> ObservedDesktop { screens[index].desktop }

    func workflowResult(_ view: WorkflowView) throws -> ComputerController.CapturedObservation {
        try observation(view, response: nil)
    }

    func observation(_ view: WorkflowView, response: VisualResponse.State?) throws -> ComputerController.CapturedObservation {
        guard view == screens[index] else { throw WorkflowError.interrupted }
        let display = try #require(view.desktop.displays.first)
        let app = ActiveApplicationDTO(name: "Fixture", bundleIdentifier: view.bundle,
                                       processIdentifier: view.desktop.pid, windowID: view.desktop.window,
                                       windowFrame: view.window, windowSharingDisabled: false, windowTitle: nil)
        let metadata = ObservationDTO(
            observationID: UUID().uuidString, coordinateSystem: "global", activeApplication: app,
            globalDesktopBounds: display.frame, selectedDisplay: display, displays: [display],
            captureRegionGlobal: view.window, virtualCursorGlobal: PointDTO(x: 0, y: 0),
            cursorScreenshotPixel: nil, virtualCursorIsInCaptureRegion: false, cursorVisualization: "offscreen",
            screenshotPixelWidth: 1280, screenshotPixelHeight: 1000, globalPointsPerScreenshotPixelX: 1,
            globalPointsPerScreenshotPixelY: 1, imageFormat: "png", encodedByteCount: 1,
            cursorMarkerIncluded: false, capturedAt: "", frameCounts: .init(),
            visualResponse: response.map { VisualResponse(state: $0, samples: 3, elapsedMS: 300) })
        return .init(metadata: metadata, desktop: view.desktop, imageData: Data([1]), mimeType: "image/png")
    }
}
