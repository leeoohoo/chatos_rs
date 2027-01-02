import ChatOSCore
import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectCommandTransportTests {
    @Test func aSuccessfulShellStillReportsTheRemoteExit() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let transport = ProjectCommandTransport(git: nil) { _, _, _ in
            .init(code: 19, stdout: Data(), stderr: Data())
        }
        let terminal = NativeMCPTerminalStore()
        let result = try await terminal.execute(
            command: "ssh chatos-target check; true", cwd: fixture.root, projectRoot: fixture.root,
            background: false, timeoutMilliseconds: 5_000, restrictToWorkspace: true, transport: transport)
        #expect(try result.bool("success"))
        let operations = try #require(result.jsonObject?["connection_results"])
        let rows = try operations.array("recent")
        #expect(rows.count == 1)
        #expect(try rows.first?.number("exit_code") == 19)
        #expect(try rows.first?.string("operation") == "ssh")
    }

    @Test func taskDirectoryCannotEscapeOrSelectAnotherWorkspace() throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        try FileManager.default.createDirectory(at: root.appendingPathComponent("worktree"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("other"),
                                                   withDestinationURL: root.deletingLastPathComponent())
        #expect(TaskHandoff.validDirectory("worktree", root: root))
        for path in ["..", "worktree/..", "other", "missing", root.path] {
            #expect(!TaskHandoff.validDirectory(path, root: root))
        }
    }

    @Test func sshScriptUsesBoundTargetAndBinaryStdin() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let transport = ProjectCommandTransport(git: nil) { command, input, _ in
            guard command == "run 'step one'" else { return .rejected }
            return .init(code: 17, stdout: try input.readToEnd() ?? Data(), stderr: Data("stderr".utf8))
        }
        let result = try await NativeMCPTerminalStore().execute(
            command: #"""
            test "$CHATOS_SSH_ALIAS" = chatos-target || exit 91
            ssh other true 2>/dev/null && exit 92
            ssh -oStrictHostKeyChecking=no chatos-target true 2>/dev/null && exit 93
            printf 'abc\0def' | ssh -oBatchMode=yes -o StrictHostKeyChecking=yes -oConnectTimeout=15 "$CHATOS_SSH_ALIAS" "run 'step one'"
            """#, cwd: fixture.root, projectRoot: fixture.root, background: false,
            timeoutMilliseconds: 10_000, restrictToWorkspace: true, transport: transport)
        let error = try result.string("stderr")
        #expect(try result.number("exit_code") == 17, "\(error)")
        #expect(error == "stderr")
        #expect(try result.string("stdout") == "abc\0def")
    }

    @Test func gitConfigAndBranchMustMatchTheProject() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let url = "https://git.example.invalid/team/wms.git"
        let pin = NativePluginManifestLoader.sha256(url)
        for unsupported in ["file:///tmp/a", "ext::sh", "https://user:pass@host/a", "https://a/b?token=x", "https://a/b\n"] {
            #expect(!ProjectGitTransport.validOrigin(unsupported))
        }
        _ = try NativeGitProcess.run(arguments: ["init", "-q"], directory: root)
        _ = try NativeGitProcess.run(arguments: ["remote", "add", "origin", url], directory: root)
        let original = try await ProjectGitTransport.captureOrigin(root: root)
        #expect(original == pin)
        func context(_ kinds: Set<String>) -> NativeLocalAgentTaskExecutionContext {
            .init(conversationID: "conversation", projectID: "p", applicationContext: .device, resolvedPath: nil,
                executionRootURL: root, workspaceScopeID: "workspace",
                toolAuthorization: .init(requiresExecution: true, enabledBuiltinKinds: kinds, pluginSelectionIDs: []),
                toolScope: .init(defaults: [], allowlist: [], terminalScope: .init(owner: "u", room: "r", agent: "a", project: "p"),
                                 gitOriginPin: pin), directFileScope: .workspace)
        }
        let read = context(["TerminalController", "CodeMaintainerRead"])
        let query: [String: LocalAgentJSONValue] = ["use_project_git": .bool(true)]
        let resolved = try await ProjectTransportScope.resolve(query, context: read)
        #expect(resolved?.git?.origin == url)
        #expect(resolved?.git?.pushBranch == nil)
        await #expect(throws: (any Error).self) {
            try await ProjectTransportScope.resolve(["use_bound_ssh": .bool(true)], context: read)
        }
        await #expect(throws: (any Error).self) {
            try await ProjectTransportScope.resolve(["use_project_git": .bool(true), "git_push_branch": .string("main")],
                                                    context: read)
        }
        let scope = try await ProjectGitTransport.resolve(root: root, pin: pin, branch: "release/v1")
        #expect(scope.origin == url)
        await #expect(throws: (any Error).self) {
            try await ProjectGitTransport.resolve(root: root, pin: "other", branch: nil)
        }
        _ = try NativeGitProcess.run(arguments: ["remote", "set-url", "--push", "origin", "https://other.invalid/project.git"], directory: root)
        await #expect(throws: (any Error).self) {
            try await ProjectGitTransport.resolve(root: root, pin: pin, branch: "main")
        }
        let input = FileHandle.nullDevice
        let refused = try scope.run(["push", String(repeating: "a", count: 40), "refs/heads/main"],
                                    input: input, controller: .init())
        #expect(refused.code != 0)
        _ = try NativeGitProcess.run(arguments: ["remote", "set-url", "origin", "https://other.invalid/redirect.git"], directory: root)
        await #expect(throws: (any Error).self) {
            try await ProjectGitTransport.resolve(root: root, pin: original, branch: nil)
        }
    }

    @Test func gitRemoteThroughIsolatedShell() async throws {
        let fixture = try TerminalFixture()
        let desktop = try TerminalFixture()
        defer { fixture.dispose(); desktop.dispose() }
        let root = fixture.root
        let home = desktop.root
        _ = try NativeGitProcess.run(arguments: ["init", "--bare", "-q", "demo.git"], directory: home)
        let server = Process()
        server.currentDirectoryURL = home
        let pipe = Pipe()
        server.standardOutput = pipe
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", Self.server]
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try #require(Int(port))
        let url = "http://127.0.0.1:\(port)/demo.git"
        try #"""
        [credential]
            helper =
            helper = "!f() { echo username=fixture; echo password=fixture123; }; f"
        """#.write(to: home.appendingPathComponent(".gitconfig"), atomically: true, encoding: .utf8)
        let git = ProjectGitTransport(origin: url, pushBranch: "test/one",
            environment: ["HOME": home.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"])
        let result = try await NativeMCPTerminalStore().execute(
            command: #"""
            set -eu
            git init -q
            git remote add origin "$CHATOS_PROJECT_ORIGIN"
            git config credential.helper '!touch leaked'
            git -c user.email=test@example.invalid -c user.name=test commit --allow-empty -qm test
            git ls-remote --exit-code origin refs/heads/missing && exit 99 || test $? = 2
            git push origin HEAD:refs/heads/test/one
            git -C . ls-remote --exit-code origin refs/heads/test/one
            test ! -e leaked
            """#, cwd: root, projectRoot: root, background: false, timeoutMilliseconds: 25_000,
            restrictToWorkspace: true, transport: .init(git: git, ssh: nil))
        let errors = try result.string("stderr")
        #expect(try result.bool("success"), "\(errors)")
        let head = try NativeGitProcess.run(arguments: ["rev-parse", "HEAD"], directory: root)
        #expect(try result.string("stdout") == String(head.stdoutString.dropLast()) + "\trefs/heads/test/one\n")
        #expect(!errors.contains("fixture123"))
        let history = try #require(result.jsonObject?["connection_results"])
        #expect(try history.array("recent").map { try $0.number("exit_code") } == [2, 0, 0])
    }

    // Exercise real Git authentication and ref updates without touching user
    // credentials, the network outside loopback or any production repository.
    private static let server = #"""
    import base64, http.server, os, subprocess
    class Server(http.server.BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def do_GET(self):
            if self.headers.get('Authorization') != 'Basic '+base64.b64encode(b'fixture:fixture123').decode():
                self.send_response(401)
                self.send_header('WWW-Authenticate','Basic realm="fixture"')
                self.end_headers()
                return
            path, _, query = self.path.partition('?')
            env=dict(os.environ, GIT_PROJECT_ROOT=os.getcwd(), GIT_HTTP_EXPORT_ALL='1', PATH_INFO=path,
                     QUERY_STRING=query, REQUEST_METHOD=self.command, REMOTE_USER='fixture',
                     CONTENT_TYPE=self.headers.get('Content-Type',''), CONTENT_LENGTH=self.headers.get('Content-Length','0'))
            data=self.rfile.read(int(env['CONTENT_LENGTH']))
            output=subprocess.check_output(['/usr/bin/git','http-backend'],input=data,env=env)
            self.send_response_only(200)
            self.flush_headers()
            self.wfile.write(output)
        do_POST=do_GET
    server=http.server.HTTPServer(('127.0.0.1',0),Server)
    print(server.server_port)
    server.serve_forever()
    """#
}
