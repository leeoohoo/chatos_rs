import ChatOSConnector
import Foundation
import SwiftUI
import Testing
@testable import ChatOSApp

@Suite("Requirement inbox")
struct RequirementInboxTests {
    @Test @MainActor
    func pendingFooterFitsNarrowSidebarWithoutJumping() {
        for title in ["待我处理", "Needs me"] {
            for scale: CGFloat in [1, 18.0 / 14] {
                let sizes = [0, 1, 99, 1000].map { count in
                    NSHostingView(rootView: RequirementPendingLabel(
                        title: title, count: count, isOpen: count > 0
                    ).environment(\.interfaceFontScale, scale).fixedSize().padding(.horizontal, 8)).fittingSize
                }
                #expect(sizes.allSatisfy { $0.width <= 220 && $0.height >= 32 })
                #expect(Set(sizes.map(\.height)).count == 1)
            }
        }
    }

    @Test
    func requirementInboxRevisionComparison() {
        let change = RequirementChange("Scope\nA\nEnd", "Scope\nB\nC\nEnd")
        #expect(change.before == "A")
        #expect(change.after == "B\nC")
        #expect(RequirementChange("A", "A\nB").before.isEmpty)
        #expect(RequirementChange("A\nB", "A").after.isEmpty)
    }

    @Test @MainActor
    func requirementDraftIsolation() {
        let drafts = RequirementDrafts()
        let key = RequirementDrafts.Key(owner: "A", id: "s", version: 1)
        let other = RequirementDrafts.Key(owner: "B", id: "s", version: 1)
        drafts[key] = ["answer": .bool(false)]
        #expect(drafts[other].isEmpty)
        #expect(drafts[.init(owner: "A", id: "s", version: 2)].isEmpty)
        drafts[other] = ["answer": .bool(true)]
        drafts.discard(owner: "A", id: "s", keeping: 2)
        #expect(drafts[key].isEmpty)
        #expect(drafts[other]["answer"] == .bool(true))
        drafts.removeAll()
        #expect(drafts[other].isEmpty)
    }

    @Test
    func requirementInboxUsesSharedReviewCases() throws {
        struct Sample: Decodable {
            let survey: LocalAgentHostRequirementSurvey
            let item: RequirementSummary
            let plan: LocalAgentHostRequirementPlan?
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../contracts/local-agent/v54/fixtures/requirement-records.json")
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: url))
        #expect(samples.map(\.item.phase) == ["review", "review", "review", "collect", "answer"])
        #expect(samples[0].survey.questions.isEmpty)
        #expect(samples[1].survey.id != samples[1].plan?.sourceSurveyID)
        for sample in samples {
            #expect(sample.item.id == sample.survey.id)
            if let plan = sample.plan {
                #expect(sample.item.matches(plan))
                #expect(!samples[3].item.matches(plan))
            }
        }
    }
}
