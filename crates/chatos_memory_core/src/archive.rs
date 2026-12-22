// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Read-only legacy archive. A partial or corrupt migration can never become visible.
use super::*;
use memory_engine_sdk::archive::{Cursor, Entry, Page, PAGE_SIZE};

impl LocalMemory {
    pub async fn migrate_history(&self, page: Page) -> Result<Option<Cursor>> {
        if page.owner != self.owner
            || page.source != self.source
            || page.digest.len() != 64
            || page.total < 0
            || page.lines.len() > PAGE_SIZE
            || (page.more && page.lines.is_empty())
        {
            return Err(Error::Conflict);
        }
        let mut tx = self.write.begin().await?;
        let mut received = if let Some(after) = &page.after {
            sqlx::query_scalar::<_,i64>("SELECT received FROM mem_archive_progress WHERE ns=$1 AND digest=$2 AND total=$3 AND epoch=$4 AND last_id=$5")
                .bind(&self.ns).bind(&page.digest).bind(page.total).bind(page.epoch).bind(after)
                .fetch_optional(&mut *tx).await?.ok_or(Error::Stale)?
        } else {
            sqlx::query("DELETE FROM mem_archive WHERE ns=$1 AND staged=1")
                .bind(&self.ns)
                .execute(&mut *tx)
                .await?;
            0
        };
        let mut last = page.after.unwrap_or_default();
        for line in page.lines {
            let entry: Entry = serde_json::from_str(&line)?;
            if entry.id <= last
                || entry.text.trim().is_empty()
                || entry.text.len() > 524288
                || !matches!(entry.role.as_str(), "user" | "assistant")
            {
                return Err(Error::Invalid("archive row"));
            }
            for id in [
                &entry.id,
                &entry.thread,
                &entry.conversation,
                &entry.project,
            ] {
                checked(id)?;
            }
            let at = DateTime::parse_from_rfc3339(&entry.created_at)
                .map_err(|_| Error::Invalid("archive timestamp"))?;
            let digest = Sha256::digest(line.as_bytes()).to_vec();
            sqlx::query(
                "INSERT INTO mem_archive(ns,staged,id,at_us,payload,checksum) VALUES($1,1,$2,$3,$4,$5)",
            )
            .bind(&self.ns)
            .bind(&entry.id)
            .bind(at.timestamp_micros())
            .bind(line)
            .bind(digest)
            .execute(&mut *tx)
            .await?;
            last = entry.id;
            received += 1;
        }
        if received > page.total || page.more != (received < page.total) {
            return Err(Error::Conflict);
        }
        sqlx::query("DELETE FROM mem_archive_progress WHERE ns=$1")
            .bind(&self.ns)
            .execute(&mut *tx)
            .await?;
        if page.more {
            sqlx::query("INSERT INTO mem_archive_progress(ns,digest,total,epoch,last_id,received) VALUES($1,$2,$3,$4,$5,$6)")
                .bind(&self.ns).bind(&page.digest).bind(page.total).bind(page.epoch).bind(&last).bind(received).execute(&mut *tx).await?;
            tx.commit().await?;
            return Ok(Some(Cursor {
                after: last,
                digest: page.digest,
                total: page.total,
                epoch: page.epoch,
            }));
        }
        let mut hash = Sha256::new();
        let checksums = sqlx::query_scalar::<_, Vec<u8>>(
            "SELECT checksum FROM mem_archive WHERE ns=$1 AND staged=1 ORDER BY id",
        )
        .bind(&self.ns)
        .fetch_all(&mut *tx)
        .await?;
        if checksums.len() as i64 != received {
            return Err(Error::Conflict);
        }
        for digest in checksums {
            hash.update(digest)
        }
        if format!("{:x}", hash.finalize()) != page.digest {
            return Err(Error::Conflict);
        }
        sqlx::query("DELETE FROM mem_archive WHERE ns=$1 AND staged=0")
            .bind(&self.ns)
            .execute(&mut *tx)
            .await?;
        sqlx::query("UPDATE mem_archive SET staged=0 WHERE ns=$1 AND staged=1")
            .bind(&self.ns)
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        Ok(None)
    }

    pub async fn archive(&self, query: &str, offset: u32) -> Result<Value> {
        if query.len() > 1024 {
            return Err(Error::Invalid("archive query"));
        }
        let mut tx = self
            .read
            .begin_with("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
            .await?;
        let total = sqlx::query_scalar::<_, i64>(
            "SELECT count(*) FROM mem_archive WHERE ns=$1 AND staged=0",
        )
        .bind(&self.ns)
        .fetch_one(&mut *tx)
        .await?;
        let rows=sqlx::query_scalar::<_,String>("SELECT payload FROM mem_archive WHERE ns=$1 AND staged=0
              AND ($2='' OR strpos(lower((payload::json->>'text')),lower($3))>0 OR strpos((payload::json->>'conversation'),$4)>0)
              ORDER BY at_us DESC,id DESC LIMIT 21 OFFSET $5")
            .bind(&self.ns).bind(query).bind(query).bind(query).bind(offset as i64).fetch_all(&mut *tx).await?;
        tx.commit().await?;
        let mut bytes = 0;
        let mut items: Vec<Entry> = vec![];
        let mut more = false;
        for line in rows {
            bytes += line.len();
            if items.len() == 20 || (!items.is_empty() && bytes > 2 * 1024 * 1024) {
                more = true;
                break;
            }
            items.push(serde_json::from_str(&line)?);
        }
        Ok(json!({"total":total,"entries":items,"more":more}))
    }
}
