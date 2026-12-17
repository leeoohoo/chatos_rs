use chatos_local_agent_protocol::{
    GetConversationCommand, GetEventCursorCommand, HostCommand, HostResult, ListEventsCommand,
    LocalAgentEventPayloadMode, LocalAgentEventRecord,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, HashMap};
use tauri::State;

use crate::host_lifecycle::HostManager;

const EVENT_PAGE_SIZE: u32 = 100;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConversationRealtimePollInput {
    owner_user_id: String,
    conversation_id: String,
    after_cursor: Option<i64>,
    observed_conversation_version: u64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ConversationRealtimeCursor {
    next_cursor: i64,
    conversation_version: u64,
    affected: bool,
    refresh_transcript: bool,
    // None skips SQLite reads. An empty list reconciles local history.
    local_turn_ids: Option<Vec<String>>,
}

#[tauri::command]
pub async fn poll_conversation_realtime(
    manager: State<'_, HostManager>,
    input: ConversationRealtimePollInput,
) -> Result<ConversationRealtimeCursor, String> {
    let owner_user_id = required("owner_user_id", input.owner_user_id)?;
    let conversation_id = required("conversation_id", input.conversation_id)?;
    let Some(after_cursor) = input.after_cursor else {
        let result = manager
            .execute(HostCommand::GetEventCursor(GetEventCursorCommand {
                owner_user_id: owner_user_id.clone(),
            }))
            .await?;
        let HostResult::EventCursor { cursor } = result else {
            return Err("Local Agent Host 返回了错误的事件游标响应。".into());
        };
        // Take the cursor first so writes racing the initial snapshot are replayed.
        let context = conversation_context(&manager, &owner_user_id, &conversation_id).await?;
        let conversation_version = context.conversation.version;
        let changed = conversation_version > input.observed_conversation_version;
        return Ok(ConversationRealtimeCursor {
            next_cursor: cursor,
            refresh_transcript: false,
            local_turn_ids: changed.then(Vec::new),
            conversation_version,
            affected: changed,
        });
    };
    let result = manager
        .execute(HostCommand::ListEvents(ListEventsCommand {
            owner_user_id: owner_user_id.clone(),
            after_cursor,
            limit: EVENT_PAGE_SIZE,
            run_id: None,
            event_type: None,
            newest_first: false,
            payload_mode: LocalAgentEventPayloadMode::Routing,
        }))
        .await?;
    let HostResult::Events {
        events,
        next_cursor,
    } = result
    else {
        return Err("Local Agent Host 返回了错误的事件响应。".into());
    };
    // No event means no new local work. Avoid serializing all historical Turns
    // on every idle poll, especially for long conversations.
    if events.is_empty() {
        return Ok(ConversationRealtimeCursor {
            next_cursor,
            conversation_version: input.observed_conversation_version,
            affected: false,
            refresh_transcript: false,
            local_turn_ids: None,
        });
    }
    let context = conversation_context(&manager, &owner_user_id, &conversation_id).await?;
    let turn_by_run = context
        .turns
        .iter()
        .map(|turn| (turn.run_id.as_str(), turn.turn_id.as_str()))
        .collect();
    Ok(route_events(
        &events,
        &turn_by_run,
        &conversation_id,
        next_cursor,
        context.conversation.version,
        input.observed_conversation_version,
    ))
}

fn route_events(
    events: &[LocalAgentEventRecord],
    turn_by_run: &HashMap<&str, &str>,
    conversation_id: &str,
    next_cursor: i64,
    conversation_version: u64,
    observed_version: u64,
) -> ConversationRealtimeCursor {
    let changed = conversation_version > observed_version;
    let mut affected = changed;
    let mut turns = BTreeSet::new();
    let mut unknown_turn = false;
    let mut refresh_transcript = false;
    for event in events {
        if !turn_by_run.contains_key(event.run_id.as_str())
            && event.payload["conversation_id"].as_str() != Some(conversation_id)
        {
            continue;
        }
        affected = true;
        if event.event_type == "memory_transcript_record_synced" {
            refresh_transcript |=
                event.payload["conversation_id"].as_str() == Some(conversation_id);
            continue;
        }
        // Keep in sync with NativeLocalAgentConversationService.isConversationWriteback.
        if matches!(
            event.event_type.as_str(),
            "task_callback_written_back"
                | "task_graph_written_back"
                | "requirement_plan_review_written_back"
                | "conversation_turn_started"
                | "conversation_turn_resumed"
                | "conversation_guidance_queued"
        ) {
            match event.payload["turn_id"]
                .as_str()
                .filter(|id| !id.is_empty())
            {
                Some(id) => {
                    turns.insert(id.to_owned());
                }
                None => unknown_turn = true,
            }
        } else if let Some(turn_id) = turn_by_run.get(event.run_id.as_str()) {
            // A version can include later pages. A terminal event must still
            // refresh its own Turn when another writeback shared the page.
            if changed
                || matches!(
                    event.event_type.as_str(),
                    "run_succeeded"
                        | "run_failed"
                        | "run_cancelled"
                        | "run_needs_review"
                        | "iteration_limit_reached"
                        | "claim_expired_needs_review"
                )
            {
                turns.insert((*turn_id).to_owned());
            }
        }
    }
    let local_turn_ids = if unknown_turn || (changed && turns.is_empty()) {
        Some(Vec::new())
    } else if turns.is_empty() {
        None
    } else {
        Some(turns.into_iter().collect())
    };
    ConversationRealtimeCursor {
        next_cursor,
        conversation_version,
        affected,
        refresh_transcript,
        local_turn_ids,
    }
}

async fn conversation_context(
    manager: &HostManager,
    owner_user_id: &str,
    conversation_id: &str,
) -> Result<chatos_local_agent_protocol::LocalConversationDetail, String> {
    let result = manager
        .execute(HostCommand::GetConversationContext(
            GetConversationCommand {
                owner_user_id: owner_user_id.to_owned(),
                conversation_id: conversation_id.to_owned(),
            },
        ))
        .await?;
    let HostResult::Conversation { conversation } = result else {
        return Err("Local Agent Host 返回了错误的会话响应。".into());
    };
    if conversation.conversation.owner_user_id != owner_user_id
        || conversation.conversation.conversation_id != conversation_id
    {
        return Err("Local Agent Host 返回了不匹配的会话。".into());
    }
    Ok(conversation)
}

fn required(field: &str, value: String) -> Result<String, String> {
    let value = value.trim().to_owned();
    if value.is_empty() || value.chars().any(char::is_control) {
        Err(format!("{field} is required"))
    } else {
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn polling_uses_bounded_event_pages() {
        assert!((1..=200).contains(&EVENT_PAGE_SIZE));
    }

    #[test]
    fn cursor_and_identifiers_are_validated() {
        assert!(required("conversation_id", "  ".into()).is_err());
        assert!(required("conversation_id", "conversation-1".into()).is_ok());
    }

    #[test]
    fn late_writebacks_route_by_turn_even_if_version_was_seen() {
        let mut event = LocalAgentEventRecord {
            event_id: "e".into(),
            cursor: 1,
            run_id: "task".into(),
            event_type: "task_callback_written_back".into(),
            payload: serde_json::json!({"conversation_id":"c","turn_id":"old"}),
            created_at_unix_ms: 1,
        };
        let route =
            |events: &[LocalAgentEventRecord]| route_events(events, &HashMap::new(), "c", 1, 3, 3);
        let result = route(&[event.clone(), event.clone()]);
        assert!(result.affected);
        assert_eq!(result.local_turn_ids, Some(vec!["old".to_owned()]));
        event.payload = serde_json::json!({"conversation_id":"c"});
        assert_eq!(route(&[event.clone()]).local_turn_ids, Some(vec![]));
        event.payload = serde_json::json!({"conversation_id":"other","turn_id":"old"});
        assert!(!route(&[event.clone()]).affected);
        event.event_type = "memory_transcript_record_synced".into();
        assert!(!route(&[event.clone()]).refresh_transcript);
        event.payload = serde_json::json!({"conversation_id":"c"});
        assert!(route(&[event.clone()]).refresh_transcript);
        event.event_type = "run_succeeded".into();
        event.payload = serde_json::Value::Null;
        let terminal = route_events(
            &[event],
            &HashMap::from([("task", "finished")]),
            "c",
            2,
            3,
            3,
        );
        assert_eq!(terminal.local_turn_ids, Some(vec!["finished".to_owned()]));
    }
}
