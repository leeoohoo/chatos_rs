import XCTest
@testable import ChatOSApp

final class LocalAgentDatabaseTests: XCTestCase {
    func testLocalAgentUsesAStableDeviceSchemaWithoutCreatingAFile() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let identifier = RuntimeConfiguration.localAgentDatabase(in: root)
        XCTAssertEqual(identifier, root.appendingPathComponent("DeviceAgent/local-agent.pgstore"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}
