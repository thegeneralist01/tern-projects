use crate::model::Assignment;
use crate::text::plain_path;
use anyhow::{bail, Context, Result};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Component, Path, PathBuf};

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "kebab-case", deny_unknown_fields)]
pub enum Request {
    Snapshot {
        view: String,
        per: i64,
        recent: i64,
        /// Scopes `recent` like Search's Worktree scope; absent keeps the global list.
        #[serde(default)]
        recent_cwd: Option<String>,
    },
    ProjectSave {
        id: Option<String>,
        name: String,
        icon: String,
        folders: Vec<String>,
        #[serde(default)]
        cwd: String,
    },
    ProjectRemove {
        id: String,
    },
    ProjectRematchChats {
        id: String,
        expected_created_ms: i64,
    },
    ChatUpdate {
        uid: String,
        pinned: Option<bool>,
        archived: Option<bool>,
        unread: Option<bool>,
        assignment: Option<Assignment>,
    },
    Archived {
        limit: i64,
        offset: i64,
    },
    SettingsUpdate {
        #[serde(default)]
        default_harness: Patch<Value>,
        icon_style: Option<String>,
        #[serde(default)]
        custom_commands: Patch<Value>,
    },
    #[cfg(windows)]
    ChooseFolder {
        start: Option<String>,
    },
    Folders {
        path: String,
        cwd: String,
        offset: i64,
        limit: i64,
    },
    Harnesses {
        #[serde(default)]
        refresh: bool,
    },
    Prs {
        roots: Vec<String>,
        #[serde(default)]
        refresh: bool,
    },
    RemoteSync { host: String },
    RemoteStatus,
    RemoteForget { host: String },
    RemoteFolders { host: String },
    RemoteLaunch {
        harness: String,
        host: String,
        path: String,
        #[serde(default)]
        custom_command: Option<String>,
    },
    LaunchPlan {
        harness: String,
        project_id: Option<String>,
        cwd: Option<String>,
        /// Local folder of a hybrid project to use as the primary folder.
        #[serde(default)]
        primary: Option<String>,
        #[serde(default)]
        custom_command: Option<String>,
    },
    DeletePreview {
        uid: String,
    },
    Delete {
        uid: String,
        expected_source: String,
        expected_version: String,
    },
    SourceIgnore {
        path: String,
        #[serde(default)]
        cwd: String,
    },
    SourceUnignore {
        path: String,
    },
    SourceIgnores,
    Transcript {
        uid: String,
    },
    Workspaces {
        request: crate::workspaces::Request,
    },
}

// Option<Value> cannot distinguish an absent field from an explicit JSON null.
#[derive(Debug, Default)]
pub enum Patch<T> {
    #[default]
    Missing,
    Present(T),
}
impl<'de, T: Deserialize<'de>> Deserialize<'de> for Patch<T> {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        T::deserialize(d).map(Self::Present)
    }
}

#[derive(Debug, Serialize)]
pub struct Project {
    pub id: String,
    pub name: String,
    pub icon: String,
    pub folders: Vec<String>,
    pub created_ms: i64,
}
pub struct Library {
    pub conn: Connection,
}

pub fn path(db: &Path) -> PathBuf {
    db.parent().unwrap_or(Path::new(".")).join("library.sqlite")
}
pub const REMOTE_PREFIX: &str = "ssh://";

/// `ssh://<host>/<abs path>` → `(host, path)` where path keeps its leading '/'.
pub fn remote_folder(value: &str) -> Option<(&str, &str)> {
    let rest = value.strip_prefix(REMOTE_PREFIX)?;
    let host = rest.split_once('/')?.0;
    Some((host, &rest[host.len()..]))
}
/// Lexically normalize a POSIX remote path; refuses control characters and escapes above root.
pub fn remote_path(path: &str) -> Result<String> {
    anyhow::ensure!(path.starts_with('/'), "Remote folder: an absolute path on the host is required");
    anyhow::ensure!(!path.contains(['\0', '\n', '\r']), "Remote folder: path contains a control character");
    let mut parts: Vec<&str> = Vec::new();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => { anyhow::ensure!(parts.pop().is_some(), "Remote folder: path escapes the host root"); }
            other => parts.push(other),
        }
    }
    Ok(format!("/{}", parts.join("/")))
}
/// Normalized `ssh://host/path` identity for a project source folder.
fn remote_folder_normalized(value: &str) -> Result<String> {
    let (host, path) = remote_folder(value).context("Source folders: malformed remote folder")?;
    crate::remote::validate_host(host).context("Source folders")?;
    Ok(format!("{REMOTE_PREFIX}{host}{}", remote_path(path).context("Source folders")?))
}
fn is_remote(value: &str) -> bool { value.starts_with(REMOTE_PREFIX) }
fn remote_path_within(cwd: &str, folder: &str) -> bool {
    let Ok(path) = remote_path(cwd) else { return false };
    folder == "/" || path == folder || path.strip_prefix(folder).is_some_and(|rest| rest.starts_with('/'))
}
pub fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64
}
pub fn id(s: &str) -> Result<i64> {
    let n = s.parse::<i64>().context("invalid project ID")?;
    anyhow::ensure!(n > 0 && n.to_string() == s, "invalid project ID");
    Ok(n)
}
impl Library {
    pub fn open(db: &Path) -> Result<Self> {
        let p = path(db);
        if let Some(parent) = p.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let _initialization = crate::db::initialization_lock(&p)?;
        let mut conn = Connection::open(&p).context("opening project library")?;
        conn.busy_timeout(std::time::Duration::from_millis(5000))?;
        conn.pragma_update(None, "foreign_keys", true)?;
        let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version < 4 {
            // Recheck under the write lock before initializing or migrating.
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
            if version == 0 {
                let tables: i64 = tx.query_row(
                    "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'",
                    [],
                    |r| r.get(0),
                )?;
                anyhow::ensure!(
                    tables == 0,
                    "unsupported library schema: unversioned nonempty database"
                );
                tx.execute_batch("
                    CREATE TABLE projects(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL,icon TEXT NOT NULL,created_ms INTEGER NOT NULL);
                    CREATE TABLE project_folders(project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,position INTEGER NOT NULL,path TEXT NOT NULL,PRIMARY KEY(project_id,position),UNIQUE(project_id,path));
                    CREATE TABLE chat_state(uid TEXT PRIMARY KEY,assignment TEXT NOT NULL DEFAULT 'automatic',project_id INTEGER REFERENCES projects(id) ON DELETE SET NULL,pinned_ms INTEGER,archived_ms INTEGER);
                    CREATE TABLE settings(key TEXT PRIMARY KEY,value TEXT NOT NULL);
                    PRAGMA user_version=1;")?;
            } else {
                anyhow::ensure!(
                    (1..=4).contains(&version),
                    "unsupported library schema version {version}; library was not overwritten"
                );
            }
            if version < 2 {
                validate_library(&tx)?;
                tx.execute_batch(
                    "CREATE TABLE project_chats(
                        project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
                        uid TEXT NOT NULL,
                        PRIMARY KEY(project_id,uid)
                    );
                    PRAGMA user_version=2;",
                )?;
            }
            if version < 3 {
                validate_library(&tx)?;
                // `path` is the exact supplied rule identity; `resolved` keeps the
                // alias target seen when the rule was added.
                tx.execute_batch(
                    "CREATE TABLE ignored_sources(path TEXT PRIMARY KEY,resolved TEXT NOT NULL);
                    PRAGMA user_version=3;",
                )?;
            }
            if version < 4 {
                validate_library(&tx)?;
                tx.execute_batch(
                    "ALTER TABLE chat_state ADD COLUMN unread_ms INTEGER;
                    PRAGMA user_version=4;",
                )?;
            }
            validate_library(&tx)?;
            tx.commit()?;
        } else {
            anyhow::ensure!(
                version == 4,
                "unsupported library schema version {version}; library was not overwritten"
            );
            validate_library(&conn)?;
        }
        conn.pragma_update(None, "journal_mode", "WAL")?;
        let lib = Self { conn };
        lib.settings()?;
        Ok(lib)
    }
    pub fn projects(&self) -> Result<Vec<Project>> {
        let mut stmt = self
            .conn
            .prepare("SELECT id,name,icon,created_ms FROM projects ORDER BY created_ms DESC,id")?;
        let mut projects = stmt
            .query_map([], |r| {
                Ok(Project {
                    id: r.get::<_, i64>(0)?.to_string(),
                    name: r.get(1)?,
                    icon: r.get(2)?,
                    created_ms: r.get(3)?,
                    folders: vec![],
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let mut folders = self
            .conn
            .prepare("SELECT path FROM project_folders WHERE project_id=? ORDER BY position")?;
        for p in &mut projects {
            p.folders = folders
                .query_map([id(&p.id)?], |r| r.get(0))?
                .collect::<rusqlite::Result<_>>()?;
            anyhow::ensure!(
                !p.folders.is_empty(),
                "malformed library: project {} has no source folders",
                p.id
            );
        }
        Ok(projects)
    }
    pub fn project(&self, project_id: &str) -> Result<Project> {
        self.projects()?
            .into_iter()
            .find(|p| p.id == project_id)
            .context("project no longer exists")
    }
    pub fn settings(&self) -> Result<Value> {
        let get = |key: &str| -> Result<Option<Value>> {
            let raw: Option<String> = self
                .conn
                .query_row("SELECT value FROM settings WHERE key=?", [key], |r| {
                    r.get(0)
                })
                .optional()?;
            raw.map(|s| serde_json::from_str(&s).context("malformed library setting"))
                .transpose()
        };
        let commands = normalize_custom_commands(&get("custom_commands")?.unwrap_or(json!([])))?;
        let mut default = get("default_harness")?.unwrap_or(Value::Null);
        if let Some(id) = default.as_str().and_then(|s| s.strip_prefix("custom:")) {
            if !commands.iter().any(|c| c.id == id) {
                default = Value::Null;
            }
        }
        validate_harness(&default, &commands)?;
        let style = get("icon_style")?.unwrap_or(json!("color"));
        anyhow::ensure!(
            style == "color" || style == "monochrome",
            "malformed icon_style setting"
        );
        Ok(json!({"default_harness":default,"icon_style":style,"custom_commands":custom_commands_json(&commands)}))
    }
    pub fn save_project(
        &mut self,
        project_id: Option<&str>,
        name: &str,
        icon: &str,
        folders: &[String],
        cwd: &str,
        home: &Path,
        index: &Connection,
    ) -> Result<Value> {
        let name = name.trim();
        anyhow::ensure!(!name.is_empty(), "Name: enter a project name");
        anyhow::ensure!(
            ["folder", "code", "terminal", "puzzle", "wrench", "rocket"].contains(&icon),
            "Icon: choose a supported icon"
        );
        anyhow::ensure!(
            !folders.is_empty(),
            "Source folders: at least one source folder is required"
        );
        let old = project_id.map(|i| self.project(i)).transpose()?;
        let mut paths = Vec::new();
        let mut seen = HashSet::new();
        for folder in folders {
            if is_remote(folder) {
                let normalized = remote_folder_normalized(folder)?;
                if seen.insert(normalized.clone()) { paths.push(normalized); }
                continue;
            }
            let expanded = expand(folder, cwd, home)?;
            // Editing must not force removal of a previously configured missing folder.
            let normalized = match readable_dir(&expanded) {
                Ok(p) => p,
                Err(e)
                    if old
                        .as_ref()
                        .is_some_and(|p| p.folders.iter().any(|s| Path::new(s) == expanded)) =>
                {
                    let _ = e;
                    lexical(&expanded)
                }
                Err(e) => return Err(e).context("Source folders"),
            };
            let normalized = normalized.to_string_lossy().into_owned();
            if seen.insert(normalized.clone()) {
                paths.push(normalized);
            }
        }
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let project_id = if let Some(project_id) = project_id {
            let project_key = project_id;
            let project_id = id(project_key)?;
            // Re-read folders under the library write lock. Keep current chat
            // identities, not a live rule for an old path that may be reused.
            let old_folders = {
                let mut stmt = tx.prepare(
                    "SELECT path FROM project_folders WHERE project_id=? ORDER BY position",
                )?;
                let folders = stmt.query_map([project_id], |r| r.get::<_, String>(0))?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                folders
            };
            anyhow::ensure!(!old_folders.is_empty(), "project no longer exists");
            if old_folders.len() != paths.len()
                || old_folders.iter().any(|folder| !paths.contains(folder))
            {
                let mut previous = old.context("missing project before folder change")?;
                previous.folders = old_folders;
                let mut membership = Membership::new(vec![previous]);
                let mut sessions = index.prepare(
                    "SELECT s.uid,s.cwd,s.host FROM sessions s
                     LEFT JOIN library.chat_state cs ON cs.uid=s.uid
                     WHERE COALESCE(cs.assignment,'automatic')='automatic'",
                )?;
                let mut records = sessions.query([])?;
                let mut retain = tx.prepare(
                    "INSERT OR IGNORE INTO project_chats(project_id,uid) VALUES(?,?)",
                )?;
                while let Some(row) = records.next()? {
                    let uid: String = row.get(0)?;
                    let cwd: String = row.get(1)?;
                    let host: String = row.get(2)?;
                    if membership.matches(project_key, &uid, &cwd, &host, "automatic", None)
                    {
                        retain.execute(params![project_id, uid])?;
                    }
                }
            }
            tx.execute(
                "UPDATE projects SET name=?,icon=? WHERE id=?",
                params![name, icon, project_id],
            )?;
            tx.execute(
                "DELETE FROM project_folders WHERE project_id=?",
                [project_id],
            )?;
            project_id
        } else {
            tx.execute(
                "INSERT INTO projects(name,icon,created_ms) VALUES(?,?,?)",
                params![name, icon, now_ms()],
            )?;
            tx.last_insert_rowid()
        };
        for (position, folder) in paths.iter().enumerate() {
            tx.execute(
                "INSERT INTO project_folders(project_id,position,path) VALUES(?,?,?)",
                params![project_id, position as i64, folder],
            )?;
        }
        tx.commit()?;
        Ok(json!({"project":self.project(&project_id.to_string())?}))
    }
    pub fn membership(&self) -> Result<Membership> {
        let mut membership = Membership::new(self.projects()?);
        let mut stmt = self.conn.prepare("SELECT project_id,uid FROM project_chats")?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let project_id = row.get::<_, i64>(0)?.to_string();
            membership
                .retained
                .entry(project_id)
                .or_default()
                .insert(row.get(1)?);
        }
        Ok(membership)
    }
    pub fn remove_project(&mut self, project_id: &str) -> Result<Value> {
        self.project(project_id)?;
        let tx = self.conn.transaction()?;
        let project_id = id(project_id)?;
        tx.execute(
            "UPDATE chat_state SET assignment='automatic',project_id=NULL WHERE project_id=?",
            [project_id],
        )?;
        tx.execute("DELETE FROM projects WHERE id=?", [project_id])?;
        tx.commit()?;
        Ok(json!({"ok":true}))
    }
    pub fn rematch_project_chats(
        &mut self,
        project_id: &str,
        expected_created_ms: i64,
    ) -> Result<Value> {
        let project_id = id(project_id)?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let created: Option<i64> = tx
            .query_row("SELECT created_ms FROM projects WHERE id=?", [project_id], |r| r.get(0))
            .optional()?;
        anyhow::ensure!(created.is_some(), "project no longer exists");
        anyhow::ensure!(
            created == Some(expected_created_ms),
            "project changed; close this prompt and refresh before trying again"
        );
        tx.execute("DELETE FROM project_chats WHERE project_id=?", [project_id])?;
        tx.commit()?;
        Ok(json!({"ok":true}))
    }
    pub fn update_chat(
        &mut self,
        uid: &str,
        pinned: Option<bool>,
        archived: Option<bool>,
        unread: Option<bool>,
        assignment: Option<Assignment>,
    ) -> Result<Value> {
        anyhow::ensure!(!uid.is_empty(), "missing chat UID");
        let assigned = match &assignment {
            Some(a) => match a.mode.as_str() {
                "project" => Some(id(&self
                    .project(
                        a.project_id
                            .as_deref()
                            .context("assignment requires project_id")?,
                    )?
                    .id)?),
                "automatic" | "none" => {
                    anyhow::ensure!(
                        a.project_id.is_none(),
                        "only project assignments accept project_id"
                    );
                    None
                }
                _ => bail!("invalid assignment mode"),
            },
            None => None,
        };
        let tx = self.conn.transaction()?;
        tx.execute("INSERT OR IGNORE INTO chat_state(uid) VALUES(?)", [uid])?;
        if let Some(pinned) = pinned {
            tx.execute("UPDATE chat_state SET pinned_ms=CASE WHEN ? THEN COALESCE(pinned_ms,?) ELSE NULL END WHERE uid=?", params![pinned,now_ms(),uid])?;
        }
        if let Some(archived) = archived {
            tx.execute("UPDATE chat_state SET archived_ms=CASE WHEN ? THEN COALESCE(archived_ms,?) ELSE NULL END WHERE uid=?", params![archived,now_ms(),uid])?;
        }
        if let Some(unread) = unread {
            tx.execute("UPDATE chat_state SET unread_ms=CASE WHEN ? THEN COALESCE(unread_ms,?) ELSE NULL END WHERE uid=?", params![unread,now_ms(),uid])?;
        }
        if let Some(a) = assignment {
            tx.execute(
                "UPDATE chat_state SET assignment=?,project_id=? WHERE uid=?",
                params![a.mode, assigned, uid],
            )?;
        }
        tx.commit()?;
        Ok(json!({"ok":true}))
    }
    pub fn update_settings(
        &mut self,
        default: Patch<Value>,
        style: Option<String>,
        custom_commands: Patch<Value>,
    ) -> Result<Value> {
        let current = self.settings()?;
        let commands = match &custom_commands {
            Patch::Present(v) => normalize_custom_commands(v)?,
            Patch::Missing => normalize_custom_commands(&current["custom_commands"])?,
        };
        let next_default = match &default {
            Patch::Present(v) => v.clone(),
            Patch::Missing => current["default_harness"].clone(),
        };
        validate_harness(&next_default, &commands)?;
        if let Some(style) = &style {
            anyhow::ensure!(
                style == "color" || style == "monochrome",
                "invalid icon style"
            );
        }
        let tx = self.conn.transaction()?;
        if let Patch::Present(v) = default {
            tx.execute("INSERT INTO settings(key,value) VALUES('default_harness',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [v.to_string()])?;
        }
        if let Some(style) = style {
            tx.execute("INSERT INTO settings(key,value) VALUES('icon_style',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [json!(style).to_string()])?;
        }
        if let Patch::Present(_) = custom_commands {
            tx.execute("INSERT INTO settings(key,value) VALUES('custom_commands',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [custom_commands_json(&commands).to_string()])?;
        }
        tx.commit()?;
        Ok(json!({"settings":self.settings()?}))
    }
    /// `[{path}]`; each path is the exact identity `unignore_source` accepts.
    pub fn ignored_sources(&self) -> Result<Value> {
        let mut stmt = self
            .conn
            .prepare("SELECT path FROM ignored_sources ORDER BY path")?;
        let rules = stmt
            .query_map([], |r| Ok(json!({"path": r.get::<_, String>(0)?})))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(Value::Array(rules))
    }
    pub fn ignore_source(&mut self, value: &str, cwd: &str, home: &Path) -> Result<Value> {
        // Missing historical folders stay valid: no existence check.
        let path = expand(value, cwd, home).context("Source folder")?;
        anyhow::ensure!(path.is_absolute(), "Source folder: an absolute path is required");
        let path = path.to_string_lossy();
        self.conn.execute(
            "INSERT OR IGNORE INTO ignored_sources(path,resolved) VALUES(?,?)",
            params![&*path, &*normalized(&path).to_string_lossy()],
        )?;
        Ok(json!({"ignored_sources":self.ignored_sources()?}))
    }
    pub fn unignore_source(&mut self, path: &str) -> Result<Value> {
        let removed = self
            .conn
            .execute("DELETE FROM ignored_sources WHERE path=?", [path])?;
        anyhow::ensure!(removed == 1, "ignored source folder no longer exists");
        Ok(json!({"ignored_sources":self.ignored_sources()?}))
    }
    pub fn ignores(&self) -> Result<Ignores> {
        let mut stmt = self.conn.prepare("SELECT path,resolved FROM ignored_sources")?;
        let mut rows = stmt.query([])?;
        let mut rules = Vec::new();
        while let Some(row) = rows.next()? {
            let path: String = row.get(0)?;
            let resolved: String = row.get(1)?;
            rules.push(lexical(Path::new(&path)));
            rules.push(normalized(&path));
            rules.push(PathBuf::from(resolved));
        }
        rules.retain(|rule| rule.is_absolute());
        Ok(Ignores { rules, cache: HashMap::new() })
    }
}

fn validate_library(conn: &Connection) -> Result<()> {
    validate_schema(conn)?;
    let malformed: i64 = conn.query_row("SELECT count(*) FROM chat_state WHERE assignment NOT IN ('automatic','project','none') OR (assignment='project' AND project_id IS NULL) OR (assignment!='project' AND project_id IS NOT NULL)", [], |r| r.get(0))?;
    anyhow::ensure!(malformed == 0, "malformed library chat assignments");
    Ok(())
}

fn validate_schema(conn: &Connection) -> Result<()> {
    let tables: &[(&str, &[(&str, &str, i64)])] = &[
        (
            "projects",
            &[
                ("id", "INTEGER", 1),
                ("name", "TEXT", 0),
                ("icon", "TEXT", 0),
                ("created_ms", "INTEGER", 0),
            ],
        ),
        (
            "project_folders",
            &[
                ("project_id", "INTEGER", 1),
                ("position", "INTEGER", 2),
                ("path", "TEXT", 0),
            ],
        ),
        (
            "chat_state",
            &[
                ("uid", "TEXT", 1),
                ("assignment", "TEXT", 0),
                ("project_id", "INTEGER", 0),
                ("pinned_ms", "INTEGER", 0),
                ("archived_ms", "INTEGER", 0),
                ("unread_ms", "INTEGER", 0),
            ],
        ),
        ("settings", &[("key", "TEXT", 1), ("value", "TEXT", 0)]),
        ("project_chats", &[("project_id", "INTEGER", 1), ("uid", "TEXT", 2)]),
        ("ignored_sources", &[("path", "TEXT", 1), ("resolved", "TEXT", 0)]),
    ];
    let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    for (table, expected) in tables {
        if (*table == "project_chats" && version < 2)
            || (*table == "ignored_sources" && version < 3)
        {
            continue;
        }
        let expected = if *table == "chat_state" && version < 4 {
            &expected[..expected.len() - 1]
        } else {
            *expected
        };
        let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
        let columns = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(5)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        anyhow::ensure!(
            columns.len() == expected.len()
                && columns.iter().zip(expected).all(|(actual, expected)| {
                    actual.0 == expected.0
                        && actual.1.eq_ignore_ascii_case(expected.1)
                        && actual.2 == expected.2
                }),
            "malformed library schema: unsupported {table} columns or primary key"
        );
    }
    let mut foreign_keys = conn.prepare("PRAGMA foreign_key_check")?;
    anyhow::ensure!(
        foreign_keys.query([])?.next()?.is_none(),
        "malformed library: invalid project references"
    );
    let malformed: i64 = conn.query_row(
        "SELECT count(*) FROM projects p WHERE trim(p.name)='' OR NOT EXISTS (SELECT 1 FROM project_folders f WHERE f.project_id=p.id AND f.position=0)",
        [], |r| r.get(0))?;
    anyhow::ensure!(
        malformed == 0,
        "malformed library: projects require a name and a Primary folder"
    );
    Ok(())
}
#[derive(Debug, Clone, Serialize, Deserialize)]
struct CustomCommand {
    id: String,
    name: String,
    command: String,
}
fn validate_harness(v: &Value, commands: &[CustomCommand]) -> Result<()> {
    if v.is_null() {
        return Ok(());
    }
    let Some(value) = v.as_str() else {
        bail!("invalid default harness");
    };
    if ["omp", "claude", "codex", "pi", "opencode", "cursor", "agy", "terminal"].contains(&value) {
        return Ok(());
    }
    if let Some(id) = value.strip_prefix("custom:") {
        anyhow::ensure!(
            commands.iter().any(|c| c.id == id),
            "Custom command not found: {id}"
        );
        return Ok(());
    }
    bail!("invalid default harness")
}
fn normalize_custom_commands(v: &Value) -> Result<Vec<CustomCommand>> {
    let items = v.as_array().context("invalid custom commands")?;
    anyhow::ensure!(items.len() <= 50, "Too many custom commands");
    let mut out = Vec::new();
    let mut ids = HashSet::new();
    for item in items {
        let id = item
            .get("id")
            .and_then(Value::as_str)
            .context("Custom command is missing an id")?;
        anyhow::ensure!(
            !id.is_empty()
                && id.len() <= 64
                && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')),
            "Custom command id is invalid"
        );
        anyhow::ensure!(ids.insert(id.to_owned()), "Duplicate custom command id: {id}");
        let name = item
            .get("name")
            .and_then(Value::as_str)
            .context("Custom command is missing a name")?
            .trim();
        anyhow::ensure!(
            !name.is_empty() && name.len() <= 120 && !name.contains(['\0', '\n', '\r']),
            "Custom command name is invalid"
        );
        let command = item
            .get("command")
            .and_then(Value::as_str)
            .context("Custom command is missing a command")?
            .trim();
        anyhow::ensure!(
            !command.is_empty() && command.len() <= 4096 && !command.contains(['\0', '\n', '\r']),
            "Custom command is invalid"
        );
        out.push(CustomCommand {
            id: id.to_owned(),
            name: name.to_owned(),
            command: command.to_owned(),
        });
    }
    Ok(out)
}
fn custom_commands_json(commands: &[CustomCommand]) -> Value {
    serde_json::to_value(commands).unwrap_or_else(|_| json!([]))
}
pub fn lexical(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for c in path.components() {
        match c {
            Component::CurDir => {}
            Component::ParentDir => {
                if matches!(out.components().next_back(), Some(Component::Normal(_))) {
                    out.pop();
                }
            }
            _ => out.push(c.as_os_str()),
        }
    }
    out
}
pub fn expand(value: &str, cwd: &str, home: &Path) -> Result<PathBuf> {
    anyhow::ensure!(!value.is_empty(), "enter a folder path");
    anyhow::ensure!(
        !value.contains(['\0', '\n', '\r']),
        "folder path contains a control character"
    );
    let path = if value == "~" {
        home.to_owned()
    } else if value.starts_with("~/") || value.starts_with("~\\") {
        home.join(&value[2..])
    } else {
        PathBuf::from(value)
    };
    let path = if path.is_absolute() {
        path
    } else {
        anyhow::ensure!(
            Path::new(cwd).is_absolute(),
            "a current working directory is required for relative paths"
        );
        Path::new(cwd).join(path)
    };
    Ok(lexical(&path))
}
pub fn readable_dir(path: &Path) -> Result<PathBuf> {
    anyhow::ensure!(
        path.is_dir(),
        "not an existing directory: {}",
        path.display()
    );
    std::fs::read_dir(path).with_context(|| format!("cannot read directory {}", path.display()))?;
    std::fs::canonicalize(path)
        .map(plain_path)
        .with_context(|| format!("cannot resolve directory {}", path.display()))
}

/// Run the Explorer folder picker in its own CLI process, without opening the library.
#[cfg(windows)]
pub fn choose_folder(start: Option<&str>) -> Result<Value> {
    use windows::core::HSTRING;
    use windows::Win32::Foundation::{ERROR_CANCELLED, HWND};
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_INPROC_SERVER,
        COINIT_APARTMENTTHREADED,
    };
    use windows::Win32::UI::Shell::{
        FileOpenDialog, IFileOpenDialog, IShellItem, SHCreateItemFromParsingName,
        FOS_FORCEFILESYSTEM, FOS_NOCHANGEDIR, FOS_PICKFOLDERS, SIGDN_FILESYSPATH,
    };

    struct Apartment;
    impl Drop for Apartment {
        fn drop(&mut self) {
            // SAFETY: created only after successful initialization on this thread.
            unsafe { CoUninitialize() }
        }
    }

    // SAFETY: all shell interfaces stay on this STA and drop before the apartment.
    // The shell allocates the result string; copy it before freeing it exactly once.
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED)?;
        let _apartment = Apartment;
        let dialog: IFileOpenDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER)?;
        dialog.SetOptions(
            dialog.GetOptions()? | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_NOCHANGEDIR,
        )?;
        if let Some(start) = start {
            // A folder removed since the last listing must not prevent browsing elsewhere.
            if let Ok(folder) = SHCreateItemFromParsingName::<_, _, IShellItem>(&HSTRING::from(start), None) {
                dialog.SetFolder(&folder)?;
            }
        }
        match dialog.Show(HWND::default()) {
            Err(e) if e.code() == ERROR_CANCELLED.to_hresult() => return Ok(json!({})),
            result => result?,
        }
        let path = dialog.GetResult()?.GetDisplayName(SIGDN_FILESYSPATH)?;
        let selected = path.to_string();
        CoTaskMemFree(Some(path.0.cast()));
        Ok(json!({"path": selected?}))
    }
}

pub fn folders(value: &str, cwd: &str, home: &Path, offset: i64, limit: i64) -> Result<Value> {
    anyhow::ensure!(
        offset >= 0 && (1..=100).contains(&limit),
        "invalid folder page"
    );
    let path = readable_dir(&expand(value, cwd, home)?)?;
    let mut entries = Vec::new();
    for entry in std::fs::read_dir(&path)? {
        let entry = entry?;
        if entry.path().is_dir() {
            entries.push((
                entry.file_name().to_string_lossy().into_owned(),
                entry.path(),
            ));
        }
    }
    entries.sort_by(|a, b| a.0.cmp(&b.0));
    let total = entries.len();
    let entries: Vec<_> = entries
        .into_iter()
        .skip(offset as usize)
        .take(limit as usize)
        .map(|(name, path)| json!({"name":name,"path":path}))
        .collect();
    Ok(json!({"path":path,"parent":path.parent(),"entries":entries,"total":total}))
}
/// Source-folder ignore rules matched by path components against both the
/// recorded and the resolved form of a path.
pub struct Ignores {
    rules: Vec<PathBuf>,
    cache: HashMap<String, bool>,
}
impl Ignores {
    pub fn is_empty(&self) -> bool {
        self.rules.is_empty()
    }
    pub fn covers(&mut self, path: &str) -> bool {
        if let Some(&hit) = self.cache.get(path) {
            return hit;
        }
        let raw = lexical(Path::new(path));
        // Relative paths would resolve against this process's cwd.
        let hit = raw.is_absolute()
            && (self.rules.iter().any(|rule| raw.starts_with(rule)) || {
                let resolved = normalized(path);
                self.rules.iter().any(|rule| resolved.starts_with(rule))
            });
        self.cache.insert(path.to_owned(), hit);
        hit
    }
}

pub struct Membership {
    folders: HashMap<String, Vec<PathBuf>>,
    /// project id → host (lowercase) → POSIX folder paths for that host.
    remote: HashMap<String, HashMap<String, Vec<String>>>,
    paths: HashMap<String, PathBuf>,
    retained: HashMap<String, HashSet<String>>,
}
fn normalized(path: &str) -> PathBuf {
    let path = resolved(path);
    #[cfg(windows)]
    {
        PathBuf::from(path.to_string_lossy().to_lowercase())
    }
    #[cfg(not(windows))]
    {
        path
    }
}
/// Canonical comparison key for a local path, matching project folder rules.
pub fn path_key(path: &str) -> String {
    normalized(path).to_string_lossy().into_owned()
}
/// `path` with symlinks resolved, so aliases such as /tmp and /private/tmp agree.
pub fn resolved(path: &str) -> PathBuf {
    std::fs::canonicalize(path).map(plain_path).unwrap_or_else(|_| {
        let path = lexical(Path::new(path));
        if path.is_absolute() {
            // Transcripts keep the old cwd after a directory move. Resolve its
            // surviving parent so aliases such as /var and /private/var agree.
            for parent in path.ancestors().skip(1) {
                if let Ok(resolved) = std::fs::canonicalize(parent) {
                    return plain_path(resolved).join(
                        path.strip_prefix(parent).expect("ancestor is a path prefix"),
                    );
                }
            }
        }
        path
    })
}
impl Membership {
    pub fn new(projects: Vec<Project>) -> Self {
        let mut folders = HashMap::new();
        let mut remote: HashMap<String, HashMap<String, Vec<String>>> = HashMap::new();
        for p in projects {
            let mut local = Vec::new();
            let mut project_remote: HashMap<String, Vec<String>> = HashMap::new();
            for f in &p.folders {
                if let Some((host, path)) = remote_folder(f) {
                    if let Ok(path) = remote_path(path) {
                        project_remote.entry(host.to_lowercase()).or_default().push(path);
                    }
                } else {
                    local.push(normalized(f));
                }
            }
            if !project_remote.is_empty() { remote.insert(p.id.clone(), project_remote); }
            folders.insert(p.id, local);
        }
        Self {
            folders,
            remote,
            paths: HashMap::new(),
            retained: HashMap::new(),
        }
    }
    pub fn matches(
        &mut self,
        project_id: &str,
        uid: &str,
        cwd: &str,
        host: &str,
        assignment: &str,
        assigned: Option<i64>,
    ) -> bool {
        match assignment {
            "none" => false,
            "project" => project_id.parse::<i64>().ok() == assigned,
            _ => {
                if self.retained.get(project_id).is_some_and(|uids| uids.contains(uid)) {
                    return true;
                }
                // Local folder rules never match remote chats and remote folder rules
                // never match local chats, even at the same path.
                if !host.is_empty() {
                    return self.remote.get(project_id).and_then(|hosts| hosts.get(&host.to_lowercase())).is_some_and(|folders| {
                        folders.iter().any(|folder| remote_path_within(cwd, folder))
                    });
                }
                if !self.paths.contains_key(cwd) {
                    self.paths.insert(cwd.to_owned(), normalized(cwd));
                }
                let path = &self.paths[cwd];
                path.is_absolute()
                    && self.folders.get(project_id).is_some_and(|folders| {
                        folders.iter().any(|folder| path.starts_with(folder))
                    })
            }
        }
    }
}
