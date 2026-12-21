import XCTest
@testable import ChatOSApp

final class LocalAgentDatabaseTests: XCTestCase {
    func testUpgradeKeepsExistingDatabaseAndPrefersAnExistingDeviceStore() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let device = root.appendingPathComponent("DeviceAgent/local-agent.sqlite3")
        let existing = root.appendingPathComponent("LocalAgent/local-agent.sqlite3")
        XCTAssertEqual(RuntimeConfiguration.localAgentDatabase(in: root), device)
        try files.createDirectory(at: device.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: existing)
        XCTAssertEqual(RuntimeConfiguration.localAgentDatabase(in: root), existing)
        try Data([2]).write(to: device)
        XCTAssertEqual(RuntimeConfiguration.localAgentDatabase(in: root), device)
        XCTAssertEqual(try Data(contentsOf: existing), Data([1]))
    }

    func testDisconnectedExternalStoreDoesNotForkTheProfile() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createSymbolicLink(at: root.appendingPathComponent("LocalAgent"),
                                     withDestinationURL: root.appendingPathComponent("missing-volume"))
        XCTAssertEqual(RuntimeConfiguration.localAgentDatabase(in: root),
                       root.appendingPathComponent("LocalAgent/local-agent.sqlite3"))
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent("DeviceAgent").path))
    }
}
