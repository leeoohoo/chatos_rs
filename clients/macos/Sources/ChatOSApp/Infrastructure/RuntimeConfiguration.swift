import ChatOSConnector
import ChatOSCore
import Foundation

enum RuntimeConfiguration {
    struct Deployment: Sendable, Equatable {
        let identifier: String
        let apiBaseURL: URL
        let connectorBaseURL: URL
    }

    static let deployment = loadDeployment()

    static var apiBaseURL: URL { deployment.apiBaseURL }

    static var projectConversationID: String {
        nonEmptyEnvironmentValue("CHATOS_PROJECT_CONVERSATION_ID")
            ?? "conversation-test-project"
    }

    static var localConnectorCloudBaseURL: URL { deployment.connectorBaseURL }

    static var localAgentMaximumConcurrentWorkItems: Int {
        clientResourceBudget.localAgentHostWorkItems
    }

    static var localAgentHostSchedulerMaximumConcurrentWorkItems: Int {
        clientResourceBudget.maximumLocalAgentHostWorkItems
    }

    static var swiftAgentMaximumConcurrentRuns: Int {
        clientResourceBudget.swiftAgentRuns
    }

    static var clientResourceBudget: NativeClientResourceBudget {
        let configuredHost = nonEmptyEnvironmentValue("CHATOS_LOCAL_AGENT_MAX_CONCURRENCY")
            .flatMap(Int.init)
            ?? (Bundle.main.object(
                forInfoDictionaryKey: "ChatOSLocalAgentMaxConcurrency"
            ) as? NSNumber)?.intValue
        let configuredTotal = nonEmptyEnvironmentValue("CHATOS_BACKGROUND_JOB_BUDGET")
            .flatMap(Int.init)
            ?? (Bundle.main.object(
                forInfoDictionaryKey: "ChatOSBackgroundJobBudget"
            ) as? NSNumber)?.intValue
        return NativeClientResourceBudgetPolicy.recommended(
            logicalProcessorCount: ProcessInfo.processInfo.activeProcessorCount,
            configuredTotalLogicalJobs: configuredTotal,
            configuredHostWorkItems: configuredHost
        )
    }

    static var nativeConnectorStateURL: URL {
        let root = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        let appRoot = root.appendingPathComponent("ChatOSSwift", isDirectory: true)
        let deploymentRoot: URL
        if deployment.identifier == "production" {
            // Keep the released profile on the historical path so existing projects,
            // plugins and permissions remain available after this migration.
            deploymentRoot = appRoot
        } else {
            deploymentRoot = appRoot
                .appendingPathComponent("Environments", isDirectory: true)
                .appendingPathComponent(safePathComponent(deployment.identifier), isDirectory: true)
        }
        return deploymentRoot
            .appendingPathComponent("NativeConnector", isDirectory: true)
            .appendingPathComponent("state.json", isDirectory: false)
    }

    static var localAgentHostConfiguration: NativeLocalAgentHostConfiguration? {
        let executable: URL
        let isolatedProjectTerminals: Bool
        if let configured = nonEmptyEnvironmentValue("CHATOS_LOCAL_AGENT_HOST_PATH") {
            executable = URL(fileURLWithPath: configured)
            isolatedProjectTerminals = false
        } else if let bundled = Bundle.main.url(forAuxiliaryExecutable: "chatos_local_agent_host") {
            executable = bundled
            // The bundled executor denies writes from read-only terminals to the source project.
            isolatedProjectTerminals = FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec")
        } else {
            return nil
        }
        let database = localAgentDatabase(in: nativeConnectorStateURL.deletingLastPathComponent())
        return .init(
            executableURL: executable,
            databaseURL: database,
            memorySourceID: nonEmptyEnvironmentValue("CHATOS_MEMORY_SOURCE_ID") ?? "chatos",
            maximumConcurrentWorkItems: localAgentHostSchedulerMaximumConcurrentWorkItems,
            initialConcurrentWorkItems: localAgentMaximumConcurrentWorkItems,
            isolatedProjectTerminals: isolatedProjectTerminals
        )
    }

    /// Keep the database, WAL, attachments and HookData together. A disconnected
    /// external volume must not silently create an empty profile on the system disk.
    static func localAgentDatabase(in root: URL) -> URL {
        func database(_ directory: String) -> URL {
            root.appendingPathComponent(directory, isDirectory: true)
                .appendingPathComponent("local-agent.sqlite3", isDirectory: false)
        }
        func hasStore(_ url: URL) -> Bool {
            let files = FileManager.default
            do {
                _ = try files.attributesOfItem(atPath: url.path)
                return true
            } catch CocoaError.fileReadNoSuchFile {
                return (try? files.destinationOfSymbolicLink(atPath: url.deletingLastPathComponent().path)) != nil
            } catch {
                // Let the Host report permission and other storage failures.
                return true
            }
        }
        let device = database("DeviceAgent")
        let existing = database("LocalAgent")
        return hasStore(device) || !hasStore(existing) ? device : existing
    }

    static var contactConversationID: String {
        nonEmptyEnvironmentValue("CHATOS_CONTACT_CONVERSATION_ID")
            ?? "conversation-contact"
    }

    private static func nonEmptyEnvironmentValue(_ key: String) -> String? {
        let value = ProcessInfo.processInfo.environment[key]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    private static func loadDeployment() -> Deployment {
        let requestedProfile = nonEmptyEnvironmentValue("CHATOS_DEPLOYMENT_PROFILE")
            ?? bundleString("ChatOSDeploymentProfile")
            ?? "local"
        if let profiles = Bundle.main.object(
            forInfoDictionaryKey: "ChatOSDeploymentProfiles"
        ) as? [String: Any],
           let value = profiles[requestedProfile] as? [String: Any],
           let apiBaseURL = validHTTPURL(value["APIBaseURL"]),
           let connectorBaseURL = validHTTPURL(value["ConnectorBaseURL"]) {
            return .init(
                identifier: requestedProfile,
                apiBaseURL: apiBaseURL,
                connectorBaseURL: connectorBaseURL
            )
        }
        if requestedProfile == "production" {
            return .init(
                identifier: "production",
                apiBaseURL: URL(string: "https://gateway.jgoool.com")!,
                connectorBaseURL: URL(string: "https://connector.jgoool.com")!
            )
        }
        return .init(
            identifier: "local",
            apiBaseURL: URL(string: "http://127.0.0.1:9080")!,
            connectorBaseURL: URL(string: "http://127.0.0.1:9080/api/connector")!
        )
    }

    private static func bundleString(_ key: String) -> String? {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty
    }

    private static func validHTTPURL(_ rawValue: Any?) -> URL? {
        guard let value = (rawValue as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: value),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else {
            return nil
        }
        return url
    }

    private static func safePathComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let normalized = value.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }
            .joined()
        return normalized.isEmpty ? "default" : normalized
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
