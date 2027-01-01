import ChatOSCore
import ChatOSConnector
import Foundation
import Testing
@testable import ChatOSApp

@Suite("Performance policies")
struct PerformancePolicyTests {
    @Test("performance trace operations keep a stable acceptance schema")
    func performanceTraceSchemaIsStable() {
        #expect(ChatOSPerformanceOperation.allCases.map(\.rawValue) == [
            "ConversationTimelineBuild",
            "MarkdownParse",
            "MarkdownLayout",
            "TodoPresentationBuild",
            "PetFrameUpdate",
            "ActivationRecoveryDispatch",
            "CodeHighlightScan",
            "CodeHighlightApply",
        ])
    }

    @Test("agent workspace coalesces changes into the minimum refresh scope")
    func agentWorkspaceCoalescesChangeRefreshes() {
        var plan = AgentWorkspaceRefreshPlan()
        let runID = UUID()
        plan.record(.init(
            ownerUserID: "alice",
            roomID: "room-1",
            runID: runID,
            kind: .runUpdated
        ))
        #expect(!plan.reloadWorkspace)
        #expect(!plan.reloadTriggerRuns)
        #expect(plan.updatedRunIDs == [runID])

        let claimedRunID = UUID()
        plan.record(.init(
            ownerUserID: "alice",
            roomID: "room-1",
            runID: claimedRunID,
            kind: .deliveryClaimed
        ))
        #expect(!plan.reloadWorkspace)
        #expect(!plan.reloadTriggerRuns)
        plan.record(.init(
            ownerUserID: "alice",
            roomID: "room-1",
            kind: .roomUpdated
        ))
        #expect(plan.reloadWorkspace)
        #expect(plan.reloadTriggerRuns)
        let consumed = plan.take()
        #expect(consumed.reloadWorkspace)
        #expect(consumed.reloadTriggerRuns)
        #expect(consumed.updatedRunIDs == [runID, claimedRunID])
        #expect(plan == .init())
    }

    @Test("conversation recency is bounded and refreshes recently used entries")
    func conversationRecencyIsBounded() {
        var recency = ConversationCacheRecency(capacity: 3)
        #expect(recency.touch("a").isEmpty)
        #expect(recency.touch("b").isEmpty)
        #expect(recency.touch("c").isEmpty)
        #expect(recency.touch("a").isEmpty)
        #expect(recency.touch("d") == ["b"])
        #expect(recency.sessionIDs == ["c", "a", "d"])
    }

    @Test("conversation recency does not evict protected sessions")
    func conversationRecencyProtectsActiveSession() {
        var recency = ConversationCacheRecency(capacity: 2)
        _ = recency.touch("active")
        _ = recency.touch("old")

        #expect(recency.touch("new", protected: ["active", "new"]) == ["old"])
        #expect(recency.sessionIDs == ["active", "new"])
    }

    @Test("thirty conversation visits retain only the eight most recent")
    func thirtyConversationVisitsStayBounded() {
        var recency = ConversationCacheRecency(capacity: 8)
        var evicted: [String] = []
        for index in 0..<30 {
            evicted.append(contentsOf: recency.touch("session-\(index)"))
        }

        #expect(recency.sessionIDs.count == 8)
        #expect(recency.sessionIDs == (22..<30).map { "session-\($0)" })
        #expect(evicted == (0..<22).map { "session-\($0)" })
    }

    @Test("visual session polling backs off when idle")
    func visualSessionPollingBacksOff() {
        #expect(VisualSessionPollingPolicy.interval(
            hasSessions: false,
            hasSelectedConversation: true,
            isSelectedSessionExpanded: true
        ) == .seconds(1_800))
        #expect(VisualSessionPollingPolicy.interval(
            hasSessions: true,
            hasSelectedConversation: false,
            isSelectedSessionExpanded: true
        ) == .seconds(15))
        #expect(VisualSessionPollingPolicy.interval(
            hasSessions: true,
            hasSelectedConversation: true,
            isSelectedSessionExpanded: false
        ) == .seconds(15))
        #expect(VisualSessionPollingPolicy.interval(
            hasSessions: true,
            hasSelectedConversation: true,
            isSelectedSessionExpanded: true
        ) == .milliseconds(450))
        #expect(!VisualSessionPollingPolicy.shouldLoadFrameData(
            hasSelectedConversation: true,
            isSelectedSessionExpanded: false
        ))
        #expect(VisualSessionPollingPolicy.shouldLoadFrameData(
            hasSelectedConversation: true,
            isSelectedSessionExpanded: true
        ))
    }

    @Test("approval events replace two-second consistency polling")
    func approvalMonitoringUsesEventStreams() {
        #expect(LocalConnectorApprovalMonitoringPolicy.consistencyCheckInterval(
            hasStreamingService: true
        ) == .seconds(60))
        #expect(LocalConnectorApprovalMonitoringPolicy.consistencyCheckInterval(
            hasStreamingService: false
        ) == .seconds(2))
    }

    @Test("requirement surveys refresh from relevant events with a low-frequency fallback")
    func requirementSurveyMonitoringUsesEventStreams() {
        #expect(RequirementSurveyMonitoringPolicy.consistencyCheckInterval == .seconds(300))
        #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: [
            "user_input_requested",
        ]))
        #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: [
            "requirement_survey_waiting",
        ]))
        #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: [
            "requirement_survey_resolved",
        ]))
        #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: [
            "run_cancelled",
        ]))
        #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: [
            "continuation_requested",
            "run_succeeded",
        ]))
        #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: ["run_failed"]))
        for type in ["iteration_limit_reached", "claim_expired_needs_review", "tool_claim_expired_needs_review"] {
            #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: [type]))
        }
        #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: ["requirement_plan_saved"]))
        #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: ["requirement_plan_waiting"]))
        #expect(RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: ["requirement_plan_confirmed"]))
        #expect(!RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: ["tool_invocation_claimed"]))
    }

    @Test("requirement survey deep links support project and conversation scopes")
    func requirementSurveyNavigationSupportsConversationScopes() {
        let projects = [ResourceItem(
            id: "project-1",
            title: "Project One",
            subtitle: nil,
            conversationID: "conversation-1",
            contactName: nil
        )]
        #expect(RequirementSurveyNavigationPolicy.destinationHeading(
            projectResourceID: "project-1",
            fallbackSurveyTitle: "Survey",
            projects: projects,
            contacts: []
        ) == "Project One")
        let contacts = [ResourceItem(
            id: "jiguli",
            title: "叽咕狸",
            subtitle: nil,
            conversationID: "contact-chat",
            contactName: "叽咕狸"
        )]
        #expect(RequirementSurveyNavigationPolicy.destinationHeading(
            projectResourceID: "conversation:contact-chat",
            fallbackSurveyTitle: "确认股票行情查询范围",
            projects: projects,
            contacts: contacts
        ) == "叽咕狸")
    }

    @Test("requirement survey center exposes project, conversation, and orphaned scopes")
    func requirementSurveyCenterExposesEverySurveyScope() {
        let projects = [ResourceItem(
            id: "project-1",
            title: "Project One",
            subtitle: nil,
            conversationID: "project-chat",
            contactName: nil
        )]
        let contacts = [ResourceItem(
            id: "jiguli",
            title: "叽咕狸",
            subtitle: nil,
            conversationID: "contact-chat",
            contactName: "叽咕狸"
        )]
        let scopes = RequirementSurveyScopePolicy.descriptors(
            projects: projects,
            contacts: contacts,
            surveys: [
                .init(
                    projectResourceID: "conversation:contact-chat",
                    sourceConversationID: "contact-chat",
                    fallbackTitle: "确认股票行情查询范围"
                ),
                .init(
                    projectResourceID: "removed-project",
                    sourceConversationID: "removed-project-chat",
                    fallbackTitle: "历史项目调研"
                ),
            ]
        )
        #expect(scopes == [
            .init(id: "project-1", title: "Project One", kind: .project),
            .init(id: "conversation:contact-chat", title: "叽咕狸", kind: .conversation),
            .init(id: "removed-project", title: "历史项目调研", kind: .unavailable),
        ])
    }

    @Test("confirmed requirement plans explain automatic continuation and offer progress navigation")
    func confirmedRequirementPlanHasExplicitNextStep() {
        #expect(RequirementPlanConfirmationPresentation.confirmedTitle == "方案已确认")
        #expect(RequirementPlanConfirmationPresentation.confirmedDetail.contains("当前版本已固定"))
        #expect(RequirementPlanConfirmationPresentation.returnToConversationTitle == "查看原任务进度")
    }

    @Test("notepad refreshes from mutations and Agent tool events with a low-frequency fallback")
    func notepadMonitoringUsesEventStreams() {
        #expect(NotepadExternalSyncPolicy.consistencyCheckInterval == .seconds(300))
        #expect(NotepadExternalSyncPolicy.shouldRefresh(forEventTypes: [
            "tool_batch_completed",
        ]))
        #expect(!NotepadExternalSyncPolicy.shouldRefresh(forEventTypes: [
            "conversation_turn_started",
            "run_succeeded",
        ]))
    }

    @Test("pet consistency refresh exists only while work is active")
    func petStatusRefreshStopsWhenIdle() {
        #expect(!PetStatusRefreshPolicy.shouldRun(isMonitoring: false, activeWorkCount: 1))
        #expect(!PetStatusRefreshPolicy.shouldRun(isMonitoring: true, activeWorkCount: 0))
        #expect(PetStatusRefreshPolicy.shouldRun(isMonitoring: true, activeWorkCount: 1))
        #expect(PetStatusRefreshPolicy.activeInterval == .seconds(20))
    }

    @Test("agent runtime reconciles communications quickly while idle heartbeat polling backs off")
    func agentRuntimeRecoveryAndHeartbeatPollingIntervals() {
        #expect(!AgentRuntimeCoordinatorPolicy.shouldStart(
            hasHeartbeatTask: true,
            hasCommunicationTask: true,
            hasExecutorRecoveryTask: true
        ))
        #expect(AgentRuntimeCoordinatorPolicy.shouldStart(
            hasHeartbeatTask: true,
            hasCommunicationTask: false,
            hasExecutorRecoveryTask: true
        ))
        #expect(AgentRuntimePollingPolicy.communicationRecoveryInterval == .seconds(30))
        #expect(AgentRuntimePollingPolicy.executorRecoveryInterval == .seconds(30))
        #expect(AgentRuntimePollingPolicy.shouldWakeCommunicationRecovery(for: .roomUpdated))
        #expect(!AgentRuntimePollingPolicy.shouldWakeCommunicationRecovery(for: .runUpdated))
        #expect(!AgentRuntimePollingPolicy.shouldWakeCommunicationRecovery(for: .deliveryClaimed))
        #expect(AgentRuntimePollingPolicy.shouldWakeExecutorRecovery(for: .roomUpdated))
        #expect(!AgentRuntimePollingPolicy.shouldWakeExecutorRecovery(for: .runUpdated))
        #expect(!AgentRuntimePollingPolicy.shouldWakeExecutorRecovery(for: .deliveryClaimed))
        #expect(!AgentRuntimePollingPolicy.shouldContinueDraining(
            processedCount: 0,
            batchSize: 64
        ))
        #expect(!AgentRuntimePollingPolicy.shouldContinueDraining(
            processedCount: 63,
            batchSize: 64
        ))
        #expect(AgentRuntimePollingPolicy.shouldContinueDraining(
            processedCount: 64,
            batchSize: 64
        ))
        #expect(AgentRuntimePollingPolicy.shouldContinueDraining(
            processedCount: 65,
            batchSize: 64
        ))
        #expect(!AgentRuntimePollingPolicy.shouldContinueDraining(
            processedCount: 1,
            batchSize: 0
        ))
        #expect(AgentRuntimePollingPolicy.heartbeatDelayMilliseconds(
            nextDueUnixMs: nil,
            nowUnixMs: 1_000
        ) == 1_800_000)
        #expect(AgentRuntimePollingPolicy.heartbeatDelayMilliseconds(
            nextDueUnixMs: 11_000,
            nowUnixMs: 1_000
        ) == 10_000)
        #expect(AgentRuntimePollingPolicy.heartbeatDelayMilliseconds(
            nextDueUnixMs: 1_000_000,
            nowUnixMs: 1_000
        ) == 300_000)
    }

    @Test("agent artifact storage wakes from changes and sleeps longer without retries")
    func agentArtifactStorageUsesChangesAndDueTime() {
        #expect(AgentRuntimePollingPolicy.shouldWakeArtifactStorage(for: .roomUpdated))
        #expect(!AgentRuntimePollingPolicy.shouldWakeArtifactStorage(for: .runUpdated))
        #expect(!AgentRuntimePollingPolicy.shouldWakeArtifactStorage(for: .deliveryClaimed))
        #expect(AgentRuntimePollingPolicy.artifactStorageDelayMilliseconds(
            nextDueUnixMs: 900,
            nowUnixMs: 1_000
        ) == 1_000)
        #expect(AgentRuntimePollingPolicy.artifactStorageDelayMilliseconds(
            nextDueUnixMs: 11_000,
            nowUnixMs: 1_000
        ) == 10_000)
        #expect(AgentRuntimePollingPolicy.artifactStorageDelayMilliseconds(
            nextDueUnixMs: nil,
            nowUnixMs: 1_000
        ) == 1_800_000)
    }

    @Test("direct Agent chat reloads only for timeline mutations")
    func directAgentChatIgnoresRunCheckpoints() {
        #expect(AgentDirectChatRefreshPolicy.shouldReloadTimeline(for: .roomUpdated))
        #expect(!AgentDirectChatRefreshPolicy.shouldReloadTimeline(for: .runUpdated))
        #expect(!AgentDirectChatRefreshPolicy.shouldReloadTimeline(for: .deliveryClaimed))
    }

    @Test("pet task process keeps local plugin progress visible while active")
    func petTaskProcessPollsLiveProjection() {
        #expect(PetTaskProcessRefreshPolicy.fallbackInterval(
            hasRealtimeIdentity: true
        ) == .seconds(2))
        #expect(PetTaskProcessRefreshPolicy.fallbackInterval(
            hasRealtimeIdentity: false
        ) == .seconds(2))
        #expect(PetTaskLiveActivityPollingPolicy.activeInterval == .seconds(2))
    }

    @Test("task reply inspector uses realtime as its primary refresh path")
    func taskReplyInspectorPollingBacksOffWithRealtime() {
        #expect(TaskReplyInspectorPollingPolicy.interval(
            hasActiveRealtimeStream: true
        ) == .seconds(60))
        #expect(TaskReplyInspectorPollingPolicy.interval(
            hasActiveRealtimeStream: false
        ) == .seconds(2))
    }

    @Test("clipboard polling backs off and stays slower in background")
    func clipboardPollingBacksOff() {
        #expect(ClipboardPollingPolicy.interval(
            isApplicationActive: true,
            idlePollCount: 0
        ) == .milliseconds(300))
        #expect(ClipboardPollingPolicy.interval(
            isApplicationActive: true,
            idlePollCount: 20
        ) == .milliseconds(1_500))
        #expect(ClipboardPollingPolicy.interval(
            isApplicationActive: false,
            idlePollCount: 20
        ) == .seconds(3))
    }

    @Test("clipboard payload preparation is bounded and deterministic")
    func clipboardPayloadPreparationIsBounded() {
        let value = "  first\nsecond  "
        let prepared = ClipboardPayloadPreparation.prepare(
            .text(value),
            maximumPayloadBytes: 1_024
        )
        let repeated = ClipboardPayloadPreparation.prepare(
            .text(value),
            maximumPayloadBytes: 1_024
        )

        #expect(prepared?.payload == .text(value))
        #expect(prepared?.preview == "first second")
        #expect(prepared?.hash == repeated?.hash)
        #expect(ClipboardPayloadPreparation.prepare(
            .image(data: Data(repeating: 1, count: 8), pasteboardType: "public.png"),
            maximumPayloadBytes: 4
        ) == nil)
    }

    @Test("clipboard ignores high-confidence credential payloads")
    func clipboardSensitiveContentIsIgnored() {
        #expect(ClipboardSensitiveContentPolicy.shouldIgnore("""
            {"WARNING_BANNER":"DO NOT SHARE this credential", "accessToken":"secret"}
            """))
        #expect(ClipboardSensitiveContentPolicy.shouldIgnore("""
            {"access_token":"secret", "refresh_token":"secret"}
            """))
        #expect(ClipboardSensitiveContentPolicy.shouldIgnore("""
            -----BEGIN OPENSSH PRIVATE KEY-----
            secret
            """))
        #expect(!ClipboardSensitiveContentPolicy.shouldIgnore("""
            Documentation mentioning accessToken without containing a credential payload.
            """))
    }

    @Test("metadata file search has a bounded timeout and result count")
    func metadataFileSearchIsBounded() {
        #expect(MetadataFileSearchPolicy.timeout == .seconds(3))
        #expect(MetadataFileSearchPolicy.maximumResultCount == 50)
    }

    @Test("clipboard thumbnails bound decoded pixels and retained images")
    func clipboardThumbnailsAreBounded() {
        #expect(ClipboardThumbnailPolicy.maximumSourcePixelCount == 64_000_000)
        #expect(ClipboardThumbnailPolicy.maximumDisplayPixelSize == 180)
        #expect(ClipboardThumbnailPolicy.maximumCachedCount == 64)
    }

    @Test("screenshot pasteboard payload is bounded")
    func screenshotPasteboardPayloadIsBounded() {
        #expect(ScreenshotPersistencePolicy.maximumPasteboardBytes == 128 * 1_024 * 1_024)
        #expect(ScreenshotPersistencePolicy.maximumTranslationBytes == 20 * 1_024 * 1_024)
    }

    @Test("media studio reference images are bounded before upload")
    func mediaStudioReferenceImagesAreBounded() {
        #expect(MediaStudioInputImagePolicy.maximumBytes == 20 * 1_024 * 1_024)
        #expect(MediaStudioInputImagePolicy.maximumSourcePixelCount == 64_000_000)
    }

    @Test("task graph polling uses realtime as the primary update path")
    func taskGraphPollingBacksOffWithRealtime() {
        #expect(MessageTaskGraphPollingState.interval(
            isEmptyGraphRetry: true,
            hasActiveRealtimeStream: true
        ) == .milliseconds(600))
        #expect(MessageTaskGraphPollingState.interval(
            isEmptyGraphRetry: false,
            hasActiveRealtimeStream: false
        ) == .seconds(2))
        #expect(MessageTaskGraphPollingState.interval(
            isEmptyGraphRetry: false,
            hasActiveRealtimeStream: true
        ) == .seconds(60))
    }

    @Test("application activation keeps an existing artifact storage coordinator")
    func applicationActivationKeepsArtifactStorageCoordinator() {
        #expect(!AgentArtifactStorageCoordinatorPolicy.shouldStart(
            existingOwnerUserID: "owner",
            requestedOwnerUserID: "owner",
            hasLiveTask: true,
            forceRestart: false
        ))
        #expect(AgentArtifactStorageCoordinatorPolicy.shouldStart(
            existingOwnerUserID: "old-owner",
            requestedOwnerUserID: "new-owner",
            hasLiveTask: true,
            forceRestart: false
        ))
        #expect(AgentArtifactStorageCoordinatorPolicy.shouldStart(
            existingOwnerUserID: "owner",
            requestedOwnerUserID: "owner",
            hasLiveTask: true,
            forceRestart: true
        ))
    }

    @Test("application activation coalesces connector recovery")
    func applicationActivationCoalescesConnectorRecovery() {
        #expect(!LocalConnectorRecoveryPolicy.shouldStart(
            forceReconnect: false,
            hasLiveTask: true,
            secondsSinceLastRecovery: nil
        ))
        #expect(!LocalConnectorRecoveryPolicy.shouldStart(
            forceReconnect: false,
            hasLiveTask: false,
            secondsSinceLastRecovery: 10
        ))
        #expect(LocalConnectorRecoveryPolicy.shouldStart(
            forceReconnect: false,
            hasLiveTask: false,
            secondsSinceLastRecovery: 60
        ))
        #expect(LocalConnectorRecoveryPolicy.shouldStart(
            forceReconnect: true,
            hasLiveTask: true,
            secondsSinceLastRecovery: 1
        ))
    }

    @Test("collapsed task cards normalize and bound long text")
    func collapsedTaskCardTextIsBounded() {
        let input = "  first\n\nsecond   " + String(repeating: "界", count: 240)
        let summary = TeamTodoCardText.collapsedSummary(input, maximumCharacters: 40)

        #expect(!summary.contains("\n"))
        #expect(!summary.contains("  "))
        #expect(summary.count == 41)
        #expect(summary.hasSuffix("…"))
        #expect(TeamTodoCardText.collapsedSummary(" short text ") == "short text")
    }

    @Test("collapsed project directories evict only their cached subtree")
    func collapsedProjectDirectoriesEvictTheirSubtree() {
        let cached = [
            "/project",
            "/project/Sources",
            "/project/Sources/Feature",
            "/project/Tests",
            "/project/SourcesElsewhere",
        ]
        let evicted = cached.filter {
            ProjectDirectoryMemoryPolicy.isCachedPath(
                $0,
                insideSubtree: "/project/Sources"
            )
        }

        #expect(evicted == ["/project/Sources", "/project/Sources/Feature"])
    }

    @Test("project code navigation history remains bounded")
    func projectCodeNavigationHistoryRemainsBounded() {
        var history = Array(0..<200)
        ProjectDirectoryMemoryPolicy.trimNavigationHistory(&history)

        #expect(history.count == ProjectDirectoryMemoryPolicy.maximumNavigationHistory)
        #expect(history.first == 72)
        #expect(history.last == 199)
    }

    @Test("project directory expansion preferences are bounded and root scoped")
    func projectDirectoryExpansionPreferencesAreBounded() {
        let root = "/project"
        var paths = Set((0..<511).map { "\(root)/folder-\($0)" })
        paths.formUnion((0..<20).map { "\(root)/folder-0/deep-\($0)" })
        paths.insert(root)
        paths.insert("/another-project/folder")

        let normalized = ProjectDirectoryExpansionStatePolicy.normalizedPaths(
            paths,
            rootPath: root
        )

        #expect(normalized.count == ProjectDirectoryExpansionStatePolicy.maximumPersistedPaths)
        #expect(!normalized.contains(root))
        #expect(!normalized.contains("/another-project/folder"))
        #expect((0..<511).allSatisfy { normalized.contains("\(root)/folder-\($0)") })

        let encodedRoot = "local://connector/device/workspace/Library/Application%20Support/%E9%A1%B9%E7%9B%AE"
        let decodedChild = "local://connector/device/workspace/Library/Application Support/项目/docs"
        #expect(ProjectDirectoryExpansionStatePolicy.normalizedPaths(
            [decodedChild],
            rootPath: encodedRoot
        ) == [decodedChild])
    }

    @Test("complete directory listings remove only missing direct expanded subtrees")
    func projectDirectoryExpansionRemovesStaleSubtrees() {
        let expanded: Set<String> = [
            "/project/kept",
            "/project/missing",
            "/project/missing/child",
            "/project/kept/deep",
        ]
        let stale = ProjectDirectoryMemoryPolicy.staleExpandedSubtreeRoots(
            expandedPaths: expanded,
            parentPath: "/project",
            availableDirectoryPaths: ["/project/kept"],
            isListingTruncated: false
        )

        #expect(stale == ["/project/missing"])
        #expect(ProjectDirectoryMemoryPolicy.staleExpandedSubtreeRoots(
            expandedPaths: expanded,
            parentPath: "/project",
            availableDirectoryPaths: ["/project/kept"],
            isListingTruncated: true
        ).isEmpty)
    }

    @Test("agent attachment thumbnail plan keeps only newest images within its source budget")
    func agentAttachmentThumbnailPlanIsBoundedAndRecent() {
        func attachment(
            _ id: String,
            size: Int,
            kind: ConversationAttachmentKind = .image
        ) -> ProjectAgentMessageAttachment {
            .init(
                id: id,
                name: "\(id).png",
                mimeType: kind == .image ? "image/png" : "text/plain",
                size: size,
                kind: kind,
                origin: .file
            )
        }

        func message(
            _ id: String,
            createdAt: Int64,
            attachments: [ProjectAgentMessageAttachment]
        ) -> ProjectAgentMessage {
            .init(
                id: id,
                ownerUserID: "owner",
                roomID: "room",
                draft: .init(senderKind: .human, senderID: "owner", content: id),
                rootMessageID: id,
                attachments: attachments,
                createdAtUnixMs: createdAt
            )
        }

        let messages = [
            message("old", createdAt: 1, attachments: [attachment("old-image", size: 4)]),
            message("new", createdAt: 2, attachments: [
                attachment("new-large", size: 7),
                attachment("new-file", size: 1, kind: .file),
                attachment("new-small", size: 3),
            ]),
        ]
        let plan = AgentAttachmentThumbnailCachePolicy.loadPlan(
            messages: messages,
            maximumSourceBytes: 10,
            maximumCount: 2
        )

        #expect(plan.map(\.attachment.id) == ["new-large", "new-small"])
        #expect(AgentAttachmentThumbnailCachePolicy.missingRequests(
            in: plan,
            cachedThumbnailsByID: [:]
        ).map(\.attachment.id) == ["new-large", "new-small"])
    }
}
