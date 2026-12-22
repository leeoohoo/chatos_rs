use crate::conversation_history::ConversationContext;
use chatos_local_agent_domain::conversation_events::conversation_change;
use chatos_local_agent_protocol::{
    GetEventCursorCommand, HostCommand, HostResult, ListEventsCommand, LocalAgentEventPayloadMode,
    LocalAgentEventRecord,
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
    // None skips PostgreSQL reads. An empty list reconciles local history.
    local_turn_ids: Option<Vec<String>>,
    // Run progress can change without a new Turn revision. Send only identifiers
    // that passed conversation routing, never the process payload.
    run_ids: BTreeSet<String>,
    task_turn_ids: BTreeSet<String>,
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
        let context = ConversationContext::Header
            .load(&manager, &owner_user_id, &conversation_id)
            .await?;
        let conversation_version = context.conversation.version;
        let changed = conversation_version > input.observed_conversation_version;
        return Ok(ConversationRealtimeCursor {
            next_cursor: cursor,
            refresh_transcript: false,
            local_turn_ids: changed.then(Vec::new),
            run_ids: BTreeSet::new(),
            task_turn_ids: BTreeSet::new(),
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
    // New Hosts resolve the event page once for all subscribers. Only older
    // v53 Hosts need a context request to recover main Run identities.
    if let Some(result) = route_projected_page(
        &events,
        &conversation_id,
        next_cursor,
        input.observed_conversation_version,
    ) {
        return Ok(result);
    }
    let context = ConversationContext::WithTurns
        .load(&manager, &owner_user_id, &conversation_id)
        .await?;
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

fn route_projected_page(
    events: &[LocalAgentEventRecord],
    conversation_id: &str,
    next_cursor: i64,
    observed_version: u64,
) -> Option<ConversationRealtimeCursor> {
    let mut version = observed_version;
    for event in events {
        let hint = event.payload.get("conversation_version")?;
        if event.payload["conversation_id"].as_str() == Some(conversation_id) {
            if let Some(current) = hint.as_u64() {
                version = version.max(current);
            }
        }
    }
    Some(route_events(
        events,
        &HashMap::new(),
        conversation_id,
        next_cursor,
        version,
        observed_version,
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
    let mut run_ids = BTreeSet::new();
    let mut task_turn_ids = BTreeSet::new();
    let mut unknown_turn = false;
    let legacy = events
        .iter()
        .any(|event| event.payload.get("conversation_version").is_none());
    let mut refresh_transcript = false;
    for event in events {
        if !turn_by_run.contains_key(event.run_id.as_str())
            && event.payload["conversation_id"].as_str() != Some(conversation_id)
        {
            continue;
        }
        affected = true;
        let change = event.payload["conversation_change"]
            .as_str()
            .unwrap_or_else(|| conversation_change(&event.event_type));
        if change == "transcript" {
            refresh_transcript |=
                event.payload["conversation_id"].as_str() == Some(conversation_id);
            continue;
        }
        run_ids.insert(event.run_id.clone());
        if let Some(turn) = event.payload["task_turn_id"]
            .as_str()
            .filter(|id| !id.trim().is_empty())
        {
            task_turn_ids.insert(turn.to_owned());
        }
        let projected = event.payload.get("conversation_version").is_some();
        let refresh = if projected {
            match event.payload["history_refresh"].as_str() {
                Some("always") => true,
                Some("if_changed") => changed,
                _ => false,
            }
        } else {
            change == "writeback"
        };
        if refresh {
            match event.payload["turn_id"]
                .as_str()
                .filter(|id| !id.trim().is_empty())
            {
                Some(id) => {
                    turns.insert(id.to_owned());
                }
                None => unknown_turn = true,
            }
        } else if !projected && (changed || change == "terminal") {
            if let Some(turn) = turn_by_run.get(event.run_id.as_str()) {
                turns.insert((*turn).to_owned());
            }
        }
    }
    let local_turn_ids = if unknown_turn || (legacy && changed && turns.is_empty()) {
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
        run_ids,
        task_turn_ids,
    }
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
    fn task_progress_is_scoped_and_deduplicated_without_reading_history() {
        let progress = |id: &str, conversation: &str| LocalAgentEventRecord {
            event_id: "event".into(),
            cursor: 1,
            run_id: id.into(),
            event_type: "tool_batch_completed".into(),
            payload: serde_json::json!({"conversation_id":conversation, "task_turn_id":id}),
            created_at_unix_ms: 1,
        };
        let events = [
            progress("child", "c"),
            progress("child", "c"),
            progress("foreign", "other"),
        ];
        let result = route_events(&events, &HashMap::new(), "c", 3, 1, 1);
        assert_eq!(result.run_ids, BTreeSet::from(["child".to_owned()]));
        assert_eq!(result.task_turn_ids, BTreeSet::from(["child".to_owned()]));
        assert!(result.affected);
        assert!(result.local_turn_ids.is_none());
        assert!(!result.refresh_transcript);
    }

    #[test]
    fn shared_page_refreshes_late_turns_but_not_task_progress() {
        let fixture: serde_json::Value = serde_json::from_str(include_str!(
            "../../../contracts/local-agent/v53/fixtures/conversation-routing-success.json"
        ))
        .unwrap();
        let events: Vec<LocalAgentEventRecord> =
            serde_json::from_value(fixture["result"]["events"].clone()).unwrap();
        for (version, expected) in [
            (6, vec!["four", "one", "three"]),
            (7, vec!["four", "three"]),
        ] {
            let result = route_projected_page(&events, "c", 6, version).unwrap();
            assert_eq!(result.conversation_version, 7);
            assert_eq!(result.local_turn_ids.unwrap(), expected);
            assert_eq!(result.task_turn_ids, BTreeSet::from(["two".into()]));
            assert!(!result.run_ids.contains("other") && !result.run_ids.contains("detached"));
        }
        let task = route_projected_page(&events[2..3], "c", 3, 6).unwrap();
        assert!(task.local_turn_ids.is_none());
    }

    #[test]
    fn resolved_events_never_require_the_full_context_or_advance_another_conversation() {
        let event = |run: &str, payload| LocalAgentEventRecord {
            event_id: run.into(),
            run_id: run.into(),
            event_type: "run_succeeded".into(),
            cursor: 7,
            created_at_unix_ms: 1,
            payload,
        };
        let route = |events: &[LocalAgentEventRecord]| route_projected_page(events, "c", 7, 3);
        let other = event(
            "other",
            serde_json::json!({
                "conversation_id": "not-c", "turn_id":"foreign", "conversation_version": 99,"history_refresh":"always"
            }),
        );
        let unbound = event("unbound", serde_json::json!({"conversation_version":null}));
        for events in [&[][..], &[other.clone(), unbound][..]] {
            let result = route(events).unwrap();
            assert_eq!(result.next_cursor, 7);
            assert_eq!(result.conversation_version, 3);
            assert!(!result.affected);
            assert!(result.local_turn_ids.is_none() && result.run_ids.is_empty());
        }
        let terminal = event(
            "main",
            serde_json::json!({
                "conversation_id":"c", "conversation_version":3, "turn_id":"old","history_refresh":"always"
            }),
        );
        let local = route(&[other, terminal]).unwrap();
        assert_eq!(local.local_turn_ids, Some(vec!["old".into()]));
        assert_eq!(local.run_ids, BTreeSet::from(["main".to_owned()]));
        let current = event(
            "current",
            serde_json::json!({
                "conversation_id":"c","conversation_version":5,"turn_id":"current","history_refresh":"if_changed"
            }),
        );
        assert_eq!(route(&[current]).unwrap().conversation_version, 5);
        let unknown = event(
            "callback",
            serde_json::json!({
                "conversation_id":"c","conversation_version":3,"history_refresh":"always"
            }),
        );
        assert_eq!(route(&[unknown]).unwrap().local_turn_ids, Some(vec![]));
        let legacy = event("legacy", serde_json::Value::Null);
        assert!(route(std::slice::from_ref(&legacy)).is_none());
        let catch_up = route_events(&[legacy], &HashMap::new(), "c", 7, 4, 3);
        assert_eq!(catch_up.local_turn_ids, Some(vec![]));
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
        let mut hinted = event.clone();
        hinted.event_type = "future_event".into();
        hinted.payload["conversation_change"] = serde_json::json!("writeback");
        assert_eq!(route(&[hinted]).local_turn_ids, result.local_turn_ids);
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
