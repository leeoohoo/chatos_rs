import AppKit
import Foundation
import Testing
@testable import ChatOSApp

struct ConversationFileLinkTests {
    @Test func relativeAndEncodedChineseNames() throws {
        let root = URL(fileURLWithPath: "/tmp/work")
        for target in ["李磊简历_排版优化版.docx", "./李磊 简历.docx", "./100%25.docx"] {
            let url = try #require(URL(string: target))
            let relative = try ConversationFileLinkReader.relativePath(url, root: root)
            #expect(!relative.hasPrefix("./"))
            #expect(!relative.contains("%25"))
        }
        #expect(try ConversationFileLinkReader.relativePath(
            URL(fileURLWithPath: "/tmp/work/李磊 简历.docx"), root: root
        ) == "李磊 简历.docx")
    }

    @Test func rejectsTraversalAndOtherConversations() throws {
        let root = URL(fileURLWithPath: "/tmp/work")
        for target in ["../other/file.docx", "%2e%2e/file", "sub/../../secret", "/tmp/work-other/file",
                       "file:///tmp/other/file", "file://server/tmp/work/file", "https://example.com/file"] {
            #expect(throws: (any Error).self) {
                try ConversationFileLinkReader.relativePath(try #require(URL(string: target)), root: root)
            }
        }
    }

    @Test func opensHiddenPluginDeliveriesAndExistingLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let report = Data("Report".utf8)
        let project = ConversationFileLinkReader.ProjectRoot(id: "project", logicalPath: root.path, url: root)
        for directory in ["chatos-plugin-artifacts", ".chatos-plugin-artifacts"] {
            let relative = "\(directory)/run/pa_file/交付报告.md"
            let file = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try report.write(to: file)
            let link = try #require(URL(string: relative))
            #expect(try ConversationFileLinkReader.read(link, root: root).data == report)
            #expect(try ConversationFileLinkReader.projectFile(link, roots: [project]).url.path == file.path)
        }
    }

    @Test func readsFullFileAndRejectsMissingDirectoriesAndSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data(repeating: 0x52, count: 150_123)
        try data.write(to: root.appendingPathComponent("李磊 简历.docx"))
        let file = try ConversationFileLinkReader.read(try #require(URL(string: "./李磊 简历.docx")), root: root)
        #expect(file.name == "李磊 简历.docx")
        #expect(file.data == data)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("link.docx").path,
            withDestinationPath: root.appendingPathComponent("李磊 简历.docx").path
        )
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("dir").path,
                                                  withDestinationPath: root.path)
        for target in ["missing.docx", "link.docx", "dir/李磊 简历.docx", "."] {
            #expect(throws: (any Error).self) {
                try ConversationFileLinkReader.read(try #require(URL(string: target)), root: root)
            }
        }
    }

    @Test func agentFilesUseTheMessageProjectAndNestedDocumentsUseTheirDirectory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appendingPathComponent("Project A")
        let other = directory.appendingPathComponent("Project B")
        let docs = project.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let readme = docs.appendingPathComponent("交接与验证.md")
        try Data("Report".utf8).write(to: readme)
        let comparison = docs.appendingPathComponent("comparison.html")
        try Data("Comparison".utf8).write(to: comparison)

        let root = ConversationFileLinkReader.ProjectRoot(
            id: "A", logicalPath: "local://connector/device/workspace/Project%20A", url: project
        )
        let unrelated = ConversationFileLinkReader.ProjectRoot(
            id: "B", logicalPath: "local://connector/device/workspace/Project%20B", url: other
        )
        let readmeLink = try #require(URL(string: "docs/交接与验证.md"))
        let match = try ConversationFileLinkReader.projectFile(readmeLink, roots: [root, unrelated])
        #expect(match.url.path == readme.path)
        #expect(match.projectID == "A")
        let nested = try ConversationFileLinkReader.projectFile(
            try #require(URL(string: "comparison.html")), roots: [root], relativeTo: docs
        )
        #expect(nested.url.path == comparison.path)
        var logicalLink = try #require(URLComponents(string: root.logicalPath))
        logicalLink.path += "/docs/交接与验证.md"
        let logical = try ConversationFileLinkReader.projectFile(
            try #require(logicalLink.url), roots: [root, unrelated]
        )
        #expect(logical.url.path == readme.path)
        #expect(throws: ConversationFileLinkError.self) {
            try ConversationFileLinkReader.projectFile(readmeLink, roots: [unrelated])
        }
        #expect(throws: ConversationFileLinkError.self) {
            try ConversationFileLinkReader.projectFile(
                try #require(URL(string: "../docs/comparison.html")), roots: [root], relativeTo: docs
            )
        }

        let otherDocs = other.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: otherDocs, withIntermediateDirectories: true)
        try Data("Another report".utf8).write(to: otherDocs.appendingPathComponent(readme.lastPathComponent))
        #expect(throws: ConversationFileLinkError.self) {
            try ConversationFileLinkReader.projectFile(readmeLink, roots: [root, unrelated])
        }
    }

    @Test @MainActor func nativeLinksAreForwardedInsteadOfLaunchingAppKit() throws {
        let view = MarkdownLayoutTextView()
        var links: [URL] = []
        view.linkHandler = { links.append($0) }
        for target in ["./李磊 简历.docx", "https://example.com/file"] {
            let url = try #require(URL(string: target))
            #expect(view.textView(view, clickedOnLink: url, at: 0))
            #expect(links.last == url)
        }
        #expect(view.delegate === view)
        #expect(view.textView(view, clickedOnLink: 42, at: 0))
        #expect(links.count == 2)
    }
}
