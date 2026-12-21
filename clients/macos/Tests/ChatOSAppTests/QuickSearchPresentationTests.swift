import ChatOSCore
import Foundation
import Testing
@testable import ChatOSApp

@MainActor
struct QuickSearchPresentationTests {
    private final class Files: FileSearchProviding {
        var request: CheckedContinuation<[MetadataFileSearchRecord], Never>?
        func search(_ text: String) async -> [MetadataFileSearchRecord] {
            await withCheckedContinuation { request = $0 }
        }
        func cancel() {} // Model a provider that can still return after cancellation.
        func complete() {
            request?.resume(returning: [.init(url: URL(fileURLWithPath: "/tmp/zz-test"), displayName: "zz-test", contentType: nil)])
            request = nil
        }
    }

    private final class Context: GlobalUtilityContext {
        var globalUtilityIsEnglish = false
        var globalUtilityProjects: [GlobalUtilitySearchItem] = [
            .init(id: "1", title: "first zz-test", subtitle: nil),
            .init(id: "2", title: "second zz-test", subtitle: nil)
        ]
        var globalUtilityContacts: [GlobalUtilitySearchItem] = []
        var searchExtras: SearchExtras?
        func requestSearchExtras() {}
        func openSearchDestination(_ action: QuickSearchAction) {}
        func globalUtilityOpenProject(_ projectID: String) {}
        func globalUtilityOpenContact(_ contactID: String) {}
        func globalUtilityOpenSettings(runtimePermissions: Bool) {}
        func globalUtilityOpenTranslationImage(data: Data, suggestedName: String) {}
    }

    @Test func lateResultsPreserveSelectionAndCannotLeakToReopenedPanel() async throws {
        let context = Context()
        let files = Files()
        let model = QuickSearchViewModel(context: context, fileProvider: files)
        defer { files.complete(); model.endPresentation() }
        model.prepareForPresentation()
        model.updateQuery("zz-test")
        for _ in 0..<200 where files.request == nil || model.results.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(files.request != nil)
        let second = try #require(model.results.firstIndex { $0.id == "project:2" })
        model.select(second)
        files.complete()
        for _ in 0..<100 where model.isSearchingFiles { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.results.contains { $0.kind == .file })
        #expect(model.results[model.selectedIndex].id == "project:2")
        model.updateQuery("zz-other")
        for _ in 0..<200 where files.request == nil { try await Task.sleep(for: .milliseconds(5)) }
        try #require(files.request != nil)
        model.endPresentation()
        model.prepareForPresentation()
        files.complete()
        try await Task.sleep(for: .milliseconds(60))
        #expect(model.query.isEmpty)
        #expect(!model.results.contains { $0.kind == .file })
        #expect(!model.isSearchingFiles)
    }
}
