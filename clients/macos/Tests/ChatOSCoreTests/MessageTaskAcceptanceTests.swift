import ChatOSCore
import Foundation
import XCTest

final class MessageTaskAcceptanceTests: XCTestCase {
    private func report(_ status: String, _ verdicts: [String]) throws -> MessageTaskAcceptanceReport {
        let data = try JSONSerialization.data(withJSONObject: ["status": status, "reason": "Concrete outcome",
            "acceptance_checks": verdicts.enumerated().map { ["criterion_index": $0.offset, "status": $0.element, "evidence": "Observed criterion \($0.offset)"] }])
        return try XCTUnwrap(MessageTaskAcceptanceReport.decode(json: String(decoding: data, as: UTF8.self)))
    }

    func testAcceptanceIsSeparateFromExecutionAndPreservesTaskFailure() throws {
        let partial = try report("failed", ["passed", "not_verified"])
        var task = MessageTask(id: "task", title: "Research", status: "succeeded")
        task = task.merging(run: MessageTaskRun(id: "run", taskID: "task", status: "succeeded", acceptanceReport: partial))
        XCTAssertEqual(task.resultDisposition, .evidenceIncomplete)
        XCTAssertEqual(task.status, "succeeded", "Completed execution must remain separate from acceptance findings")
        XCTAssertEqual(task.lastRun?.acceptanceReport?.checks.count, 2)
        task = task.merging(run: MessageTaskRun(id: "run", taskID: "task", status: "failed", acceptanceReport: partial))
        XCTAssertEqual(task.resultDisposition, .executionFailed, "Execution error must not be disguised by partial evidence")
        XCTAssertEqual(try report("failed", ["passed", "failed"]).disposition, .acceptanceFailed)
        XCTAssertEqual(try report("succeeded", ["passed", "failed"]).disposition, .acceptanceFailed,
                       "A completed verification may find that the inspected result did not pass")
        XCTAssertEqual(try report("succeeded", ["passed", "not_verified"]).disposition, .evidenceIncomplete)
        XCTAssertEqual(try report("blocked", ["not_verified"]).disposition, .blocked)
        XCTAssertEqual(try report("failed", ["passed"]).disposition, .acceptanceFailed)
        XCTAssertEqual(try report("succeeded", ["passed"]).disposition, .acceptancePassed)
    }

    func testMalformedAndMissingReportsCannotImplyAcceptance() {
        for json in ["{}", "not json",
            #"{"status":"succeeded","reason":"done","acceptance_checks":[]}"#,
            #"{"status":"failed","reason":"gap","acceptance_checks":[{"criterion_index":5,"status":"not_verified","evidence":"missing"}]}"#] {
            XCTAssertNil(MessageTaskAcceptanceReport.decode(json: json))
        }
        let task = MessageTask(id: "t", title: "Unknown outcome", status: "failed")
        XCTAssertNil(task.resultDisposition, "Do not guess from unstructured model prose")
    }

    func testOutcomeWithoutExplicitCriteriaDecodesAsCompleted() throws {
        let report = try XCTUnwrap(MessageTaskAcceptanceReport.decode(json:
            #"{"result_status":"succeeded","reason":"Verified the page rendered","acceptance_without_criteria":true,"acceptance_checks":[]}"#
        ))
        XCTAssertTrue(report.withoutExplicitCriteria)
        XCTAssertTrue(report.acceptanceCanComplete)
        let task = MessageTask(id: "review", title: "Review", status: "succeeded")
            .merging(run: MessageTaskRun(id: "run", taskID: "review", status: "succeeded", acceptanceReport: report))
        XCTAssertEqual(task.presentationStatus, .completed)
        XCTAssertNil(MessageTaskAcceptanceReport.decode(json:
            #"{"result_status":"succeeded","reason":"Missing checklist","acceptance_without_criteria":true}"#
        ))
    }

    func testResultStatusUsesTheNewUnambiguousField() throws {
        let json = #"{"result_status":"blocked","reason":"Waiting for prerequisite","acceptance_checks":[{"criterion_index":0,"status":"not_verified","evidence":"Credential missing"}]}"#
        let report = try XCTUnwrap(MessageTaskAcceptanceReport.decode(json: json))
        XCTAssertEqual(report.resultStatus, "blocked")
        XCTAssertEqual(report.disposition, .blocked)

        let legacyWithoutChecks = try XCTUnwrap(MessageTaskAcceptanceReport.decode(
            json: #"{"result_status":"blocked","reason":"Waiting for a required credential."}"#
        ))
        XCTAssertEqual(legacyWithoutChecks.resultStatus, "blocked")
        XCTAssertEqual(legacyWithoutChecks.checks, [])
        XCTAssertEqual(legacyWithoutChecks.disposition, .blocked)
    }

    func testOrdinaryTaskUsesSharedTerminalGate() throws {
        let complete = try report("succeeded", ["passed", "passed"])
        XCTAssertTrue(complete.acceptanceCanComplete)
        XCTAssertFalse(complete.acceptanceCanFinishBlocked)
        XCTAssertTrue(complete.actionableChecks.isEmpty)

        let terminalBlock = try report("blocked", ["blocked", "passed"])
        XCTAssertFalse(terminalBlock.acceptanceCanComplete)
        XCTAssertTrue(terminalBlock.acceptanceCanFinishBlocked)
        XCTAssertTrue(terminalBlock.actionableChecks.isEmpty)

        let prematureBlock = try report("blocked", ["blocked", "not_verified"])
        XCTAssertFalse(prematureBlock.acceptanceCanFinishBlocked)
        XCTAssertEqual(prematureBlock.actionableChecks.map(\.criterionIndex), [1])
    }

    func testScopeExclusionDoesNotCountAsPassedOrWaiveAnApplicableCheck() throws {
        let completed = try report("succeeded", ["passed", "not_applicable"])
        XCTAssertTrue(completed.acceptanceCanComplete)
        XCTAssertEqual(completed.disposition, .acceptancePassed)
        XCTAssertTrue(completed.actionableChecks.isEmpty)
        XCTAssertFalse(AgentExecutionAcceptanceGate.canComplete(completed.gateChecks),
                       "Team Todo acceptance still requires every check to pass")

        let incomplete = try report("succeeded", ["not_verified", "not_applicable"])
        XCTAssertFalse(incomplete.acceptanceCanComplete)
        XCTAssertEqual(incomplete.actionableChecks.map(\.criterionIndex), [0])
        XCTAssertTrue(try report("blocked", ["blocked", "not_applicable"]).acceptanceCanFinishBlocked)
        XCTAssertNil(MessageTaskAcceptanceReport.decode(json:
            #"{"result_status":"succeeded","reason":"Wrong scope","acceptance_checks":[{"criterion_index":0,"status":"not_applicable","evidence":"Feature absent"}]}"#
        ))
    }

    func testPresentationSeparatesNormalRunCompletionFromBlockedDelivery() throws {
        let blocked = try report("blocked", ["not_verified"])
        var task = MessageTask(id: "task", title: "Research", status: "succeeded")
        task = task.merging(run: MessageTaskRun(
            id: "run",
            taskID: task.id,
            status: "succeeded",
            acceptanceReport: blocked
        ))

        XCTAssertEqual(task.status, "succeeded")
        XCTAssertEqual(task.lastRun?.status, "succeeded")
        XCTAssertEqual(task.presentationStatus, .resultBlocked)
    }

    func testDependentTaskExplainsThatItNeverStarted() {
        let prerequisite = MessageTaskReference(
            id: "prerequisite",
            title: "Prepare plan",
            status: "succeeded",
            resultStatus: "blocked",
            displayStatus: "result_blocked"
        )
        let task = MessageTask(
            id: "dependent",
            title: "Implement",
            status: "blocked",
            prerequisiteTaskIDs: [prerequisite.id],
            prerequisiteTasks: [prerequisite]
        )

        XCTAssertTrue(prerequisite.blocksDependentExecution)
        XCTAssertTrue(task.wasPreventedFromStartingByPrerequisite)
        XCTAssertFalse(task.canRetryExecution)
        XCTAssertEqual(task.dependencyBlockingPrerequisites, [prerequisite])
        XCTAssertEqual(task.presentationStatus, .dependencyBlocked)

        XCTAssertTrue(MessageTask(
            id: "blocked",
            title: "Blocked execution",
            status: "blocked"
        ).canRetryExecution)
    }

    func testSuccessfulGateDoesNotBecomeBlockedByAcceptancePresentation() {
        let review = MessageTaskReference(
            id: "review",
            status: "succeeded",
            resultStatus: "succeeded",
            displayStatus: "acceptance_failed"
        )
        XCTAssertFalse(review.blocksDependentExecution,
                       "Acceptance findings must not rewrite the explicit dependency gate")
    }
}
