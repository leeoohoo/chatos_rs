@testable import ChatOSConnector
import ChatOSCore
import CryptoKit
import Darwin
import Foundation
import Testing

struct NativeRemoteTransferTests {
    private static func shell(
        _ script: String, shell: String = "/bin/sh", spool: NativeRemoteSpool? = nil,
        limit: Int = 4096
    ) throws -> CapturedProcessResult {
        try NativeRemoteStream.capture(
            executable: shell, arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin"],
            timeout: 10, limit: limit, spool: spool, controller: NativeProcessController()
        )
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("remote ' " + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private var stream: NativeRemoteStream {
        .init { command, _, limit, spool in try Self.shell(command, spool: spool, limit: limit) }
    }

    @Test func directoryListingHandlesZshEmptyGlobsAndNextPage() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        func page(_ offset: Int) throws -> [String] {
            let script = NativeOpenSSHClient.directoryScript(path: root.path, offset: offset, limit: 2)
            let result = try Self.shell(script, shell: "/bin/zsh")
            #expect(result.exitCode == 0)
            let fields = result.stdout.split(separator: 0, omittingEmptySubsequences: false)
            return stride(from: 1, to: fields.count, by: 5).map { String(decoding: fields[$0], as: UTF8.self) }
        }
        #expect(try page(0).isEmpty)
        try Data().write(to: root.appendingPathComponent("a"))
        #expect(try page(0) == ["a"])
        for name in ["b", "c", ".hidden"] { try Data().write(to: root.appendingPathComponent(name)) }
        #expect(try page(0) == ["a", "b", "c"])
        #expect(try page(2) == ["c", ".hidden"])
    }

    @Test func uploadsRejectDirectorySymlinkAndUnexpectedContent() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tmp = root.appendingPathComponent(".chatos-upload-test")
        let dest = root.appendingPathComponent("output")
        let link = root.appendingPathComponent("link")
        let data = Data("fixture".utf8)
        try data.write(to: tmp)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        func commit(_ target: URL, overwrite: Bool, expected: Data = Data("fixture".utf8)) throws -> Int {
            let script = NativeOpenSSHClient.uploadCommitScript(
                overwrite: overwrite, sha256: NativeOpenSSHClient.hex(SHA256.hash(data: expected))
            )
            return try Self.shell("""
            set -e
            tmp=\(NativeOpenSSHClient.shellQuote(tmp.path))
            target=\(NativeOpenSSHClient.shellQuote(target.path))
            \(script)
            """).exitCode
        }
        for overwrite in [true, false] {
            #expect(try commit(root, overwrite: overwrite) == 72)
            #expect(try commit(link, overwrite: overwrite) == 72)
        }
        #expect(try commit(dest, overwrite: true, expected: Data()) == 65)
        #expect(try commit(dest, overwrite: false) == 0)
        #expect(try Data(contentsOf: dest) == data)
        try data.write(to: tmp)
        #expect(try commit(dest, overwrite: false) == 73)
        try Data("old".utf8).write(to: dest)
        #expect(try commit(dest, overwrite: true) == 0)
        #expect(try Data(contentsOf: dest) == data)
    }

    @Test func rangesSupportLinesAndUnicodeBoundaries() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file")
        let text = "abc中文\nlast line\nend"
        try Data(text.utf8).write(to: file)
        let info = try await stream.stat(file.path)
        #expect(info.size == text.utf8.count)
        let bytes = try await stream.range(file.path, offset: 0, lines: nil, limit: 4)
        #expect(bytes.jsonObject?["content"] == .string("abc"))
        #expect(bytes.jsonObject?["next_offset"] == .number(3))
        let lines = try await stream.range(file.path, offset: 1, lines: 1, limit: 100)
        #expect(lines.jsonObject?["content"] == .string("last line\n"))
        #expect(lines.jsonObject?["next_offset"] == .number(2))
        let end = try await stream.range(file.path, offset: 2, lines: 8, limit: 100)
        #expect(end.jsonObject?["content"] == .string("end"))
        #expect(end.jsonObject?["has_more"] == .bool(false))
    }

    @Test func streamsLargeBinaryWithoutReturningBytesAndVerifiesSource() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("big.bin")
        let bytes = Data(repeating: 0xbb, count: 1024 * 1024 + 13)
        try bytes.write(to: file)
        let spool = try NativeRemoteSpool(limit: bytes.count)
        let digest = try await stream.download(path: file.path, into: spool)
        #expect(digest == NativeOpenSSHClient.hex(SHA256.hash(data: bytes)))
        let input = try spool.input()
        var metadata = stat()
        #expect(fstat(input.fileDescriptor, &metadata) == 0)
        #expect(metadata.st_nlink == 0)
        #expect(metadata.st_mode & 0o077 == 0)
        #expect(try input.readToEnd() == bytes)
        let small = try NativeRemoteSpool(limit: 12)
        await #expect(throws: NativeRemoteFailure.outputLimit) {
            try await stream.download(path: file.path, into: small)
        }
        #expect(small.progress.bytes == 0)
    }

    @Test func streamingLimitKillsWriterAndRejectsIncompleteDigest() throws {
        let small = try NativeRemoteSpool(limit: 64)
        #expect(throws: NativeRemoteFailure.outputLimit) {
            try Self.shell("yes fixture", spool: small)
        }
        let file = try NativeRemoteSpool(limit: 50)
        let result = try Self.shell("printf secret", spool: file)
        #expect(result.stdout.isEmpty)
        #expect(throws: NativeRemoteFailure.checksum) { try file.finish(digest: "invalid") }
    }

    @Test func controlSocketPartitionsConnectionIdentityAndHostPolicy() throws {
        var draft = NativeRemoteConnectionServiceTests.passwordDraft
        let path = try NativeOpenSSHClient.persistentControlPath(for: draft)
        #expect(try NativeOpenSSHClient.persistentControlPath(for: draft) == path)
        draft.hostKeyPolicy = draft.hostKeyPolicy == .strict ? .acceptNew : .strict
        #expect(try NativeOpenSSHClient.persistentControlPath(for: draft) != path)
    }
}
