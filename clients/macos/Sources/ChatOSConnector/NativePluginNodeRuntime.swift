import Foundation

/// Resolve only host-managed runtimes. Package metadata can constrain the version,
/// but never supplies an executable path, a module to load, or shell source.
enum NativePluginNodeRuntime {
    private static let alternatives = [
        "/usr/local/opt/chatos-node@26/bin/node",
        "/opt/homebrew/opt/node@26/bin/node", "/usr/local/opt/node@26/bin/node",
        "/usr/local/opt/chatos-node@24/bin/node",
        "/opt/homebrew/opt/node@24/bin/node", "/usr/local/opt/node@24/bin/node",
        "/opt/homebrew/opt/node@22/bin/node", "/usr/local/opt/node@22/bin/node"
    ]

    static func launcherPrefix(manifest: [String: Any]) async throws -> String {
        guard let engines = manifest["engines"] as? [String: Any],
              let range = engines["node"] as? String, !range.isEmpty, range != "*" else { return "" }
        let node = try NativePluginInstaller.resolveExecutable(named: "node")
        let npm = try NativePluginInstaller.resolveExecutable(named: "npm").resolvingSymlinksInPath()
        let semver = npm.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("node_modules/semver/index.js")
        // Some OS distributions do not ship npm's private semver dependency.
        // Keep the default runtime and the actual sandbox handshake in that case.
        guard FileManager.default.fileExists(atPath: semver.path), validRangeText(range) else { return "" }
        var seen = Set<String>()
        let candidates = ([node.path] + alternatives).filter {
            FileManager.default.isExecutableFile(atPath: $0) &&
                seen.insert(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path).inserted
        }
        let selected = try await select(candidates: candidates, range: range, semver: semver)
        guard selected != node.path else { return "" }
        let directory = URL(fileURLWithPath: selected).deletingLastPathComponent().path
        return "export PATH=\"\(directory):$PATH\"\n"
    }

    static func validRangeText(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 &&
            value.range(of: #"[^0-9.vxX*+~^<>=| -]"#, options: .regularExpression) == nil
    }

    static func select(candidates: [String], range: String, semver: URL) async throws -> String {
        let check = """
        const semver = require(process.argv[1]);
        const range = process.argv[2];
        const match = !semver.validRange(range) || semver.satisfies(process.versions.node, range);
        console.log(match ? "ok" : process.versions.node);
        """
        var versions: [String] = []
        for candidate in candidates {
            try Task.checkCancellation()
            let data: Data
            do {
                data = try await NativePluginInstaller.runNPMProcess(
                    executableURL: URL(fileURLWithPath: candidate),
                    arguments: ["-e", check, "--", semver.path, range],
                    currentDirectoryURL: URL(fileURLWithPath: "/"),
                    timeout: 5, stderrLimit: 4096, overflowMessage: "Node.js 版本检查输出过长",
                    timeoutMessage: "Node.js 版本检查超时", failureLabel: "Node.js 版本检查"
                )
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
            let version = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if version == "ok" { return candidate }
            if version.range(of: #"^\d{1,4}\.\d{1,4}\.\d{1,4}$"#, options: .regularExpression) != nil {
                versions.append(version)
            }
        }
        guard !versions.isEmpty else {
            throw NativeConnectorError.pluginInstallation("无法验证 Node.js 版本，请检查 Node.js 和 npm 是否可正常运行")
        }
        throw NativeConnectorError.pluginInstallation(
            "MCP 要求 Node.js \(range)，检测到 \(versions.joined(separator: "、"))。请配置兼容的 Node.js 后重试，原插件未更改。"
        )
    }
}
