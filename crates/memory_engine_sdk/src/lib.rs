// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

pub mod archive;
#[cfg(feature = "client")]
mod client;
mod models;
pub mod replication;
mod runtime_context;
mod token_estimator;

#[cfg(feature = "client")]
pub use self::client::{MemoryEngineClient, RunPendingRollupsOptions};
pub use self::models::{
    BatchSyncRecordsResponse, CompactTurnsResponse, ComposeContextBlock, ComposeContextMeta,
    ComposeContextPolicy, ComposeContextRequest, ComposeContextResponse, ComposeTokenBudget,
    CountThreadRecordsResponse, DashboardOverviewResponse, DeleteThreadResponse, EngineJobPolicy,
    EngineJobRun, EngineModelProfile, EngineRecord, EngineSource, EngineSubjectMemory,
    EngineSubjectMemoryScope, EngineSummary, EngineThread, EngineThreadSnapshot, GetThreadResponse,
    JobRunsBundleResponse, ListJobRunsRequest, ListResponse, ListSourcesRequest,
    ListSummariesByThreadLabelRequest, ProjectHistoryAttachment, ProjectHistoryMessage,
    ProjectHistoryPage, ProjectHistoryQuery, ProjectHistoryRequest, ProjectHistorySource,
    QuerySubjectMemoriesRequest, RotateSourceSecretResponse, RunPendingRollupsResponse,
    RunPendingSummariesResponse, RunPendingSummaryRebuildResponse, RunSubjectMemoryScopesResponse,
    RunThreadActiveSummaryResponse, RunThreadSummaryResponse, SdkAuthStatusResponse,
    SdkBatchSyncRecordsRequest, SdkComposeContextRequest, SdkCountThreadRecordsRequest,
    SdkDeleteThreadRecordsRequest, SdkDeleteThreadSummaryRequest,
    SdkGetLatestThreadSnapshotRequest, SdkGetRecordRequest, SdkGetThreadActiveSummaryStatusRequest,
    SdkGetThreadRequest, SdkGetThreadSnapshotByTurnRequest, SdkGetTurnProcessRecordsRequest,
    SdkListCompactTurnsRequest, SdkListSummariesByThreadLabelRequest, SdkListThreadRecordsRequest,
    SdkListThreadSummariesRequest, SdkListThreadsRequest, SdkQuerySubjectMemoriesRequest,
    SdkRunPendingRollupsRequest, SdkRunPendingSummariesRequest, SdkRunPendingSummaryRebuildRequest,
    SdkRunSubjectMemoryScopesRequest, SdkRunThreadActiveSummaryRequest, SdkRunThreadSummaryRequest,
    SdkUpsertSubjectMemoryScopeRequest, SdkUpsertThreadRequest, SdkUpsertThreadSnapshotRequest,
    SystemListSummariesByThreadLabelRequest, SystemQuerySubjectMemoriesRequest,
    SystemUpsertSubjectMemoryScopeRequest, ThreadRecordsPageResponse, ThreadSnapshotLookupResponse,
    TurnProcessRecordsResponse, TurnRecordSlice, UpsertRecordInput, UpsertSourceRequest,
    UpsertSubjectMemoryScopeRequest, UpsertThreadSnapshotRequest, PROJECT_HISTORY_EXCERPT_CHARS,
    PROJECT_HISTORY_MESSAGE_CHARS, PROJECT_HISTORY_OPERATION, PROJECT_HISTORY_PAGE_SIZE,
};
pub use self::models::{ComposeContextError, MEMORY_RECALL_CHANGED_CODE};
pub use self::models::{
    MemoryRecallEpoch, MemoryReviewAction, MemoryReviewContext, MemoryReviewFact,
    MemoryReviewReceipt, MemoryReviewRequest, MemoryReviewScope, MemoryReviewWriteRequest,
    MEMORY_RECALL_EPOCH_OPERATION, MEMORY_REVIEW_READ_OPERATION, MEMORY_REVIEW_WRITE_OPERATION,
};
pub use self::runtime_context::{
    issue_runtime_context_assertion, runtime_context_assertion_key_id,
    verify_runtime_context_assertion, ExpectedRuntimeContext, IssueRuntimeContextAssertion,
    RuntimeContextAssertionClaims, RuntimeContextAssertionIssuer,
    MEMORY_ENGINE_RUNTIME_CONTEXT_AUDIENCE, RUNTIME_CONTEXT_ASSERTION_OPERATIONS,
    RUNTIME_CONTEXT_MAX_TTL_SECONDS,
};
pub use self::token_estimator::{
    estimate_text_tokens, estimate_utf8_bytes_tokens, CONSERVATIVE_TOKEN_ESTIMATOR_ID,
};
