use chatos_local_agent_protocol::{
    GetConversationContextCommand, GetConversationHistoryCommand, HostCommand, HostResult,
    LocalConversationDetail, LocalConversationHistoryPage,
};
use tauri::State;

use crate::host_lifecycle::HostManager;

const CONVERSATION_HISTORY_PAGE_SIZE: u32 = 10;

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
) -> Result<LocalConversationHistoryPage, String> {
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
    Ok(*page)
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
