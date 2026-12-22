import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentGroupChatScheduler {
    /// Drains all currently reachable deliveries in one project. Each round first claims at most
    /// one delivery per Agent, then runs different Agents concurrently. Waiting for the round to
    /// finish before claiming again preserves per-Agent serialization while re-reading the member
    /// queue lets an Agent's `@mention` wake another Agent without server polling.
    public func drainProject(
        ownerUserID: String,
        projectID: String,
        maximumRuns: Int = 32
    ) async throws -> [DeliveryAttemptReceipt] {
        guard maximumRuns > 0 else { return [] }
        let store = try await service.store()
        guard let room = try await store.activeRoom(
            ownerUserID: ownerUserID,
            projectID: projectID
        ) else { throw AgentGroupChatError.notFound }

        return try await drain(
            store: store,
            ownerUserID: ownerUserID,
            room: room,
            maximumRuns: maximumRuns
        )
    }

    /// Drains one durable conversation, whether it is a project team or a private chat.
    public func drainConversation(
        ownerUserID: String,
        roomID: String,
        maximumRuns: Int = 32
    ) async throws -> [DeliveryAttemptReceipt] {
        guard maximumRuns > 0 else { return [] }
        let store = try await service.store()
        guard let room = try await store.room(ownerUserID: ownerUserID, roomID: roomID),
              room.status == .active else {
            throw AgentGroupChatError.notFound
        }
        guard try await store.hasPendingDeliveries(
            ownerUserID: ownerUserID,
            roomID: roomID,
            lane: .manager
        ) else { return [] }
        return try await drain(
            store: store,
            ownerUserID: ownerUserID,
            room: room,
            maximumRuns: maximumRuns
        )
    }

    /// Drains only the communication/manager lane for one conversation. This intentionally does
    /// not acquire the account-wide executor recovery lease: durable lane constraints prevent a
    /// duplicate claim, while new Human messages remain responsive during long project Todos.
    public func drainCommunication(
        ownerUserID: String,
        roomID: String,
        maximumRuns: Int = 32
    ) async throws -> [DeliveryAttemptReceipt] {
        guard maximumRuns > 0 else { return [] }
        let store = try await service.store()
        guard let room = try await store.room(ownerUserID: ownerUserID, roomID: roomID),
              room.status == .active else {
            throw AgentGroupChatError.notFound
        }
        return try await drain(
            store: store,
            ownerUserID: ownerUserID,
            room: room,
            maximumRuns: maximumRuns,
            lane: .manager
        )
    }

    /// Drains manager lanes across every active team and private conversation without waiting for
    /// executor recovery. The background heartbeat uses this path so communication does not depend
    /// on which conversation, if any, is currently visible in the UI.
    public func drainCommunications(
        ownerUserID: String,
        maximumRuns: Int = 64
    ) async throws -> [DeliveryAttemptReceipt] {
        guard maximumRuns > 0 else { return [] }
        let store = try await service.store()
        _ = try await store.quarantineNeedsReviewManagerDeliveries(
            ownerUserID: ownerUserID,
            nowUnixMs: now()
        )
        guard try await store.hasOutstandingDeliveries(ownerUserID: ownerUserID, lane: .manager) else {
            return []
        }
        let recovered = try await recoverInterruptedRuns(
            store: store, ownerUserID: ownerUserID, maximumRuns: 1, lane: .manager
        )
        let fresh = try await drainAccountQueue(
            store: store,
            ownerUserID: ownerUserID,
            maximumRuns: maximumRuns - recovered.count,
            lane: .manager
        )
        return recovered + fresh
    }

    /// Drains all account-owned conversations so a Relay message that opens another private
    /// conversation is delivered without requiring that destination to be visible in the UI.
    public func drainAccount(
        ownerUserID: String,
        maximumRuns: Int = 64
    ) async throws -> [DeliveryAttemptReceipt] {
        guard maximumRuns > 0 else { return [] }
        try Task.checkCancellation()
        return try await drainAccountPass(
            ownerUserID: ownerUserID,
            maximumRuns: maximumRuns
        )
    }

    func drainAccountPass(
        ownerUserID: String,
        maximumRuns: Int
    ) async throws -> [DeliveryAttemptReceipt] {
        let store = try await service.store()
        guard try await store.hasOutstandingDeliveries(ownerUserID: ownerUserID) else {
            return []
        }
        let hasInterruptedRuns = try await store.listInterruptedRuns(
            ownerUserID: ownerUserID,
            limit: 1,
            dueAtUnixMs: now()
        ).isEmpty == false
        let hasFreshDeliveries = try await store.hasPendingDeliveries(ownerUserID: ownerUserID)
        if maximumRuns > 1, hasInterruptedRuns, hasFreshDeliveries {
            let recoveryBudget = max(1, maximumRuns / 2)
            let freshBudget = maximumRuns - recoveryBudget
            var recovered: [DeliveryAttemptReceipt] = []
            var fresh: [DeliveryAttemptReceipt] = []
            var firstError: Error?
            await withTaskGroup(of: AccountPassCompletion.self) { group in
                group.addTask {
                    do {
                        return .recovered(try await recoverInterruptedRuns(
                            store: store,
                            ownerUserID: ownerUserID,
                            maximumRuns: recoveryBudget
                        ))
                    } catch {
                        return .failed(error)
                    }
                }
                group.addTask {
                    do {
                        return .fresh(try await drainAccountQueue(
                            store: store,
                            ownerUserID: ownerUserID,
                            maximumRuns: freshBudget,
                            lane: nil
                        ))
                    } catch {
                        return .failed(error)
                    }
                }
                for await completion in group {
                    switch completion {
                    case let .recovered(receipts):
                        recovered = receipts
                    case let .fresh(receipts):
                        fresh = receipts
                    case let .failed(error):
                        if firstError == nil { firstError = error }
                    }
                }
            }
            if let firstError { throw firstError }

            var results = recovered + fresh
            if results.count < maximumRuns {
                results.append(contentsOf: try await recoverInterruptedRuns(
                    store: store,
                    ownerUserID: ownerUserID,
                    maximumRuns: maximumRuns - results.count
                ))
            }
            if results.count < maximumRuns {
                results.append(contentsOf: try await drainAccountQueue(
                    store: store,
                    ownerUserID: ownerUserID,
                    maximumRuns: maximumRuns - results.count,
                    lane: nil
                ))
            }
            return results
        }
        var results = try await recoverInterruptedRuns(
            store: store,
            ownerUserID: ownerUserID,
            maximumRuns: maximumRuns
        )
        if results.count < maximumRuns {
            results.append(contentsOf: try await drainAccountQueue(
                store: store,
                ownerUserID: ownerUserID,
                maximumRuns: maximumRuns - results.count,
                lane: nil
            ))
        }
        return results
    }

    private enum AccountPassCompletion: @unchecked Sendable {
        case recovered([DeliveryAttemptReceipt])
        case fresh([DeliveryAttemptReceipt])
        case failed(Error)
    }

    func drainAccountQueue(
        store: PostgresAgentGroupChatStore,
        ownerUserID: String,
        maximumRuns: Int,
        lane: LocalAgentRunLane?
    ) async throws -> [DeliveryAttemptReceipt] {
        guard maximumRuns > 0,
              try await store.hasPendingDeliveries(
                  ownerUserID: ownerUserID,
                  lane: lane
              ) else {
            return []
        }
        let executionPriority: LocalAgentExecutionPriority = lane == .manager
            ? .interactive
            : .background
        var claimContext = try await accountDrainClaimContext(
            store: store,
            ownerUserID: ownerUserID
        )
        return try await withThrowingTaskGroup(
            of: ScheduledWorkCompletion.self,
            returning: [DeliveryAttemptReceipt].self
        ) { group in
            var completed: [OrderedDeliveryAttemptReceipt] = []
            var inFlightCount = 0
            var nextOrder = 0
            var nextAgentIndex = 0
            var shouldSchedule = true
            var firstError: Error?

            while inFlightCount > 0
                    || (shouldSchedule
                        && !Task.isCancelled
                        && completed.count < maximumRuns) {
                var exhaustedAgentIDs = Set<String>()
                while shouldSchedule,
                      !Task.isCancelled,
                      !claimContext.agentIDs.isEmpty,
                      exhaustedAgentIDs.count < claimContext.agentIDs.count,
                      completed.count + inFlightCount < maximumRuns {
                    let agentID = claimContext.agentIDs[
                        nextAgentIndex % claimContext.agentIDs.count
                    ]
                    nextAgentIndex = (nextAgentIndex + 1) % claimContext.agentIDs.count
                    guard !exhaustedAgentIDs.contains(agentID) else { continue }
                    do {
                        try await runtime.checkExecutionAdmission()
                    } catch {
                        if firstError == nil { firstError = error }
                        shouldSchedule = false
                        break
                    }
                    let executionPermit: LocalAgentExecutionPermit?
                    if inFlightCount == 0 {
                        executionPermit = await executionGovernor.acquire(
                            priority: executionPriority
                        )
                    } else {
                        executionPermit = await executionGovernor.tryAcquire()
                    }
                    guard let executionPermit else { break }
                    if Task.isCancelled {
                        await executionPermit.releaseAndWait()
                        shouldSchedule = false
                        break
                    }
                    let delivery: ProjectAgentDelivery?
                    do {
                        if let lane {
                            delivery = try await store.claimNextDelivery(
                                ownerUserID: ownerUserID,
                                agentID: agentID,
                                lane: lane,
                                nowUnixMs: now()
                            )
                        } else {
                            delivery = try await store.claimNextDelivery(
                                ownerUserID: ownerUserID,
                                agentID: agentID,
                                nowUnixMs: now()
                            )
                        }
                    } catch {
                        await executionPermit.releaseAndWait()
                        if firstError == nil { firstError = error }
                        shouldSchedule = false
                        break
                    }
                    guard let delivery else {
                        await executionPermit.releaseAndWait()
                        exhaustedAgentIDs.insert(agentID)
                        continue
                    }
                    do {
                        let room: ProjectAgentRoom
                        if let known = claimContext.roomByID[delivery.roomID] {
                            room = known
                        } else if let loaded = try await store.room(
                            ownerUserID: ownerUserID,
                            roomID: delivery.roomID
                        ) {
                            room = loaded
                            claimContext.roomByID[loaded.id] = loaded
                        } else {
                            throw AgentGroupChatError.notFound
                        }
                        let key = Self.memberKey(roomID: room.id, agentID: agentID)
                        let member: ProjectAgentRoomMember
                        if let known = claimContext.memberByRoomAndAgent[key] {
                            member = known
                        } else if let loaded = try await store.listMembers(
                            ownerUserID: ownerUserID,
                            roomID: room.id
                        ).first(where: { $0.agentID == agentID && $0.status == .active }) {
                            member = loaded
                            claimContext.memberByRoomAndAgent[key] = loaded
                        } else {
                            throw AgentGroupChatError.notMember
                        }
                        let work = ClaimedWork(
                            order: nextOrder,
                            room: room,
                            member: member,
                            delivery: delivery,
                            executionPermit: executionPermit
                        )
                        nextOrder += 1
                        guard let prepared = try await prepareClaimedWork(
                            work,
                            store: store,
                            ownerUserID: ownerUserID
                        ) else {
                            exhaustedAgentIDs.insert(agentID)
                            continue
                        }
                        inFlightCount += 1
                        group.addTask {
                            .finished(await runPreparedClaimedWork(
                                prepared,
                                store: store,
                                ownerUserID: ownerUserID
                            ))
                        }
                    } catch {
                        await executionPermit.releaseAndWait()
                        if firstError == nil { firstError = error }
                        shouldSchedule = false
                        break
                    }
                }

                guard inFlightCount > 0 else { break }
                guard let completion = try await group.next() else { break }
                inFlightCount -= 1
                switch completion {
                case let .finished(receipt):
                    if let receipt { completed.append(receipt) }
                case let .failed(error):
                    if firstError == nil { firstError = error }
                    shouldSchedule = false
                }
                if shouldSchedule, !Task.isCancelled {
                    do {
                        guard try await store.hasPendingDeliveries(
                            ownerUserID: ownerUserID,
                            lane: lane
                        ) else {
                            shouldSchedule = false
                            continue
                        }
                        claimContext = try await accountDrainClaimContext(
                            store: store,
                            ownerUserID: ownerUserID
                        )
                        if !claimContext.agentIDs.isEmpty {
                            nextAgentIndex %= claimContext.agentIDs.count
                        } else {
                            nextAgentIndex = 0
                        }
                    } catch {
                        if firstError == nil { firstError = error }
                        shouldSchedule = false
                    }
                }
            }

            if let firstError { throw firstError }
            completed.sort { $0.order < $1.order }
            return completed.map(\.receipt)
        }
    }

    private struct AccountDrainClaimContext {
        var roomByID: [String: ProjectAgentRoom]
        var memberByRoomAndAgent: [String: ProjectAgentRoomMember]
        var agentIDs: [String]
    }

    private func accountDrainClaimContext(
        store: PostgresAgentGroupChatStore,
        ownerUserID: String
    ) async throws -> AccountDrainClaimContext {
        let teams = try await store.listRooms(ownerUserID: ownerUserID, includeArchived: false)
        let directs = try await store.listDirectConversations(
            ownerUserID: ownerUserID,
            includeArchived: false
        )
        let roomByID = Dictionary(uniqueKeysWithValues: (teams + directs).map { ($0.id, $0) })
        var memberByRoomAndAgent: [String: ProjectAgentRoomMember] = [:]
        var agentIDs: [String] = []
        var seenAgentIDs = Set<String>()
        for member in try await store.listActiveMembers(ownerUserID: ownerUserID) {
            guard roomByID[member.roomID] != nil else { continue }
            memberByRoomAndAgent[Self.memberKey(
                roomID: member.roomID,
                agentID: member.agentID
            )] = member
            if seenAgentIDs.insert(member.agentID).inserted {
                agentIDs.append(member.agentID)
            }
        }
        return .init(
            roomByID: roomByID,
            memberByRoomAndAgent: memberByRoomAndAgent,
            agentIDs: agentIDs
        )
    }

    enum ScheduledWorkCompletion: @unchecked Sendable {
        case finished(OrderedDeliveryAttemptReceipt?)
        case failed(Error)
    }

    func drain(
        store: PostgresAgentGroupChatStore,
        ownerUserID: String,
        room: ProjectAgentRoom,
        maximumRuns: Int,
        lane: LocalAgentRunLane? = nil
    ) async throws -> [DeliveryAttemptReceipt] {
        guard maximumRuns > 0,
              try await store.hasPendingDeliveries(
                  ownerUserID: ownerUserID,
                  roomID: room.id,
                  lane: lane
              ) else {
            return []
        }
        let executionPriority: LocalAgentExecutionPriority = lane == .manager
            ? .interactive
            : .background
        var members = try await store.listMembers(ownerUserID: ownerUserID, roomID: room.id)
        return try await withThrowingTaskGroup(
            of: ScheduledWorkCompletion.self,
            returning: [DeliveryAttemptReceipt].self
        ) { group in
            var completed: [OrderedDeliveryAttemptReceipt] = []
            var inFlightCount = 0
            var nextOrder = 0
            var nextMemberIndex = 0
            var shouldSchedule = true
            var firstError: Error?

            while inFlightCount > 0
                    || (shouldSchedule
                        && !Task.isCancelled
                        && completed.count < maximumRuns) {
                var exhaustedAgentIDs = Set<String>()
                while shouldSchedule,
                      !Task.isCancelled,
                      !members.isEmpty,
                      exhaustedAgentIDs.count < members.count,
                      completed.count + inFlightCount < maximumRuns {
                    let member = members[nextMemberIndex % members.count]
                    nextMemberIndex = (nextMemberIndex + 1) % members.count
                    guard !exhaustedAgentIDs.contains(member.agentID) else { continue }
                    do {
                        try await runtime.checkExecutionAdmission()
                    } catch {
                        if firstError == nil { firstError = error }
                        shouldSchedule = false
                        break
                    }
                    let executionPermit: LocalAgentExecutionPermit?
                    if inFlightCount == 0 {
                        executionPermit = await executionGovernor.acquire(
                            priority: executionPriority
                        )
                    } else {
                        executionPermit = await executionGovernor.tryAcquire()
                    }
                    guard let executionPermit else { break }
                    if Task.isCancelled {
                        await executionPermit.releaseAndWait()
                        shouldSchedule = false
                        break
                    }
                    let delivery: ProjectAgentDelivery?
                    do {
                        if let lane {
                            delivery = try await store.claimNextDelivery(
                                ownerUserID: ownerUserID,
                                roomID: room.id,
                                agentID: member.agentID,
                                lane: lane,
                                nowUnixMs: now()
                            )
                        } else {
                            delivery = try await store.claimNextDelivery(
                                ownerUserID: ownerUserID,
                                roomID: room.id,
                                agentID: member.agentID,
                                nowUnixMs: now()
                            )
                        }
                    } catch {
                        await executionPermit.releaseAndWait()
                        if firstError == nil { firstError = error }
                        shouldSchedule = false
                        break
                    }
                    guard let delivery else {
                        await executionPermit.releaseAndWait()
                        exhaustedAgentIDs.insert(member.agentID)
                        continue
                    }
                    let work = ClaimedWork(
                        order: nextOrder,
                        room: room,
                        member: member,
                        delivery: delivery,
                        executionPermit: executionPermit
                    )
                    nextOrder += 1
                    do {
                        guard let prepared = try await prepareClaimedWork(
                            work,
                            store: store,
                            ownerUserID: ownerUserID
                        ) else {
                            exhaustedAgentIDs.insert(member.agentID)
                            continue
                        }
                        inFlightCount += 1
                        group.addTask {
                            .finished(await runPreparedClaimedWork(
                                prepared,
                                store: store,
                                ownerUserID: ownerUserID
                            ))
                        }
                    } catch {
                        if firstError == nil { firstError = error }
                        shouldSchedule = false
                        break
                    }
                }

                guard inFlightCount > 0 else { break }
                guard let completion = try await group.next() else { break }
                inFlightCount -= 1
                switch completion {
                case let .finished(receipt):
                    if let receipt { completed.append(receipt) }
                case let .failed(error):
                    if firstError == nil { firstError = error }
                    shouldSchedule = false
                }
                if shouldSchedule, !Task.isCancelled {
                    do {
                        guard try await store.hasPendingDeliveries(
                            ownerUserID: ownerUserID,
                            roomID: room.id,
                            lane: lane
                        ) else {
                            shouldSchedule = false
                            continue
                        }
                        members = try await store.listMembers(
                            ownerUserID: ownerUserID,
                            roomID: room.id
                        )
                        if !members.isEmpty {
                            nextMemberIndex %= members.count
                        } else {
                            nextMemberIndex = 0
                        }
                    } catch {
                        if firstError == nil { firstError = error }
                        shouldSchedule = false
                    }
                }
            }

            if let firstError { throw firstError }
            completed.sort { $0.order < $1.order }
            return completed.map(\.receipt)
        }
    }

    private struct PreparedClaimedWork: Sendable {
        let work: ClaimedWork
        let todoID: String?
        let cancellationHandle: LocalAgentExecutorCancellationHandle?
    }

    /// Registers scheduler ownership and executor cancellation before any model task starts. A
    /// manager launched in the same rolling-window fill can therefore cancel its executor even if
    /// the manager reaches `todo_update` before the executor child receives CPU time.
    private func prepareClaimedWork(
        _ work: ClaimedWork,
        store: PostgresAgentGroupChatStore,
        ownerUserID: String
    ) async throws -> PreparedClaimedWork? {
        do {
            let todoID: String?
            if work.delivery.lane == .executor,
               let candidateTodoID = work.delivery.todoID {
                let todos = try await store.todos(
                    ownerUserID: ownerUserID,
                    todoIDs: [candidateTodoID]
                )
                todoID = todos[candidateTodoID]?.agentID == work.delivery.targetAgentID
                    ? candidateTodoID
                    : nil
            } else {
                todoID = nil
            }
            let handle = todoID == nil ? nil : LocalAgentExecutorCancellationHandle()
            let ownership = await activeDeliveryRegistry.acquire(
                deliveryID: work.delivery.id, ownerUserID: ownerUserID,
                agentID: work.delivery.targetAgentID, lane: work.delivery.lane
            )
            guard ownership == .acquired else {
                if ownership == .managerActive {
                    try await store.deferUnstartedManagerDelivery(
                        ownerUserID: ownerUserID, deliveryID: work.delivery.id
                    )
                }
                await work.executionPermit.releaseAndWait()
                return nil
            }
            if let todoID, let handle {
                await executorTaskRegistry.register(todoID: todoID, handle: handle)
            }
            return .init(work: work, todoID: todoID, cancellationHandle: handle)
        } catch {
            await work.executionPermit.releaseAndWait()
            throw error
        }
    }

    private func runPreparedClaimedWork(
        _ prepared: PreparedClaimedWork,
        store: PostgresAgentGroupChatStore,
        ownerUserID: String
    ) async -> OrderedDeliveryAttemptReceipt {
        let work = prepared.work
        let task: Task<OrderedDeliveryAttemptReceipt, Never> = Task {
            let receipt: DeliveryAttemptReceipt
            do {
                receipt = try await runClaimedDeliveryHandlingFailure(
                    store: store,
                    ownerUserID: ownerUserID,
                    projectID: work.room.projectID,
                    room: work.room,
                    member: work.member,
                    delivery: work.delivery
                )
            } catch {
                receipt = .init(
                    deliveryID: work.delivery.id,
                    agentID: work.delivery.targetAgentID,
                    outcome: .failed,
                    detail: Self.failureDetail(error)
                )
            }
            return OrderedDeliveryAttemptReceipt(order: work.order, receipt: receipt)
        }
        prepared.cancellationHandle?.install { task.cancel() }
        let completed = await task.value
        await activeDeliveryRegistry.unregister(deliveryID: completed.receipt.deliveryID)
        if let todoID = prepared.todoID,
           let handle = prepared.cancellationHandle {
            await executorTaskRegistry.unregister(todoID: todoID, handle: handle)
        }
        await work.executionPermit.releaseAndWait()
        await service.publishChange(.init(
            ownerUserID: ownerUserID,
            roomID: work.room.id,
            agentID: work.delivery.targetAgentID,
            kind: .roomUpdated
        ))
        await publishTodoWakeupChange(store: store, delivery: work.delivery)
        return completed
    }

    static func memberKey(roomID: String, agentID: String) -> String {
        "\(roomID)\u{0}\(agentID)"
    }
}
