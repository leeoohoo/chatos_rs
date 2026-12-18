import AppKit
import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import Testing
import WebKit

@Suite("Web Design Scout packaged macOS integration")
@MainActor
struct NativeDesignScoutIntegrationTests {
    @Test func mediaApprovalsAreHostControlled() {
        for name in ["design_scout_generate_artwork", "design_scout_critique_preview"] {
            let policy = NativeLocalConnectorService.toolPolicy(nil, componentKey: NativeDesignScoutIdentity.componentKey, toolName: name)
            #expect(policy.approvalMode == "per_call")
            #expect(policy.riskLevel == "high")
        }
    }

    @Test func packagedDesignWorkflows() async throws {
        guard let installedPath = ProcessInfo.processInfo.environment["CHATOS_SCOUT_ACCEPTANCE_PACKAGE"] else {
            return
        }
        _ = NSApplication.shared
        let installation = URL(fileURLWithPath: installedPath, isDirectory: true)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChatOSScoutTest-" + UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateURL = root.appendingPathComponent("connector-state.json")
        let pluginID = NativeDesignScoutIdentity.pluginID
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "scout-test-owner", username: "scout-test", displayName: nil, role: "user")
        state.deviceID = "scout-test-device"
        // Isolated in-memory provider, no paid operations or network calls.
        state.approvalMode = .fullControl
        state.workspaces = [.init(id: "scout-test-workspace", alias: "Test", absoluteRoot: workspace.path, fingerprint: "test")]
        state.installedPluginIDs = [pluginID]
        state.installedPluginRecords = [pluginID: .init(
            pluginID: pluginID, releaseID: "scout-test-package", version: "0.3.0",
            artifactSHA256: String(repeating: "c", count: 64),
            installationPath: installation.path, installedAt: "2026-12-02T00:00:00Z",
            pluginKey: NativeDesignScoutIdentity.marketplaceKey,
            packageFileSHA256: try NativePluginInstallationIntegrity.snapshot(
                installationURL: installation, maximumFiles: 100, maximumBytes: 8_000_000
            )
        )]
        try JSONEncoder().encode(state).write(to: stateURL)
        let service = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: Ticket(),
            scoutMedia: .init(service: FixtureMedia(), reviewer: FixtureMedia())
        )
        let owner = try #require(state.user?.id)
        let project = "scout-test-project"
        let application = LocalConnectorPluginApplicationContext(projectID: project, projectName: "Marrow Press", projectRoot: workspace.path)
        let run = UUID().uuidString
        let installed = try await service.installedAgentPlugins(ownerUserID: owner)

        func provider(for runID: String) async throws -> NativeAgentPluginToolProvider {
            let runContext = try LocalAgentChatRunContext(
                ownerUserID: owner, projectID: project, roomID: "room-(runID)", agentID: "agent",
                deliveryID: runID, triggerMessageID: "message", rootMessageID: "message",
                runID: runID, hopCount: 0, lane: .executor
            )
            let providers = try await service.makeAgentPluginSkillToolProviders(
                ownerUserID: owner, runContext: runContext, plugins: installed, projectContext: application
            )
            let first = try #require(providers.first)
            _ = try await first.pluginSkillSession.activate(named: "web-design-scout")
            return first
        }

        let tools = try await provider(for: run)
        func call(
            _ tool: String, _ arguments: [String: NativeJSONValue] = [:],
            via provider: NativeAgentPluginToolProvider? = nil
        ) async throws -> [String: NativeJSONValue] {
            let result = try await (provider ?? tools).execute(.init(
                id: UUID().uuidString, name: "design_scout_" + tool,
                arguments: NativeJSONValue.object(arguments).canonicalJSONString
            ))
            guard !result.isError else { throw TestFailure(tool: tool, details: result.content) }
            #expect(!result.content.contains(NativeDesignScoutIdentity.metadataKey))
            #expect(!result.content.contains(project))
            let json = try JSONDecoder().decode(NativeJSONValue.self, from: Data(result.content.utf8))
            return try #require(json.jsonObject)
        }
        func fields(_ receipt: [String: NativeJSONValue]) throws -> [String: NativeJSONValue] {
            try #require(receipt["structuredContent"]?.jsonObject)
        }
        func write(_ path: String, _ text: String) -> NativeJSONValue {
            .object(["op": .string("write"), "path": .string(path), "text": .string(text)])
        }
        func snapshot(_ receipt: [String: NativeJSONValue]) throws -> NSBitmapImageRep {
            let base64 = try #require(receipt["content"]?.jsonArray?.first(where: { $0.jsonObject?["type"]?.jsonString == "image" })?.jsonObject?["data"]?.jsonString)
            let bytes = try #require(Data(base64Encoded: base64))
            return try #require(NSBitmapImageRep(data: bytes))
        }

        let launch = try await service.launchPluginApplication(
            pluginID: pluginID, componentKey: NativeDesignScoutIdentity.applicationKey,
            context: application, expectedOwnerUserID: owner
        )
        #expect(launch.application.bridgeCapabilities == ["host.context.read"] + NativeDesignScoutIdentity.bridgeCapabilities)
        var page = URLRequest(url: launch.url)
        page.setValue(launch.authenticationToken, forHTTPHeaderField: LocalConnectorPluginApplicationLaunch.authenticationHeaderName)
        let appHTML = try await URLSession.shared.data(for: page).0
        #expect(String(decoding: appHTML, as: UTF8.self).contains("设计结果"))
        #expect(try fields(await call("list_designs"))["totalMatched"]?.jsonNumber == 0)
        let installedManifest = try NativePluginManifestLoader.loadManifest(
            from: installation.appendingPathComponent("chatos.plugin.json")
        )
        let runtime = try await NativePluginRuntimeContextResolver.resolve(
            manifest: installedManifest, componentKey: NativeDesignScoutIdentity.applicationKey,
            runtimeRootURL: service.pluginRuntimeRootURL, pluginID: pluginID,
            host: .init(ownerUserID: owner, deviceID: "scout-test-device", workspaceID: "scout-test-workspace",
                        workspaceRoot: workspace, projectID: project, projectName: "Marrow Press")
        )
        let legacyScope = NativePluginManifestLoader.sha256("project:" + project).prefix(24)
        let legacyRoot = runtime.dataURL.appendingPathComponent("results/" + legacyScope, isDirectory: true)
        try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
        let legacyIndex = legacyRoot.appendingPathComponent("index.json")
        let original = "<svg>previous design stays on disk</svg>"
        let legacyFiles = (1...6).map { "old-design-\($0).svg" }
        for file in legacyFiles {
            try Data(original.utf8).write(to: workspace.appendingPathComponent(file))
        }
        let legacy = try JSONEncoder().encode(["pages": legacyFiles])
        try legacy.write(to: legacyIndex)
        #expect(try fields(await call("list_designs"))["totalMatched"]?.jsonNumber == 0)

        func review() async throws {
            let checks = try fields(await call("check_design"))
            #expect(checks["ready"]?.jsonBool == false)
            #expect(checks["unmeasured"]?.jsonNumber == 0)
            let reviewed = try fields(await call("review_design", [
                "pass": .bool(true), "intent": .string("Print workshop"),
                "observation": .string("The warm brown surface frames a cream heading."),
                "decision": .string("Keep the high contrast on both widths."),
                "similarityReason": .string("Shared letterpress colors are intentional for this set.")
            ]))
            #expect(reviewed["ready"]?.jsonBool == true)
        }
        _ = try await call("create_design", ["title": .string("Marrow Press"), "kind": .string("static-site"), "directionMode": .string("specified")])
        let header = """
        <!doctype html><html lang="en"><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <meta charset="UTF-8"><link rel="stylesheet" href="/styles/press.css"></head>
        """
        let home = header + """
        <body><header>Marrow Press</header><main><p>Printmaking workshop, since 1986</p>
        <h1>Made under pressure.</h1><a id="editions" href="/editions/">Browse editions</a></main></body></html>
        """
        _ = try await call("save_site_files", ["changes": .array([write("index.html", home)])])
        let incomplete = try fields(await call("check_design"))
        #expect(incomplete["findings"]?.jsonArray?.count == 2)
        let inner = header + """
        <body><main><h1>Small-run editions</h1><img src="../art/ink.svg" width="160" height="120" alt="Woodcut">
        <button id="details">See edition details</button><output></output>
        <script src="../scripts/edition.js"></script></main></body></html>
        """
        _ = try await call("save_site_files", ["changes": .array([
            write("styles/press.css", "body{margin:0;background:#53331e;color:#fff8df;font:20px Georgia}main,header{padding:24px}a{color:inherit}h1{font-size:clamp(38px,8vw,112px)}"),
            write("art/ink.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 160 120\"><rect width=\"160\" height=\"120\" fill=\"#eb9c39\"/></svg>"),
            write("scripts/edition.js", "document.querySelector('#details').onclick=()=>document.querySelector('output').textContent='Edition of 24';"),
            write("editions/index.html", inner)
        ])])
        let opened = try await call("open_design_preview", ["route": .string("index.html")])
        #expect(try fields(opened)["text"]?.jsonString?.contains("Made under pressure.") == true)
        let pixels = try snapshot(opened)
        let background = try #require(pixels.colorAt(x: pixels.pixelsWide - 10, y: pixels.pixelsHigh - 10)?.usingColorSpace(.deviceRGB))
        #expect(background.redComponent < 0.55)
        #expect(background.blueComponent < 0.35)
        let next = try fields(await call("inspect_design_preview", ["click": .string("#editions")]))
        #expect(next["text"]?.jsonString?.contains("Small-run editions") == true)
        let interacted = try fields(await call("inspect_design_preview", ["click": .string("#details")]))
        #expect(interacted["text"]?.jsonString?.contains("Edition of 24") == true)
        for route in ["index.html", "editions/index.html"] {
            for viewport in ["desktop", "mobile"] where route != "index.html" || viewport != "desktop" {
                let rendered = try fields(await call("open_design_preview", [
                    "route": .string(route), "viewport": .string(viewport)
                ]))
                #expect(rendered["errors"]?.jsonArray?.isEmpty == true)
                if viewport == "mobile" { #expect(rendered["width"]?.jsonNumber == 390) }
            }
        }
        try await review()
        #expect(try fields(await call("deliver_design"))["delivered"]?.jsonBool == true)

        let key = NativeDesignScoutBindings.Key(owner: owner, project: project, run: run)
        let selected = try #require(await NativeDesignScoutBindings.shared.selection(for: key))
        _ = try await DesignScoutHostRequest.post(
            "validate-selection", body: JSONEncoder().encode(["selection": selected]), launch: launch
        )
        let taskRun = UUID().uuidString
        let secondKey = NativeDesignScoutBindings.Key(owner: owner, project: project, run: taskRun)
        await NativeDesignScoutBindings.shared.inherit(from: run, to: secondKey)
        let second = try await provider(for: taskRun)
        let read = try fields(await call("select_design", via: second))
        #expect(read["target"]?.jsonObject?["route"]?.jsonString == "editions/index.html")
        _ = try await call("start_edit", via: second)
        _ = try await call("save_site_files", ["changes": .array([
            write("editions/index.html", inner.replacingOccurrences(of: "Small-run editions", with: "Winter editions"))
        ])], via: second)
        let deliveredPage = try fields(await call("read_site_file", ["path": .string("editions/index.html")]))
        #expect(deliveredPage["text"]?.jsonString?.contains("Small-run editions") == true)

        _ = try await call("create_design", ["title": .string("Marrow Press boards"), "kind": .string("svg"), "directionMode": .string("specified")])
        for title in ["Cover", "Editions"] {
            let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 400"><rect width="600" height="400" fill="#563722"/>
            <text x="40" y="220" font-size="62" fill="#efcf99">\(title)</text></svg>
            """
            _ = try await call("save_svg", ["title": .string(title), "mode": .string("add"), "svg": .string(svg)])
            _ = try snapshot(await call("open_design_preview", ["title": .string(title)]))
        }
        try await review()
        #expect(try fields(await call("deliver_design"))["delivered"]?.jsonBool == true)
        #expect(try Data(contentsOf: legacyIndex) == legacy)
        for file in legacyFiles {
            #expect(try String(contentsOf: workspace.appendingPathComponent(file), encoding: .utf8) == original)
        }
        // Run the exploratory path with actual WebKit frames, including an intentionally clipped focus.
        _ = try await call("create_design", ["title": .string("Landscape study"), "kind": .string("static-site")])
        let simple = "<html><body style='margin:0;overflow:hidden;background:#213044;color:white'>"
        func renderStudy(_ text: String, viewport: String = "desktop") async throws -> [String: NativeJSONValue] {
            _ = try await call("save_site_files", ["changes": .array([write("index.html", simple + text + "</body></html>")])])
            return try fields(await call("open_design_preview", ["viewport": .string(viewport)]))
        }
        let cropped = try await renderStudy("<button style='position:absolute;left:411px' data-scout-focus='bottle'>Open</button>", viewport: "mobile")
        #expect(cropped["visualIssues"]?.jsonArray?.contains(.string("Clipped focal element: bottle")) == true)
        let blank = try await renderStudy("<script>document.body.dataset.shown='1'</script>")
        #expect(blank["renderRecorded"]?.jsonBool == true)
        #expect(try fields(await call("check_design"))["findings"]?.jsonArray?.isEmpty == false)
        let artwork = try fields(await call("generate_artwork", [
            "path": .string("images/sky.jpg"), "prompt": .string("Dawn, mountains and mist"), "shape": .string("landscape")
        ]))
        #expect(artwork["affected"]?.jsonArray == [.string("images/sky.jpg")])
        _ = try snapshot(await call("read_site_file", ["path": .string("images/sky.jpg")]))
        _ = try await renderStudy("<h1>Mountain</h1><img src='images/sky.jpg'>")
        let timed = try fields(await call("inspect_design_preview", ["waitMs": .number(180)]))
        #expect(timed["frameComparison"]?.jsonObject?["changedCells"]?.jsonNumber == 0)
        let critique = try await call("critique_preview", ["brief": .string("Inspect spatial depth.")])
        #expect(critique["content"]?.jsonArray?.first?.jsonObject?["text"]?.jsonString == "Bring the foreground closer.")
        _ = try await call("save_direction", ["name": .string("Wide"), "focus": .string("Open sky")])
        _ = try await renderStudy("<h1 style='background:gold;color:black;padding:10rem'>Water</h1>")
        _ = try await call("save_direction", ["name": .string("Detail"), "focus": .string("Close crop")])
        _ = try await call("choose_direction", ["name": .string("Wide"), "reason": .string("More room for the sky")])
        let restored = try fields(await call("read_site_file", ["path": .string("index.html")]))
        #expect(restored["text"]?.jsonString?.contains("Mountain") == true)
        let winner = try #require(await NativeDesignScoutBindings.shared.selection(for: key))
        let imagePath = "/api/designs/" + winner.id + "/draft/" + winner.revision + "/directions/0"
        var thumbnail = URLRequest(url: try #require(URL(string: imagePath, relativeTo: launch.url)))
        thumbnail.setValue(launch.authenticationToken, forHTTPHeaderField: LocalConnectorPluginApplicationLaunch.authenticationHeaderName)
        let thumbnailData = try await URLSession.shared.data(for: thumbnail).0
        #expect(NSBitmapImageRep(data: thumbnailData)?.pixelsWide == 1365)
        // Open the real settings application in a nonpersistent view. Inspect labels and zoom without
        // granting the page any ChatOS bridge capabilities or touching a live account.
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let workbench = WKWebView(frame: .init(x: 0, y: 0, width: 1120, height: 880), configuration: config)
        workbench.load(page)
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            if (try? await workbench.evaluateJavaScript("document.querySelectorAll('.directions figure').length")) as? Int == 2 { break }
        }
        let active = try await workbench.evaluateJavaScript("document.querySelector('.directions .chosen strong')?.textContent")
        #expect((active as? String)?.contains("Wide") == true)
        let zoom = try await workbench.evaluateJavaScript("document.querySelector('.direction-zoom').click(); document.querySelector('#design-preview').open")
        #expect(zoom as? Bool == true)
        _ = try await workbench.evaluateJavaScript("document.querySelector('#design-preview').close()")
        // A choice made in the workbench must also be visible to a subsequent conversation.
        _ = try await call("create_design", ["title": .string("Arrival"), "kind": .string("static-site"), "motionRequired": .bool(true)])
        _ = try await renderStudy("""
          <button id='enter' style='padding:24px'>At the gate</button>
          <script>document.querySelector('#enter').onclick=()=>document.body.style.background='#835738'</script>
          """)
        let transition = try fields(await call("inspect_design_preview", ["waitMs": .number(120), "click": .string("#enter")]))
        #expect((transition["frameComparison"]?.jsonObject?["changedCells"]?.jsonNumber ?? 0) > 0)
        _ = try await call("save_direction", ["name": .string("Gate"), "focus": .string("At the gate")])
        _ = try await renderStudy("<h1 style='background:#954342;text-align:center;padding:15rem'>River</h1>")
        _ = try await call("save_direction", ["name": .string("River"), "focus": .string("From the water")])
        _ = try await workbench.evaluateJavaScript("document.querySelector('#design-refresh').click()")
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            if (try? await workbench.evaluateJavaScript("document.querySelectorAll('.directions .choose-direction').length")) as? Int == 2 { break }
        }
        let confirm = try await workbench.evaluateJavaScript("""
          document.querySelector('.directions .choose-direction').click()
          document.querySelector('#direction-confirm').open
          """)
        #expect(confirm as? Bool == true)
        _ = try await workbench.evaluateJavaScript("document.querySelector('#direction-confirm [value=choose]').click()")
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            if (try? await workbench.evaluateJavaScript("document.querySelectorAll('.directions .chosen').length")) as? Int == 2 { break }
        }
        let chosen = try fields(await call("select_design", ["title": .string("Arrival")], via: second))
        #expect(chosen["design"]?.jsonObject?["direction"]?.jsonObject?["chosen"]?.jsonString == "Gate")
        let restoredPage = try fields(await call("read_site_file", ["path": .string("index.html")], via: second))
        #expect(restoredPage["text"]?.jsonString?.contains("At the gate") == true)
        workbench.stopLoading()
        await NativeDesignScoutBindings.shared.release(runID: taskRun)
        await NativeDesignScoutBindings.shared.release(runID: run)
        await service.cancelAgentPluginTools(runID: taskRun)
        await service.cancelAgentPluginTools(runID: run)
        await service.pluginApplicationRuntime.stopAll()
    }

    private struct FixtureMedia: SessionBoundMediaGenerationServicing, MediaStudioTextGenerating {
        func boundToCurrentSession() async throws -> any MediaGenerationServicing { self }
        func fetchModels() async throws -> [MediaGenerationModel] {
            ["gpt-image-1", "gpt-6.1-sol"].map {
                .init(id: $0, name: $0, provider: "fixture", modelName: $0, enabled: true, taskEnabled: true,
                      hasAPIKey: true, supportsImages: true)
            }
        }
        func generateImage(_ request: ImageGenerationRequest) async throws -> ImageGenerationResult {
            #expect(request.prompt == "Dawn, mountains and mist")
            #expect(request.size == "1536x1024" && request.count == 1)
            let image = GeneratedMediaAsset(id: "art", mimeType: "image/png",
                base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
            return .init(id: "one", modelConfigID: request.modelConfigID, modelName: "fixture", createdAt: "", images: [image])
        }
        func generateText(_ request: MediaStudioTextGenerationRequest) async throws -> String {
            #expect(request.modelConfigID == "gpt-6.1-sol")
            let url = try #require(request.images.first?.fileURL)
            #expect(try Data(contentsOf: url).starts(with: [255,216]))
            return "Bring the foreground closer."
        }
        func generateVideo(_ request: VideoGenerationRequest,
            progress: @escaping @Sendable (VideoGenerationProgress) async -> Void) async throws -> VideoGenerationResult {
            throw CancellationError()
        }
    }

    private struct Ticket: LocalConnectorPairingTicketProviding {
        func issueLocalConnectorPairingTicket() async throws -> String { "unused" }
    }

    private struct TestFailure: Error {
        let tool: String
        let details: String
    }
}
