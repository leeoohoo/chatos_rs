// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::ClientStorageError;
use chatos_local_agent_protocol::LOCAL_AGENT_MAX_INPUT_BYTES;

pub(super) fn bind_retry(
    input_json: &str,
    retry_instruction: Option<&str>,
    coordinator_run_id: Option<&str>,
) -> Result<String, ClientStorageError> {
    let mut input: serde_json::Value = serde_json::from_str(input_json)
        .map_err(|error| ClientStorageError::InvalidState(error.to_string()))?;
    chatos_local_agent_protocol::TaskRetry {
        coordinator_run_id,
        instruction: retry_instruction,
    }
    .apply(&mut input)
    .map_err(ClientStorageError::InvalidState)?;
    let encoded = serde_json::to_string(&input)
        .map_err(|error| ClientStorageError::InvalidState(error.to_string()))?;
    if encoded.len() > LOCAL_AGENT_MAX_INPUT_BYTES {
        return Err(ClientStorageError::InvalidState(format!(
            "task input exceeds the {LOCAL_AGENT_MAX_INPUT_BYTES} byte limit"
        )));
    }
    Ok(encoded)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn appends_instructions_without_discarding_task_input() {
        let encoded = bind_retry(
            r#"{"objective":"ship","retry_instructions":["first"]}"#,
            Some("second"),
            None,
        )
        .expect("append instruction");
        let value: serde_json::Value = serde_json::from_str(&encoded).expect("decode");
        assert_eq!(value["objective"], "ship");
        assert_eq!(
            value["retry_instructions"],
            serde_json::json!(["first", "second"])
        );
    }

    #[test]
    fn accepts_the_same_instruction_for_a_new_attempt() {
        let encoded = bind_retry(
            r#"{"retry_instructions":["try the safe fallback"]}"#,
            Some(" try the safe fallback "),
            None,
        )
        .unwrap();
        let input: serde_json::Value = serde_json::from_str(&encoded).unwrap();
        assert_eq!(
            input["retry_instructions"],
            serde_json::json!(["try the safe fallback", "try the safe fallback"])
        );
    }
}
