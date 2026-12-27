use std::collections::HashSet;
use std::path::Path;
use anyhow::Context;
use rusqlite::{params, Connection, OpenFlags};
use crate::model::{Candidate, Parsed, Resume};
use crate::text::{clean_user, one_line, cap_body};
use super::Adapter;

struct TextMessage {
    id: String,
    role: String,
    time_ms: i64,
    order: i64,
    texts: Vec<String>,
}

struct V2Transcript {
    messages: Vec<TextMessage>,
    message_ids: HashSet<String>,
    has_assistant_rows: bool,
    has_user_text: bool,
}

pub struct OpenCodeAdapter;

/// Bump when adapter output changes without the source `time_updated` changing,
/// so existing index rows reparse instead of keeping stale counts/transcripts.
const CACHE_REVISION: &str = "2";

impl Adapter for OpenCodeAdapter {
    fn agent(&self) -> &'static str { "opencode" }

    fn candidates(&mut self, home: &Path) -> anyhow::Result<Vec<Candidate>> {
        let db_path = opencode_db(home);
        if !db_path.exists() {
            return Ok(vec![]);
        }
        let conn = open_conn(&db_path)?;
        let session = session_table(&conn)?;
        let mut stmt = conn.prepare(&format!(
            "SELECT id, time_updated FROM {session} \
             WHERE parent_id IS NULL AND time_archived IS NULL",
        ))?;
        let out = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?
            .flatten()
            .map(|(id, updated_ms)| Candidate {
                source: format!("opencode:{id}"),
                version: format!("{updated_ms}:{CACHE_REVISION}"),
            })
            .collect();
        Ok(out)
    }

    fn parse(&mut self, home: &Path, c: &Candidate) -> anyhow::Result<Option<Parsed>> {
        let id = c.source.strip_prefix("opencode:").unwrap_or(&c.source);
        let db_path = opencode_db(home);
        let conn = open_conn(&db_path)?;
        let session = session_table(&conn)?;

        let row: Option<(String, Option<String>, Option<String>, i64, i64)> = conn.query_row(
            &format!(
                "SELECT COALESCE(title,''), directory, \
                 json_extract(model,'$.id'), \
                 COALESCE(time_created,0), COALESCE(time_updated,0) \
                 FROM {session} WHERE id=?1",
            ),
            params![id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        ).ok();

        let Some((db_title, cwd_opt, model_opt, created_ms, updated_ms)) = row else {
            return Ok(None);
        };
        let cwd = cwd_opt.unwrap_or_default();

        let rows = if session == "session_v2" {
            let v2 = v2_text_messages(&conn, id)?;
            let mut messages = v2.messages;
            // An upgraded store can keep frozen v1 rows beside a v2 session whose
            // transcript is still incomplete there (only user rows, or no rows at
            // all). Recover missing legacy messages only in that case; once v2 has
            // assistant rows, v2 is authoritative and frozen v1 summaries/compactions
            // must not be mixed back in.
            if table_exists(&conn, "message")? && table_exists(&conn, "part")? {
                let recover_assistant = !v2.has_assistant_rows;
                let recover_user = !v2.has_user_text;
                if recover_assistant || recover_user {
                    for message in legacy_text_messages(&conn, id)? {
                        if v2.message_ids.contains(&message.id) {
                            continue;
                        }
                        let recover = recover_assistant
                            || (recover_user && message.role == "user");
                        if recover {
                            messages.push(message);
                        }
                    }
                }
            }
            messages.sort_by(|a, b| {
                (a.time_ms, a.order, &a.id).cmp(&(b.time_ms, b.order, &b.id))
            });
            messages
        } else {
            legacy_text_messages(&conn, id)?
        };

        let mut messages: i64 = 0;
        let mut first_user: Option<String> = None;
        let mut last_assistant = String::new();
        let mut body_parts: Vec<String> = Vec::new();

        for message in &rows {
            let mut counted = false;
            for text in &message.texts {
                if message.role == "user" {
                    if let Some(t) = clean_user(text) {
                        if first_user.is_none() { first_user = Some(t.clone()); }
                        if !counted { messages += 1; counted = true; }
                        body_parts.push(t);
                    }
                } else if message.role == "assistant" && !text.is_empty() {
                    last_assistant = one_line(text, 300);
                    if !counted { messages += 1; counted = true; }
                    body_parts.push(text.clone());
                }
            }
        }

        if first_user.is_none() { return Ok(None); }
        let first_user = first_user.unwrap();

        // Title: use db_title unless it starts with "New session - ".
        let raw_title = if db_title.starts_with("New session - ") || db_title.is_empty() {
            one_line(&first_user, 80)
        } else {
            db_title
        };
        let title = one_line(&raw_title, 120);

        let mut body = format!("{}\n{}", title, body_parts.join("\n"));
        cap_body(&mut body, 1_000_000);

        Ok(Some(Parsed {
            id: id.to_string(),
            title,
            cwd,
            branch: None,
            model: model_opt.filter(|s| !s.is_empty()),
            created_ms,
            updated_ms,
            messages,
            first_user,
            last_assistant,
            body,
            resume: Resume::tab(
                String::new(),
                vec!["opencode".to_string(), "--session".to_string(), id.to_string()],
            ),
        }))
    }
}

fn opencode_db(home: &Path) -> std::path::PathBuf {
    home.join(".local/share/opencode/opencode.db")
}

fn open_conn(db_path: &Path) -> anyhow::Result<Connection> {
    let conn = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .with_context(|| format!("opening opencode db {}", db_path.display()))?;
    conn.execute_batch("PRAGMA busy_timeout=2000;")?;
    Ok(conn)
}

fn table_exists(conn: &Connection, name: &str) -> anyhow::Result<bool> {
    let count: i64 = conn.query_row(
        "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1",
        [name],
        |r| r.get(0),
    )?;
    Ok(count > 0)
}

/// OpenCode v2 migrates v1 sessions into `session_v2` and leaves the v1 tables
/// frozen alongside, so the v2 tables are the source of truth when present.
fn session_table(conn: &Connection) -> anyhow::Result<&'static str> {
    Ok(if table_exists(conn, "session_v2")? { "session_v2" } else { "session" })
}

/// Text messages for an OpenCode v2 session in message order: user text from
/// `session_message.data.text`; assistant text from `session_part` text parts
/// followed by inline `data.content` text items, matching OpenCode's `withParts`.
fn v2_text_messages(conn: &Connection, id: &str) -> anyhow::Result<V2Transcript> {
    let mut parts = conn.prepare(
        "SELECT json_extract(data,'$.text') FROM session_part \
         WHERE session_id = ?1 AND message_id = ?2 AND type = 'text' \
         ORDER BY ordinal",
    )?;
    let mut messages = conn.prepare(
        "SELECT id, type, COALESCE(time_created,0), seq, data FROM session_message \
         WHERE session_id = ?1 AND type IN ('user', 'assistant') \
         ORDER BY seq",
    )?;
    let mut transcript = V2Transcript {
        messages: Vec::new(),
        message_ids: HashSet::new(),
        has_assistant_rows: false,
        has_user_text: false,
    };
    let mut query = messages.query(params![id])?;
    while let Some(m) = query.next()? {
        let message_id: String = m.get(0)?;
        let kind: String = m.get(1)?;
        let time_ms: i64 = m.get(2)?;
        let order: i64 = m.get(3)?;
        let data: String = m.get(4)?;
        let value: serde_json::Value =
            serde_json::from_str(&data).unwrap_or(serde_json::Value::Null);
        transcript.message_ids.insert(message_id.clone());
        if kind == "user" {
            if let Some(text) = value.get("text").and_then(|v| v.as_str()) {
                if !text.is_empty() {
                    transcript.has_user_text = true;
                    transcript.messages.push(TextMessage {
                        id: message_id,
                        role: "user".to_string(),
                        time_ms,
                        order,
                        texts: vec![text.to_string()],
                    });
                }
            }
            continue;
        }
        transcript.has_assistant_rows = true;
        let mut texts = Vec::new();
        let mut found = parts.query(params![id, message_id])?;
        while let Some(part) = found.next()? {
            if let Some(text) = part.get::<_, Option<String>>(0)? {
                if !text.is_empty() {
                    texts.push(text);
                }
            }
        }
        if let Some(content) = value.get("content").and_then(|v| v.as_array()) {
            for part in content {
                if part.get("type").and_then(|v| v.as_str()) == Some("text") {
                    if let Some(text) = part.get("text").and_then(|v| v.as_str()) {
                        if !text.is_empty() {
                            texts.push(text.to_string());
                        }
                    }
                }
            }
        }
        if !texts.is_empty() {
            transcript.messages.push(TextMessage {
                id: message_id,
                role: "assistant".to_string(),
                time_ms,
                order,
                texts,
            });
        }
    }
    Ok(transcript)
}

/// Text messages from the frozen v1 `message`/`part` projection, grouped by
/// message id so multiple text parts count as one message.
fn legacy_text_messages(conn: &Connection, id: &str) -> anyhow::Result<Vec<TextMessage>> {
    let mut stmt = conn.prepare(
        "SELECT m.id, json_extract(m.data,'$.role'), COALESCE(m.time_created,0), \
         json_extract(p.data,'$.text') \
         FROM part p \
         JOIN message m ON m.id = p.message_id \
         WHERE p.session_id = ?1 \
         AND json_extract(p.data,'$.type') = 'text' \
         AND COALESCE(json_extract(p.data,'$.synthetic'),0) = 0 \
         ORDER BY m.time_created, m.id, p.id",
    )?;
    let mut query = stmt.query(params![id])?;
    let mut messages: Vec<TextMessage> = Vec::new();
    while let Some(row) = query.next()? {
        let message_id: String = row.get(0)?;
        let role: String = row.get(1)?;
        let time_ms: i64 = row.get(2)?;
        let text: Option<String> = row.get(3)?;
        let Some(text) = text.filter(|text| !text.is_empty()) else {
            continue;
        };
        if role != "user" && role != "assistant" {
            continue;
        }
        if let Some(last) = messages.last_mut().filter(|last| last.id == message_id) {
            last.texts.push(text);
            continue;
        }
        let order = messages.len() as i64;
        messages.push(TextMessage {
            id: message_id,
            role,
            time_ms,
            order,
            texts: vec![text],
        });
    }
    Ok(messages)
}
