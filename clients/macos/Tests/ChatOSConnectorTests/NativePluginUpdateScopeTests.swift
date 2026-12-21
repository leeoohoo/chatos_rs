import ChatOSCore
import Foundation
import Testing
@testable import ChatOSConnector

struct NativePluginUpdateScopeTests {
    typealias Executor = NativeLocalAgentPluginInstallerToolExecutor

    private let installed: [LocalAgentJSONValue] = [
        .object(["plugin_id": .string("id1"), "display_name": .string("REA"), "package_name": .string("rea-agents")]),
        .object(["plugin_id": .string("id2"), "display_name": .string("Craft Anything")]),
        .object(["plugin_id": .string("id3"), "display_name": .string("Browser CDP"), "component_keys": .array([.string("cdp")])])
    ]

    @Test func narrowedUpdateSurvivesShortFollowUps() {
        let initial = "确认更新 Browser CDP 和 REA"
        let latest = "你只要更新 REA 和 Craft 即可"
        for text in [initial, latest, "更新啊", "更新REA", "更新全部插件"] {
            #expect(Executor.hasExplicitInstallIntent(text))
        }
        #expect(NativePluginUpdateScope.allows("id3", request: initial, installed: installed))
        for followUp in ["更新啊", "继续", "确认更新", "重试"] {
            let request = Executor.authorizedInstallerRequest(current: followUp, previous: [initial, latest, "更新啊", ""])
            #expect(request == latest)
            #expect(NativePluginUpdateScope.allows("id1", request: request, installed: installed))
            #expect(NativePluginUpdateScope.allows("id2", request: request, installed: installed))
            #expect(!NativePluginUpdateScope.allows("id3", request: request, installed: installed))
        }
        #expect(!NativePluginUpdateScope.allows("id3", request: initial + "，" + latest, installed: installed))
        for mixed in ["更新 REA，再看看 Craft", "只更新 REA，再看看 Craft", "Update REA and check Craft"] {
            #expect(NativePluginUpdateScope.allows("id1", request: mixed, installed: installed))
            #expect(!NativePluginUpdateScope.allows("id2", request: mixed, installed: installed))
        }
    }

    @Test func noImplicitPermissionAfterInterruption() {
        for text in ["取消更新 REA", "确认更新 REA 了吗？", "更新 REA 吗", "查询 REA 更新", "不升级 REA",
                     "只更新 Craft，REA 不动", "Update REA except Craft", "更新日志", "换个话题"] {
            #expect(!Executor.hasExplicitInstallIntent(text))
            let request = Executor.authorizedInstallerRequest(current: "更新啊", previous: ["更新 REA", text])
            #expect(!NativePluginUpdateScope.allows("id1", request: request, installed: installed))
        }
        #expect(Executor.authorizedInstallerRequest(current: "更新啊", previous: ["安装 REA"]) == "更新啊")
    }

    @Test func matchingRequiresInstalledUnambiguousName() {
        let ambiguous = installed + [.object(["plugin_id": .string("id4"), "display_name": .string("Craft Tools")])]
        #expect(!NativePluginUpdateScope.allows("id2", request: "更新 Craft", installed: ambiguous))
        #expect(NativePluginUpdateScope.allows("id2", request: "更新 Craft Anything", installed: ambiguous))
        #expect(!NativePluginUpdateScope.allows("id4", request: "更新 Craft Anything", installed: ambiguous))
        #expect(!NativePluginUpdateScope.allows("id1", request: "更新 real-tools", installed: installed))
        #expect(NativePluginUpdateScope.allows("id1", request: "更新REA", installed: installed))
        #expect(NativePluginUpdateScope.allows("id1", request: "Update rea-agents.", installed: installed))
        #expect(NativePluginUpdateScope.allows("id3", request: "升级 cdp", installed: installed))
        #expect(NativePluginUpdateScope.allows("id3", request: "你帮我把所有插件都更新一下", installed: installed))
        #expect(!NativePluginUpdateScope.allows("missing", request: "更新全部插件", installed: installed))
    }

    @Test func runtimePrefersDefaultAndFallsBackOnlyWhenNeeded() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        func fixture(_ name: String, response: String) throws -> String {
            let file = dir.appendingPathComponent(name)
            try Data("#!/bin/sh\necho '\(response)'\n".utf8).write(to: file)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file.path
        }
        let preferred = try fixture("default", response: "ok")
        let incompatible = try fixture("old", response: "24.14.1")
        let fallback = try fixture("alternative", response: "ok")
        func select(_ paths: [String]) async throws -> String {
            try await NativePluginNodeRuntime.select(candidates: paths, range: ">=26", semver: dir)
        }
        let first = try await select([preferred, fallback])
        let second = try await select([incompatible, fallback])
        #expect(first == preferred)
        #expect(second == fallback)
        do {
            _ = try await select([incompatible])
            Issue.record("Incompatible runtime accepted")
        } catch NativeConnectorError.pluginInstallation(let message) {
            #expect(message.contains("24.14.1"))
            #expect(message.contains(">=26"))
        }
    }

    @Test func installerOnlyReportsSafeRuntimeFacts() {
        let stderr = "/private/path secret requires Node.js 22.x (>=22.23.4); this process runs Node.js 24.14.1 secret"
        let report = NativePluginRuntimeError.processExited(1, stderr).installerDiagnostic
        #expect(report.contains("22.23.4"))
        #expect(report.contains("24.14.1"))
        #expect(!report.contains("secret"))
        #expect(!report.contains("/private"))
        let unknown = NativePluginRuntimeError.processExited(2, "untrusted content").installerDiagnostic
        #expect(unknown.contains("2"))
        #expect(!unknown.contains("untrusted"))
        #expect(NativePluginNodeRuntime.validRangeText("^22.23.4 || ^24.22.1 || >=26.12.1"))
        #expect(!NativePluginNodeRuntime.validRangeText(">=24\n$PATH"))
        #expect(!NativePluginNodeRuntime.validRangeText(String(repeating: "0", count: 257)))
    }
}
