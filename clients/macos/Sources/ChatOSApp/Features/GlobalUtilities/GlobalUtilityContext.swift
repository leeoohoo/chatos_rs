import Foundation
import ChatOSCore

struct SearchExtras: Codable, Equatable, Sendable {
    let owner: String
    let agents: [GlobalUtilitySearchItem]
    let rooms: [GlobalUtilitySearchItem]
}

extension Notification.Name {
    static let searchContextUpdated = Notification.Name("ChatOS.searchContextUpdated")
}

struct GlobalUtilitySearchItem: Codable, Hashable, Sendable {
    let id: String
    let title: String
    let subtitle: String?
    var conversationID: String? = nil
}

@MainActor
protocol GlobalUtilityContext: AnyObject {
    var globalUtilityIsEnglish: Bool { get }
    var searchExtras: SearchExtras? { get }
    func requestSearchExtras()
    func openSearchDestination(_ action: QuickSearchAction)
    var globalUtilityProjects: [GlobalUtilitySearchItem] { get }
    var globalUtilityContacts: [GlobalUtilitySearchItem] { get }

    func globalUtilityOpenProject(_ projectID: String)
    func globalUtilityOpenContact(_ contactID: String)
    func globalUtilityOpenSettings(runtimePermissions: Bool)
    func globalUtilityOpenTranslationImage(data: Data, suggestedName: String)
}

extension AppModel: GlobalUtilityContext {
    var searchExtras: SearchExtras? { nil }
    func requestSearchExtras() {}

    func loadSearchExtras() async -> SearchExtras? {
        guard let owner = authenticatedUserID,
              let store = try? await agentGroupChatService.store(),
              let agents = try? await store.listAgents(ownerUserID: owner, includeArchived: false),
              let rooms = try? await store.listRooms(ownerUserID: owner),
              authenticatedUserID == owner else { return nil }
        return SearchExtras(owner: owner, agents: agents.map {
            .init(id: $0.id, title: $0.draft.name, subtitle: globalUtilityIsEnglish ? "Agent chat" : "Agent 私聊")
        }, rooms: rooms.map {
            .init(id: $0.id, title: $0.draft.name, subtitle: globalUtilityIsEnglish ? "Group chat" : "历史群聊")
        })
    }

    func openSearchDestination(_ action: QuickSearchAction) {
        switch action {
        case let .openConversation(id):
            _ = openConversation(id)
            return
        case let .openAgent(owner, id) where owner == authenticatedUserID:
            requestedAgentTeamNavigation = .init(roomID: "", todoID: nil, agentID: id)
        case let .openRoom(owner, id) where owner == authenticatedUserID:
            requestedAgentTeamNavigation = .init(roomID: id, todoID: nil)
        default: return
        }
        selection = .agentGroupChat
        showMainWindow()
    }

    var globalUtilityIsEnglish: Bool {
        interfaceLanguage == .english
    }

    var globalUtilityProjects: [GlobalUtilitySearchItem] {
        projects.map {
            GlobalUtilitySearchItem(id: $0.id, title: $0.title, subtitle: $0.subtitle, conversationID: $0.conversationID)
        }
    }

    var globalUtilityContacts: [GlobalUtilitySearchItem] {
        contacts.map {
            GlobalUtilitySearchItem(id: $0.id, title: $0.title, subtitle: $0.subtitle, conversationID: $0.conversationID)
        }
    }

    func globalUtilityOpenProject(_ projectID: String) {
        openGlobalSearchProject(projectID)
    }

    func globalUtilityOpenContact(_ contactID: String) {
        openGlobalSearchContact(contactID)
    }

    func globalUtilityOpenSettings(runtimePermissions: Bool) {
        openGlobalSearchSettings(tab: runtimePermissions ? .runtime : nil)
    }

    func globalUtilityOpenTranslationImage(data: Data, suggestedName: String) {
        openPetTranslationImage(data: data, suggestedName: suggestedName)
    }
}
