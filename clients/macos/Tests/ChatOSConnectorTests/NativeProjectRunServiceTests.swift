@testable import ChatOSConnector
import ChatOSCore
import ChatOSCodeReadWorkerClient
import Darwin
import Foundation
import XCTest

final class NativeProjectRunServiceTests: XCTestCase {
    func testRepairsMavenJDKAndTargetTogetherWithoutChangingOtherSettings() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-run-java-repair-\(UUID().uuidString)", isDirectory: true)
        let module = root.appendingPathComponent("admin", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try Data("<project><modules><module>admin</module></modules></project>".utf8).write(to: root.appendingPathComponent("pom.xml"))
        try Data("""
        <project><artifactId>admin</artifactId><version>1</version>
          <properties><maven.compiler.release>17</maven.compiler.release></properties>
          <dependencies><dependency><groupId>org.projectlombok</groupId><artifactId>lombok</artifactId><version>1.18.24</version></dependency></dependencies>
          <build><plugins><plugin><artifactId>spring-boot-maven-plugin</artifactId>
            <executions><execution><goals><goal>repackage</goal></goals></execution></executions>
          </plugin></plugins></build>
        </project>
        """.utf8).write(to: module.appendingPathComponent("pom.xml"))
        for wrapper in [root.appendingPathComponent("mvnw"), module.appendingPathComponent("mvnw")] {
            try Data("#!/bin/sh\nprintf '%s\\n' 'class file has wrong version 65.0, should be 61.0' >&2\nexit 1\n".utf8).write(to: wrapper)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        }
        var jdks: [ProjectRunToolchainOption] = []
        for version in ["21.0.11", "19.0.2", "1.8.0_361", "17.0.6"] {
            let home = root.appendingPathComponent("jdk-\(version)", isDirectory: true)
            let bin = home.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try Data("JAVA_VERSION=\"\(version)\"\n".utf8).write(to: home.appendingPathComponent("release"))
            for name in ["java", "javac"] {
                let tool = bin.appendingPathComponent(name)
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tool)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            }
            let java = bin.appendingPathComponent("java").resolvingSymlinksInPath().path
            jdks.append(.init(id: java, kind: "java", label: "JDK", version: version, path: java, source: "fixture", isDefault: false))
        }
        let context = try await makeRunService(root: root, codeReadWorker: ProjectRunInProcessCodeReadWorker(javaOptions: jdks))
        let catalog = try await context.service.fetchCatalog(projectID: context.projectID)
        let target = try XCTUnwrap(catalog.targets.first {
            $0.cwd.hasSuffix("/admin") && !$0.rebuildsMavenDependencies
        })
        let reactor = try XCTUnwrap(catalog.targets.first { $0.rebuildsMavenDependencies })
        _ = try await context.service.setDefaultTarget(projectID: context.projectID, targetID: target.id)
        let configuration = try await context.service.updateEnvironment(
            projectID: context.projectID, selectedToolchains: ["java": jdks[0].path], customToolchains: [:], environmentVariables: ["PORT": "8081"]
        )
        let repair = try XCTUnwrap(configuration.javaRepair)
        XCTAssertEqual(repair.javaVersion, "17.0.6")
        XCTAssertEqual(repair.targetID, reactor.id)

        let updated = try await context.service.applyJavaRepair(projectID: context.projectID, repair: repair)

        XCTAssertEqual(updated.defaultTargetID, reactor.id)
        let environment = try await context.service.fetchEnvironment(projectID: context.projectID)
        XCTAssertEqual(environment.selectedToolchains["java"], repair.javaPath)
        XCTAssertEqual(environment.environmentVariables, ["PORT": "8081"])
        XCTAssertNil(environment.javaRepair)
        do {
            _ = try await context.service.applyJavaRepair(projectID: context.projectID, repair: repair)
            XCTFail("An outdated repair should not apply again")
        } catch NativeProjectRunError.javaRepairUnavailable {}

        _ = try await context.service.setDefaultTarget(projectID: context.projectID, targetID: target.id)
        try await context.service.start(projectID: context.projectID, targetID: target.id)
        let didExit = try await waitForProjectRunExit(context: context, timeout: .seconds(3))
        XCTAssertTrue(didExit)
        let failedEnvironment = try await context.service.fetchEnvironment(projectID: context.projectID)
        XCTAssertEqual(failedEnvironment.javaRepair?.targetID, reactor.id)
        XCTAssertEqual(failedEnvironment.javaRepair?.javaVersion, "17.0.6")
    }

    func testReportsMavenJavaCompatibilityBeforeAndAfterLaunch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-run-lombok-\(UUID().uuidString)", isDirectory: true)
        let jdk = root.appendingPathComponent("jdk21", isDirectory: true)
        let bin = jdk.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
        <project><dependencies><dependency><groupId>org.projectlombok</groupId>
        <artifactId>lombok</artifactId><version>1.18.24</version></dependency></dependencies></project>
        """.utf8).write(to: root.appendingPathComponent("pom.xml"))
        let java = bin.appendingPathComponent("java")
        let javac = bin.appendingPathComponent("javac")
        let wrapper = root.appendingPathComponent("mvnw")
        let release = jdk.appendingPathComponent("release")
        try Data("JAVA_VERSION=\"21.0.11\"\n".utf8).write(to: release)
        for executable in [java, javac] { try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable) }
        try Data(#"""
        #!/bin/sh
        printf '%s\n' 'java.lang.NoSuchFieldError: com.sun.tools.javac.tree.JCTree$JCImport qualid' >&2
        exit 1
        """#.utf8).write(to: wrapper)
        for executable in [java, javac, wrapper] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }
        let context = try await makeRunService(root: root)
        let environment = try await context.service.updateEnvironment(
            projectID: context.projectID, selectedToolchains: ["java": java.path], customToolchains: [:], environmentVariables: [:]
        )
        XCTAssertFalse(environment.hasBlockingIssues)
        let issue = try XCTUnwrap(environment.validationIssues.first)
        XCTAssertEqual(issue.kind, "warning")
        XCTAssertTrue(issue.message.contains("JDK 21"))
        XCTAssertTrue(issue.hint?.contains("1.18.30") == true)

        try await context.service.start(projectID: context.projectID, targetID: context.targetID)

        let didExit = try await waitForProjectRunExit(context: context, timeout: .seconds(3))
        XCTAssertTrue(didExit)
        let state = try await context.service.fetchState(projectID: context.projectID)
        XCTAssertEqual(state.instances.first?.failureSummary, .javaAnnotationProcessor)
        XCTAssertTrue(state.instances.first?.log?.contains("JCImport") == true)
        XCTAssertEqual(NativeProjectJavaDiagnostics.failureSummary(log: "错误的类文件: example.jar，类文件具有错误的版本 65.0, 应为 52.0"), .javaClassVersion)

        try Data("JAVA_VERSION=\"17.0.6\"\n".utf8).write(to: release)
        let compatibleEnvironment = try await context.service.fetchEnvironment(projectID: context.projectID)
        XCTAssertTrue(compatibleEnvironment.validationIssues.isEmpty)
    }

    func testUsesSelectedPackageManagerAndNodeWhenTheirDirectoriesOverlap() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-run-node-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"scripts":{"dev":"example"}}"#.utf8).write(to: root.appendingPathComponent("package.json"))
        let node = root.appendingPathComponent("Node install/bin/node")
        let npm = root.appendingPathComponent("Npm install/bin/npm")
        for (executable, script) in [
            (node, "echo selected-node"),
            (npm, "node > selected-tools.txt"),
            (node.deletingLastPathComponent().appendingPathComponent("npm"), "exit 1"),
            (npm.deletingLastPathComponent().appendingPathComponent("node"), "exit 1"),
        ] {
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n\(script)\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }
        let context = try await makeRunService(root: root)
        let environment = try await context.service.updateEnvironment(
            projectID: context.projectID, selectedToolchains: ["node": node.path, "npm": npm.path],
            customToolchains: [:], environmentVariables: ["PATH": npm.deletingLastPathComponent().path]
        )
        XCTAssertEqual(environment.toolchainOptions["npm"]?.first?.path, npm.path)

        try await context.service.start(projectID: context.projectID, targetID: context.targetID)

        let didExit = try await waitForProjectRunExit(context: context, timeout: .seconds(3))
        XCTAssertTrue(didExit)
        let output = try String(contentsOf: root.appendingPathComponent("selected-tools.txt"), encoding: .utf8)
        XCTAssertEqual(output, "selected-node\n")
    }

    func testSelectedJDKReachesMavenWrapper() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-run-java-\(UUID().uuidString)", isDirectory: true)
        let javaBin = root.appendingPathComponent("Selected JDK/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: javaBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("<project/>".utf8).write(to: root.appendingPathComponent("pom.xml"))
        let java = javaBin.appendingPathComponent("java")
        let javac = javaBin.appendingPathComponent("javac")
        let wrapper = root.appendingPathComponent("mvnw")
        for executable in [java, javac] {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        }
        try Data(#"""
        #!/bin/sh
        printf '%s\n' "$JAVA_HOME" "$(command -v java)" > selected-java.txt
        """#.utf8).write(to: wrapper)
        for executable in [java, javac, wrapper] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }
        let context = try await makeRunService(root: root)
        _ = try await context.service.updateEnvironment(
            projectID: context.projectID,
            selectedToolchains: ["java": java.path],
            customToolchains: [:],
            environmentVariables: ["JAVA_HOME": "/another-jdk"]
        )

        try await context.service.start(projectID: context.projectID, targetID: context.targetID)

        let didExit = try await waitForProjectRunExit(context: context, timeout: .seconds(3))
        XCTAssertTrue(didExit)
        let output = try String(contentsOf: root.appendingPathComponent("selected-java.txt"), encoding: .utf8)
        let resolvedJava = java.resolvingSymlinksInPath()
        XCTAssertEqual(output, "\(resolvedJava.deletingLastPathComponent().deletingLastPathComponent().path)\n\(resolvedJava.path)\n")
    }

    func testPublishesStartAndTerminationChangesWithoutPolling() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("import time\ntime.sleep(1)\n".utf8)
            .write(to: root.appendingPathComponent("main.py"))

        let stateURL = root.appendingPathComponent("connector-state.json")
        var connectorState = NativeConnectorPersistentState.empty
        connectorState.deviceID = "device"
        connectorState.workspaces = [
            .init(
                id: "workspace",
                alias: "test",
                absoluteRoot: root.path,
                fingerprint: "test"
            ),
        ]
        try NativeConnectorStateStore(stateURL: stateURL).save(connectorState)
        let connector = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                stateURL: stateURL
            ),
            ticketProvider: ProjectRunTicketProvider()
        )
        let service = NativeProjectRunService(
            connector: connector,
            preferencesURL: root.appendingPathComponent("run-preferences.json"),
            maximumRetainedExitedInstances: 2,
            codeReadWorker: ProjectRunInProcessCodeReadWorker()
        )
        let projectID = "project"
        await service.updateProjects([.init(
            id: projectID,
            name: "Project",
            rootPath: "local://connector/device/workspace",
            latestConversationID: nil
        )])
        let catalog = try await service.fetchCatalog(projectID: projectID)
        let target = try XCTUnwrap(catalog.targets.first)

        let startChanges = await service.changes(projectID: projectID)
        try await service.start(projectID: projectID, targetID: target.id)
        let receivedStart = await receivesUpdate(from: startChanges, timeout: .seconds(1))
        XCTAssertTrue(receivedStart)

        let terminationChanges = await service.changes(projectID: projectID)
        let receivedTermination = await receivesUpdate(
            from: terminationChanges,
            timeout: .seconds(3)
        )
        XCTAssertTrue(receivedTermination)

        let state = try await service.fetchState(projectID: projectID)
        XCTAssertEqual(state.instances.count, 1)
        XCTAssertEqual(state.instances.first?.status, "exited")
        XCTAssertFalse(state.isRunning)

        for _ in 0..<2 {
            let startChanges = await service.changes(projectID: projectID)
            try await service.start(projectID: projectID, targetID: target.id)
            let receivedStart = await receivesUpdate(from: startChanges, timeout: .seconds(1))
            XCTAssertTrue(receivedStart)

            let terminationChanges = await service.changes(projectID: projectID)
            let receivedTermination = await receivesUpdate(
                from: terminationChanges,
                timeout: .seconds(3)
            )
            XCTAssertTrue(receivedTermination)
        }
        let boundedState = try await service.fetchState(projectID: projectID)
        XCTAssertEqual(boundedState.instances.count, 2)
    }

    func testParentExitCleansDescendantsWithoutBlockingProjectRunActor() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-run-descendant-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
        import pathlib
        import subprocess
        child = subprocess.Popen(["/bin/sleep", "10"])
        pathlib.Path("child.pid").write_text(str(child.pid))
        print("parent exiting", flush=True)
        """.utf8).write(to: root.appendingPathComponent("main.py"))
        let context = try await makeRunService(root: root)
        let childPIDURL = root.appendingPathComponent("child.pid")

        let startedAt = ContinuousClock.now
        try await context.service.start(
            projectID: context.projectID,
            targetID: context.targetID
        )
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: childPIDURL.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let childPID = try XCTUnwrap(pid_t(
            String(contentsOf: childPIDURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        ))
        let didExit = try await waitForProjectRunExit(context: context, timeout: .seconds(3))
        XCTAssertTrue(didExit)
        XCTAssertLessThan(ContinuousClock.now - startedAt, .seconds(3))
        for _ in 0..<100 where projectRunProcessExists(childPID) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(projectRunProcessExists(childPID))
    }

    func testStopTerminatesOnlyTheOwnedProjectRunProcessGroup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-run-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
        import pathlib
        import subprocess
        import time
        child = subprocess.Popen(["/bin/sleep", "30"])
        pathlib.Path("child.pid").write_text(str(child.pid))
        time.sleep(30)
        """.utf8).write(to: root.appendingPathComponent("main.py"))
        let context = try await makeRunService(root: root)
        let childPIDURL = root.appendingPathComponent("child.pid")
        try await context.service.start(
            projectID: context.projectID,
            targetID: context.targetID
        )
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: childPIDURL.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let childPID = try XCTUnwrap(pid_t(
            String(contentsOf: childPIDURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        ))
        let runningState = try await context.service.fetchState(projectID: context.projectID)
        let instanceID = try XCTUnwrap(runningState.instances.first?.id)

        let stoppedAt = ContinuousClock.now
        try await context.service.stop(instanceID: instanceID)
        let didExit = try await waitForProjectRunExit(context: context, timeout: .seconds(3))
        XCTAssertTrue(didExit)
        XCTAssertLessThan(ContinuousClock.now - stoppedAt, .seconds(3))
        for _ in 0..<100 where projectRunProcessExists(childPID) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(projectRunProcessExists(childPID))
    }

    private func receivesUpdate(
        from stream: AsyncStream<Void>,
        timeout: Duration
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in stream { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func makeRunService(
        root: URL,
        codeReadWorker: any CodeReadWorkerExecuting = ProjectRunInProcessCodeReadWorker()
    ) async throws -> ProjectRunTestContext {
        let stateURL = root.appendingPathComponent("connector-state.json")
        var connectorState = NativeConnectorPersistentState.empty
        connectorState.deviceID = "device"
        connectorState.workspaces = [
            .init(
                id: "workspace",
                alias: "test",
                absoluteRoot: root.path,
                fingerprint: "test"
            ),
        ]
        try NativeConnectorStateStore(stateURL: stateURL).save(connectorState)
        let connector = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                stateURL: stateURL
            ),
            ticketProvider: ProjectRunTicketProvider()
        )
        let service = NativeProjectRunService(
            connector: connector,
            preferencesURL: root.appendingPathComponent("run-preferences.json"),
            codeReadWorker: codeReadWorker
        )
        let projectID = "project"
        await service.updateProjects([.init(
            id: projectID,
            name: "Project",
            rootPath: "local://connector/device/workspace",
            latestConversationID: nil
        )])
        let catalog = try await service.fetchCatalog(projectID: projectID)
        let targetID = try XCTUnwrap(catalog.targets.first?.id)
        return .init(service: service, projectID: projectID, targetID: targetID)
    }

    private func waitForProjectRunExit(
        context: ProjectRunTestContext,
        timeout: Duration
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            let state = try await context.service.fetchState(projectID: context.projectID)
            if state.instances.first?.isRunning == false { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func projectRunProcessExists(_ processID: pid_t) -> Bool {
        Darwin.kill(processID, 0) == 0 || errno == EPERM
    }

}

private struct ProjectRunTestContext {
    var service: NativeProjectRunService
    var projectID: String
    var targetID: String
}

private struct ProjectRunTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String { "unused" }
}
