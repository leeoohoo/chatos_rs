@testable import ChatOSConnector
import ChatOSCore
import XCTest

final class NativeAgentBuiltinToolSkillCoverageTests: XCTestCase {
    func testNativeBuiltinAuditEnumeratesLiveDefinitionsAndIsComplete() throws {
        let report = try NativeAgentBuiltinToolProvider.skillCoverageReport()

        let expectedNames = NativeMCPCodeReadTools.workerToolNames
            .union(NativeMCPProjectGitReadTools.toolNames)
            .union(NativeMCPCodeWriteStore.toolNames)
            .union(NativeMCPTerminalStore.toolNames)
        XCTAssertEqual(expectedNames.count, 22)
        XCTAssertEqual(report.totalTools, expectedNames.count)
        XCTAssertEqual(report.coveredTools, report.totalTools)
        XCTAssertTrue(report.isComplete)
        XCTAssertTrue(report.issues.isEmpty)
    }
}
