import { lazy, type ComponentProps } from "react";

export const LocalTerminalWorkspace = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/local-terminal/adapters/TauriLocalTerminalAdapter"),
    import("../features/local-terminal/ui/LocalTerminalWorkspace"),
  ]);
  const port = new adapterModule.TauriLocalTerminalAdapter();
  return {
    default: ({ hostReady, ownerUserId }: { hostReady: boolean; ownerUserId: string }) => (
      <viewModule.LocalTerminalWorkspace hostReady={hostReady} ownerUserId={ownerUserId} port={port} />
    ),
  };
});

export const AgentManagementWorkspace = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/agent-management/adapters/TauriAgentManagementAdapter"),
    import("../features/agent-management/ui/AgentManagementView"),
  ]);
  const port = new adapterModule.TauriAgentManagementAdapter();
  type Props = Omit<ComponentProps<typeof viewModule.AgentManagementView>, "port">;
  return {
    default: (props: Props) => <viewModule.AgentManagementView {...props} port={port} />,
  };
});

export const RequirementInbox = lazy(async () => {
  const [adapter, ui] = await Promise.all([
    import("../features/requirement-surveys/adapters/TauriRequirementSurveyAdapter"),
    import("../features/requirement-surveys/ui/RequirementInbox"),
  ]);
  const port = new adapter.TauriRequirementSurveyAdapter();
  type Props = Omit<ComponentProps<typeof ui.RequirementInbox>, "port">;
  return { default: (props: Props) => <ui.RequirementInbox {...props} port={port} /> };
});

export const RequirementSurveyWorkspace = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/requirement-surveys/adapters/TauriRequirementSurveyAdapter"),
    import("../features/requirement-surveys/ui/RequirementSurveyCenterView"),
  ]);
  const port = new adapterModule.TauriRequirementSurveyAdapter();
  type Props = Omit<ComponentProps<typeof viewModule.RequirementSurveyCenterView>, "port">;
  return {
    default: (props: Props) => <viewModule.RequirementSurveyCenterView {...props} port={port} />,
  };
});

export const MediaStudioWorkspace = lazy(async () => {
  const [mediaAdapterModule, storyAdapterModule, viewModule] = await Promise.all([
    import("../features/media-studio/adapters/TauriMediaStudioAdapter"),
    import("../features/story-studio/adapters/TauriStoryStudioAdapter"),
    import("../features/media-studio/ui/MediaStudioView"),
  ]);
  const mediaPort = new mediaAdapterModule.TauriMediaStudioAdapter();
  const storyPort = new storyAdapterModule.TauriStoryStudioAdapter();
  return {
    default: ({ ownerUserId }: { ownerUserId: string }) => (
      <viewModule.MediaStudioView ownerUserId={ownerUserId} port={mediaPort} storyPort={storyPort} />
    ),
  };
});

export const AccessControlWorkspace = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/access-control/adapters/TauriAccessControlAdapter"),
    import("../features/access-control/ui/AccessControlView"),
  ]);
  const port = new adapterModule.TauriAccessControlAdapter();
  return {
    default: ({ hostReady, ownerUserId }: { hostReady: boolean; ownerUserId: string }) => (
      <viewModule.AccessControlView hostReady={hostReady} ownerUserId={ownerUserId} port={port} />
    ),
  };
});

export const GeneralSettingsWorkspace = lazy(async () => {
  const viewModule = await import("../features/general-settings/ui/GeneralSettingsView");
  return { default: viewModule.GeneralSettingsView };
});

export const WeChatCompanionWorkspace = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/wechat-companion/adapters/TauriWeChatCompanionAdapter"),
    import("../features/wechat-companion/ui/WeChatCompanionView"),
  ]);
  const port = new adapterModule.TauriWeChatCompanionAdapter();
  return {
    default: ({ ownerUserId }: { ownerUserId: string }) => (
      <viewModule.WeChatCompanionView ownerUserId={ownerUserId} port={port} />
    ),
  };
});

export const PetSettingsWorkspace = lazy(async () => {
  const viewModule = await import("../features/pet/ui/PetSettingsView");
  return { default: viewModule.PetSettingsView };
});

export const GlobalUtilitiesSettingsWorkspace = lazy(async () => {
  const viewModule = await import("../features/global-utilities/ui/GlobalUtilitiesSettingsView");
  return { default: viewModule.GlobalUtilitiesSettingsView };
});

export const AiModelSettingsWorkspace = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/ai-model-settings/adapters/TauriAiModelSettingsAdapter"),
    import("../features/ai-model-settings/ui/AiModelSettingsView"),
  ]);
  const port = new adapterModule.TauriAiModelSettingsAdapter();
  return {
    default: ({ ownerUserId }: { ownerUserId: string }) => (
      <viewModule.AiModelSettingsView ownerUserId={ownerUserId} port={port} />
    ),
  };
});

export const DeviceGatewayWorkspace = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/device-gateway/adapters/TauriDeviceGatewayAdapter"),
    import("../features/device-gateway/ui/DeviceGatewayView"),
  ]);
  const port = new adapterModule.TauriDeviceGatewayAdapter();
  type Props = Omit<ComponentProps<typeof viewModule.DeviceGatewayView>, "port">;
  return {
    default: (props: Props) => <viewModule.DeviceGatewayView {...props} port={port} />,
  };
});

export const PluginSettingsWorkspace = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/plugin-settings/adapters/TauriPluginSettingsAdapter"),
    import("../features/plugin-settings/ui/PluginSettingsView"),
  ]);
  const port = new adapterModule.TauriPluginSettingsAdapter();
  type Props = Omit<ComponentProps<typeof viewModule.PluginSettingsView>, "port">;
  return {
    default: (props: Props) => <viewModule.PluginSettingsView {...props} port={port} />,
  };
});

export const SystemPermissionsWorkspace = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/runtime-permissions/adapters/TauriSystemPermissionsAdapter"),
    import("../features/runtime-permissions/ui/SystemPermissionsView"),
  ]);
  const port = new adapterModule.TauriSystemPermissionsAdapter();
  return {
    default: ({ hostReady, ownerUserId }: { hostReady: boolean; ownerUserId: string }) => (
      <viewModule.SystemPermissionsView hostReady={hostReady} ownerUserId={ownerUserId} port={port} />
    ),
  };
});

export const ToolApprovalSettingsView = lazy(async () => {
  const module = await import("../features/tool-approval/ui/ToolApprovalSettingsView");
  return { default: module.ToolApprovalSettingsView };
});

export const PluginApplicationsView = lazy(async () => {
  const module = await import("../features/plugin-applications/ui/PluginApplicationsView");
  return { default: module.PluginApplicationsView };
});

export const PluginApplicationHostView = lazy(async () => {
  const module = await import("../features/plugin-applications/ui/PluginApplicationsView");
  return { default: module.PluginApplicationHostView };
});

export const RemoteConnectionDetailWorkspace = lazy(async () => {
  const [fileAdapterModule, terminalAdapterModule, viewModule] = await Promise.all([
    import("../features/remote-files/adapters/TauriRemoteFileAdapter"),
    import("../features/remote-terminal/adapters/TauriRemoteTerminalAdapter"),
    import("../features/remote-connection/ui/RemoteConnectionDetailView"),
  ]);
  const remoteFilePort = new fileAdapterModule.TauriRemoteFileAdapter();
  const remoteTerminalPort = new terminalAdapterModule.TauriRemoteTerminalAdapter();
  type Props = Omit<
    ComponentProps<typeof viewModule.RemoteConnectionDetailView>,
    "remoteFilePort" | "remoteTerminalPort"
  >;
  return {
    default: (props: Props) => (
      <viewModule.RemoteConnectionDetailView
        {...props}
        remoteFilePort={remoteFilePort}
        remoteTerminalPort={remoteTerminalPort}
      />
    ),
  };
});

export const ProjectWorkspaceSurface = lazy(async () => {
  const [directoryAdapterModule, gitAdapterModule, runAdapterModule, viewModule] = await Promise.all([
    import("../features/project-directory/adapters/TauriProjectDirectoryAdapter"),
    import("../features/project-git/adapters/TauriProjectGitAdapter"),
    import("../features/project-run/adapters/TauriProjectRunAdapter"),
    import("../features/project-directory/ui/ProjectWorkspaceSurface"),
  ]);
  const directoryPort = new directoryAdapterModule.TauriProjectDirectoryAdapter();
  const gitPort = new gitAdapterModule.TauriProjectGitAdapter();
  const runPort = new runAdapterModule.TauriProjectRunAdapter();
  type Props = Omit<
    ComponentProps<typeof viewModule.ProjectWorkspaceSurface>,
    "directoryPort" | "gitPort" | "runPort"
  >;
  return {
    default: (props: Props) => (
      <viewModule.ProjectWorkspaceSurface
        {...props}
        directoryPort={directoryPort}
        gitPort={gitPort}
        runPort={runPort}
      />
    ),
  };
});

export const ProjectConversationPlaceholder = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/project-conversation/adapters/TauriProjectConversationAdapter"),
    import("../features/project-conversation/ui/ProjectConversationPlaceholder"),
  ]);
  const port = new adapterModule.TauriProjectConversationAdapter();
  type Props = Omit<ComponentProps<typeof viewModule.ProjectConversationPlaceholder>, "port">;
  return {
    default: (props: Props) => <viewModule.ProjectConversationPlaceholder {...props} port={port} />,
  };
});

export const ContactConversationView = lazy(async () => {
  const module = await import("../features/contact-conversation/ui/ContactConversationView");
  return { default: module.ContactConversationView };
});

export const CreateProjectSheet = lazy(async () => {
  const [adapterModule, viewModule] = await Promise.all([
    import("../features/project-creation/adapters/TauriProjectCreationAdapter"),
    import("../features/project-creation/ui/CreateProjectSheet"),
  ]);
  const port = new adapterModule.TauriProjectCreationAdapter();
  type Props = Omit<ComponentProps<typeof viewModule.CreateProjectSheet>, "port">;
  return {
    default: (props: Props) => <viewModule.CreateProjectSheet {...props} port={port} />,
  };
});

export const RemoteConnectionEditorSheet = lazy(async () => {
  const module = await import("../features/remote-connection/ui/RemoteConnectionEditorSheet");
  return { default: module.RemoteConnectionEditorSheet };
});
