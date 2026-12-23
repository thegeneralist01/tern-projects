//! Antigravity CLI stores searchable text separately from its conversation summaries.
use super::Adapter;
use crate::db::open_readonly;
use crate::model::{Candidate, Parsed, Resume};
use crate::text::{cap_body, iso_ms, one_line, percent_decode};
use anyhow::{Context, Result};
use rusqlite::Connection;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::Path;

#[derive(Default)]
pub struct AgyAdapter {
    db: Option<Connection>,
    chunks: HashMap<String, Vec<i64>>,
}

impl Adapter for AgyAdapter {
    fn agent(&self) -> &'static str {
        "agy"
    }

    fn candidates(&mut self, home: &Path) -> Result<Vec<Candidate>> {
        *self = Self::default();
        let store = home.join(".gemini/antigravity-cli");
        let path = store.join("conversation_summaries.db");
        let conversations = store.join("conversations");
        if !path.try_exists()? {
            return Ok(vec![]);
        }
        let db = open_readonly(&path)?;
        db.execute_batch("PRAGMA busy_timeout=2000; BEGIN;")?;

        // The FTS conversation_id column is unindexed. Scan it once, then read
        // text by rowid only for changed chats, all from the same snapshot.
        let mut archived = HashSet::new();
        if db.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='conversations_fts')",
            [],
            |row| row.get::<_, bool>(0),
        )? {
            let mut stmt = db.prepare(
                "SELECT conversation_id, rowid, chunk_index, archived
                 FROM conversations_fts ORDER BY chunk_index",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(row) = rows.next()? {
                let id: String = row.get(0)?;
                // Chunk -1 contains conversation metadata only.
                if row.get::<_, bool>(3)? {
                    archived.insert(id);
                } else if row.get::<_, i64>(2)? >= 0 {
                    self.chunks.entry(id).or_default().push(row.get(1)?);
                }
            }
        }

        let mut candidates = Vec::new();
        {
            let mut stmt = db.prepare(
                "SELECT conversation_id, last_modified_time, step_count, title, preview, workspace_uris
                 FROM conversation_summaries
                 WHERE coalesce(parent_conversation_id, '') = '' AND step_count > 0",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(row) = rows.next()? {
                let id: String = row.get(0)?;
                if archived.contains(&id) || !valid_id(&id) {
                    continue;
                }
                // The shared summary cache can also contain desktop-only chats.
                // Only offer IDs backed by a CLI conversation (SQLite or legacy protobuf).
                let file = conversations.join(&id);
                if !file.with_extension("db").try_exists()?
                    && !file.with_extension("pb").try_exists()?
                {
                    continue;
                }
                // Search chunks may arrive after the summary has already been indexed.
                let mut version = Sha256::new();
                for column in [1, 3, 4, 5] {
                    version.update(row.get_ref(column)?.as_bytes()?);
                    version.update([0]);
                }
                version.update(row.get::<_, i64>(2)?.to_le_bytes());
                if let Some(chunks) = self.chunks.get(&id) {
                    for rowid in chunks {
                        version.update(rowid.to_le_bytes());
                    }
                }
                candidates.push(Candidate {
                    source: format!("agy:{id}"),
                    version: format!("{:x}", version.finalize()),
                });
            }
        }
        self.db = Some(db);
        Ok(candidates)
    }

    fn parse(&mut self, _home: &Path, c: &Candidate) -> Result<Option<Parsed>> {
        let id = c
            .source
            .strip_prefix("agy:")
            .context("invalid agy source")?;
        let db = self.db.as_ref().context("missing agy snapshot")?;
        let (title, preview, uris, modified): (String, String, String, String) = db.query_row(
            "SELECT title, preview, workspace_uris, last_modified_time
             FROM conversation_summaries WHERE conversation_id=?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )?;
        let updated_ms =
            iso_ms(&modified.replacen(' ', "T", 1)).context("invalid agy timestamp")?;
        let cwd = workspace(&uris).unwrap_or_default();
        let mut body = format!("{title}\n{preview}");
        let mut last_assistant = String::new();
        let mut first_user = String::new();
        let mut messages = 0;
        if let Some(chunks) = self.chunks.get(id) {
            let mut stmt = db.prepare_cached(
                "SELECT user_body, agent_body, user_step_byte_offsets, agent_step_byte_offsets
                 FROM conversations_fts WHERE rowid=?1",
            )?;
            for rowid in chunks {
                let mut rows = stmt.query([rowid])?;
                let row = rows.next()?.context("missing agy chunk")?;
                for role in 0..2 {
                    let text = row.get_ref(role)?.as_str_or_null()?.unwrap_or("");
                    if text.trim().is_empty() {
                        continue;
                    }
                    // Offsets are JSON pairs [step index, byte offset], stored as blobs.
                    let offsets = row
                        .get_ref(role + 2)?
                        .as_bytes_or_null()?
                        .unwrap_or_default();
                    let steps =
                        serde_json::from_slice::<Vec<(usize, usize)>>(offsets).unwrap_or_default();
                    messages += steps.len().max(1) as i64;
                    if role == 0 && first_user.is_empty() {
                        first_user = one_line(text, 120);
                    } else if role == 1 {
                        let start = steps.last().map_or(0, |pair| pair.1);
                        last_assistant = one_line(text.get(start..).unwrap_or(text), 300);
                    }
                    if body.len() < 1_000_000 {
                        body.push('\n');
                        body.push_str(text);
                        cap_body(&mut body, 1_000_000);
                    }
                }
            }
        }
        let Some(title) = [title, preview, first_user.clone()]
            .into_iter()
            .find(|s| !s.trim().is_empty())
        else {
            return Ok(None);
        };
        Ok(Some(Parsed {
            id: id.to_owned(),
            title: one_line(&title, 120),
            cwd,
            branch: None,
            model: None,
            // The summary store exposes only the last modification time.
            created_ms: updated_ms,
            updated_ms,
            messages,
            first_user,
            last_assistant,
            body,
            resume: Resume::tab(
                String::new(),
                vec!["agy".into(), "--conversation".into(), id.into()],
            ),
        }))
    }
}

fn valid_id(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => b == b'-',
            _ => b.is_ascii_hexdigit(),
        })
}

fn workspace(uris: &str) -> Option<String> {
    let folders: Vec<String> = serde_json::from_str(uris).ok()?;
    folders.iter().find_map(|uri| {
        let path = percent_decode(uri.strip_prefix("file:///")?);
        #[cfg(windows)]
        let path = path.replace('/', "\\");
        #[cfg(not(windows))]
        let path = format!("/{path}");
        (Path::new(&path).is_absolute() && !path.chars().any(char::is_control)).then_some(path)
    })
}
