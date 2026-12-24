use super::*;

#[async_trait]
pub trait DirectRoomPauseStore: Send + Sync {
    async fn direct_room_pause(
        &self,
        command: &IdempotentCommand,
        owner: &str,
        room: &str,
        paused: Option<bool>,
        now: i64,
    ) -> Result<(bool, bool), ClientStorageError>;
}

pub trait LocalAgentStore:
    LocalAgentRunStore
    + DirectRoomPauseStore
    + LocalAgentToolStore
    + LocalAgentTaskStore
    + LocalPluginInstallationStore
    + LocalPluginHookBundleStore
    + LocalHookEventStore
    + LocalConversationStore
    + LocalConversationRuntimeSettingsStore
    + LocalNotepadStore
    + LocalRemoteConnectionStore
    + LocalAgentArtifactStore
    + LocalRequirementSurveyStore
    + LocalCapabilitySnapshotStore
    + LocalModelConfigSnapshotStore
    + LocalMemoryOutboxStore
    + LocalMemoryContextCacheStore
{
}

impl<T> LocalAgentStore for T where
    T: LocalAgentRunStore
        + DirectRoomPauseStore
        + LocalAgentToolStore
        + LocalAgentTaskStore
        + LocalPluginInstallationStore
        + LocalPluginHookBundleStore
        + LocalHookEventStore
        + LocalConversationStore
        + LocalConversationRuntimeSettingsStore
        + LocalNotepadStore
        + LocalRemoteConnectionStore
        + LocalAgentArtifactStore
        + LocalRequirementSurveyStore
        + LocalCapabilitySnapshotStore
        + LocalModelConfigSnapshotStore
        + LocalMemoryOutboxStore
        + LocalMemoryContextCacheStore
{
}
