@testable import ChatOSConnector
import ChatOSCodeReadWorkerClient
import ChatOSCodeReadWorkerCore
import ChatOSCodeReadWorkerProtocol
import ChatOSCore
import Darwin
import Foundation
import XCTest

final class NativeProjectRunAnalyzerTests: XCTestCase {
    func testFindsMavenReactorBuildTargetAndDeclaredLombokVersion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-maven-\(UUID().uuidString)", isDirectory: true)
        let module = root.appendingPathComponent("admin app", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try Data("<project><packaging>pom</packaging><modules><module>admin app</module></modules></project>".utf8)
            .write(to: root.appendingPathComponent("pom.xml"))
        try Data("""
        <project xmlns="http://maven.apache.org/POM/4.0.0">
          <parent><version>1.0-SNAPSHOT</version></parent>
          <artifactId>admin</artifactId>
          <properties><lombok.version>1.18.24</lombok.version><maven.compiler.release>17</maven.compiler.release><java.version>21</java.version></properties>
          <dependencies><dependency><groupId>org.projectlombok</groupId><artifactId>lombok</artifactId><version>${lombok.version}</version></dependency></dependencies>
          <build><plugins><plugin><artifactId>spring-boot-maven-plugin</artifactId>
            <executions><execution><goals><goal>repackage</goal></goals></execution></executions>
          </plugin></plugins></build>
        </project>
        """.utf8).write(to: module.appendingPathComponent("pom.xml"))

        let analysis = try await NativeProjectRunAnalyzer(codeReadWorker: ProjectRunInProcessCodeReadWorker()).analyze(root: root)

        let target = try XCTUnwrap(analysis.targets.first { $0.label.contains("Build & Run") })
        XCTAssertTrue(target.command.hasSuffix(" -pl './admin app' -am -DskipTests clean package && java -jar 'target/admin-1.0-SNAPSHOT.jar'"))
        XCTAssertEqual(target.mavenLombokVersion, "1.18.24")
        XCTAssertEqual(target.minimumJavaMajor, 17)
        XCTAssertTrue(target.rebuildsMavenDependencies)
        XCTAssertEqual(analysis.targets.first(where: { $0.cwd == target.cwd && $0.command == "mvn spring-boot:run" })?.mavenLombokVersion, "1.18.24")
        XCTAssertEqual(analysis.targets.filter { $0.label.contains("Build & Run") }.count, 1)
    }

    func testDetectsNodeAndSwiftTargetsLocally() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-swift-run-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"scripts":{"dev":"vite","test":"vitest"}}"#.utf8)
            .write(to: root.appendingPathComponent("package.json"))
        let swiftPackage = root.appendingPathComponent("Native", isDirectory: true)
        try FileManager.default.createDirectory(at: swiftPackage, withIntermediateDirectories: true)
        try Data("// swift-tools-version: 6.2\n".utf8)
            .write(to: swiftPackage.appendingPathComponent("Package.swift"))
        let executionCache = root.appendingPathComponent(".chatos/executions/run/frontend", isDirectory: true)
        try FileManager.default.createDirectory(at: executionCache, withIntermediateDirectories: true)
        try Data(#"{"scripts":{"start":"fake-cache-target"}}"#.utf8)
            .write(to: executionCache.appendingPathComponent("package.json"))

        let result = try await NativeProjectRunAnalyzer(
            codeReadWorker: ProjectRunInProcessCodeReadWorker()
        ).analyze(root: root)

        XCTAssertTrue(result.targets.contains(where: { $0.command == "npm run dev" }))
        XCTAssertTrue(result.targets.contains(where: { $0.command == "swift run" }))
        XCTAssertEqual(result.targets.first?.command, "npm run dev")
        XCTAssertTrue(result.configurationFiles.contains(where: { $0.path == "package.json" }))
        XCTAssertTrue(result.configurationFiles.contains(where: { $0.path == "Native/Package.swift" }))
        XCTAssertFalse(result.configurationFiles.contains(where: { $0.path.contains(".chatos") }))
    }

    func testLargePackageManifestIsNotLoadedForDetectionOrPreview() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-run-analyzer-large-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(repeating: UInt8(ascii: "x"), count: 2 * 1_024 * 1_024 + 1)
            .write(to: root.appendingPathComponent("package.json"))

        let result = try await NativeProjectRunAnalyzer(
            codeReadWorker: ProjectRunInProcessCodeReadWorker()
        ).analyze(root: root)

        XCTAssertFalse(result.targets.contains(where: { $0.kind == "node" }))
        XCTAssertEqual(
            result.configurationFiles.first(where: { $0.path == "package.json" })?.preview,
            nil
        )
    }

    func testManifestDetectionDoesNotDependOnDirectoryEnumerationBudget() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-run-analyzer-bounded-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for index in 0..<4 {
            try Data().write(to: root.appendingPathComponent("unrelated-\(index).txt"))
        }
        try Data(#"{"scripts":{"dev":"vite"}}"#.utf8)
            .write(to: root.appendingPathComponent("package.json"))

        let result = try await NativeProjectRunAnalyzer(
            maximumChildrenPerDirectory: 1,
            codeReadWorker: ProjectRunInProcessCodeReadWorker()
        )
            .analyze(root: root)

        XCTAssertTrue(result.targets.contains(where: { $0.command == "npm run dev" }))
    }
}

struct ProjectRunInProcessCodeReadWorker: CodeReadWorkerExecuting {
    var javaOptions: [ProjectRunToolchainOption]? = nil

    func execute(
        operation: String,
        arguments: [String: CodeReadWorkerJSONValue],
        projectRoot: URL,
        requestCWD: String?,
        defaultToolRoot: String?,
        ripgrepURL: URL?
    ) async throws -> CodeReadWorkerJSONValue {
        var status = stat()
        guard projectRoot.path.withCString({ Darwin.lstat($0, &status) }) == 0 else {
            throw CodeReadWorkerProcessClientError.invalidResponse
        }
        let result = try ChatOSCodeReadWorkerEngine.execute(.init(
            protocolVersion: ChatOSCodeReadWorkerProtocol.maximumVersion,
            requestID: UUID().uuidString,
            helperInstanceID: UUID().uuidString,
            deadlineUnixMilliseconds: Int64((Date().timeIntervalSince1970 + 10) * 1_000),
            operation: operation,
            arguments: arguments,
            projectRootPath: projectRoot.path,
            projectRootIdentity: .init(
                device: UInt64(status.st_dev),
                inode: UInt64(status.st_ino)
            ),
            requestCWD: requestCWD,
            defaultToolRoot: defaultToolRoot,
            ripgrepPath: ripgrepURL?.path,
            ripgrepIdentity: nil
        ))
        guard let javaOptions, case var .object(root) = result,
              case var .object(toolchainOptions)? = root["toolchain_options"] else { return result }
        let options = javaOptions.map { option -> CodeReadWorkerJSONValue in
            .object([
                "id": .string(option.id), "kind": .string("java"), "label": .string(option.label),
                "path": .string(option.path), "version": option.version.map(CodeReadWorkerJSONValue.string) ?? .null,
                "source": .string(option.source), "is_default": .bool(option.isDefault),
            ])
        }
        toolchainOptions["java"] = .array(options)
        root["toolchain_options"] = .object(toolchainOptions)
        return .object(root)
    }
}
