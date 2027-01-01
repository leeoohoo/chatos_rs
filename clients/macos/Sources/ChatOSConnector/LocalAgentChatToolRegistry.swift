import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentChatToolProvider {
    static let toolDefinitions = makeToolDefinitions(language: .english)
    private static let chineseToolDefinitions = makeToolDefinitions(language: .simplifiedChinese)

    static func toolDefinitions(language: ChatOSLanguage) -> [AgentToolDefinition] {
        language == .english ? toolDefinitions : chineseToolDefinitions
    }

    static func messagePayload(language: ChatOSLanguage) -> AgentToolDefinition.PayloadRule {
        .init(text: "content", references: "document_refs",
              feedback: LocalAgentPromptCatalog.render(.feedbackContent, language: language))
    }

    private static func makeToolDefinitions(language: ChatOSLanguage) -> [AgentToolDefinition] {
        func text(_ key: LocalAgentPromptTemplate) -> String {
            LocalAgentPromptCatalog.render(key, language: language)
        }
        func schemaText(_ key: LocalAgentPromptTemplate) -> String {
            String(decoding: try! JSONEncoder().encode(text(key)), as: UTF8.self)
        }
        var definitions: [AgentToolDefinition] = [
            .init(
                name: workspaceSnapshotToolName,
                description: text(.toolWorkspaceSnapshot),
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: readAllUnreadToolName,
                description: text(.toolReadAllUnread),
                schema: Data(#"{"type":"object","properties":{"limit":{"type":"integer","minimum":1,"maximum":500}},"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: readAttachmentToolName,
                description: text(.toolReadAttachment),
                schema: Data(#"{"type":"object","properties":{"message_ref":{"type":"string","minLength":1,"maxLength":600},"attachment_ref":{"type":"string","minLength":1,"maxLength":600},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1,"maximum":12000}},"required":["message_ref","attachment_ref"],"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: createDocumentToolName,
                description: text(.toolCreateDocument),
                schema: Data("""
                {"type":"object","properties":{"name":{"type":"string","minLength":1,"maxLength":512},"title":{"type":"string","minLength":1,"maxLength":512},"markdown":{"type":"string","minLength":1,"maxLength":\(AgentCommunicationPolicy.standard.maximumDocumentBytes)}},"required":["name","title","markdown"],"additionalProperties":false}
                """.utf8),
                effect: .write
            ),
            .init(
                name: Self.proposeMemberToolName,
                description: text(.toolProposeMember),
                schema: Data(#"{"type":"object","properties":{"name":{"type":"string","minLength":1,"maxLength":120},"role":{"type":"string","minLength":1,"maxLength":160},"responsibility":{"type":"string","maxLength":8000},"role_prompt":{"type":"string","minLength":1,"maxLength":32000},"thinking_level":{"type":"string","enum":["auto","none","minimal","low","medium","high","xhigh","max"]},"rationale":{"type":"string","maxLength":4000}},"required":["name","role","role_prompt"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: proposeExistingMemberToolName,
                description: text(.toolProposeExistingMember),
                schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600},"target_agent_ref":{"type":"string","minLength":1,"maxLength":600},"role":{"type":"string","minLength":1,"maxLength":160},"responsibility":{"type":"string","maxLength":8000}},"required":["team_ref","target_agent_ref","role"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: proposeMemberRemovalToolName,
                description: text(.toolProposeMemberRemoval),
                schema: Data(#"{"type":"object","properties":{"target_agent_ref":{"type":"string","minLength":1,"maxLength":600},"reason":{"type":"string","minLength":1,"maxLength":4000},"handoff_plan":{"type":"string","maxLength":8000}},"required":["target_agent_ref","reason"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: deleteAgentToolName,
                description: text(.toolDeleteAgent),
                schema: Data(#"{"type":"object","properties":{"target_agent_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["target_agent_ref"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: sendMessageToolName,
                description: text(.toolSendMessage),
                schema: Data("""
                {"type":"object","properties":{"content":{"type":"string","minLength":1,"maxLength":\(AgentCommunicationPolicy.standard.maximumMessageCharacters)},"reply_to_message_ref":{"type":"string","minLength":1,"maxLength":600},"target_agent_ref":{"type":"string","minLength":1,"maxLength":600},"team_ref":{"type":"string","minLength":1,"maxLength":600},"document_refs":{"type":"array","minItems":1,"items":{"type":"string","minLength":1,"maxLength":600},"maxItems":\(AgentCommunicationPolicy.standard.maximumDocumentsPerMessage),"uniqueItems":true},"mention_agent_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":64,"uniqueItems":true}},"additionalProperties":false}
                """.utf8),
                effect: .write
            ),
            .init(
                name: completeHeartbeatToolName,
                description: text(.toolCompleteHeartbeat),
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: completeManagerCycleToolName,
                description: text(.toolCompleteManagerCycle),
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: todoListToolName,
                description: text(.toolTodoList),
                schema: Data(#"{"type":"object","properties":{"include_terminal":{"type":"boolean","default":false}},"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: todoScheduleStateToolName,
                description: text(.toolTodoScheduleState),
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: todoStartNextToolName,
                description: text(.toolTodoStartNext),
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: todoExecutionOptionsToolName,
                description: text(.toolTodoExecutionOptions),
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: todoDependencyOptionsToolName,
                description: text(.toolTodoDependencyOptions),
                schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["team_ref"],"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: todoAddToolName,
                description: text(.toolTodoAdd),
                schema: Data(#"{"type":"object","properties":{"title":{"type":"string","minLength":1,"maxLength":500},"detail":{"type":"string","maxLength":16000},"objective":{"type":"string","minLength":1,"maxLength":8000},"scope":{"type":"string","minLength":1,"maxLength":16000},"expected_outputs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"maxItems":64},"constraints":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"maxItems":64},"priority":{"type":"integer","minimum":0,"maximum":100,"default":50},"team_ref":{"type":"string","minLength":1,"maxLength":600},"assignee_ref":{"type":"string","minLength":1,"maxLength":600},"depends_on_todo_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":64},"source_message_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"minItems":1,"maxItems":64},"requires_execution":{"type":"boolean","default":true},"builtin_capabilities":{"type":"array","description":\#(schemaText(.fieldTodoCapabilities)),"items":{"type":"string","enum":["project_read","project_write","terminal","requirement_survey_read","requirement_survey_write"]}},"plugin_hints":{"type":"array","items":{"type":"object","properties":{"plugin_ref":{"type":"string","minLength":1,"maxLength":600},"reason":{"type":"string","maxLength":1000}},"required":["plugin_ref"],"additionalProperties":false},"maxItems":32}},"required":["title","team_ref"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: todoUpdateToolName,
                description: text(.toolTodoUpdate),
                schema: Data(#"{"type":"object","properties":{"todo_ref":{"type":"string","minLength":1,"maxLength":600},"title":{"type":"string","minLength":1,"maxLength":500},"detail":{"type":"string","maxLength":16000},"objective":{"type":"string","minLength":1,"maxLength":8000},"scope":{"type":"string","minLength":1,"maxLength":16000},"expected_outputs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"minItems":1,"maxItems":64},"constraints":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"maxItems":64},"priority":{"type":"integer","minimum":0,"maximum":100},"status":{"type":"string","enum":["pending","cancelled"]},"depends_on_todo_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":64},"source_message_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":64},"requires_execution":{"type":"boolean","default":true},"builtin_capabilities":{"type":"array","description":\#(schemaText(.fieldDashboardSummary)),"items":{"type":"string","enum":["project_read","project_write","terminal","requirement_survey_read","requirement_survey_write"]}},"plugin_hints":{"type":"array","items":{"type":"object","properties":{"plugin_ref":{"type":"string","minLength":1,"maxLength":600},"reason":{"type":"string","maxLength":1000}},"required":["plugin_ref"],"additionalProperties":false},"maxItems":32}},"required":["todo_ref"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: todoReorderToolName,
                description: text(.toolTodoReorder),
                schema: Data(#"{"type":"object","properties":{"todo_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"minItems":1,"maxItems":500,"uniqueItems":true}},"required":["todo_refs"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: todoReadProgressToolName,
                description: text(.toolTodoReadProgress),
                schema: Data(#"{"type":"object","properties":{"todo_ref":{"type":"string","minLength":1,"maxLength":600},"limit":{"type":"integer","minimum":1,"maximum":500,"default":100}},"required":["todo_ref"],"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: teamAssetListToolName,
                description: text(.toolTeamAssetList),
                schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600}},"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: teamAssetGetToolName,
                description: text(.toolTeamAssetGet),
                schema: Data(#"{"type":"object","properties":{"asset_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["asset_ref"],"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: teamAssetCreateToolName,
                description: text(.toolTeamAssetCreate),
                schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600},"category":{"type":"string","enum":["overview","current_progress","tech_stack","architecture","conventions","decision","reference"]},"title":{"type":"string","minLength":1,"maxLength":240},"markdown":{"type":"string","minLength":1,"maxLength":128000}},"required":["team_ref","category","title","markdown"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: teamAssetUpdateToolName,
                description: text(.toolTeamAssetUpdate),
                schema: Data(#"{"type":"object","properties":{"asset_ref":{"type":"string","minLength":1,"maxLength":600},"category":{"type":"string","enum":["overview","current_progress","tech_stack","architecture","conventions","decision","reference"]},"title":{"type":"string","minLength":1,"maxLength":240},"markdown":{"type":"string","minLength":1,"maxLength":128000}},"required":["asset_ref","category","title","markdown"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: teamAssetArchiveToolName,
                description: text(.toolTeamAssetArchive),
                schema: Data(#"{"type":"object","properties":{"asset_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["asset_ref"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: teamAssetReviewListToolName,
                description: text(.toolTeamAssetReviewList),
                schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600}},"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: teamAssetReviewResolveToolName,
                description: text(.toolTeamAssetReviewResolve),
                schema: Data(#"{"type":"object","properties":{"review_ref":{"type":"string","minLength":1,"maxLength":600},"outcome":{"type":"string","enum":["applied","rejected"]},"asset_ref":{"type":"string","minLength":1,"maxLength":600},"reason":{"type":"string","minLength":1,"maxLength":4000}},"required":["review_ref","outcome"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: projectDashboardGetToolName,
                description: text(.toolProjectDashboardGet),
                schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600}} ,"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: projectDashboardUpdateToolName,
                description: text(.toolProjectDashboardUpdate),
                schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600},"expected_revision":{"type":"integer","minimum":1},"phase":{"type":"string","minLength":1,"maxLength":240},"health":{"type":"string","enum":["on_track","at_risk","blocked","completed"]},"summary":{"type":"string","minLength":1,"maxLength":800,"description":\#(schemaText(.fieldDashboardAction))},"next_steps":{"type":"array","items":{"type":"string","minLength":1,"maxLength":240,"description":"一个使用自然语言描述的可执行动作"},"maxItems":5},"milestones":{"type":"array","maxItems":64,"items":{"type":"object","properties":{"id":{"type":"string","minLength":1,"maxLength":512},"title":{"type":"string","minLength":1,"maxLength":240},"detail":{"type":"string","maxLength":8000},"status":{"type":"string","enum":["pending","in_progress","blocked","completed"]},"progress_percent":{"type":"integer","minimum":0,"maximum":100},"acceptance_criteria":{"type":"array","items":{"type":"string","minLength":1,"maxLength":2000},"maxItems":32},"todo_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":128,"uniqueItems":true},"target_at_unix_ms":{"type":"integer","minimum":0}},"required":["id","title","status","progress_percent"],"additionalProperties":false}},"issues":{"type":"array","maxItems":64,"items":{"type":"object","properties":{"id":{"type":"string","minLength":1,"maxLength":512},"title":{"type":"string","minLength":1,"maxLength":240},"detail":{"type":"string","maxLength":8000},"requested_action":{"type":"string","minLength":1,"maxLength":4000},"severity":{"type":"string","enum":["info","warning","critical"]},"owner":{"type":"string","enum":["human","agent","external"]},"todo_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["id","title","requested_action","severity","owner"],"additionalProperties":false}}},"required":["team_ref","phase","health","summary"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: agentSkillActivateToolName,
                description: text(.toolAgentSkillActivate),
                schema: Data(#"{"type":"object","properties":{"skill_ref":{"type":"string","minLength":1,"maxLength":240}},"required":["skill_ref"],"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: agentSkillReadResourceToolName,
                description: text(.toolAgentSkillReadResource),
                schema: Data(#"{"type":"object","properties":{"skill_ref":{"type":"string","minLength":1,"maxLength":240},"relative_path":{"type":"string","minLength":1,"maxLength":1000},"offset":{"type":"integer","minimum":0},"max_chars":{"type":"integer","minimum":1,"maximum":160000,"default":160000}},"required":["skill_ref","relative_path"],"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: todoGetContextToolName,
                description: text(.toolTodoGetContext),
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
            ),
            .init(
                name: todoProgressAppendToolName,
                description: text(.toolTodoProgressAppend),
                schema: Data(#"{"type":"object","properties":{"stage":{"type":"string","maxLength":240},"detail":{"type":"string","minLength":1,"maxLength":16000}},"required":["detail"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: todoCompleteToolName,
                description: text(.toolTodoComplete),
                schema: Data(#"{"type":"object","properties":{"summary":{"type":"string"},"asset_update_suggestions":{"type":"array","maxItems":8,"items":{"type":"object","properties":{"category":{"type":"string","enum":["overview","current_progress","tech_stack","architecture","conventions","decision","reference"]},"title":{"type":"string","minLength":1,"maxLength":240},"markdown":{"type":"string","minLength":1,"maxLength":128000},"rationale":{"type":"string","minLength":1,"maxLength":4000}},"required":["category","title","markdown","rationale"],"additionalProperties":false}}},"additionalProperties":false}"#.utf8),
                effect: .write
            ),
            .init(
                name: todoBlockToolName,
                description: text(.toolTodoBlock),
                schema: Data(#"{"type":"object","properties":{"reason":{"type":"string","minLength":1,"maxLength":8000}},"required":["reason"],"additionalProperties":false}"#.utf8),
                effect: .write
            ),
        ]
        if let index = definitions.firstIndex(where: { $0.name == sendMessageToolName }) {
            definitions[index].payloadRule = messagePayload(language: language)
        }
        return definitions
    }
}
