import ChatOSCore
import XCTest

final class ExecutionAcceptanceTests: XCTestCase {
    func testHistoricalCheckStatesRemainDecodableForRunDetails() throws {
        let statuses = try JSONDecoder().decode([AgentExecutionAcceptanceStatus].self, from: Data(
            #"["pending","in_progress","passed","failed","not_verified","blocked","not_applicable"]"#.utf8
        ))
        XCTAssertEqual(statuses, AgentExecutionAcceptanceStatus.allCases)
    }
}
