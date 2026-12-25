use chatos_local_agent_protocol::{
    GetConversationContextCommand, GetConversationHistoryCommand, HostCommand, HostResult,
    LocalConversationDetail, LocalConversationHistoryPage, LocalConversationMessageRole,
};
use serde::Serialize;
use std::collections::HashMap;
use tauri::State;

use crate::host_lifecycle::HostManager;

const CONVERSATION_HISTORY_PAGE_SIZE: u32 = 10;

#[derive(Serialize)]
pub struct ConversationHistoryProjection {
    #[serde(flatten)]
    page: LocalConversationHistoryPage,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    reply_task_references: Vec<ReplyTaskReference>,
}

#[derive(Serialize)]
struct ReplyTaskReference {
    display_id: String,
    task_id: String,
    conversation_id: String,
    turn_id: String,
    user_message_id: String,
}

impl ConversationHistoryProjection {
    fn new(page: LocalConversationHistoryPage) -> Self {
        let messages: HashMap<_, _> = page
            .messages
            .iter()
            .map(|m| (m.message_id.as_str(), m))
            .collect();
        let turns: HashMap<_, _> = page.turns.iter().map(|t| (t.turn_id.as_str(), t)).collect();
        let mut references = Vec::new();
        for reply in page.visible_replies.iter().flatten() {
            let Some(message) = messages.get(reply.message_id.as_str()) else {
                continue;
            };
            let Some(turn) = turns.get(message.turn_id.as_str()) else {
                continue;
            };
            if message.role != LocalConversationMessageRole::Assistant {
                continue;
            }
            let callback = &message.metadata["task_runner_async"];
            // Match macOS projectedReply: legacy graph rows use their own task index.
            let legacy_task = reply
                .task_index
                .and_then(|index| message.content["tasks"].as_array()?.get(index));
            let task = legacy_task.unwrap_or(callback);
            let Some(task_id) = reference_text(&task["task_id"]) else {
                continue;
            };
            let source = if legacy_task.is_some() {
                &serde_json::Value::Null
            } else {
                callback
            };
            references.push(ReplyTaskReference {
                display_id: reply.display_id.clone(),
                task_id: task_id.to_owned(),
                conversation_id: reference_text(&source["source_session_id"])
                    .unwrap_or(&message.conversation_id)
                    .to_owned(),
                turn_id: reference_text(&source["source_turn_id"])
                    .unwrap_or(&turn.turn_id)
                    .to_owned(),
                user_message_id: reference_text(&source["source_user_message_id"])
                    .unwrap_or(&turn.user_message_id)
                    .to_owned(),
            });
        }
        Self {
            page,
            reply_task_references: references,
        }
    }
}

fn reference_text(value: &serde_json::Value) -> Option<&str> {
    value
        .as_str()
        .map(str::trim)
        .filter(|text| !text.is_empty())
}

/// Only reads that inspect Turn state need the full list of Runs.
#[derive(Clone, Copy)]
pub(crate) enum ConversationContext {
    Header,
    WithTurns,
}

impl ConversationContext {
    pub(crate) fn for_send(guidance_turn_id: Option<&str>) -> Self {
        if guidance_turn_id.is_some() {
            Self::WithTurns
        } else {
            Self::Header
        }
    }

    pub(crate) fn command(self, owner: &str, id: &str) -> HostCommand {
        HostCommand::GetConversationContext(GetConversationContextCommand {
            owner_user_id: owner.to_owned(),
            conversation_id: id.to_owned(),
            header_only: matches!(self, Self::Header),
        })
    }

    pub(crate) async fn load(
        self,
        manager: &HostManager,
        owner: &str,
        id: &str,
    ) -> Result<LocalConversationDetail, String> {
        let result = manager.execute(self.command(owner, id)).await?;
        let HostResult::Conversation { conversation } = result else {
            return Err("Local Agent Host 返回了错误的会话响应。".into());
        };
        if conversation.conversation.owner_user_id != owner
            || conversation.conversation.conversation_id != id
        {
            return Err("Local Agent Host 返回了不匹配的会话。".into());
        }
        Ok(conversation)
    }
}

#[tauri::command]
pub async fn load_conversation_history(
    manager: State<'_, HostManager>,
    owner_user_id: String,
    conversation_id: String,
    before_cursor: Option<String>,
    local_turn_ids: Option<Vec<String>>,
) -> Result<ConversationHistoryProjection, String> {
    let owner_user_id = required("owner_user_id", owner_user_id)?;
    let conversation_id = required("conversation_id", conversation_id)?;
    let result = manager
        .execute(HostCommand::GetConversationHistory(
            GetConversationHistoryCommand {
                owner_user_id: owner_user_id.clone(),
                conversation_id: conversation_id.clone(),
                before_cursor,
                limit: CONVERSATION_HISTORY_PAGE_SIZE,
                local_turn_ids,
            },
        ))
        .await?;
    let HostResult::ConversationHistory { mut page } = result else {
        return Err("Local Agent Host returned an unexpected history result".into());
    };
    if page.conversation.owner_user_id != owner_user_id
        || page.conversation.conversation_id != conversation_id
    {
        return Err("Local Agent Host returned mismatched conversation history".into());
    }
    // Older v53 hosts return only durable rows. Use the same domain projection.
    if page.visible_replies.is_none() {
        chatos_local_agent_domain::conversation_presentation::project_history(&mut page);
    }
    Ok(ConversationHistoryProjection::new(*page))
}

fn required(field: &str, value: String) -> Result<String, String> {
    let value = value.trim().to_owned();
    if value.is_empty() {
        Err(format!("{field} is required"))
    } else {
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn presentation_fixture() -> LocalConversationHistoryPage {
        let envelope: serde_json::Value = serde_json::from_str(include_str!(
            "../../../contracts/local-agent/v54/fixtures/conversation-presentation-success.json"
        ))
        .unwrap();
        serde_json::from_value(envelope["result"]["page"].clone()).unwrap()
    }

    #[test]
    fn reply_inspectors_bind_callbacks_and_legacy_rows_to_their_own_tasks() {
        let page = presentation_fixture();
        let projection = ConversationHistoryProjection::new(page.clone());
        let pairs: Vec<_> = projection
            .reply_task_references
            .iter()
            .map(|r| (r.display_id.as_str(), r.task_id.as_str()))
            .collect();
        assert!(pairs.contains(&("callback", "task-1")));
        assert!(pairs.contains(&("legacy::task-A", "task-A")));
        assert!(pairs.contains(&("legacy::task-B", "task-B")));
        assert!(!pairs
            .iter()
            .any(|(id, _)| ["delivery", "latest-main", "guidance"].contains(id)));
        assert_eq!(projection.page, page);
        let serialized = serde_json::to_value(projection).unwrap();
        assert!(serialized.get("conversation").is_some());
        assert!(serialized.get("page").is_none());
    }

    #[test]
    fn reply_inspector_uses_the_callback_source_and_ignores_blank_task_ids() {
        let mut page = presentation_fixture();
        let callback = page
            .messages
            .iter_mut()
            .find(|m| m.message_id == "callback")
            .unwrap();
        callback.metadata["task_runner_async"]["source_session_id"] =
            serde_json::json!("source-conversation");
        callback.metadata["task_runner_async"]["source_turn_id"] = serde_json::json!("source-turn");
        callback.metadata["task_runner_async"]["source_user_message_id"] =
            serde_json::json!("source-user");
        let projection = ConversationHistoryProjection::new(page.clone());
        let reference = projection
            .reply_task_references
            .iter()
            .find(|r| r.display_id == "callback")
            .unwrap();
        assert_eq!(
            (
                &*reference.conversation_id,
                &*reference.turn_id,
                &*reference.user_message_id
            ),
            ("source-conversation", "source-turn", "source-user")
        );
        page.messages
            .iter_mut()
            .find(|m| m.message_id == "callback")
            .unwrap()
            .metadata["task_runner_async"]["task_id"] = serde_json::json!("   ");
        assert!(!ConversationHistoryProjection::new(page)
            .reply_task_references
            .iter()
            .any(|r| r.display_id == "callback"));
    }

    #[test]
    fn new_messages_only_need_the_header_but_guidance_checks_turn_state() {
        for (turn, header_only) in [(None, true), (Some("turn-1"), false)] {
            let command = ConversationContext::for_send(turn).command("owner", "c");
            let HostCommand::GetConversationContext(input) = command else {
                panic!("unexpected command");
            };
            assert_eq!(input.header_only, header_only);
            assert_eq!(
                (input.owner_user_id.as_str(), input.conversation_id.as_str()),
                ("owner", "c")
            );
        }
    }

    #[test]
    fn history_page_size_matches_macos_source_of_truth() {
        assert_eq!(CONVERSATION_HISTORY_PAGE_SIZE, 10);
    }

    #[test]
    fn identifiers_must_not_be_empty() {
        assert!(required("conversation_id", "  ".into()).is_err());
        assert_eq!(
            required("conversation_id", " conversation-1 ".into()).unwrap(),
            "conversation-1"
        );
    }
}
