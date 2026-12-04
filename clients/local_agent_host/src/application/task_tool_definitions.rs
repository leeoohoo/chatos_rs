// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::{json, Value};

pub use chatos_local_agent_protocol::{
    LOCAL_AGENT_CANCEL_TASK_TOOL_NAME as CANCEL_TASK_TOOL,
    LOCAL_AGENT_CREATE_TASKS_TOOL_NAME as CREATE_TASKS_TOOL,
    LOCAL_AGENT_CREATE_TASK_TOOL_NAME as CREATE_TASK_TOOL,
    LOCAL_AGENT_DECIDE_TASK_ROUTE_TOOL_NAME as DECIDE_TASK_ROUTE_TOOL,
    LOCAL_AGENT_GET_TASK_DEPENDENCY_GRAPH_TOOL_NAME as GET_TASK_DEPENDENCY_GRAPH_TOOL,
    LOCAL_AGENT_GET_TASK_TOOL_NAME as GET_TASK_TOOL,
    LOCAL_AGENT_LIST_TASKS_TOOL_NAME as LIST_TASKS_TOOL,
    LOCAL_AGENT_RESOLVE_TASK_FOLLOWUP_TOOL_NAME as RESOLVE_TASK_FOLLOWUP_TOOL,
    LOCAL_AGENT_RETRY_TASK_TOOL_NAME as RETRY_TASK_TOOL,
    LOCAL_AGENT_TASK_TOOL_NAMES as TASK_TOOL_NAMES,
    LOCAL_AGENT_WAIT_FOR_TASK_COMPLETION_TOOL_NAME as WAIT_FOR_TASK_COMPLETION_TOOL,
};
pub const TASK_BUILTIN_KIND_VALUES: [&str; 8] = [
    "AskUser",
    "CodeMaintainerRead",
    "CodeMaintainerWrite",
    "TerminalController",
    "RemoteConnectionController",
    "RequirementSurveyRead",
    "RequirementSurveyWrite",
    "Notepad",
];
const TASK_SELECTABLE_BUILTIN_KIND_VALUES: [&str; 7] = [
    "CodeMaintainerRead",
    "CodeMaintainerWrite",
    "TerminalController",
    "RemoteConnectionController",
    "RequirementSurveyRead",
    "RequirementSurveyWrite",
    "Notepad",
];
pub const TASK_READ_ONLY_TOOLS: [&str; 5] = [
    LIST_TASKS_TOOL,
    GET_TASK_TOOL,
    DECIDE_TASK_ROUTE_TOOL,
    WAIT_FOR_TASK_COMPLETION_TOOL,
    GET_TASK_DEPENDENCY_GRAPH_TOOL,
];
pub const TASK_APPROVAL_EXEMPT_TOOLS: [&str; 5] = [
    CREATE_TASK_TOOL,
    CREATE_TASKS_TOOL,
    CANCEL_TASK_TOOL,
    RETRY_TASK_TOOL,
    RESOLVE_TASK_FOLLOWUP_TOOL,
];

pub fn task_model_tools() -> Vec<Value> {
    vec![
        json!({
            "type": "function",
            "name": LIST_TASKS_TOOL,
            "description": "List durable tasks created from the current conversation/project. Use this before answering any question about current Task state instead of relying on conversation history or retained Memory. execution_status reports whether the worker finished; result_status is the dependency gate; effective_status is the state to use when deciding whether work succeeded or can unblock descendants. Results are newest-first, mark superseded historical Tasks, and never include another conversation or account.",
            "parameters": {
                "type": "object",
                "properties": {
                    "status": {
                        "type": "string",
                        "enum": ["draft", "ready", "queued", "running", "succeeded", "failed", "blocked", "cancelled", "archived"]
                    },
                    "keyword": {"type": "string", "maxLength": 500},
                    "tag": {"type": "string", "maxLength": 256},
                    "scheduled_only": {"type": "boolean"},
                    "parent_task_id": {"type": "string", "maxLength": 256},
                    "source_run_id": {"type": "string", "maxLength": 256},
                    "limit": {"type": "integer", "minimum": 1, "maximum": 500, "default": 50},
                    "offset": {"type": "integer", "minimum": 0, "maximum": 100000, "default": 0}
                },
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": GET_TASK_TOOL,
            "description": "Get a durable task by task_id and resolve its complete replacement chain to the current leaf Task(s). Always use current_tasks for current state and effective_status for delivery/dependency decisions; execution_status=succeeded does not override result_status=failed or blocked. requested_task may be a cancelled or otherwise superseded historical Task.",
            "parameters": {
                "type": "object",
                "properties": {"task_id": {"type": "string", "minLength": 1}},
                "required": ["task_id"],
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": DECIDE_TASK_ROUTE_TOOL,
            "description": "Make the Host-auditable routing decision required by an active workflow Plugin before Main Chat completes. Choose durable_investigation only when the requested outcome is a read-only evidence report that needs project inspection but no mutation, command execution, Plugin, external MCP, or follow-up implementation. Choose durable_planning to produce a proposal, durable_execution to carry out an authorized request directly, or resume_plan to use the current plan as the execution contract. Choose direct_response only when Main Chat can fully answer without a Task. Decide semantically, never by keyword matching. Follow the Host-provided next_action.",
            "parameters": {
                "type": "object",
                "properties": {
                    "route": {
                        "type": "string",
                        "enum": ["direct_response", "durable_investigation", "durable_planning", "durable_execution", "resume_plan"]
                    },
                    "reason": {
                        "type": "string",
                        "minLength": 1,
                        "maxLength": 2000,
                        "description": "A concise semantic reason grounded in the user's requested outcome. Do not quote secrets or use keyword-match explanations."
                    },
                    "workflow": {
                        "type": "object",
                        "description": "Supply only when the current message acts on the exact Host-bound draft. For a status question or a separate request, omit workflow. Identity fields must exactly match the Host binding. current_user_quote must be copied from the current user message; historical assistant text is invalid. Use revise_exact only when the user changes an identifiable goal, scope, constraint, or acceptance condition. A status question or a repeated instruction to execute the same work does not revise the draft.",
                        "properties": {
                            "relation": {
                                "type": "string",
                                "enum": ["confirm_exact", "revise_exact", "abandon_exact", "clarify"]
                            },
                            "plan_id": {"type": "string", "minLength": 1},
                            "revision": {"type": "integer", "minimum": 1},
                            "markdown_sha256": {"type": "string", "pattern": "^[0-9a-f]{64}$"},
                            "binding_version": {"type": "integer", "minimum": 1},
                            "current_user_quote": {"type": "string", "minLength": 1, "maxLength": 1000},
                            "revision_instruction": {
                                "type": "string",
                                "minLength": 1,
                                "maxLength": 2000,
                                "description": "Required for revise_exact with durable_planning. Describe the concrete change requested in the quoted user message."
                            }
                        },
                        "required": ["relation", "plan_id", "revision", "markdown_sha256", "binding_version", "current_user_quote"],
                        "additionalProperties": false
                    }
                },
                "required": ["route", "reason"],
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": CREATE_TASK_TOOL,
            "description": "Create one coherent durable task for the current conversation/project. Write a self-contained, user-facing Task description, compile the minimum relevant prior context into context_summary, and explicitly select any required attachment_refs. The Task cannot inspect Main Chat history or retained Memory. Never dump the whole conversation, embed base64, or copy secrets. Use this only when splitting would not enable useful concurrency, specialization, ownership, or independent acceptance. The Rust Local Agent Host binds, validates, persists, schedules, and writes the result back locally.",
            "parameters": {
                "type": "object",
                "properties": {
                    "task_kind": {
                        "type": "string",
                        "enum": ["planning", "execution"],
                        "description": "Optional compatibility hint. After decide_task_route, the Host uses the selected Task kind and the current workflow state. Omit this field normally; an explicit conflicting value is rejected before any Task is created."
                    },
                    "after_plan_confirmation": {
                        "type": "string",
                        "enum": ["deliver_plan", "execute_plan"],
                        "default": "execute_plan",
                        "description": "For task_kind=planning, use deliver_plan when the user's requested outcome is the plan itself; confirmation then closes the workflow without creating a delivery Task. Use execute_plan only when the user already requested implementation or another durable action after confirmation. Ignored for execution Tasks."
                    },
                    "requirements": task_requirements_schema(),
                    "title": {"type": "string", "minLength": 1},
                    "objective": {"type": "string", "minLength": 1},
                    "expected_outputs": task_contract_list_schema("Concrete artifacts, decisions, reports, or verified changes this Task must return."),
                    "acceptance_criteria": task_contract_list_schema("Observable, evidence-based conditions that must be true before this Task can be reported complete."),
                    "final_response_max_chars": {"type":"integer", "minimum":1, "maximum":32000, "description":"Optional explicit maximum for the entire final user-facing response, counted in Unicode scalar values including whitespace, punctuation and Markdown. Set this when the user requires a bounded textual delivery; not a file-content limit."},
                    "description": task_description_schema(),
                    "context_summary": task_context_summary_schema(),
                    "attachment_refs": task_attachment_refs_schema(),
                    "input_payload": {},
                    "priority": {"type": "integer"},
                    "tags": {
                        "type": "array",
                        "items": {"type": "string"},
                        "uniqueItems": true
                    },
                    "default_model_config_id": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Optional explicit model configuration id for this Task. When omitted, inherit the model selected for the current Main Chat."
                    },
                    "thinking_level": thinking_level_override_schema(),
                    "requires_execution": {
                        "type": "boolean",
                        "description": "Whether this Task needs command execution, tests, builds, Git mutations, or file mutation. Project reads and the bounded read-only Git tools remain available without an execution workspace."
                    },
                    "verification_contract": verification_contract_schema(),
                    "git_evidence": git_evidence_schema(),
                    "enabled_builtin_kinds": builtin_kind_selection_schema(),
                    "notepad_user_request_quote": notepad_user_request_quote_schema(),
                    "external_mcp_config_ids": {
                        "type": "array",
                        "maxItems": 0,
                        "items": {"type": "string"},
                        "description": "External MCP configurations are not locally selectable yet; send an empty array."
                    },
                    "plugin_hints": plugin_hints_schema(),
                    "owned_paths": task_owned_paths_schema(),
                    "prerequisite_task_ids": prerequisite_task_ids_schema(),
                    "supersedes_task_ids": supersedes_task_ids_schema(),
                    "schedule": task_schedule_schema()
                },
                "required": ["requirements", "title", "objective", "context_summary", "attachment_refs", "expected_outputs", "acceptance_criteria", "requires_execution", "enabled_builtin_kinds"],
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": CREATE_TASKS_TOOL,
            "description": "Create a durable local multi-Task graph for a compound outcome. Give each Task its own user-facing description, minimum self-contained context_summary, and explicit attachment_refs; never forward the whole conversation, all Memory, base64, or secrets. Start every Task that can safely run now; independent Tasks must not wait for planning, reporting, persistence, or review work. Use prerequisite_refs only for a true hard gate whose concrete output is required before the dependent can begin. Use context_refs for useful related results that must never delay scheduling. Split auxiliary Solution/Notepad persistence, status writeback, archival, and summary work away from the core critical path. Each Task uses a unique client_ref and references may only name Tasks in this call.",
            "parameters": {
                "type": "object",
                "properties": {
                    "requirements": task_requirements_schema(),
                    "supersedes_task_ids": supersedes_task_ids_schema(),
                    "graph_goal": {"type": "string", "minLength": 1, "maxLength": 8000},
                    "decomposition_rationale": {
                        "type": "string",
                        "minLength": 1,
                        "maxLength": 8000,
                        "description": "Why these Tasks have distinct outputs or ownership and how the graph enables specialization, concurrency, dependencies, or independent acceptance."
                    },
                    "notification_policy": graph_notification_policy_schema(),
                    "final_delivery_ref": {
                        "type": "string", "minLength": 1,
                        "description": "Optional client_ref of the final synthesis/delivery Task. It must depend directly or transitively on every other Task. Its full user-facing result is delivered once to Main Chat instead of excerpts of all reports."
                    },
                    "tasks": {
                        "type": "array",
                        "minItems": 2,
                        "maxItems": 50,
                        "items": create_task_item_schema()
                    }
                },
                "required": ["requirements", "graph_goal", "decomposition_rationale", "tasks"],
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": CANCEL_TASK_TOOL,
            "description": "Cancel a pending or running task from the current conversation/project because it conflicts with the user's latest intent. When the current Run contains a pending task_followup_review, prefer resolve_task_followup so every candidate is decided together. A direct cancellation is reconciled atomically with that Task's review, but every remaining pending candidate must still be resolved before replacement work can be created.",
            "parameters": {
                "type": "object",
                "properties": {
                    "task_id": {"type": "string", "minLength": 1},
                    "reason": {"type": "string", "minLength": 1, "maxLength": 1000},
                    "replacement_task_ids": {
                        "type": "array",
                        "items": {"type": "string", "minLength": 1},
                        "uniqueItems": true,
                        "description": "New Task ids that supersede this Task. Replacement cancellations are internal plan maintenance and do not publish a user-facing cancellation callback."
                    }
                },
                "required": ["task_id", "reason"],
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": RETRY_TASK_TOOL,
            "description": "Retry one failed or blocked Task only during the current program-owned task_graph_recovery. Use it only when the Task contract is unchanged and current evidence identifies a concrete different safe correction. The Host rejects Tasks outside the current recovery context, stale versions, needs_review work, empty corrections, and repeated corrections. Use a replacement Task graph instead when method, capability, scope, ownership, or dependencies must change.",
            "parameters": {
                "type": "object",
                "properties": {
                    "task_id": {"type": "string", "minLength": 1},
                    "expected_version": {"type": "integer", "minimum": 1},
                    "correction": {"type": "string", "minLength": 1, "maxLength": 8000}
                },
                "required": ["task_id", "expected_version", "correction"],
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": WAIT_FOR_TASK_COMPLETION_TOOL,
            "description": "Use exactly once after tasks have been created or adjusted. This is a background handoff signal, not polling; immediately return a concise handoff summary because the final result is written back to this conversation.",
            "parameters": {"type": "object", "properties": {}, "additionalProperties": false}
        }),
        json!({
            "type": "function",
            "name": GET_TASK_DEPENDENCY_GRAPH_TOOL,
            "description": "Get the complete local dependency graph containing one task from the current conversation/project. ready is true only when the requested Task itself can be materialized now. blocked_by uses each prerequisite's effective_status, including its result_status dependency gate rather than execution_status alone.",
            "parameters": {
                "type": "object",
                "properties": {"task_id": {"type": "string", "minLength": 1}},
                "required": ["task_id"],
                "additionalProperties": false
            }
        }),
        super::task_followup_tool::definition(),
    ]
}

fn task_contract_list_schema(description: &str) -> Value {
    json!({
        "type": "array",
        "minItems": 1,
        "maxItems": 50,
        "items": {"type": "string", "minLength": 1, "maxLength": 4000},
        "description": description
    })
}

fn task_requirements_schema() -> Value {
    json!({
        "type": "array",
        "minItems": 1,
        "maxItems": 50,
        "items": {
            "type": "object",
            "properties": {
                "requirement_id": {"type": "string", "minLength": 1, "maxLength": 128},
                "source_quote": {"type": "string", "minLength": 1, "maxLength": 4000},
                "interpreted_requirement": {"type": "string", "minLength": 4, "maxLength": 4000, "description": "Observable result, not a referential phrase such as handle it or follow above."},
                "requires_change": {"type": "boolean"}
            },
            "required": ["requirement_id", "source_quote", "interpreted_requirement", "requires_change"],
            "additionalProperties": false
        },
        "description": "Trace every requested outcome to an exact excerpt of an authoritative user message. The Host binds the source message identity. Prefix every expected_outputs and acceptance_criteria entry with one or more bound markers such as [R1]."
    })
}

fn git_evidence_schema() -> Value {
    json!({
        "type": "string",
        "enum": ["snapshot", "snapshot_and_all_current_diffs"],
        "description": "Optional evidence requirement chosen by the Main Chat model. Set snapshot only when the requested outcome depends on current Git repository state, or snapshot_and_all_current_diffs when it requires inspecting every current change. The Task must collect successful read-only native Git results for the selected mode. Omit for ordinary source investigation, historical Git mentions, and requests that only limit Git use."
    })
}

fn verification_contract_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "subject_identity": {"type": "string", "minLength": 1, "maxLength": 512},
            "workflow_entry": {"type": "string", "minLength": 1, "maxLength": 4096},
            "checks": {
                "type": "array",
                "minItems": 1,
                "maxItems": 50,
                "items": {
                    "type": "object",
                    "properties": {
                        "check_id": {"type": "string", "minLength": 1, "maxLength": 128},
                        "depends_on": {
                            "type": "array",
                            "maxItems": 49,
                            "items": {"type": "string", "minLength": 1, "maxLength": 128},
                            "uniqueItems": true
                        }
                    },
                    "required": ["check_id", "depends_on"],
                    "additionalProperties": false
                }
            },
            "require_full_rerun": {"type": "boolean"}
        },
        "required": ["subject_identity", "workflow_entry", "checks", "require_full_rerun"],
        "additionalProperties": false,
        "description": "Optional frozen multi-check workflow. The project Skill, Plugin, or configuration supplies the authoritative workflow entry and check graph; do not invent a universal check list."
    })
}

fn task_description_schema() -> Value {
    json!({
        "type": "string",
        "description": "User-facing detail shown in Task Details and passed to the worker. Write it in the user's language. Explain what this Task will do, its scope and boundaries, meaningful steps or handoffs, and how the result will be delivered. Use a brief paragraph for simple work and short paragraphs or bullets for larger work. Use confirmed facts; avoid repeating the objective or acceptance criteria, inventing steps or requirements, and including credentials or raw internal context."
    })
}

fn task_context_summary_schema() -> Value {
    json!({
        "type": "string",
        "minLength": 1,
        "maxLength": 16000,
        "description": "A minimal, self-contained compilation of only the prior conversation facts this Task needs: concrete decisions, constraints, identifiers, paths, URLs, prior verified results, and the purpose of every selected attachment reference. Do not say 'see above', 'use previous chat', or 'read Memory'. Do not paste the whole conversation, raw logs, base64, passwords, tokens, API keys, Authorization headers, or other secret values. If no prior context is needed, state that explicitly."
    })
}

fn task_attachment_refs_schema() -> Value {
    json!({
        "type": "array",
        "maxItems": 32,
        "uniqueItems": true,
        "items": {
            "type": "string",
            "pattern": "^local-attachment:[A-Za-z0-9_.-]{1,200}$"
        },
        "description": "Only the opaque authorized_local_ref values for attachments this Task actually needs. Select from the current task_context_compilation_contract catalog. Use [] when no attachment is needed. Never include paths, bytes, data URLs, or base64."
    })
}

fn supersedes_task_ids_schema() -> Value {
    json!({
        "type": "array", "maxItems": 50, "uniqueItems": true,
        "items": {"type": "string", "minLength": 1},
        "description": "Ids of affected old Tasks selected with replace in the current task_followup_review, or terminal historical Tasks that corrected work supersedes. Do not call cancel_task first for a held replacement: creating this Task graph atomically cancels the held old Tasks, inserts the corrected work, and records the replacement chain. All ids must belong to this conversation. Omit for ordinary creation."
    })
}

fn thinking_level_override_schema() -> Value {
    json!({
        "type": "string",
        "enum": ["none", "auto", "minimal", "low", "medium", "high", "xhigh", "max"],
        "description": "Optional reasoning level override for this Task. Omit it to use the selected model configuration's default Thinking level. Use medium for implementation from an established diagnosis or checklist and for routine browser acceptance. Use high only when the Task must resolve substantial ambiguity, compare multiple plausible architectures or causes, or make a consequential synthesis; many steps, Plugin use, and broad regression coverage alone do not justify high."
    })
}

fn builtin_kind_selection_schema() -> Value {
    json!({
        "type": "array",
        "items": {"type": "string", "enum": TASK_SELECTABLE_BUILTIN_KIND_VALUES},
        "uniqueItems": true,
        "description": "Select only capabilities explicitly required by the user's requested deliverable or named input. Never add a capability because it might be useful for scratch work or generic persistence. In particular, select Notepad only when the user explicitly requests a Notepad record or identifies an existing note as input. AskUser is added automatically when required by policy; CodeMaintainerWrite implies CodeMaintainerRead; RequirementSurveyWrite implies RequirementSurveyRead."
    })
}

fn notepad_user_request_quote_schema() -> Value {
    json!({
        "type": "string",
        "minLength": 2,
        "maxLength": 500,
        "description": "Required only when enabled_builtin_kinds contains Notepad and Notepad was not explicitly selected in the UI. Copy an exact phrase from the current user message that asks to record/save something in Notepad or identifies an existing note as input. Do not paraphrase and do not use generic task text as evidence."
    })
}

fn plugin_hints_schema() -> Value {
    json!({
        "type": "array",
        "maxItems": 16,
        "items": {
            "type": "object",
            "properties": {
                "plugin_key": {"type": "string", "minLength": 1},
                "component_key": {"type": "string", "minLength": 1},
                "reason": {"type": "string", "maxLength": 1000}
            },
            "required": ["plugin_key", "component_key"],
            "additionalProperties": false
        }
    })
}

fn graph_notification_policy_schema() -> Value {
    json!({
        "type": "string",
        "enum": ["progress_summary", "all_tasks", "milestones", "graph_summary"],
        "default": "progress_summary",
        "description": "progress_summary (default) shows a short per-Run status message at actual execution start, updates it at completion/failure/block/cancel, then delivers one full final result. graph_summary is opt-in quiet mode; milestones emits marked milestones, failures/blockers and a final summary; all_tasks preserves legacy Task callbacks."
    })
}

fn create_task_item_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "client_ref": {"type": "string", "minLength": 1},
            "title": {"type": "string", "minLength": 1},
            "objective": {"type": "string", "minLength": 1},
            "expected_outputs": task_contract_list_schema("Concrete artifacts, decisions, reports, or verified changes owned by this Task."),
            "acceptance_criteria": task_contract_list_schema("Observable, evidence-based completion conditions for this Task."),
            "requirement_refs": {
                "type": "array",
                "minItems": 1,
                "items": {"type": "string", "minLength": 1, "maxLength": 128},
                "uniqueItems": true,
                "description": "Requirement ids this Task contributes diagnosis evidence, implementation, or verification to. Binding a requirement does not change this Task's objective or capabilities. A change requirement must also be referenced by at least one execution Task with write capability."
            },
            "final_response_max_chars": {"type":"integer", "minimum":1, "maximum":32000, "description":"Optional explicit maximum for the entire final user-facing response, counted in Unicode scalar values including whitespace, punctuation and Markdown. Set this when the user requires a bounded textual delivery; not a file-content limit."},
            "description": task_description_schema(),
            "context_summary": task_context_summary_schema(),
            "attachment_refs": task_attachment_refs_schema(),
            "input_payload": {},
            "priority": {"type": "integer"},
            "tags": {
                "type": "array",
                "items": {"type": "string"},
                "uniqueItems": true
            },
            "default_model_config_id": {
                "type": "string",
                "minLength": 1,
                "description": "Optional explicit model configuration id for this Task. When omitted, inherit the model selected for the current Main Chat."
            },
            "thinking_level": thinking_level_override_schema(),
            "requires_execution": {"type": "boolean"},
            "verification_contract": verification_contract_schema(),
            "git_evidence": git_evidence_schema(),
            "enabled_builtin_kinds": builtin_kind_selection_schema(),
            "notepad_user_request_quote": notepad_user_request_quote_schema(),
            "external_mcp_config_ids": {
                "type": "array",
                "maxItems": 0,
                "items": {"type": "string"}
            },
            "plugin_hints": plugin_hints_schema(),
            "owned_paths": task_owned_paths_schema(),
            "notification_milestone": notification_milestone_schema(),
            "prerequisite_refs": {
                "type": "array",
                "items": {"type": "string", "minLength": 1},
                "uniqueItems": true,
                "description": "Hard scheduling gates. Every referenced Task must finish execution and report result_status=succeeded before this Task may start. Never use for optional planning persistence, status writeback, archival, summaries, or independent review; use context_refs for those relationships."
            },
            "context_refs": {
                "type": "array",
                "items": {"type": "string", "minLength": 1},
                "uniqueItems": true,
                "description": "Non-blocking context relationships to other client_ref values. They are preserved for explanation and graph display but never delay scheduling. Use this for auxiliary plan persistence, status writeback, archival, summaries, independent review, or any related work whose failure must not stop the core deliverable."
            },
            "prerequisite_task_ids": prerequisite_task_ids_schema(),
            "schedule": task_schedule_schema()
        },
        "required": ["client_ref", "title", "objective", "context_summary", "attachment_refs", "expected_outputs", "acceptance_criteria", "requirement_refs", "requires_execution", "enabled_builtin_kinds"],
        "additionalProperties": false
    })
}

fn task_owned_paths_schema() -> Value {
    json!({
        "type": "array", "maxItems": 200,
        "items": {"type": "string", "minLength": 1, "maxLength": 4096},
        "uniqueItems": true,
        "description": "Normalized project-relative files or directories this Task may mutate through built-ins or Plugins. Independent writers must use disjoint paths; add a prerequisite when two Tasks may touch the same file. For CodeMaintainerWrite, an omitted or empty list claims the whole project. Plugin-only Tasks with no known project-file mutation may use an empty list and are isolated by Plugin runtime."
    })
}

fn notification_milestone_schema() -> Value {
    json!({
        "type": "boolean",
        "default": false,
        "description": "Under milestones policy, publish this Task's start and terminal result as an important user-visible milestone."
    })
}

fn prerequisite_task_ids_schema() -> Value {
    json!({
        "type": "array",
        "items": {"type": "string", "minLength": 1},
        "uniqueItems": true,
        "description": "Existing Task ids that must complete successfully before this Task runs. Use only ids returned by Task tools for the current user and project."
    })
}

fn task_schedule_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "mode": {"type": "string", "enum": ["manual", "once", "interval", "contact_async"]},
            "run_at": {"type": "string", "description": "Optional RFC 3339 time at which this Task may start."},
            "interval_seconds": {"type": "integer", "minimum": 1}
        },
        "additionalProperties": false,
        "description": "Optional scheduling request. Main Chat Tasks retain contact_async behavior; a supplied run_at delays execution."
    })
}
