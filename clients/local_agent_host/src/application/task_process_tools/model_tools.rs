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
            "description": "Record a concise, user-visible Task execution milestone and any acceptance checks whose state changed. The Task detail UI shows the frozen criteria immediately and overlays these updates while the Run is active. Report concrete evidence as soon as a criterion becomes in_progress, passed, failed, not_verified, blocked, or not_applicable; do not wait for the final response. Once evidence fully satisfies a criterion, the next meaningful milestone must mark it passed instead of leaving it in_progress until the final report. Combine criteria changed by the same evidence in one update. Do not log every low-level tool call and never include secrets or hidden reasoning.",
            "parameters": {
                "type": "object",
                "properties": {
                    "operation": {
                        "type": "string",
                        "enum": ["append", "replace", "clear"],
                        "default": "append"
                    },
                    "heading": {"type": "string", "maxLength": 240},
                    "content": {"type": "string", "maxLength": PROCESS_ENTRY_MAX_CHARS},
                    "acceptance_checks": {
                        "type": "array",
                        "maxItems": 50,
                        "items": {
                            "type": "object",
                            "properties": {
                                "criterion_index": {"type":"integer", "minimum":0},
                                "status": {"type":"string", "enum":["pending","in_progress","passed","failed","not_verified","blocked","not_applicable"]},
                                "evidence": {"type":"string", "maxLength":2000}
                            },
                            "required":["criterion_index","status"],
                            "additionalProperties":false
                        }
                    }
                },
                "additionalProperties": false
            }
        }),
        json!({
            "type": "function",
            "name": TASK_OUTCOME_REPORT_TOOL,
            "description": "Optionally submit a final Task outcome with a structured status and the complete user-facing response. The Host records your conclusion and delivers the response as written. Use your own judgment and evidence to decide when to finish. A plain final response also ends the Run.",
            "parameters": {
                "type": "object",
                "properties": {
                    "result_status": {
                        "type": "string",
                        "enum": ["succeeded", "failed", "blocked"],
                        "description": "Your assessment of the requested outcome. Use blocked when a prerequisite is outstanding, and state what remains in the response."
                    },
                    "final_response": {"type": "string", "description": "Complete final response to deliver to the user."},
                    "acceptance_checks": {
                        "type": "array", "maxItems": 50,
                        "items": {
                            "type": "object",
                            "properties": {
                                "criterion_index": {"type":"integer", "minimum":0},
                                "status": {"type":"string", "enum":["passed","failed","not_verified","blocked","not_applicable"]},
                                "evidence": {"type":"string", "minLength":1, "maxLength":2000}
                            },
                            "required":["criterion_index","status","evidence"],
                            "additionalProperties":false
                        }
                    },
                    "reason": {
                        "type": "string",
                        "description": "Evidence or context for the reported outcome."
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
                            "next_method": {"type":"string", "minLength":1, "maxLength":1000},
                            "user_question": {"type":"string", "minLength":1, "maxLength":1000}
                        },
                        "required": ["classification", "evidence"],
                        "additionalProperties": false,
                        "description": "Optional details about the blocker and what could resolve it."
                    },
                    "verification_report": {
                        "type": "object",
                        "properties": {
                            "subject_identity": {"type":"string", "minLength":1, "maxLength":512},
                            "full_rerun": {"type":"boolean"},
                            "checks": {
                                "type":"array", "minItems":1, "maxItems":50,
                                "items": {
                                    "type":"object",
                                    "properties": {
                                        "check_id": {"type":"string", "minLength":1, "maxLength":128},
                                        "status": {"type":"string", "enum":["passed","failed","skipped_due_to"]},
                                        "evidence": {"type":"string", "maxLength":2000},
                                        "skipped_due_to": {
                                            "type":"array", "maxItems":49, "uniqueItems":true,
                                            "items":{"type":"string", "minLength":1, "maxLength":128}
                                        }
                                    },
                                    "required":["check_id","status"],
                                    "additionalProperties":false
                                }
                            }
                        },
                        "required":["subject_identity","full_rerun","checks"],
                        "additionalProperties":false,
                        "description":"Optional structured verification findings."
                    }
                },
                "required": ["result_status", "reason"],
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
                "[Task Execution Process]\nUse `{}` for meaningful progress updates and `{}` to allocate or release a local service address. Finish with a plain final response or call `{}` with a status and the complete user-facing response. Base the outcome on the user request, observed results, and what remains. Record the actual limitations and any next step. Keep secrets and private reasoning out of progress updates and delivery.",
                TASK_PROCESS_RECORD_TOOL,
                TASK_PROCESS_ALLOCATE_SERVICE_TOOL,
                TASK_OUTCOME_REPORT_TOOL
            )
        }]
    })
}
