import AppKit
import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import Testing

@Suite("Web Design Scout packaged macOS integration")
@MainActor
struct NativeDesignScoutIntegrationTests {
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
        state.workspaces = [.init(id: "scout-test-workspace", alias: "Test", absoluteRoot: workspace.path, fingerprint: "test")]
        state.installedPluginIDs = [pluginID]
        state.installedPluginRecords = [pluginID: .init(
            pluginID: pluginID, releaseID: "scout-test-package", version: "0.2.0",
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
            ticketProvider: Ticket()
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
            let base64 = try #require(receipt["content"]?.jsonArray?.first?.jsonObject?["data"]?.jsonString)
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

        _ = try await call("create_design", ["title": .string("Marrow Press"), "kind": .string("static-site")])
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

        _ = try await call("create_design", ["title": .string("Marrow Press boards"), "kind": .string("svg")])
        for title in ["Cover", "Editions"] {
            let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 400"><rect width="600" height="400" fill="#563722"/>
            <text x="40" y="220" font-size="62" fill="#efcf99">(title)</text></svg>
            """
            _ = try await call("save_svg", ["title": .string(title), "mode": .string("add"), "svg": .string(svg)])
            _ = try snapshot(await call("open_design_preview", ["title": .string(title)]))
        }
        #expect(try fields(await call("deliver_design"))["delivered"]?.jsonBool == true)
        #expect(try Data(contentsOf: legacyIndex) == legacy)
        for file in legacyFiles {
            #expect(try String(contentsOf: workspace.appendingPathComponent(file), encoding: .utf8) == original)
        }
        await NativeDesignScoutBindings.shared.release(runID: taskRun)
        await NativeDesignScoutBindings.shared.release(runID: run)
        await service.cancelAgentPluginTools(runID: taskRun)
        await service.cancelAgentPluginTools(runID: run)
        await service.pluginApplicationRuntime.stopAll()
    }

    private struct Ticket: LocalConnectorPairingTicketProviding {
        func issueLocalConnectorPairingTicket() async throws -> String { "unused" }
    }

    private struct TestFailure: Error {
        let tool: String
        let details: String
    }
}
