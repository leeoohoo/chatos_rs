@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

actor PlatformToolHostStub: LocalAgentHostClientServicing {
    enum Mode {
        case idle
        case oneSideEffectingClaim
        case preflightDeniedClaim
        case onePendingApproval
        case renewingClaim(renewalAccepted: Bool)
        case renewingClaimAfterTransientFailures(Int)
        case eventDrivenClaim
        case terminalEvent(String)
        case concurrentClaims(Int)
        case staggeredClaims
        case delayedClaim(emptyAttempts: Int)
    }

    private let mode: Mode
    private var didClaim = false
    private var commands: [Data] = []
    private var renewals = 0
    private var commits = 0
    private var claimAttempts = 0
    private var eventDelivered = false
    private var eventListRequests = 0
    private var concurrentClaimCount = 0
    private var staggeredClaimAvailable = false
    private var holdingCursor = false
    private var holdingClaims = false
    private var failRefill = false

    func holdCursor(_ value: Bool) { holdingCursor = value }
    func holdClaims(_ value: Bool) { holdingClaims = value }
    func failNextRefill() { failRefill = true }

    private let toolName: String
    init(mode: Mode, toolName: String = "write_local_state") {
        self.toolName = toolName
        self.mode = mode
    }

    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func request(command: Data) async throws -> Data {
        commands.append(command)
        let object = try JSONSerialization.jsonObject(with: command) as? [String: Any]
        switch object?["type"] as? String {
        case "get_event_cursor":
            guard supportsEventStream else {
                throw CocoaError(.featureUnsupported)
            }
            while holdingCursor { try await Task.sleep(for: .milliseconds(5)) }
            return try json(["type": "event_cursor", "cursor": 0])
        case "wait_events":
            guard supportsEventStream else {
                throw CocoaError(.featureUnsupported)
            }
            eventListRequests += 1
            guard !eventDelivered else {
                try await Task.sleep(for: .milliseconds(50))
                return try json(["type": "events", "events": [], "next_cursor": 1])
            }
            try await Task.sleep(for: .milliseconds(100))
            eventDelivered = true
            let eventType = if case let .terminalEvent(value) = mode {
                value
            } else {
                "tool_batch_requested"
            }
            return try json([
                "type": "events",
                "events": [[
                    "cursor": 1,
                    "event_id": "event-tool-batch",
                    "run_id": "run-1",
                    "event_type": eventType,
                    "created_at_unix_ms": 1,
                ]],
                "next_cursor": 1,
            ])
        case "claim_next_tool":
            claimAttempts += 1
            while holdingClaims { try await Task.sleep(for: .milliseconds(5)) }
            if failRefill, claimAttempts > 1 {
                failRefill = false
                throw URLError(.networkConnectionLost)
            }
            if case let .concurrentClaims(limit) = mode {
                guard concurrentClaimCount < limit else {
                    return try json(["type": "tool_claim", "claim": NSNull()])
                }
                concurrentClaimCount += 1
                return try json([
                    "type": "tool_claim",
                    "claim": [
                        "worker_id": "worker-1",
                        "claim_token": "claim-token-\(concurrentClaimCount)",
                        "invocation": invocation(
                            status: "running",
                            version: 2,
                            index: concurrentClaimCount
                        ),
                    ],
                ])
            }
            if case .staggeredClaims = mode {
                let canClaim = concurrentClaimCount == 0
                    || (concurrentClaimCount == 1 && staggeredClaimAvailable)
                guard canClaim, concurrentClaimCount < 2 else {
                    return try json(["type": "tool_claim", "claim": NSNull()])
                }
                concurrentClaimCount += 1
                return try json([
                    "type": "tool_claim",
                    "claim": [
                        "worker_id": "worker-1",
                        "claim_token": "claim-token-\(concurrentClaimCount)",
                        "invocation": invocation(
                            status: "running",
                            version: 2,
                            index: concurrentClaimCount
                        ),
                    ],
                ])
            }
            let hasClaim = switch mode {
            case .oneSideEffectingClaim, .preflightDeniedClaim, .renewingClaim,
                 .renewingClaimAfterTransientFailures: true
            case .idle, .onePendingApproval, .terminalEvent: false
            case .eventDrivenClaim: eventDelivered
            case .concurrentClaims, .staggeredClaims: false
            case let .delayedClaim(emptyAttempts): claimAttempts > emptyAttempts
            }
            guard hasClaim, !didClaim else {
                return try json(["type": "tool_claim", "claim": NSNull()])
            }
            didClaim = true
            var claim: [String: Any] = [
                "worker_id": "worker-1",
                "claim_token": "claim-token-1",
                "invocation": invocation(status: "running", version: 2),
            ]
            if case .preflightDeniedClaim = mode {
                claim["preflight_outcome"] = [
                    "type": "failed",
                    "error": "skill_activation_required",
                    "detail": [
                        "required_skill_refs": ["product-skill:test"],
                    ],
                ]
            }
            return try json([
                "type": "tool_claim",
                "claim": claim,
            ])
        case "renew_tool_claim":
            renewals += 1
            if case let .renewingClaimAfterTransientFailures(count) = mode,
               renewals <= count {
                throw URLError(.networkConnectionLost)
            }
            let accepted = switch mode {
            case let .renewingClaim(renewalAccepted): renewalAccepted
            case .renewingClaimAfterTransientFailures: true
            case .idle, .oneSideEffectingClaim, .preflightDeniedClaim,
                 .onePendingApproval, .eventDrivenClaim, .terminalEvent, .concurrentClaims,
                 .staggeredClaims, .delayedClaim: true
            }
            return try json([
                "type": "tool_claim_renewed",
                "renewed": accepted,
            ])
        case "commit_tool":
            commits += 1
            return try json([
                "type": "tool_commit",
                "result": [
                    "invocation": invocation(status: "needs_review", version: 3),
                    "run": run(),
                ],
            ])
        case "list_pending_tool_approvals":
            guard case .onePendingApproval = mode else {
                return try json(["type": "pending_tool_approvals", "invocations": []])
            }
            return try json([
                "type": "pending_tool_approvals",
                "invocations": [approvalInvocation(status: "pending", version: 2)],
            ])
        case "decide_tool_approval":
            return try json([
                "type": "tool_approval",
                "result": [
                    "invocation": approvalInvocation(status: "pending", version: 3, approved: true),
                    "run": run(status: "running"),
                ],
            ])
        default:
            throw CocoaError(.featureUnsupported)
        }
    }

    func lastCommand() throws -> [String: LocalAgentJSONValue] {
        guard let data = commands.last else { throw CocoaError(.fileNoSuchFile) }
        let value = try JSONDecoder().decode(LocalAgentJSONValue.self, from: data)
        guard case let .object(object) = value else { throw CocoaError(.fileReadCorruptFile) }
        return object
    }

    func committedOutcomeType() throws -> LocalAgentJSONValue? {
        try committedOutcome()?["type"]
    }

    func committedOutcome() throws -> [String: LocalAgentJSONValue]? {
        for data in commands.reversed() {
            let value = try JSONDecoder().decode(LocalAgentJSONValue.self, from: data)
            guard case let .object(object) = value,
                  object["type"] == .string("commit_tool"),
                  case let .object(outcome)? = object["outcome"] else { continue }
            return outcome
        }
        return nil
    }

    func renewalCount() -> Int { renewals }

    func commitCount() -> Int { commits }

    func claimAttemptCount() -> Int { claimAttempts }

    func eventListRequestCount() -> Int { eventListRequests }

    func makeClaimAvailable() { eventDelivered = true }

    func makeStaggeredClaimAvailable() {
        staggeredClaimAvailable = true
    }

    private var supportsEventStream: Bool {
        switch mode {
        case .eventDrivenClaim, .terminalEvent,
             .oneSideEffectingClaim, .preflightDeniedClaim: true
        case .idle, .onePendingApproval, .renewingClaim,
             .renewingClaimAfterTransientFailures, .concurrentClaims,
             .staggeredClaims, .delayedClaim: false
        }
    }

    private func invocation(status: String, version: Int, index: Int = 1) -> [String: Any] {
        [
            "invocation_id": "invocation-\(index)",
            "run_id": "run-\(index)",
            "batch_id": "batch-\(index)",
            "call_id": "call-\(index)",
            "tool_name": toolName,
            "execution_route": "platform",
            "arguments": [:],
            "side_effecting": true,
            "requires_approval": false,
            "approval_status": "not_required",
            "status": status,
            "version": version,
            "created_at_unix_ms": 1,
            "updated_at_unix_ms": 2,
        ]
    }

    private func approvalInvocation(
        status: String,
        version: Int,
        approved: Bool = false
    ) -> [String: Any] {
        [
            "invocation_id": "approval-invocation-1",
            "run_id": "run-1",
            "batch_id": "batch-1",
            "call_id": "call-1",
            "tool_name": "commit_edit_session",
            "execution_route": "platform",
            "arguments": ["session_id": "session-1"],
            "side_effecting": true,
            "requires_approval": true,
            "approval_status": approved ? "approved" : "pending",
            "approval_decided_by": approved ? "macos-local-approval" : NSNull(),
            "approval_reason": approved ? "Approved in the local client." : NSNull(),
            "approval_decided_at_unix_ms": approved ? 3 : NSNull(),
            "status": status,
            "version": version,
            "created_at_unix_ms": 1,
            "updated_at_unix_ms": 2,
        ]
    }

    private func run(status: String = "needs_review") -> [String: Any] {
        [
            "run_id": "run-1",
            "owner_user_id": "user-1",
            "owner_entity_type": "conversation_turn",
            "owner_entity_id": "turn-1",
            "profile_key": "main_chat",
            "model_config_ref": "model-1",
            "model_config_revision": "revision-1",
            "capability_policy_revision": "policy-1",
            "input": [:],
            "status": status,
            "iteration": 1,
            "model_attempt": 1,
            "max_iterations": 8,
            "version": 3,
            "checkpoint": NSNull(),
            "created_at_unix_ms": 1,
            "updated_at_unix_ms": 2,
        ]
    }

    private func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }
}
