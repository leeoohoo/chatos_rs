import Foundation
import Testing

@Suite("Workspace toolbar architecture")
struct WorkspaceToolbarArchitectureTests {
    @Test("global actions use the native toolbar instead of a titlebar accessory")
    func globalActionsUseNativeToolbar() throws {
        let macOSRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appRoot = macOSRoot.appendingPathComponent("Sources/ChatOSApp")
        let rootView = try String(
            contentsOf: appRoot.appendingPathComponent("RootView.swift"),
            encoding: .utf8
        )
        let applicationDelegate = try String(
            contentsOf: appRoot.appendingPathComponent("ChatOSApplicationDelegate.swift"),
            encoding: .utf8
        )

        #expect(rootView.contains("WorkspaceToolbar(model: model)"))
        #expect(rootView.contains("ToolbarItemGroup(placement: .primaryAction)"))
        #expect(rootView.contains("model.isNotepadPresented = true"))
        #expect(rootView.contains("model.openGlobalSearchSettings()"))
        #expect(!rootView.contains("WorkspaceTitlebarActionsView"))
        #expect(!applicationDelegate.contains("NSTitlebarAccessoryViewController"))
        #expect(!applicationDelegate.contains("installTitlebarActions"))
    }
}
