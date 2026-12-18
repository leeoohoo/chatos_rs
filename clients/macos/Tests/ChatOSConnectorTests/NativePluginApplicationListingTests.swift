import ChatOSCore
import Foundation
import Testing
@testable import ChatOSConnector

struct NativePluginApplicationListingTests {
    @Test
    func pluginApplicationsRespectAccountScope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "owner", username: "owner", displayName: "Owner", role: "user")
        state.deviceID = "device"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "https://connector.example.test")!, stateURL: stateURL),
            ticketProvider: OfflineTicketProvider()
        )
        let listing = PluginApplicationListUseCase(service: service)
        let applications = try await listing.load(ownerUserID: "owner")
        #expect(applications.isEmpty)
        await #expect(throws: CancellationError.self) {
            try await listing.load(ownerUserID: "other-owner")
        }
    }

    private struct OfflineTicketProvider: LocalConnectorPairingTicketProviding {
        func issueLocalConnectorPairingTicket() async throws -> String {
            throw URLError(.userAuthenticationRequired)
        }
    }
}
