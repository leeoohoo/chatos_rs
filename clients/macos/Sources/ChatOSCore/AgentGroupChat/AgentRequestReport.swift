/// The receiving Agent's assessment at the end of one communication turn.
/// This is historical context, never an execution result, permission or retry signal.
public struct AgentRequestReport: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case inProgress = "in_progress", delivered, blocked, needsInput = "needs_input"
    }
    public enum Origin: String, Codable, Sendable {
        case request, project, environment, agentChoice = "agent_choice", unknown
    }
    public let state: State
    public let evidence: String?
    public let constraintOrigin: Origin?
    public let constraint: String?
    public let alternative: String?
    public let nextStep: String?
    public struct Observation: Codable, Equatable, Sendable {
        public let ref: String
        public let origin: Origin
        public let constraint: String
        public let evidence: String?

        package init(ref: String, origin: Origin, constraint: String, evidence: String?) {
            self.ref = ref
            self.origin = origin
            self.constraint = constraint
            self.evidence = evidence
        }
    }
    public package(set) var resolvedConstraints: [String]?
    public package(set) var constraintRef: String?
    public package(set) var priorConstraints: [Observation]?
    public package(set) var omittedConstraints: Int?
    public package(set) var priorEvidence: [String]?
    public package(set) var omittedEvidence: Int?

    enum CodingKeys: String, CodingKey {
        case state, evidence, constraint, alternative
        case constraintOrigin = "constraint_origin"
        case nextStep = "next_step"
        case resolvedConstraints = "resolved_constraints"
        case constraintRef = "constraint_ref"
        case priorConstraints = "prior_constraints"
        case omittedConstraints = "omitted_constraints"
        case priorEvidence = "prior_evidence"
        case omittedEvidence = "omitted_evidence"
    }

    package init(state: State, evidence: String?, constraintOrigin: Origin?, constraint: String?,
                 alternative: String?, nextStep: String?) {
        self.state = state
        self.evidence = evidence
        self.constraintOrigin = constraintOrigin
        self.constraint = constraint
        self.alternative = alternative
        self.nextStep = nextStep
    }
}
