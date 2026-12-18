import ChatOSAPI
import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import ChatOSWorkerRuntime
import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class ApplicationLifecycleObservers {
    private var cancellables = Set<AnyCancellable>()

    func bind(_ model: AppModel) {
        cancellables.removeAll()
        model.authentication.$phase
            .removeDuplicates()
            .sink { [weak model] phase in
                model?.applyAuthenticationPhase(phase)
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .chatOSAuthenticationDidExpire)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in
                model?.authentication.expireSession()
            }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in
                model?.prepareLocalConnectorForSystemSleep()
            }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in
                model?.recoverLocalConnector(forceReconnect: true)
                model?.recoverLocalAgentHostAfterSystemWake()
                model?.restartAgentHeartbeatCoordinator()
                model?.restartAgentArtifactStorageCoordinator()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .nativeLocalAgentHostDidExit)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in
                model?.recoverLocalAgentHostAfterUnexpectedExit()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .nativeLocalAgentHostRecoveryRequested)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in
                model?.recoverLocalAgentHostIfNeeded()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .agentHeartbeatConfigurationDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in
                model?.restartAgentHeartbeatCoordinator()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in
                ChatOSPerformanceSignpost.measure(.activationRecoveryDispatch) {
                    model?.authentication.retrySessionRestoreIfNeeded()
                    model?.recoverLocalConnector(forceReconnect: false)
                    model?.recoverLocalAgentHostIfNeeded()
                    model?.ensureAgentRuntimeCoordinators()
                    model?.ensureAgentArtifactStorageCoordinator()
                    model?.startVisualSessionMonitoring()
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in model?.stopVisualSessionMonitoring() }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in model?.stopVisualSessionMonitoring() }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak model] _ in model?.startVisualSessionMonitoring() }
            .store(in: &cancellables)
        model.localConnectorControl.$status
            .map { $0?.connectorRunning == true }
            .removeDuplicates()
            .filter { $0 }
            .sink { [weak model] _ in
                model?.refreshWorkspace()
            }
            .store(in: &cancellables)
        model.localConnectorControl.$status
            .map { status -> String? in
                guard status?.configured == true else { return nil }
                return status?.user?.id
            }
            .compactMap { $0 }
            .sink { [weak model] ownerUserID in
                guard model?.authenticatedUserID == ownerUserID else { return }
                model?.refreshLocalAgentControlPlane(ownerUserID: ownerUserID)
            }
            .store(in: &cancellables)
        model.localConnectorControl.$status
            .map { $0?.configured == true ? $0?.user?.id : nil }
            .removeDuplicates()
            .sink { [weak model] owner in
                guard let owner, model?.authenticatedUserID == owner else { return }
                model?.refreshPluginApplications()
            }
            .store(in: &cancellables)
        model.localConnectorControl.$plugins
            .map { plugins in
                plugins.map { "\($0.pluginID):\($0.installed):\($0.enabled):\($0.latestVersion)" }
                    .sorted()
            }
            .removeDuplicates()
            .sink { [weak model] _ in
                model?.refreshPluginApplications()
            }
            .store(in: &cancellables)
        model.$selection
            .removeDuplicates()
            .sink { [weak model] selection in
                model?.activateConversation(for: selection)
            }
            .store(in: &cancellables)
    }
}
