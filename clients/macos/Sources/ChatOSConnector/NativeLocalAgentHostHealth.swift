import ChatOSCore
import Foundation

struct NativeLocalAgentHealthRequest: Codable, Equatable {
    let protocolVersion: Int
    let commandId: String
    let command: NativeLocalAgentHealthCommand
}

struct NativeLocalAgentHealthCommand: Codable, Equatable {
    let type: String
}

struct NativeLocalAgentHealthResponse: Codable, Equatable {
    let protocolVersion: Int
    let commandId: String
    let ok: Bool
    let result: NativeLocalAgentHealthResult?
    let error: NativeLocalAgentHealthError?
}

struct NativeLocalAgentHealthResult: Codable, Equatable {
    let type: String
    let service: String
    let storageReady: Bool
    let recoveredClaims: UInt64
    let maxFrameBytes: Int
    let maxMessageBytes: Int
    let scheduler: NativeLocalAgentHealthScheduler
}

struct NativeLocalAgentHealthScheduler: Codable, Equatable {
    let maximumConcurrentWorkItems: Int
    let targetConcurrentWorkItems: Int
    let effectiveMaximumConcurrentWorkItems: Int
    let pressureLevel: NativeLocalAgentHostPressureLevel
    let activeWorkItems: Int
    let idleWorkers: Int
    let queuedReadyWorkItems: Int
    let acceptingNewWork: Bool
    let activeMemorySyncItems: Int
    let memoryWorkerErrors: UInt64
    let admissionInFlightWorkItems: Int

    private enum CodingKeys: String, CodingKey {
        case maximumConcurrentWorkItems
        case targetConcurrentWorkItems
        case effectiveMaximumConcurrentWorkItems
        case pressureLevel
        case activeWorkItems
        case idleWorkers
        case queuedReadyWorkItems
        case acceptingNewWork
        case activeMemorySyncItems
        case memoryWorkerErrors
        case admissionInFlightWorkItems
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        maximumConcurrentWorkItems = try container.decode(
            Int.self,
            forKey: .maximumConcurrentWorkItems
        )
        targetConcurrentWorkItems = try container.decode(
            Int.self,
            forKey: .targetConcurrentWorkItems
        )
        effectiveMaximumConcurrentWorkItems = try container.decode(
            Int.self,
            forKey: .effectiveMaximumConcurrentWorkItems
        )
        pressureLevel = try container.decode(
            NativeLocalAgentHostPressureLevel.self,
            forKey: .pressureLevel
        )
        activeWorkItems = try container.decode(Int.self, forKey: .activeWorkItems)
        idleWorkers = try container.decode(Int.self, forKey: .idleWorkers)
        queuedReadyWorkItems = try container.decode(Int.self, forKey: .queuedReadyWorkItems)
        acceptingNewWork = try container.decodeIfPresent(
            Bool.self,
            forKey: .acceptingNewWork
        ) ?? true
        activeMemorySyncItems = try container.decodeIfPresent(
            Int.self,
            forKey: .activeMemorySyncItems
        ) ?? 0
        memoryWorkerErrors = try container.decodeIfPresent(UInt64.self, forKey: .memoryWorkerErrors) ?? 0
        admissionInFlightWorkItems = try container.decodeIfPresent(
            Int.self,
            forKey: .admissionInFlightWorkItems
        ) ?? 0
    }

    var isValid: Bool {
        NativeLocalAgentConcurrencyPolicy.validated(maximumConcurrentWorkItems) != nil
            && (1...maximumConcurrentWorkItems).contains(targetConcurrentWorkItems)
            && (1...maximumConcurrentWorkItems).contains(
                effectiveMaximumConcurrentWorkItems
            )
            && (0...maximumConcurrentWorkItems).contains(activeWorkItems)
            && (0...maximumConcurrentWorkItems).contains(idleWorkers)
            && queuedReadyWorkItems >= 0
            && (0...1).contains(activeMemorySyncItems)
            && (0...maximumConcurrentWorkItems).contains(admissionInFlightWorkItems)
            && activeWorkItems + idleWorkers == maximumConcurrentWorkItems
    }
}

struct NativeLocalAgentHealthError: Codable, Equatable {
    let code: String
    let message: String
    let retryable: Bool
}
