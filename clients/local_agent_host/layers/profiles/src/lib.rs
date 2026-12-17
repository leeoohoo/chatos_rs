// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Shared business-profile adapters for the durable Local Agent runtime.

mod ai_step;
mod memory;
mod planner;
mod planner_support;
mod planner_tools;

pub use planner_support::task_plugin_choices;
pub use ai_step::{
    reduce_ai_step_outcome, ChatosAiRuntimeStepExecutor, ConservativeToolSafetyPolicy,
    DurableAiProfile, ExecutedLocalAiStep, LocalAiStepExecutor, LocalAiStepPlanner,
    LocalToolHookGate, NamedReadOnlyTools, PreparedLocalAiStep, ToolSafetyPolicy,
};
pub use planner::{
    ControlPlaneLocalAiStepPlanner, LocalCapabilityResolver, LocalHookContextProvider,
    LocalModelRuntimeResolver, ResolvedLocalCapabilities,
    TransientLocalModelRuntime, MAIN_CHAT_PROFILE_KEY, TASK_EXECUTION_PROFILE_KEY,
};
