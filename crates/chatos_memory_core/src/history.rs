// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use memory_engine_sdk::{
    ProjectHistoryMessage, ProjectHistoryPage, ProjectHistoryQuery, PROJECT_HISTORY_MESSAGE_CHARS,
    PROJECT_HISTORY_PAGE_SIZE,
};

#[derive(Default)]
pub struct TranscriptPage {
    pub records: Vec<EngineRecord>,
    pub turns: Vec<String>,
    pub before: Option<String>,
}

type Cursor = (String, i64, String);

fn cursor(raw: Option<&str>, identity: &str) -> Result<(i64, String)> {
    let Some(raw) = raw else {
        return Ok((i64::MAX, String::new()));
    };
    if raw.len() > 8192 {
        return Err(Error::Invalid("history cursor"));
    }
    let (id, at, key): Cursor = serde_json::from_str(raw)?;
    if id != identity {
        return Err(Error::Invalid("history cursor scope"));
    }
    Ok((at, key))
}

impl LocalMemory {
    /// Page by complete turns, using the first record timestamp and unit as a stable tie-break.
    pub async fn transcript(
        &self,
        thread: &str,
        conversation: &str,
        before: Option<&str>,
        limit: u32,
    ) -> Result<TranscriptPage> {
        let identity = hash(&(&self.ns, checked(thread)?, checked(conversation)?))?;
        let (at, last) = cursor(before, &identity)?;
        let mut tx = self.read.begin().await?;
        let limit = limit.clamp(1, 100) as usize;
        let mut units = sqlx::query_as::<_, (i64, String, String)>(
            "SELECT min(r.at_us) as first_at,r.unit,r.turn FROM mem_records r
             JOIN mem_scopes s USING(ns,scope) WHERE r.ns=? AND s.thread=? AND r.conversation=?
             GROUP BY r.unit HAVING (min(r.at_us),r.unit)<(?,?)
             ORDER BY first_at DESC,r.unit DESC LIMIT ?",
        )
        .bind(&self.ns)
        .bind(thread)
        .bind(conversation)
        .bind(at)
        .bind(last)
        .bind((limit + 1) as i64)
        .fetch_all(&mut *tx)
        .await?;
        let mut page = TranscriptPage::default();
        if units.len() > limit {
            units.truncate(limit);
            let row = &units[limit - 1];
            page.before = Some(serde_json::to_string(&(identity, row.0, &row.1))?);
        }
        let ids = units.iter().map(|r| &r.1).collect::<Vec<_>>();
        let rows=sqlx::query_as::<_,(String,String,String)>(
            "SELECT r.payload,s.agent,s.project FROM mem_records r JOIN mem_scopes s USING(ns,scope)
             WHERE r.ns=? AND s.thread=? AND r.conversation=? AND r.unit IN (SELECT value FROM json_each(?))
             ORDER BY r.at_us,r.id")
            .bind(&self.ns).bind(thread).bind(conversation).bind(serde_json::to_string(&ids)?)
            .fetch_all(&mut *tx).await?;
        tx.commit().await?;
        for (payload, agent, project) in rows {
            page.records
                .push(serde_json::from_str::<Message>(&payload)?.into_record(
                    self,
                    &Scope {
                        thread: thread.into(),
                        agent,
                        project,
                    },
                ));
        }
        page.turns = units.into_iter().map(|r| r.2).collect();
        Ok(page)
    }

    /// Callers must first authorize the project through the Host's project-history tool.
    pub async fn project_history(
        &self,
        project: &str,
        q: &ProjectHistoryQuery,
    ) -> Result<ProjectHistoryPage> {
        checked(
            project
                .strip_prefix("project:")
                .ok_or(Error::Invalid("project"))?,
        )?;
        q.validate().map_err(Error::Invalid)?;
        let identity = hash(&(&self.ns, project, &q.query))?;
        let (at, last) = cursor(q.cursor.as_deref(), &identity)?;
        let terms = q
            .query
            .as_deref()
            .unwrap_or_default()
            .split_whitespace()
            .map(|s| s.to_ascii_lowercase())
            .collect::<Vec<_>>();
        let phrase = terms
            .iter()
            .filter(|s| s.chars().count() >= 3)
            .map(|s| format!("\"{}\"", s.replace('"', "\"\"")))
            .collect::<Vec<_>>()
            .join(" AND ");
        // MATCH is a candidate filter only. Short CJK terms and punctuation use literal
        // substring comparisons in this project's rows. Never interpret input as FTS syntax.
        let mut query=sqlx::QueryBuilder::<sqlx::Sqlite>::new(
            "SELECT r.payload,s.thread,s.agent,r.at_us,r.id FROM mem_records r JOIN mem_scopes s USING(ns,scope) WHERE r.ns=");
        query.push_bind(&self.ns).push(" AND s.project=").push_bind(project)
            .push(" AND (r.at_us,r.id)<(").push_bind(at).push(",").push_bind(last).push(")")
            .push(" AND length(trim(r.body))>0 AND json_extract(r.payload,'$.thread_kind') IN ('main_chat','agent_conversation','agent_task','todo_execution')");
        if let Some(id) = &q.message_id {
            query.push(" AND r.id=").push_bind(id);
        }
        if !phrase.is_empty() {
            query
                .push(" AND r.rowid IN (SELECT rowid FROM mem_search WHERE mem_search MATCH ")
                .push_bind(phrase)
                .push(")");
        }
        for term in terms {
            query
                .push(" AND instr(lower(r.body),")
                .push_bind(term)
                .push(")>0");
        }
        query
            .push(" ORDER BY r.at_us DESC,r.id DESC LIMIT ")
            .push_bind((PROJECT_HISTORY_PAGE_SIZE + 1) as i64);
        let mut rows = query
            .build_query_as::<(String, String, String, i64, String)>()
            .fetch_all(&self.read)
            .await?;
        let mut page = ProjectHistoryPage::default();
        if rows.len() > PROJECT_HISTORY_PAGE_SIZE {
            rows.truncate(PROJECT_HISTORY_PAGE_SIZE);
            let last = &rows[PROJECT_HISTORY_PAGE_SIZE - 1];
            page.next_cursor = Some(serde_json::to_string(&(identity, last.3, &last.4))?);
        }
        for (payload, thread, agent, _, _) in rows {
            let m = serde_json::from_str::<Message>(&payload)?;
            let r = m.into_record(
                self,
                &Scope {
                    thread,
                    agent,
                    project: project.to_owned(),
                },
            );
            if let Some(mut message) = ProjectHistoryMessage::from_record(r) {
                if let Some(text) = &q.query {
                    message.excerpt(text)
                } else {
                    message.page_text(q.offset.unwrap_or(0), PROJECT_HISTORY_MESSAGE_CHARS)
                }
                page.messages.push(message);
            }
        }
        Ok(page)
    }
}
