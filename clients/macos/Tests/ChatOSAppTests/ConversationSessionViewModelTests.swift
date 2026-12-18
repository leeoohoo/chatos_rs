import ChatOSCore
import ChatOSConnector
import Combine
import Foundation
import XCTest
@testable import ChatOSApp

@MainActor
final class ConversationSessionViewModelTests: XCTestCase {
    func testAttachmentLoaderRejectsOversizedFileBeforeReadingContents() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("conversation-oversized-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(20 * 1_024 * 1_024 + 1))
        try handle.close()

        let result = ConversationSessionViewModel.loadAttachmentFiles([url])

        XCTAssertTrue(result.attachments.isEmpty)
        XCTAssertEqual(result.errors.count, 1)
    }

    func testAttachmentLoaderBoundsAggregateBytesBeforeRetainingAllFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("conversation-aggregate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.bin")
        let second = directory.appendingPathComponent("second.bin")
        for url in [first, second] {
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(12 * 1_024 * 1_024))
            try handle.close()
        }

        let result = ConversationSessionViewModel.loadAttachmentFiles([first, second])

        XCTAssertEqual(result.attachments.count, 1)
        XCTAssertLessThanOrEqual(
            result.attachments.reduce(0) { $0 + $1.size },
            ConversationSessionViewModel.maximumAttachmentBytes
        )
        XCTAssertEqual(result.errors, ["附件总大小不能超过 20 MB"])
    }

    func testAttachmentLoaderInspectsAtMostMaximumAttachmentCount() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("conversation-count-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try (0..<25).map { index in
            let url = directory.appendingPathComponent("\(index).txt")
            try Data("x".utf8).write(to: url)
            return url
        }

        let result = ConversationSessionViewModel.loadAttachmentFiles(urls)

        XCTAssertEqual(result.attachments.count, ConversationSessionViewModel.maximumAttachmentCount)
        XCTAssertEqual(result.errors, ["单次最多添加 20 个附件"])
    }

    func testTimelineObservationIgnoresUnrelatedConversationUpdates() async throws {
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore()
        )
        try await Task.sleep(for: .milliseconds(50))
        var timelineUpdateCount = 0
        let timelineCancellable = viewModel.timelineObservationState.objectWillChange.sink {
            timelineUpdateCount += 1
        }
        let initialRevision = viewModel.timelineObservationState.revision

        viewModel.isSending = true
        viewModel.sendError = "send failed"
        viewModel.historyError = "history failed"
        viewModel.runtimeSettingsError = "settings failed"

        XCTAssertEqual(timelineUpdateCount, 0)
        XCTAssertEqual(viewModel.timelineObservationState.revision, initialRevision)

        viewModel.focus(turnID: "turn-1", promptID: nil, taskID: nil, runID: nil)

        XCTAssertEqual(timelineUpdateCount, 1)
        XCTAssertEqual(viewModel.timelineObservationState.revision, initialRevision + 1)
        withExtendedLifetime(timelineCancellable) {}
    }

    func testComposerDraftPublishesOnlyComposerStateUpdates() async throws {
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore()
        )
        try await Task.sleep(for: .milliseconds(50))
        var conversationUpdateCount = 0
        var composerUpdateCount = 0
        let conversationCancellable = viewModel.objectWillChange.sink {
            conversationUpdateCount += 1
        }
        let composerCancellable = viewModel.composerState.objectWillChange.sink {
            composerUpdateCount += 1
        }
        let initialTimelineBuildCount = viewModel.timelineItemsBuildCount

        for index in 1 ... 200 {
            viewModel.draft = String(repeating: "x", count: index)
        }

        XCTAssertEqual(viewModel.composerState.draft.count, 200)
        XCTAssertEqual(conversationUpdateCount, 0)
        XCTAssertEqual(composerUpdateCount, 200)
        XCTAssertEqual(viewModel.timelineItemsBuildCount, initialTimelineBuildCount)
        withExtendedLifetime((conversationCancellable, composerCancellable)) {}
    }

    func testComposerAttachmentStateDoesNotPublishConversationUpdates() async throws {
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore()
        )
        try await Task.sleep(for: .milliseconds(50))
        var conversationUpdateCount = 0
        var composerUpdateCount = 0
        let conversationCancellable = viewModel.objectWillChange.sink {
            conversationUpdateCount += 1
        }
        let composerCancellable = viewModel.composerState.objectWillChange.sink {
            composerUpdateCount += 1
        }

        viewModel.addLongPastedText("attachment content")
        viewModel.attachmentError = "failed"

        XCTAssertEqual(viewModel.composerState.attachments.count, 1)
        XCTAssertEqual(viewModel.composerState.attachmentError, "failed")
        XCTAssertEqual(conversationUpdateCount, 0)
        XCTAssertEqual(composerUpdateCount, 3)
        withExtendedLifetime((conversationCancellable, composerCancellable)) {}
    }

    func testComposerCapabilitySelectionIsForwardedAndClearedAfterSend() async throws {
        let commandService = ConversationCommandServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            commandService: commandService
        )
        viewModel.draft = "帮我整理成一份正式文档"
        viewModel.selectedCapability = .plugin(
            key: "document-plugin",
            componentKey: "document-mcp",
            displayName: "Document"
        )

        viewModel.sendDraft()

        try await waitUntil {
            await commandService.commands().count == 1 && !viewModel.isSending
        }
        let commands = await commandService.commands()
        let command = try XCTUnwrap(commands.first)
        XCTAssertEqual(
            command.explicitCapabilitySelection,
            .plugin(key: "document-plugin", componentKey: "document-mcp", displayName: "Document")
        )
        XCTAssertNil(viewModel.selectedCapability)
    }

    func testSendingInvalidatesPendingAttachmentImports() async throws {
        let commandService = ConversationCommandServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            commandService: commandService
        )
        viewModel.draft = "先发送当前内容"
        let staleToken = viewModel.attachmentImportState.begin()
        let fileTaskID = UUID()
        let imageTaskID = UUID()
        viewModel.attachmentFileLoadTasks[fileTaskID] = Task {
            try? await Task.sleep(for: .seconds(10))
        }
        viewModel.pastedImageNormalizationTasks[imageTaskID] = Task {
            try? await Task.sleep(for: .seconds(10))
        }

        viewModel.sendDraft()

        XCTAssertFalse(viewModel.attachmentImportState.accepts(staleToken))
        XCTAssertTrue(viewModel.attachmentFileLoadTasks.isEmpty)
        XCTAssertTrue(viewModel.pastedImageNormalizationTasks.isEmpty)
        try await waitUntil {
            await commandService.commands().count == 1 && !viewModel.isSending
        }
    }

    func testRuntimeUnavailableRecoversSendAndRejectsLateHostResponse() async throws {
        let commandService = ConversationCommandServiceStub(delayNewTurn: true)
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            commandService: commandService
        )
        viewModel.draft = "需要重新发送的内容"

        viewModel.sendDraft()
        try await waitUntil {
            let hasDelayedNewTurn = await commandService.hasDelayedNewTurn()
            return hasDelayedNewTurn && viewModel.turns.count == 1
        }
        viewModel.localAgentRuntimeDidBecomeUnavailable()
        try await waitUntil {
            !viewModel.isSending && viewModel.turns.isEmpty
        }

        XCTAssertEqual(viewModel.draft, "需要重新发送的内容")
        XCTAssertEqual(viewModel.sendError, "任务组件连接已中断，请重新发送。")
        viewModel.draft = "用户后来输入的内容"

        await commandService.resumeDelayedNewTurn()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(viewModel.draft, "用户后来输入的内容")
        XCTAssertTrue(viewModel.turns.isEmpty)
        XCTAssertFalse(viewModel.isSending)
    }

    func testInactiveGuidanceFallsBackToNewTurnWithinSameSendLifecycle() async throws {
        let commandService = ConversationCommandServiceStub(
            rejectGuidanceAsInactive: true
        )
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [ConversationRemoteServiceStub.turn(revision: 1)],
            historyStore: ConversationHistoryStore(),
            commandService: commandService
        )
        viewModel.draft = "改用新消息继续"

        viewModel.sendDraft()
        try await waitUntil {
            await commandService.commands().count == 2 && !viewModel.isSending
        }

        let commands = await commandService.commands()
        XCTAssertEqual(commands.first?.turnID, "turn-1")
        XCTAssertNotEqual(commands.last?.turnID, "turn-1")
        XCTAssertEqual(commands.last?.content, "改用新消息继续")
        XCTAssertNil(viewModel.sendLifecycleState.activeToken)
    }

    func testReconnectReconcileRefreshesConversationHistory() async throws {
        let remoteService = ConversationRemoteServiceStub()
        let realtimeService = ConversationRealtimeServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            remoteService: remoteService,
            realtimeService: realtimeService
        )
        viewModel.activate()

        try await waitUntil {
            let hasSubscriber = await realtimeService.hasSubscriber(sessionID: "session-1")
            return viewModel.turns.first?.revision == 1
                && !viewModel.isRefreshing
                && hasSubscriber
        }

        await realtimeService.yield(
            ConversationRealtimeSignal(
                eventID: "reconcile-1",
                eventSequence: 0,
                sessionID: "session-1",
                turnID: nil,
                kind: .reconcile,
                eventName: "conversation.reconcile",
                timestamp: "2026-09-03T08:00:00Z"
            )
        )

        try await waitUntil {
            viewModel.turns.first?.revision == 2
                && viewModel.turns.first?.finalAssistantMessage?.text == "任务已完成"
        }

        let requestedSessionIDs = await remoteService.requestedSessionIDs()
        XCTAssertEqual(requestedSessionIDs, ["session-1", "session-1"])
    }

    func testLiveTaskCardStartsAndCompletesWhileRemoteHistoryIsBlocked() async throws {
        let history = LiveConversationHistoryStub()
        let realtime = ConversationRealtimeServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            remoteService: history,
            realtimeService: realtime
        )
        viewModel.activate()
        defer {
            viewModel.deactivate()
            Task { await history.releaseRemoteHistory() }
        }
        try await waitUntil {
            let remoteIsBlocked = await history.isRemoteHistoryBlocked()
            let subscribed = await realtime.hasSubscriber(sessionID: "session-1")
            return remoteIsBlocked && subscribed
        }

        var signal = Self.reconcileSignal(id: "task-started")
        signal.localHistoryTurnIDs = ["turn-1"]
        await realtime.yield(signal)
        try await waitUntil {
            viewModel.turns.first?.assistantReplies.first?.taskCallback?.status == "running"
        }

        await history.completeTask()
        signal.eventID = "task-completed"
        await realtime.yield(signal)
        try await waitUntil {
            viewModel.turns.first?.assistantReplies.first?.taskCallback?.status == "completed"
        }
        let targetQueries = await history.targetQueries()
        XCTAssertEqual(targetQueries, [["turn-1"], ["turn-1"]])

        await history.releaseRemoteHistory()
        try await waitUntil { viewModel.hasOlder }
        XCTAssertEqual(viewModel.turns.first?.assistantReplies.map(\.id), ["task-card"])
        XCTAssertEqual(viewModel.turns.first?.assistantReplies.first?.taskCallback?.status, "completed")
    }

    func testRealtimeResubscribesWhenStreamEnds() async throws {
        let realtime = ConversationRealtimeServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            realtimeService: realtime
        )
        viewModel.activate()
        defer { viewModel.deactivate() }
        try await waitUntil { await realtime.hasSubscriber(sessionID: "session-1") }
        await realtime.finish(sessionID: "session-1")
        try await waitUntil { await realtime.subscriptionCount() == 2 }
    }

    func testRealtimeReconcileRefreshesSilently() async throws {
        let remoteService = ConversationRemoteServiceStub()
        let realtimeService = ConversationRealtimeServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            remoteService: remoteService,
            realtimeService: realtimeService
        )
        viewModel.activate()

        try await waitUntil {
            await remoteService.requestCount() == 1 && !viewModel.isRefreshing
        }
        await remoteService.setFetchDelay(milliseconds: 300)

        await realtimeService.yield(Self.reconcileSignal(id: "reconcile-silent"))

        try await waitUntil {
            await remoteService.requestCount() == 2
        }
        XCTAssertFalse(viewModel.isRefreshing)
    }

    func testRealtimeSignalsAreCoalescedIntoOneRefresh() async throws {
        let remoteService = ConversationRemoteServiceStub()
        let realtimeService = ConversationRealtimeServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            remoteService: remoteService,
            realtimeService: realtimeService
        )
        viewModel.activate()

        try await waitUntil {
            let hasSubscriber = await realtimeService.hasSubscriber(sessionID: "session-1")
            return await remoteService.requestCount() == 1
                && !viewModel.isRefreshing
                && hasSubscriber
        }

        await realtimeService.yield(Self.reconcileSignal(id: "reconcile-1"))
        await realtimeService.yield(Self.reconcileSignal(id: "reconcile-2"))
        await realtimeService.yield(Self.reconcileSignal(id: "reconcile-3"))

        try await waitUntil {
            await remoteService.requestCount() == 2
        }
        try await Task.sleep(for: .milliseconds(350))
        let requestCount = await remoteService.requestCount()
        XCTAssertEqual(requestCount, 2)
    }

    func testUnchangedSnapshotDoesNotPublishViewUpdates() async throws {
        let turn = ConversationRemoteServiceStub.turn(revision: 1)
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [turn],
            historyStore: ConversationHistoryStore()
        )

        try await waitUntil { viewModel.turns == [turn] }
        try await Task.sleep(for: .milliseconds(50))
        var updateCount = 0
        let cancellable = viewModel.objectWillChange.sink {
            updateCount += 1
        }

        await viewModel.refreshSnapshot()

        XCTAssertEqual(updateCount, 0)
        withExtendedLifetime(cancellable) {}
    }
}
