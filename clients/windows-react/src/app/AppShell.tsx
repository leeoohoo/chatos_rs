import { useRequirementNavigation } from "../features/requirement-surveys/application/requirementNavigation";
import { Suspense, useEffect, useRef, useState } from "react";
import type { AuthSession } from "../features/authentication/domain/authentication";
import type { AskUserPort } from "../features/ask-user/ports/AskUserPort";
import type { ConversationHistoryPort } from "../features/conversation-history/ports/ConversationHistoryPort";
import type { ConversationComposerPort } from "../features/conversation-composer/ports/ConversationComposerPort";
import type { ConversationAttachmentPort } from "../features/conversation-attachments/ports/ConversationAttachmentPort";
import type { ConversationRealtimePort } from "../features/conversation-realtime/ports/ConversationRealtimePort";
import type { ConversationRuntimeSettingsPort } from "../features/conversation-runtime-settings/ports/ConversationRuntimeSettingsPort";
import type { RunInspectorPort } from "../features/run-inspector/ports/RunInspectorPort";
import type { ToolApprovalPort } from "../features/tool-approval/ports/ToolApprovalPort";
import type { ToolApprovalSettingsPort } from "../features/tool-approval/ports/ToolApprovalSettingsPort";
import { GlobalToolApprovalOverlay } from "../features/tool-approval/ui/GlobalToolApprovalOverlay";
import { HostReadyGate } from "../features/host-lifecycle/ui/HostReadyGate";
import { useHostLifecycleStore } from "../features/host-lifecycle/application/hostLifecycleStore";
import type { HostLifecyclePort } from "../features/host-lifecycle/ports/HostLifecyclePort";
import { useGeneralSettingsStore } from "../features/general-settings/application/generalSettingsStore";
import type { GeneralSettingsPort } from "../features/general-settings/ports/GeneralSettingsPort";
import { usePetPreferencesStore } from "../features/pet/application/petPreferencesStore";
import type { PetPreferencesPort } from "../features/pet/ports/PetPreferencesPort";
import type { PetPresentationPort } from "../features/pet/ports/PetPresentationPort";
import type { PetSurfaceRequest } from "../features/pet/ports/PetSurfaceRequestPort";
import { startPetPresentationPolling } from "../features/pet/application/petPresentationPolling";
import { useGlobalUtilityPreferencesStore } from "../features/global-utilities/application/globalUtilityPreferencesStore";
import type { GlobalUtilityPreferencesPort } from "../features/global-utilities/ports/GlobalUtilityPreferencesPort";
import { usePluginApplicationStore } from "../features/plugin-applications/application/pluginApplicationStore";
import { selectAuthenticatedWorkspace } from "./workspaceEntry";
import type { PluginApplicationPort } from "../features/plugin-applications/ports/PluginApplicationPort";
import { useProjectConversationStore } from "../features/project-conversation/application/projectConversationStore";
import { useRemoteConnectionStore } from "../features/remote-connection/application/remoteConnectionStore";
import type { RemoteConnectionPort } from "../features/remote-connection/ports/RemoteConnectionPort";
import { useWorkspaceIndexStore } from "../features/workspace-index/application/workspaceIndexStore";
import type { WorkspaceSelection } from "../features/workspace-index/domain/workspaceIndex";
import type { WorkspaceIndexPort } from "../features/workspace-index/ports/WorkspaceIndexPort";
import type { QuickSearchNavigationPort } from "../features/quick-search/ports/QuickSearchPort";
import { WorkspaceSidebar } from "../features/workspace-index/ui/WorkspaceSidebar";
import { interfaceText } from "../shared/interfaceLocale";
import { PetRequestedSurface } from "./PetRequestedSurface";
import { useWorkspaceFocus } from "./useWorkspaceFocus";
import {
  LocalTerminalWorkspace,
  AgentManagementWorkspace,
  RequirementInbox,
  RequirementSurveyWorkspace,
  MediaStudioWorkspace,
  AccessControlWorkspace,
  GeneralSettingsWorkspace,
  WeChatCompanionWorkspace,
  PetSettingsWorkspace,
  GlobalUtilitiesSettingsWorkspace,
  AiModelSettingsWorkspace,
  DeviceGatewayWorkspace,
  PluginSettingsWorkspace,
  SystemPermissionsWorkspace,
  ToolApprovalSettingsView,
  PluginApplicationsView,
  PluginApplicationHostView,
  RemoteConnectionDetailWorkspace,
  ProjectWorkspaceSurface,
  ProjectConversationPlaceholder,
  ContactConversationView,
  CreateProjectSheet,
  RemoteConnectionEditorSheet,
} from "./WorkspaceSurfaces";

interface AppShellProps {
  hostLifecycle: HostLifecyclePort;
  generalSettings: GeneralSettingsPort;
  petPreferences: PetPreferencesPort;
  globalUtilities: GlobalUtilityPreferencesPort;
  petPresentation: PetPresentationPort;
  pluginApplication: PluginApplicationPort;
  workspaceIndex: WorkspaceIndexPort;
  remoteConnection: RemoteConnectionPort;
  conversationHistory: ConversationHistoryPort;
  conversationComposer: ConversationComposerPort;
  conversationAttachments: ConversationAttachmentPort;
  conversationRealtime: ConversationRealtimePort;
  conversationRuntimeSettings: ConversationRuntimeSettingsPort;
  runInspector: RunInspectorPort;
  askUser: AskUserPort;
  toolApproval: ToolApprovalPort & ToolApprovalSettingsPort;
  quickSearchNavigation: QuickSearchNavigationPort;
  session: AuthSession;
  petSurface: PetSurfaceRequest | null;
  onPetSurfaceChange(surface: PetSurfaceRequest | null): void;
  onLogout(): Promise<void>;
}

export function AppShell({
  hostLifecycle,
  generalSettings,
  petPreferences,
  globalUtilities,
  petPresentation,
  pluginApplication,
  workspaceIndex,
  remoteConnection,
  conversationHistory,
  conversationComposer,
  conversationAttachments,
  conversationRealtime,
  conversationRuntimeSettings,
  runInspector,
  askUser,
  toolApproval,
  quickSearchNavigation,
  session,
  petSurface,
  onPetSurfaceChange,
  onLogout,
}: AppShellProps) {
  const snapshot = useHostLifecycleStore((state) => state.snapshot);
  const activateGeneralSettings = useGeneralSettingsStore((state) => state.activate);
  const activatePetPreferences = usePetPreferencesStore((state) => state.activate);
  const activateGlobalUtilities = useGlobalUtilityPreferencesStore((state) => state.activate);
  const resetGlobalUtilities = useGlobalUtilityPreferencesStore((state) => state.reset);
  const interfaceLanguage = useGeneralSettingsStore((state) => state.settings.interfaceLanguage);
  const diagnostics = useHostLifecycleStore((state) => state.diagnostics);
  const start = useHostLifecycleStore((state) => state.start);
  const retry = useHostLifecycleStore((state) => state.retry);
  const workspaceSnapshot = useWorkspaceIndexStore((state) => state.snapshot);
  const workspaceOwnerUserId = useWorkspaceIndexStore((state) => state.ownerUserId);
  const acceptCreatedProject = useWorkspaceIndexStore((state) => state.acceptCreatedProject);
  const acceptRemovedProject = useWorkspaceIndexStore((state) => state.acceptRemovedProject);
  const resetProjectConversations = useProjectConversationStore((state) => state.reset);
  const removeProjectConversation = useProjectConversationStore((state) => state.remove);
  const remoteConnections = useRemoteConnectionStore((state) => state.connections);
  const remoteOwnerUserId = useRemoteConnectionStore((state) => state.ownerUserId);
  const remoteHostAvailable = useRemoteConnectionStore((state) => state.hostAvailable);
  const remoteActiveLoadRequest = useRemoteConnectionStore((state) => state.activeLoadRequest);
  const acceptSavedRemoteConnection = useRemoteConnectionStore((state) => state.acceptSaved);
  const acceptDeletedRemoteConnection = useRemoteConnectionStore((state) => state.acceptDeleted);
  const pluginApplications = usePluginApplicationStore((state) => state.applications);
  const resetPluginApplications = usePluginApplicationStore((state) => state.reset);
  const [selection, setSelection] = useState<WorkspaceSelection>({ kind: "workbench" });
  const [agentTeamNavigationTarget, setAgentTeamNavigationTarget] = useState<{
    roomId: string;
    todoId: string;
    requestId: number;
  } | null>(null);
  const agentTeamNavigationSequence = useRef(0);
  const [activeSurface, setActiveSurface] = useState<"workspace" | "general-settings" | "wechat-companion" | "pet-settings" | "global-utilities" | "ai-models" | "device-gateway" | "plugin-settings" | "tool-approval" | "runtime-permissions" | "access-control">("workspace");
  const [showAccountMenu, setShowAccountMenu] = useState(false);
  const sessionStartedAt = useRef(Date.now());
  const [showCreateProject, setShowCreateProject] = useState(false);
  const [remoteEditorTarget, setRemoteEditorTarget] = useState<"create" | string | null>(null);
  const { settingsSurfaceRef, settingsOpen } = useWorkspaceFocus(activeSurface, setActiveSurface);
  const text = (key: Parameters<typeof interfaceText>[1]) => interfaceText(interfaceLanguage, key);

  useEffect(() => {
    void start(hostLifecycle, session.user.id);
  }, [hostLifecycle, session.user.id, start]);

  useEffect(() => {
    void activateGeneralSettings(generalSettings, session.user.id);
  }, [activateGeneralSettings, generalSettings, session.user.id]);

  useEffect(() => {
    void activatePetPreferences(petPreferences, session.user.id);
  }, [activatePetPreferences, petPreferences, session.user.id]);

  useEffect(() => {
    void activateGlobalUtilities(globalUtilities, session.user.id);
  }, [activateGlobalUtilities, globalUtilities, session.user.id]);

  useEffect(() => {
    if (!snapshot.ready) {
      void petPresentation.refresh(session.user.id).catch(() => undefined);
      return undefined;
    }
    return startPetPresentationPolling(petPresentation, session.user.id);
  }, [petPresentation, session.user.id, snapshot.ready]);

  useEffect(() => {
    sessionStartedAt.current = Date.now();
    setSelection({ kind: "workbench" });
    setActiveSurface("workspace");
    setShowAccountMenu(false);
    setShowCreateProject(false);
    setRemoteEditorTarget(null);
    setAgentTeamNavigationTarget(null);
    resetProjectConversations(session.user.id);
    resetPluginApplications(pluginApplication);
  }, [pluginApplication, resetPluginApplications, resetProjectConversations, session.user.id]);

  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    void quickSearchNavigation.subscribeNavigation((payload) => {
      if (payload.ownerUserId !== session.user.id) return;
      if (payload.destination === "project" && payload.resourceId) {
        setSelection({ kind: "project", id: payload.resourceId });
        setActiveSurface("workspace");
      } else if (payload.destination === "contact" && payload.resourceId) {
        setSelection({ kind: "contact", id: payload.resourceId });
        setActiveSurface("workspace");
      } else if (payload.destination === "settings") {
        // A hidden quick-search window can deliver the action that opened it
        // after the authenticated shell has mounted.  That event belongs to
        // the previous presentation; it must not override the macOS-style
        // workspace entry route during the first frame after login.
        if (Date.now() - sessionStartedAt.current < 750) return;
        setActiveSurface("general-settings");
      } else if (payload.destination === "runtimePermissions") {
        setActiveSurface("runtime-permissions");
      }
    }).then((dispose) => {
      if (disposed) dispose();
      else unlisten = dispose;
    });
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, [quickSearchNavigation, session.user.id]);

  useEffect(() => {
    if (selection.kind === "project"
      && !workspaceSnapshot.projects.some((project) => project.id === selection.id)) {
      setSelection({ kind: "workbench" });
    }
    if (selection.kind === "contact"
      && !workspaceSnapshot.contacts.some((contact) => contact.id === selection.id)) {
      setSelection({ kind: "workbench" });
    }
  }, [selection, workspaceSnapshot.contacts, workspaceSnapshot.projects]);

  // macOS opens the authenticated shell on a real resource workspace.  The
  // previous Windows shell left the synthetic workbench selected while the
  // index was loading, which made the first authenticated frame look like a
  // settings/dashboard page and required an extra click before any resource
  // could be used.  Select the first trusted project (or contact) once the
  // owner-scoped index arrives.  An explicit user selection is preserved.
  useEffect(() => {
    if (
      activeSurface !== "workspace"
      || selection.kind !== "workbench"
      || workspaceOwnerUserId !== session.user.id
    ) return;
    setSelection((current) => selectAuthenticatedWorkspace(
      current,
      activeSurface,
      session.user.id,
      workspaceOwnerUserId,
      workspaceSnapshot,
    ));
  }, [
    activeSurface,
    selection.kind,
    session.user.id,
    workspaceOwnerUserId,
    workspaceSnapshot.contacts,
    workspaceSnapshot.projects,
  ]);

  useEffect(() => {
    if (selection.kind !== "remote"
      || remoteOwnerUserId !== session.user.id
      || !remoteHostAvailable
      || remoteActiveLoadRequest != null
      || remoteConnections.some((connection) => connection.id === selection.id)) return;
    setSelection({ kind: "workbench" });
    setRemoteEditorTarget(null);
  }, [
    remoteActiveLoadRequest,
    remoteConnections,
    remoteHostAvailable,
    remoteOwnerUserId,
    selection,
    session.user.id,
  ]);

  const selectedProject = selection.kind === "project"
    ? workspaceSnapshot.projects.find((project) => project.id === selection.id)
    : undefined;
  const selectedContact = selection.kind === "contact"
    ? workspaceSnapshot.contacts.find((contact) => contact.id === selection.id)
    : undefined;
  const selectedRemoteConnection = selection.kind === "remote"
    ? remoteConnections.find((connection) => connection.id === selection.id)
    : undefined;
  const selectedPluginApplication = selection.kind === "application"
    ? pluginApplications.find((application) => (
      application.pluginId === selection.pluginId
      && application.componentKey === selection.componentKey
    ))
    : undefined;
  const editingRemoteConnection = remoteEditorTarget && remoteEditorTarget !== "create"
    ? remoteConnections.find((connection) => connection.id === remoteEditorTarget) ?? null
    : null;
  const defaultContactReady = workspaceSnapshot.contacts.some((contact) => contact.id === "jiguli");
  const workspaceTitle = selection.kind === "terminal"
    ? text("localTerminal")
      : selection.kind === "agentManagement"
        ? text("agentManagement")
      : selection.kind === "requirementSurveys"
        ? text("requirementSurveys")
      : selection.kind === "mediaStudio"
        ? text("mediaStudio")
      : selection.kind === "applications"
        ? text("applications")
      : selection.kind === "application"
        ? selectedPluginApplication?.displayName ?? text("applications")
      : selectedProject?.title ?? selectedContact?.title ?? selectedRemoteConnection?.name ?? text("workbench");
  const workspaceEyebrow = selection.kind === "mediaStudio"
    ? "MEDIA STUDIO"
    : selection.kind === "agentManagement"
      ? "AGENT MANAGEMENT"
      : selection.kind === "requirementSurveys"
        ? "REQUIREMENT SURVEYS"
        : selection.kind === "applications" || selection.kind === "application"
          ? "PLUGIN APPLICATIONS"
          : "LOCAL WORKSPACE";
  const selectWorkspace = (nextSelection: WorkspaceSelection) => {
    setSelection(nextSelection);
    setActiveSurface("workspace");
  };
  const openRequirementSource = (projectId: string, conversation: string, reference?: string) => {
    const cached = useProjectConversationStore.getState();
    const phase = cached.ownerUserId === session.user.id ? cached.phase(projectId) : null;
    const project = workspaceSnapshot.projects.find(item => item.id === projectId
      && (item.conversationId ?? (phase?.kind === "available" ? phase.conversationId : null)) === conversation);
    const contact = workspaceSnapshot.contacts.find(item => item.conversationId === conversation);
    if (!project && !contact) return false;
    useRequirementNavigation.setState({ destination: { conversation, reference } });
    selectWorkspace(project ? { kind: "project", id: project.id } : { kind: "contact", id: contact!.id });
    return true;
  };
  const openRequirementTeam = (roomId: string, todoId: string) => {
    setAgentTeamNavigationTarget({ roomId, todoId, requestId: ++agentTeamNavigationSequence.current });
    selectWorkspace({ kind: "agentManagement" });
  };
  const handleLogout = async () => {
    await globalUtilities.deactivate(session.user.id).catch(() => undefined);
    resetGlobalUtilities();
    await onLogout();
  };

  return (
    <>
      <Suspense fallback={null}>
        <RequirementInbox conversation={selectedContact?.conversationId} owner={session.user.id} ready={snapshot.ready} workspace={workspaceSnapshot}
          legacy={() => selectWorkspace({ kind: "requirementSurveys" })}
          openConversation={openRequirementSource} openTeam={openRequirementTeam} />
      </Suspense>
      <aside aria-hidden={settingsOpen} className="sidebar" aria-label={text("mainNavigation")}>
        <div className="brand">
          <span className="brand-mark">C</span>
          <span>ChatOS</span>
        </div>
        <WorkspaceSidebar
          hostReady={snapshot.ready}
          ownerUserId={session.user.id}
          remoteConnection={remoteConnection}
          workspaceIndex={workspaceIndex}
          selection={selection}
          onSelectionChange={selectWorkspace}
          onCreateProject={() => setShowCreateProject(true)}
          onCreateRemoteConnection={() => setRemoteEditorTarget("create")}
        />
        <div className="sidebar-status">
          <span className={`status-light status-light--${snapshot.phase}`} />
          <span>{snapshot.label}</span>
        </div>
        <div className="account-menu-anchor">
          {showAccountMenu && (
            <div className="account-menu" role="menu">
              <button
                onClick={() => {
                  setActiveSurface("general-settings");
                  setShowAccountMenu(false);
                }}
                role="menuitem"
                type="button"
              ><span aria-hidden="true">⚙</span>{text("settings")}</button>
              <button
                onClick={() => {
                  onPetSurfaceChange("notepad");
                  setShowAccountMenu(false);
                }}
                role="menuitem"
                type="button"
              ><span aria-hidden="true">▤</span>{text("notepad")}</button>
              <button
                className="account-menu__danger"
                onClick={() => void handleLogout()}
                role="menuitem"
                type="button"
              ><span aria-hidden="true">↪</span>{text("signOut")}</button>
            </div>
          )}
          <button
            aria-expanded={showAccountMenu}
            aria-haspopup="menu"
            className="account-button"
            onClick={() => setShowAccountMenu((visible) => !visible)}
            type="button"
          >
            <span className="account-avatar">{(session.user.displayName ?? session.user.username).slice(0, 1).toUpperCase()}</span>
            <span className="account-copy">
              <strong>{session.user.displayName ?? session.user.username}</strong>
              <small>{text("settings")}</small>
            </span>
            <span aria-hidden="true" className="account-menu-chevron">⌃</span>
          </button>
        </div>
      </aside>
      <section
        aria-hidden={settingsOpen}
        className="content-surface content-surface--resource-workspace"
      >
        <header className="workspace-header">
          <div>
            <p className="eyebrow">{workspaceEyebrow}</p>
            <h1>{workspaceTitle}</h1>
          </div>
          <span className="protocol-badge">Host v{snapshot.protocolVersion}</span>
        </header>
        <Suspense fallback={<div className="workspace-loading"><span className="mini-spinner" />{text("loadingWorkspace")}</div>}>
          {selection.kind === "terminal" ? (
          <LocalTerminalWorkspace
            hostReady={snapshot.ready}
            ownerUserId={session.user.id}
          />
        ) : selection.kind === "agentManagement" ? (
          <AgentManagementWorkspace
            navigationTarget={agentTeamNavigationTarget}
            askUserPort={askUser}
            attachmentPort={conversationAttachments}
            historyPort={conversationHistory}
            ownerUserId={session.user.id}
            onNavigationHandled={(requestId) => {
              setAgentTeamNavigationTarget((current) => (
                current?.requestId === requestId ? null : current
              ));
            }}
            projects={workspaceSnapshot.projects}
            realtimePort={conversationRealtime}
            runInspectorPort={runInspector}
            runtimeSettingsPort={conversationRuntimeSettings}
          />
        ) : selection.kind === "requirementSurveys" ? (
          <RequirementSurveyWorkspace
            hostReady={snapshot.ready}
            ownerUserId={session.user.id}
            projects={workspaceSnapshot.projects}
            onOpenConversation={openRequirementSource}
            onOpenTeam={openRequirementTeam}
          />
        ) : selection.kind === "mediaStudio" ? (
          <MediaStudioWorkspace ownerUserId={session.user.id} />
        ) : selection.kind === "applications" || (selection.kind === "application" && !selectedPluginApplication) ? (
          <PluginApplicationsView
            hostReady={snapshot.ready}
            ownerUserId={session.user.id}
            port={pluginApplication}
            onOpen={(application) => setSelection({
              kind: "application",
              pluginId: application.pluginId,
              componentKey: application.componentKey,
            })}
            onOpenPluginManagement={() => setActiveSurface("plugin-settings")}
          />
        ) : selectedPluginApplication ? (
          <PluginApplicationHostView
            application={selectedPluginApplication}
            hostReady={snapshot.ready}
            ownerUserId={session.user.id}
            port={pluginApplication}
            projects={workspaceSnapshot.projects}
            onBack={() => setSelection({ kind: "applications" })}
          />
        ) : selectedRemoteConnection ? (
          <RemoteConnectionDetailWorkspace
            connection={selectedRemoteConnection}
            connections={remoteConnections}
            ownerUserId={session.user.id}
            port={remoteConnection}
            onDeleted={(connectionId) => {
              acceptDeletedRemoteConnection(session.user.id, connectionId);
              setRemoteEditorTarget(null);
              setSelection({ kind: "workbench" });
            }}
            onEdit={() => setRemoteEditorTarget(selectedRemoteConnection.id)}
          />
        ) : selectedProject ? (
          <ProjectWorkspaceSurface
            ownerUserId={session.user.id}
            projectId={selectedProject.id}
            projectName={selectedProject.title}
            onProjectRemoved={(projectId) => {
              removeProjectConversation(projectId);
              acceptRemovedProject(session.user.id, projectId);
              setSelection({ kind: "workbench" });
            }}
            messages={(
              <ProjectConversationPlaceholder
                ownerUserId={session.user.id}
                project={selectedProject}
                hostReady={snapshot.ready}
                hostDetail={snapshot.detail}
                onHostRetry={() => void retry(hostLifecycle)}
                defaultContactReady={defaultContactReady}
                historyPort={conversationHistory}
                composerPort={conversationComposer}
                attachmentPort={conversationAttachments}
                realtimePort={conversationRealtime}
                runtimeSettingsPort={conversationRuntimeSettings}
                runInspectorPort={runInspector}
                askUserPort={askUser}
              />
            )}
          />
        ) : selectedContact ? (
          <ContactConversationView
            askUserPort={askUser}
            attachmentPort={conversationAttachments}
            composerPort={conversationComposer}
            contact={selectedContact}
            historyPort={conversationHistory}
            ownerUserId={session.user.id}
            realtimePort={conversationRealtime}
            runInspectorPort={runInspector}
            runtimeSettingsPort={conversationRuntimeSettings}
          />
        ) : (
          <HostReadyGate
            snapshot={snapshot}
            diagnostics={diagnostics}
            onRetry={() => void retry(hostLifecycle)}
          />
          )}
        </Suspense>
      </section>
      {settingsOpen && (
        <section
          ref={settingsSurfaceRef}
          aria-labelledby="settings-overlay-title"
          aria-modal="true"
          className="content-surface content-surface--settings"
          role="dialog"
          tabIndex={-1}
        >
          <aside className="settings-overlay-navigation" aria-label={text("settings")}>
            <header>
              <div><strong id="settings-overlay-title">{text("settings")}</strong><small>ChatOS</small></div>
              <button aria-label={interfaceLanguage === "en-US" ? "Close settings" : "关闭设置"} onClick={() => setActiveSurface("workspace")} type="button">×</button>
            </header>
            <nav>
              <p className="settings-overlay-navigation__section-title">ChatOS</p>
              <SettingsNavigationButton active={activeSurface === "general-settings"} detail={text("generalAccountDetail")} icon="⚙" label={text("generalAccount")} onClick={() => setActiveSurface("general-settings")} />
              <SettingsNavigationButton active={activeSurface === "wechat-companion"} detail={text("wechatCompanionDetail")} icon="⌗" label={text("wechatCompanion")} onClick={() => setActiveSurface("wechat-companion")} />
              <SettingsNavigationButton active={activeSurface === "pet-settings"} detail={text("petSettingsDetail")} icon="🐾" label={text("petSettings")} onClick={() => setActiveSurface("pet-settings")} />
              <SettingsNavigationButton active={activeSurface === "global-utilities"} detail={text("globalUtilitiesDetail")} icon="⌘" label={text("globalUtilities")} onClick={() => setActiveSurface("global-utilities")} />
              <SettingsNavigationButton active={activeSurface === "ai-models"} detail={text("aiModelsDetail")} icon="✦" label={text("aiModels")} onClick={() => setActiveSurface("ai-models")} />
              <p className="settings-overlay-navigation__section-title">{interfaceLanguage === "en-US" ? "Native Connector" : "本机连接器"}</p>
              <SettingsNavigationButton active={activeSurface === "device-gateway"} detail={text("deviceGatewayDetail")} icon="⌁" label={text("deviceGateway")} onClick={() => setActiveSurface("device-gateway")} />
              <SettingsNavigationButton active={activeSurface === "plugin-settings"} detail={text("pluginSettingsDetail")} icon="◇" label={text("pluginSettings")} onClick={() => setActiveSurface("plugin-settings")} />
              <SettingsNavigationButton active={activeSurface === "tool-approval"} detail={text("commandApprovalDetail")} icon="✓" label={text("commandApproval")} onClick={() => setActiveSurface("tool-approval")} />
              <SettingsNavigationButton active={activeSurface === "runtime-permissions"} detail={text("runtimePermissionsDetail")} icon="⌁" label={text("runtimePermissions")} onClick={() => setActiveSurface("runtime-permissions")} />
              <SettingsNavigationButton active={activeSurface === "access-control"} detail={text("accessControlDetail")} icon="▣" label={text("accessControl")} onClick={() => setActiveSurface("access-control")} />
            </nav>
          </aside>
          <Suspense fallback={<div className="workspace-loading"><span className="mini-spinner" />{text("loadingWorkspace")}</div>}>
            {activeSurface === "general-settings" ? (
              <GeneralSettingsWorkspace
                displayName={session.user.displayName}
                onLogout={handleLogout}
                ownerUserId={session.user.id}
                port={generalSettings}
                role={session.user.role}
                username={session.user.username}
              />
            ) : activeSurface === "wechat-companion" ? (
              <WeChatCompanionWorkspace ownerUserId={session.user.id} />
            ) : activeSurface === "pet-settings" ? (
              <PetSettingsWorkspace ownerUserId={session.user.id} port={petPreferences} />
            ) : activeSurface === "global-utilities" ? (
              <GlobalUtilitiesSettingsWorkspace ownerUserId={session.user.id} port={globalUtilities} />
            ) : activeSurface === "ai-models" ? (
              <AiModelSettingsWorkspace ownerUserId={session.user.id} />
            ) : activeSurface === "device-gateway" ? (
              <DeviceGatewayWorkspace
                hostPort={hostLifecycle}
                ownerUserId={session.user.id}
                username={session.user.username}
              />
            ) : activeSurface === "plugin-settings" ? (
              <PluginSettingsWorkspace
                ownerUserId={session.user.id}
                onOpenInstallationAssistant={() => selectWorkspace({ kind: "contact", id: "plugin-installer" })}
              />
            ) : activeSurface === "tool-approval" ? (
              <ToolApprovalSettingsView
                approvalPort={toolApproval}
                hostReady={snapshot.ready}
                ownerUserId={session.user.id}
                settingsPort={toolApproval}
              />
            ) : activeSurface === "runtime-permissions" ? (
              <SystemPermissionsWorkspace hostReady={snapshot.ready} ownerUserId={session.user.id} />
            ) : activeSurface === "access-control" ? (
              <AccessControlWorkspace hostReady={snapshot.ready} ownerUserId={session.user.id} />
            ) : null}
          </Suspense>
        </section>
      )}
      <PetRequestedSurface
        hostReady={snapshot.ready}
        loadingLabel={text("loadingWorkspace")}
        onChange={onPetSurfaceChange}
        onOpenTranslation={() => { void petPresentation.openTranslation(); }}
        onSelectResource={(kind, id) => selectWorkspace({ kind, id })}
        ownerUserId={session.user.id}
        resources={workspaceSnapshot}
        surface={petSurface}
      />
      <GlobalToolApprovalOverlay
        hostReady={snapshot.ready}
        ownerUserId={session.user.id}
        port={toolApproval}
      />
      {showCreateProject && (
        <Suspense fallback={null}>
          <CreateProjectSheet
            ownerUserId={session.user.id}
            onDismiss={() => setShowCreateProject(false)}
            onCreated={(project) => {
              acceptCreatedProject(session.user.id, project);
              selectWorkspace({ kind: "project", id: project.id });
            }}
          />
        </Suspense>
      )}
      {remoteEditorTarget && (
        <Suspense fallback={null}>
          <RemoteConnectionEditorSheet
            connections={remoteConnections}
            editingConnection={editingRemoteConnection}
            key={remoteEditorTarget}
            ownerUserId={session.user.id}
            port={remoteConnection}
            onDismiss={() => setRemoteEditorTarget(null)}
            onSaved={(connection) => {
              acceptSavedRemoteConnection(session.user.id, connection);
              selectWorkspace({ kind: "remote", id: connection.id });
            }}
          />
        </Suspense>
      )}
    </>
  );
}

function SettingsNavigationButton({
  active,
  detail,
  icon,
  label,
  onClick,
}: {
  active: boolean;
  detail: string;
  icon: string;
  label: string;
  onClick(): void;
}) {
  return (
    <button
      aria-current={active ? "page" : undefined}
      className={`sidebar-settings-button ${active ? "sidebar-settings-button--active" : ""}`}
      onClick={onClick}
      type="button"
    >
      <span aria-hidden="true">{icon}</span>
      <span><strong>{label}</strong><small>{detail}</small></span>
    </button>
  );
}
