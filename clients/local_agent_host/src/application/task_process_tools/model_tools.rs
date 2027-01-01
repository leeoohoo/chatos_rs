use super::*;

pub fn task_process_model_tools() -> Vec<Value> {
    vec![
        json!({
            "type": "function",
            "name": TASK_PROCESS_ALLOCATE_SERVICE_TOOL,
            "description": "Allocate or release a Run-scoped loopback service address before starting a local server. Allocate returns the actual port and service_url; pass that port to the backend and the returned URL to dependent frontend processes. A busy preferred_port is never killed or taken over and automatically falls back to another port.",
            "parameters": {
                "type": "object",
                "properties": {
                    "operation": {"type": "string", "enum": ["allocate", "release"], "default": "allocate"},
                    "service_name": {"type": "string", "minLength": 1, "maxLength": 64},
                    "preferred_port": {"type": "integer", "minimum": 1024, "maximum": 65535},
                    "scheme": {"type": "string", "enum": ["http", "https"], "default": "http"}
                },
                "required": ["service_name"],
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": TASK_PROCESS_RECORD_TOOL,
            "description": "Record a concise, user-visible Task execution milestone when useful. Keep secrets and private reasoning out of updates.",
            "parameters": {
                "type": "object",
                "properties": {
                    "operation": {
                        "type": "string",
                        "enum": ["append", "replace", "clear"],
                        "default": "append"
                    },
                    "heading": {"type": "string", "maxLength": 240},
                    "content": {"type": "string", "maxLength": PROCESS_ENTRY_MAX_CHARS}
                },
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": TASK_OUTCOME_REPORT_TOOL,
            "description": "Record your assessment of the task and deliver the final response as written. A plain final response also ends the Run.",
            "parameters": {
                "type": "object",
                "properties": {
                    "result_status": {
                        "type": "string",
                        "enum": ["succeeded", "failed", "blocked"],
                        "description": "Your assessment of the requested outcome. Use blocked when a prerequisite is outstanding, and state what remains in the response."
                    },
                    "final_response": {"type": "string", "description": "Complete final response to deliver to the user."},
                    "reason": {
                        "type": "string",
                        "description": "Evidence or context for the reported outcome."
                    },
                    "acceptance_checks": {
                        "type":"array",
                        "description":"Optional observations about the supplied criteria, indexed from zero.",
                        "items":{"type":"object","additionalProperties":false,"required":["criterion_index","status"],
                            "properties":{"criterion_index":{"type":"integer","minimum":0},
                                "status":{"type":"string","enum":["passed","failed","blocked","not_verified","not_applicable"]},
                                "evidence":{"type":"string"}}}
                    },
                    "blocker": {
                        "type": "object",
                        "properties": {
                            "classification": {
                                "type": "string",
                                "enum": ["handled_locally", "retry_with_changed_method", "replan_required", "user_action_required", "unknown_side_effects_needs_review"]
                            },
                            "evidence": {"type":"string", "minLength":1, "maxLength":2000},
                            "failure_fingerprint": {"type":"string", "minLength":1, "maxLength":1000},
                            "previous_method": {"type":"string", "minLength":1, "maxLength":1000},
                            "next_method": {"type":"string", "minLength":1, "maxLength":1000,
                                "description":"Supply only a concrete, safe, untried alternative available now. Omit this field when progress depends on an unmet prerequisite."},
                            "user_action_kind": {
                                "type":"string",
                                "enum":["decision","authorization","interactive_login","private_input"],
                                "description":"For user_action_required only. Identify a choice reserved to the user, missing authorization, interactive login, or private input only the user possesses. Explain why it is essential in evidence. Never request secrets or delegate the work back to the user."
                            },
                            "user_question": {"type":"string", "minLength":1, "maxLength":1000,
                                "description":"Ask for one specific user-only action. Do not ask the user to run commands, fix dependencies, create builds, generate reports or perform technical checks."}
                        },
                        "required": ["classification"],
                        "additionalProperties": false,
                        "description": "Try feasible alternatives in the current run and finish independent work first. For technical blockers describe the evidence and previous method, use replan_required and omit user_question. For a user-only action supply both user_action_kind and user_question. If a side effect is uncertain use unknown_side_effects_needs_review."
                    }
                },
                "required": ["result_status"],
                "additionalProperties": false
            }
        }),
    ]
}

pub fn task_process_prompt_item() -> Value {
    json!({
        "type": "message",
        "role": "system",
        "content": [{
            "type": "input_text",
            "text": format!(
                "[Task Execution Process]\nUse `{}` for meaningful progress updates and `{}` to allocate or release a local service address. Finish with a plain final response or report your outcome through `{}`. Base the outcome on the user request, observed results, and what remains. Record the actual limitations and any next step. Keep secrets and private reasoning out of progress updates and delivery.",
                TASK_PROCESS_RECORD_TOOL,
                TASK_PROCESS_ALLOCATE_SERVICE_TOOL,
                TASK_OUTCOME_REPORT_TOOL
            )
        }]
    })
}
