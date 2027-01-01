import ChatOSCore
import Foundation
import XCTest

final class MessageTaskAcceptanceTests: XCTestCase {
    private func report(_ status: String, _ verdicts: [String]) throws -> MessageTaskAcceptanceReport {
        let data = try JSONSerialization.data(withJSONObject: ["status": status, "reason": "Concrete outcome",
            "acceptance_checks": verdicts.enumerated().map { ["criterion_index": $0.offset, "status": $0.element, "evidence": "Observed criterion \($0.offset)"] }])
        return try XCTUnwrap(MessageTaskAcceptanceReport.decode(json: String(decoding: data, as: UTF8.self)))
    }

    func testLegacyChecksRemainReadableButCannotOverrideTheAgent() throws {
        for status in ["passed", "failed", "blocked", "not_verified", "not_applicable"] {
            let success = try report("succeeded", [status])
            let task = MessageTask(id: "task", title: "Research", status: "succeeded").merging(
                run: MessageTaskRun(id: "run", taskID: "task", status: "succeeded", acceptanceReport: success)
            )
            XCTAssertEqual(task.presentationStatus, .completed)
            XCTAssertNil(task.resultDisposition)
            XCTAssertEqual(task.lastRun?.acceptanceReport?.checks.count, 1)
            XCTAssertEqual(try report("failed", [status]).disposition, .executionFailed)
            XCTAssertEqual(try report("blocked", [status]).disposition, .blocked)
        }
    }

    func testOptionalEvidenceDoesNotHideObservationsOrOverrideTheAgent() throws {
        let report = try XCTUnwrap(MessageTaskAcceptanceReport.decode(json:
            #"{"result_status":"succeeded","acceptance_checks":[{"criterion_index":0,"status":"failed"},{"criterion_index":1,"status":"passed","evidence":"second command succeeded"}]}"#
        ))
        XCTAssertNil(report.disposition)
        XCTAssertEqual(report.checks.map(\.status), [.failed, .passed])
        XCTAssertEqual(report.checks.map(\.evidence), ["", "second command succeeded"])
    }

    func testMalformedLegacyDetailsCannotHideAnExplicitOutcome() {
        for json in ["{}", "not json"] {
            XCTAssertNil(MessageTaskAcceptanceReport.decode(json: json))
        }
        let result = MessageTaskAcceptanceReport.decode(json:
            #"{"result_status":"blocked","acceptance_checks":[{"outdated":true}]}"#)
        XCTAssertEqual(result?.disposition, .blocked)
        XCTAssertNil(MessageTask(id: "t", title: "Unknown outcome", status: "failed").resultDisposition)
    }

    func testOutcomeWithoutExplicitCriteriaDecodesAsCompleted() throws {
        let report = try XCTUnwrap(MessageTaskAcceptanceReport.decode(json:
            #"{"result_status":"succeeded","reason":"Verified the page rendered","acceptance_without_criteria":true,"acceptance_checks":[]}"#
        ))
        XCTAssertTrue(report.withoutExplicitCriteria)
        let task = MessageTask(id: "review", title: "Review", status: "succeeded")
            .merging(run: MessageTaskRun(id: "run", taskID: "review", status: "succeeded", acceptanceReport: report))
        XCTAssertEqual(task.presentationStatus, .completed)
        XCTAssertNotNil(MessageTaskAcceptanceReport.decode(json:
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
