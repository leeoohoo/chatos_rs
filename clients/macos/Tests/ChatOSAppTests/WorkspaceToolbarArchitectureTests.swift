import Foundation
import Testing

@Suite("Workspace toolbar architecture")
struct WorkspaceToolbarArchitectureTests {
    private func source(_ file: String) throws -> String {
        let macOSRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appRoot = macOSRoot.appendingPathComponent("Sources/ChatOSApp")
        return try String(contentsOf: appRoot.appendingPathComponent(file), encoding: .utf8)
    }

    @Test("Account and Notepad stay in the pinned sidebar footer")
    func globalActionsUseSidebarFooter() throws {
        let rootView = try source("RootView.swift")
        let applicationDelegate = try source("ChatOSApplicationDelegate.swift")
        let sidebar = try source("ResourceSidebar.swift")
        #expect(sidebar.contains(".safeAreaInset(edge: .bottom"))
        #expect(sidebar.contains("model.isNotepadPresented = true"))
        #expect(sidebar.contains("model.openGlobalSearchSettings()"))
        #expect(sidebar.contains("model.authentication.logout()"))
        #expect(sidebar.contains("ToolbarItemGroup(placement: .navigation)"))
        #expect(!rootView.contains("WorkspaceToolbar("))
        #expect(!rootView.contains("model.isNotepadPresented = true"))
        #expect(!rootView.contains("WorkspaceTitlebarActionsView"))
        #expect(!applicationDelegate.contains("NSTitlebarAccessoryViewController"))
        #expect(!applicationDelegate.contains("installTitlebarActions"))
    }

    @Test("Project messages do not duplicate the sidebar survey destination")
    func surveysUseSidebarNavigation() throws {
        let sidebar = try source("ResourceSidebar.swift")
        let messages = try source("Features/Chat/ProjectMessagesView.swift")
        #expect(sidebar.contains(".tag(SidebarSelection.requirementSurveys)"))
        #expect(!messages.contains(".requirementSurveys"))
    }
}
