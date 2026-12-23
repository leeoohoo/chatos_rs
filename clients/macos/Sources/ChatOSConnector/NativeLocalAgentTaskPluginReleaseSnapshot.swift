import ChatOSCore
import Foundation

struct NativeLocalAgentTaskPluginReleaseSnapshot: Sendable, Equatable {
    let pluginKey: String
    let componentKey: String
    let pluginID: String
    let releaseID: String
    let version: String
    let artifactSHA256: String
    let allowsParallelTaskExecution: Bool

    init(
        pluginKey: String,
        componentKey: String,
        pluginID: String,
        releaseID: String,
        version: String,
        artifactSHA256: String,
        allowsParallelTaskExecution: Bool = false
    ) {
        self.pluginKey = pluginKey
        self.componentKey = componentKey
        self.pluginID = pluginID
        self.releaseID = releaseID
        self.version = version
        self.artifactSHA256 = artifactSHA256
        self.allowsParallelTaskExecution = allowsParallelTaskExecution
    }

    init(jsonValue: LocalAgentJSONValue) throws {
        guard case let .object(values) = jsonValue,
              case let .string(pluginKey)? = values["plugin_key"],
              case let .string(componentKey)? = values["component_key"],
              case let .string(pluginID)? = values["plugin_id"],
              case let .string(releaseID)? = values["release_id"],
              case let .string(version)? = values["version"],
              case let .string(artifactSHA256)? = values["artifact_sha256"],
              !pluginKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !componentKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !pluginID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !releaseID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !artifactSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let allowsParallelTaskExecution: Bool
        switch values["allows_parallel_task_execution"] {
        case .some(.bool(let value)): allowsParallelTaskExecution = value
        case nil: allowsParallelTaskExecution = false
        default: throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        self.init(
            pluginKey: pluginKey,
            componentKey: componentKey,
            pluginID: pluginID,
            releaseID: releaseID,
            version: version,
            artifactSHA256: artifactSHA256,
            allowsParallelTaskExecution: allowsParallelTaskExecution
        )
    }
}
