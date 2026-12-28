@testable import ChatOSCodeReadWorkerCore
import ChatOSCodeReadWorkerProtocol
import CryptoKit
import Darwin
import Foundation
import XCTest

extension CodeReadWorkerEngineTests {
    func testFindsToolsAcrossPathHomebrewAndVersionManagers() throws {
        let fixture = try CodeReadWorkerFixture()
        defer { fixture.dispose() }
        let cellar = fixture.root.appendingPathComponent("Cellar", isDirectory: true)
        let pathBin = fixture.root.appendingPathComponent("custom-bin", isDirectory: true)
        let python = cellar.appendingPathComponent("python@3.12/3.12.7/libexec/bin/python3")
        let virtualEnv = fixture.root.appendingPathComponent(".venv", isDirectory: true)
        let executables = [
            python, pathBin.appendingPathComponent("mvn"),
            fixture.root.appendingPathComponent(".nvm/versions/node/v22.4.1/bin/node"),
            fixture.root.appendingPathComponent(".nvm/versions/node/v20.19.0/bin/node"),
            fixture.root.appendingPathComponent(".sdkman/candidates/gradle/9.2.1/bin/gradle"),
        ]
        for executable in executables {
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Discovery must work without running the candidate binary.
            try Data().write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }
        try FileManager.default.createSymbolicLink(at: pathBin.appendingPathComponent("python3"), withDestinationURL: python)
        try FileManager.default.createDirectory(at: virtualEnv.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Data().write(to: virtualEnv.appendingPathComponent("pyvenv.cfg"))
        try FileManager.default.createSymbolicLink(at: virtualEnv.appendingPathComponent("bin/python3"), withDestinationURL: python)

        let options = try ProjectRunToolchainDiscovery(
            home: fixture.root, projectRoot: fixture.root, searchPath: [pathBin.path], brewCellars: [cellar.path], checkDeadline: {}
        ).discover()

        let pythonOptions = try options.array("python").map { try $0.object }
        XCTAssertEqual(pythonOptions.first?["version"], .string("3.12.7"))
        XCTAssertEqual(pythonOptions.filter { $0["source"] == .string("Homebrew") }.count, 1)
        XCTAssertTrue(pythonOptions.contains { $0["source"] == .string(".venv") })
        let nodeOptions = try options.array("node").map { try $0.object }
        XCTAssertEqual(nodeOptions.filter { $0["source"] == .string("nvm") }.map { $0["version"] }, [.string("v22.4.1"), .string("v20.19.0")])
        let maven = try options.array("mvn").first?.object
        XCTAssertEqual(maven?["path"], .string(pathBin.appendingPathComponent("mvn").path))
        let gradle = try options.array("gradle").first?.object
        XCTAssertEqual(gradle?["version"], .string("9.2.1"))
    }

    func testFindsRegisteredAndHomebrewJDKsWithoutDuplicateSymlinks() throws {
        let fixture = try CodeReadWorkerFixture()
        defer { fixture.dispose() }
        let registered = fixture.root.appendingPathComponent("JavaVirtualMachines", isDirectory: true)
        let brew = fixture.root.appendingPathComponent("opt", isDirectory: true)
        try FileManager.default.createDirectory(at: registered, withIntermediateDirectories: true)
        let jdk25 = brew.appendingPathComponent("openjdk@25/libexec/openjdk.jdk", isDirectory: true)
        for (bundle, version) in [(jdk25, "25.0.1"), (registered.appendingPathComponent("jdk8.jdk"), "1.8.0_361")] {
            let home = bundle.appendingPathComponent("Contents/Home", isDirectory: true)
            let bin = home.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try Data("JAVA_VERSION=\"\(version)\"\n".utf8).write(to: home.appendingPathComponent("release"))
            for name in ["java", "javac"] {
                let executable = bin.appendingPathComponent(name)
                try Data().write(to: executable)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            }
        }
        try FileManager.default.createSymbolicLink(
            at: brew.appendingPathComponent("openjdk"),
            withDestinationURL: brew.appendingPathComponent("openjdk@25", isDirectory: true)
        )
        let analyzer = ProjectRunWorkerAnalyzer(
            root: fixture.root,
            deadlineUnixMilliseconds: Int64((Date().timeIntervalSince1970 + 10) * 1_000)
        )

        let options = try analyzer.discoverJavaToolchains(
            registeredRoots: [registered.path], brewRoots: [brew.path], versionManagerRoots: []
        ).map { try $0.object }

        XCTAssertEqual(options.map { $0["version"] }, [.null, .string("25.0.1"), .string("1.8.0_361")])
        XCTAssertEqual(options.first?["path"], .string("/usr/bin/java"))
        let brewOnly = try analyzer.discoverJavaToolchains(
            registeredRoots: [], brewRoots: [brew.path], versionManagerRoots: []
        ).map { try $0.object }
        XCTAssertEqual(brewOnly.map { $0["version"] }, [.string("25.0.1")])
    }

    func testRangeReadsRespectCRLFAndRawReadsPreserveTheOriginal() throws {
        let fixture = try CodeReadWorkerFixture()
        defer { fixture.dispose() }
        let text = "first\r\nsecond\r\nthird\nlast"
        try Data(text.utf8).write(to: fixture.root.appendingPathComponent("report.md"))
        let range = try fixture.execute("read_file_range", [
            "path": .string("report.md"), "start_line": .number(2), "end_line": .number(2)
        ]).object
        let raw = try fixture.execute("read_file_raw", ["path": .string("report.md")]).object
        XCTAssertEqual(try range.string("content"), "second")
        XCTAssertEqual(try raw.string("content"), text)
        XCTAssertEqual(range["sha256"], raw["sha256"])
    }

    func testVersionedTaskReadRequiresTheSameFileAndStillEnforcesProjectScope() throws {
        let fixture = try CodeReadWorkerFixture()
        defer { fixture.dispose() }
        let file = fixture.root.appendingPathComponent("script.txt")
        try Data("first".utf8).write(to: file)
        var arguments: [String: CodeReadWorkerJSONValue] = [
            "read_operation": .string("read_file_raw"),
            "read_arguments": .object(["path": .string("script.txt")]),
        ]
        let old = try fixture.execute("task_read_file_versioned_v1", arguments).object
        arguments["known_version"] = .string(try old.string("file_version"))
        let hit = try fixture.execute("task_read_file_versioned_v1", arguments).object
        XCTAssertEqual(hit["unchanged"], .bool(true))
        XCTAssertNil(hit["output"])

        // Overwrite with the same size and restore mtime. The changed file must
        // still miss the cache because the descriptor's ctime is different.
        let mtime = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        )
        try Data("later".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let edited = try fixture.execute("task_read_file_versioned_v1", arguments).object
        XCTAssertNil(edited["unchanged"])
        XCTAssertEqual(try edited["output"]?.object.string("content"), "later")

        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("hidden".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        XCTAssertThrowsError(try fixture.execute("task_read_file_versioned_v1", arguments))
    }

    func testReadsListsAndSearchesWithinAuthorizedRoot() throws {
        let fixture = try CodeReadWorkerFixture()
        defer { fixture.dispose() }
        let sources = fixture.root.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try Data("struct Station {\n    let dockingCode = \"NOVA\"\n}\n".utf8)
            .write(to: sources.appendingPathComponent("Station.swift"))

        let listed = try fixture.execute("list_dir", ["path": .string(".")]).object
        XCTAssertTrue(try listed.array("entries").contains {
            try $0.object.string("name") == "Sources"
        })
        let read = try fixture.execute(
            "read_file_raw",
            ["path": .string("Sources/Station.swift")]
        ).object
        XCTAssertTrue(try read.string("content").contains("dockingCode"))
        XCTAssertEqual(try read.string("sha256").count, 64)

        let searched = try fixture.execute(
            "search_text",
            ["pattern": .string("dockingCode")]
        ).object
        XCTAssertEqual(try searched.number("count"), 1)
        XCTAssertEqual(
            try searched.array("results").first?.object.string("path"),
            "Sources/Station.swift"
        )

        let presented = try fixture.execute(
            "open_file_in_pet",
            [
                "path": .string("Sources/Station.swift"),
                "line": .number(2),
                "mode": .string("edit"),
            ]
        ).object
        XCTAssertEqual(try presented.string("relative_path"), "Sources/Station.swift")
        XCTAssertEqual(try presented.number("line"), 2)
        XCTAssertEqual(try presented.string("mode"), "edit")
    }

    func testVerifiesFileIdentityAndRejectsDigestMismatchAndSymlink() throws {
        let fixture = try CodeReadWorkerFixture()
        defer { fixture.dispose() }
        let data = Data(repeating: 0x7a, count: 96 * 1_024)
        let file = fixture.root.appendingPathComponent("preview.png")
        try data.write(to: file)
        let arguments: [String: CodeReadWorkerJSONValue] = [
            "name": .string(file.lastPathComponent),
            "byte_size": .number(Double(data.count)),
            "sha256": .string(sha256(data)),
        ]
        let result = try fixture.execute("verify_file_identity_v1", arguments).object
        XCTAssertEqual(try result.number("byte_count"), Double(data.count))
        XCTAssertFalse(try result.string("device").isEmpty)
        XCTAssertFalse(try result.string("inode").isEmpty)

        XCTAssertThrowsError(try fixture.execute(
            "verify_file_identity_v1",
            arguments.merging(["sha256": .string(String(repeating: "0", count: 64))]) {
                _, new in new
            }
        ))
        let link = fixture.root.appendingPathComponent("linked.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try fixture.execute(
            "verify_file_identity_v1",
            arguments.merging(["name": .string(link.lastPathComponent)]) { _, new in new }
        ))
    }

    func testRejectsSymbolicLinkEscapeAndChangedRootIdentity() throws {
        let fixture = try CodeReadWorkerFixture()
        defer { fixture.dispose() }
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("outside-\(UUID().uuidString)")
        try Data("secret".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("escape"),
            withDestinationURL: outside
        )
        XCTAssertThrowsError(try fixture.execute(
            "read_file_raw",
            ["path": .string("escape")]
        )) { error in
            XCTAssertEqual(error.localizedDescription, "路径超出当前项目范围")
        }

        var request = try fixture.request("list_dir", [:])
        request = .init(
            protocolVersion: request.protocolVersion,
            requestID: request.requestID,
            helperInstanceID: request.helperInstanceID,
            deadlineUnixMilliseconds: request.deadlineUnixMilliseconds,
            operation: request.operation,
            arguments: request.arguments,
            projectRootPath: request.projectRootPath,
            projectRootIdentity: .init(
                device: request.projectRootIdentity.device,
                inode: request.projectRootIdentity.inode &+ 1
            ),
            requestCWD: nil,
            defaultToolRoot: nil,
            ripgrepPath: nil,
            ripgrepIdentity: nil
        )
        XCTAssertThrowsError(try ChatOSCodeReadWorkerEngine.execute(request))
    }

    func testExpiredRequestDoesNotTouchProject() throws {
        let fixture = try CodeReadWorkerFixture()
        defer { fixture.dispose() }
        let base = try fixture.request("list_dir", [:])
        let expired = CodeReadWorkerRequest(
            protocolVersion: base.protocolVersion,
            requestID: base.requestID,
            helperInstanceID: base.helperInstanceID,
            deadlineUnixMilliseconds: 1,
            operation: base.operation,
            arguments: base.arguments,
            projectRootPath: base.projectRootPath,
            projectRootIdentity: base.projectRootIdentity,
            requestCWD: nil,
            defaultToolRoot: nil,
            ripgrepPath: nil,
            ripgrepIdentity: nil
        )
        XCTAssertThrowsError(try ChatOSCodeReadWorkerEngine.execute(expired))
    }
}
