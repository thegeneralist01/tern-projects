use super::*;
use std::process::{Command, Stdio};

pub(super) struct Plan {
    agent: String,
    executable: PathBuf,
    id: String,
    ids: Vec<String>,
    databases: Vec<(PathBuf, String, Vec<&'static str>)>,
    rollouts: Vec<PathBuf>,
    /// OpenCode only: the CLI and store are v2 (`session_v2` tables); deletion
    /// runs with `--standalone` so no background service is left behind.
    opencode_v2: bool,
    pub(super) state: Vec<Value>,
}

pub(super) fn prepare(home: &Path, chat: &Chat) -> Result<super::Plan> {
    valid_id(&chat.id)?;
    let executable = crate::harnesses::native_delete_executable(home, &chat.agent)?;
    let opencode_v2 = crate::harnesses::opencode_v2_help(&executable.help);
    inspect(home, chat, executable.path, opencode_v2)
}

fn inspect(home: &Path, chat: &Chat, executable: PathBuf, opencode_v2: bool) -> Result<super::Plan> {
    let mut stamps = BTreeSet::new();
    stamps.insert(executable.canonicalize()?);
    let mut p = Plan {
        agent: chat.agent.clone(),
        executable,
        id: chat.id.clone(),
        ids: vec![chat.id.clone()],
        databases: vec![],
        rollouts: vec![],
        opencode_v2: false,
        state: vec![],
    };
    let mut targets = vec![];
    if chat.agent == "codex" {
        ensure!(
            is_uuid(&chat.id),
            "Codex permanent deletion requires an exact UUID, never a name or path"
        );
        let root = home.join(".codex");
        safe_path(home, &root, true)?;
        let mut paths = std::fs::read_dir(&root)?
            .map(|entry| Ok(entry?.path()))
            .collect::<Result<Vec<_>>>()?;
        paths.sort();
        for path in paths {
            let name = path
                .file_name()
                .context("Missing Codex database name")?
                .to_string_lossy();
            let table = if versioned(&name, "state_") {
                Some(("threads", "id"))
            } else if versioned(&name, "thread_history_") {
                Some(("thread_items", "thread_id"))
            } else {
                None
            };
            if let Some((table, column)) = table {
                validate_database(&root, &path)?;
                let conn = crate::db::open_readonly(&path)?;
                let conn = conn.unchecked_transaction()?;
                snapshot_rows(&conn, &path, table, &[column], &p.ids, &mut p.state)?;
                let count: i64 = conn.query_row(
                    &format!("SELECT count(*) FROM {table} WHERE {column}=?1"),
                    [&chat.id],
                    |r| r.get(0),
                )?;
                if count > 0 {
                    targets.push(format!(
                        "{}: {table}[{column}={}] (native cleanup)",
                        path.display(),
                        chat.id
                    ));
                }
                if table == "threads" && count > 0 {
                    let rollout: Option<String> = conn.query_row(
                        "SELECT rollout_path FROM threads WHERE id=?1",
                        [&chat.id],
                        |r| r.get(0),
                    )?;
                    if let Some(rollout) = rollout.filter(|s| !s.is_empty()) {
                        let path = if Path::new(&rollout).is_absolute() {
                            PathBuf::from(rollout)
                        } else {
                            home.join(rollout)
                        };
                        if path.try_exists()? {
                            let path = checked_rollout(&root, &path)?;
                            stamps.insert(path.clone());
                            p.rollouts.push(path);
                        }
                    }
                }
                p.databases.push((path, table.into(), vec![column]));
            }
        }
        if let Some(path) = chat
            .source
            .strip_prefix("codex:")
            .filter(|s| Path::new(s).is_absolute())
        {
            let path = checked_rollout(&root, Path::new(path))?;
            stamps.insert(path.clone());
            p.rollouts.push(path);
        }
        // List every matching rollout, including archived copies: native code must remove them all.
        for directory in ["sessions", "archived_sessions"] {
            let path = root.join(directory);
            if path.try_exists()? {
                collect_rollouts(&root, &path, &chat.id, &mut p.rollouts, &mut stamps)?;
            }
        }
        p.rollouts.sort();
        p.rollouts.dedup();
        targets.extend(p.rollouts.iter().map(|p| p.display().to_string()));
        ensure!(
            !targets.is_empty(),
            "No verifiable Codex source rows or rollouts remain"
        );
    } else {
        ensure!(
            chat.source == format!("opencode:{}", chat.id),
            "OpenCode source ID mismatch"
        );
        let root = home.join(".local/share/opencode");
        safe_path(home, &root, true)?;
        let path = root.join("opencode.db");
        validate_database(&root, &path)?;
        let conn = crate::db::open_readonly(&path)?;
        let conn = conn.unchecked_transaction()?;
        // Native deletion must verify the store generation the CLI deletes from:
        // v1 `session delete` removes v1 rows, v2 removes `session_v2` rows.
        let store_v2 = table_exists(&conn, "session_v2")?;
        ensure!(
            opencode_v2 == store_v2,
            if opencode_v2 {
                "OpenCode v2 CLI needs the v2 session store; run OpenCode once to upgrade the store, then try again"
            } else {
                "The OpenCode session store was upgraded to v2; update the OpenCode CLI before deleting this chat"
            }
        );
        let session = if store_v2 { "session_v2" } else { "session" };
        let mut queue = vec![chat.id.clone()];
        let mut seen = BTreeSet::new();
        while let Some(id) = queue.pop() {
            ensure!(
                seen.insert(id.clone()),
                "OpenCode session hierarchy contains a cycle or duplicate child"
            );
            let mut stmt =
                conn.prepare(&format!("SELECT id FROM {session} WHERE parent_id=?1 ORDER BY id"))?;
            let children = stmt
                .query_map([&id], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            for child in children {
                valid_id(&child)?;
                queue.push(child);
            }
        }
        p.ids = seen.into_iter().collect();
        for id in &p.ids {
            targets.push(format!(
                "{}: {session}[id={id}] and native-owned messages/parts",
                path.display()
            ));
        }
        // Required source schemas are checked before invoking the native mutation.
        let required: Vec<(&str, Vec<&'static str>)> = if store_v2 {
            vec![
                ("session_v2", vec!["id"]),
                ("session_message", vec!["session_id"]),
                ("session_part", vec!["session_id"]),
            ]
        } else {
            vec![
                ("session", vec!["id"]),
                ("message", vec!["session_id"]),
                ("part", vec!["session_id"]),
            ]
        };
        for (table, columns) in required {
            snapshot_rows(&conn, &path, table, &columns, &p.ids, &mut p.state)?;
            p.databases
                .push((path.clone(), table.into(), columns));
        }
        if store_v2 {
            // OpenCode v2 also removes/cascades these session-owned rows on delete.
            // Snapshot and verify them when the store schema has them so leftover
            // cleanup is detected and changes to owned rows invalidate the token.
            for (table, columns) in [
                ("session_inbox", vec!["session_id"]),
                ("instruction_entry", vec!["session_id"]),
                ("instruction_state", vec!["session_id"]),
                ("blob_ref", vec!["session_id"]),
                ("blob_ref_v2", vec!["session_id"]),
                ("codemode_repl_session", vec!["session_id"]),
                ("codemode_repl_blob_ref", vec!["session_id"]),
                ("job", vec!["session_id", "child_session_id"]),
                ("session_asset", vec!["session_id"]),
            ] {
                if table_has_columns(&conn, table, &columns)? {
                    snapshot_rows(&conn, &path, table, &columns, &p.ids, &mut p.state)?;
                    p.databases.push((path.clone(), table.into(), columns));
                }
            }
        }
        p.opencode_v2 = store_v2;
    }
    Ok(super::Plan {
        ids: p.ids.clone(),
        operation: Operation::Native(p),
        targets,
        stamps,
    })
}

// Preserve SQLite value types and every column, including ownership/reference fields.
// Sorting exact encoded rows makes the token independent of query plans and insertion order.
fn snapshot_rows(
    conn: &Connection,
    path: &Path,
    table: &str,
    owner_columns: &[&str],
    ids: &[String],
    state: &mut Vec<Value>,
) -> Result<()> {
    use rusqlite::types::ValueRef;
    let where_clause = owner_columns
        .iter()
        .map(|column| format!("{column}=?1"))
        .collect::<Vec<_>>()
        .join(" OR ");
    let mut stmt = conn.prepare(&format!("SELECT * FROM {table} WHERE {where_clause}"))?;
    let columns = stmt
        .column_names()
        .into_iter()
        .map(str::to_string)
        .collect::<Vec<_>>();
    let mut rows = BTreeSet::new();
    for id in ids {
        let mut query = stmt.query([id])?;
        while let Some(row) = query.next()? {
            let mut cells = Vec::with_capacity(columns.len());
            for i in 0..columns.len() {
                cells.push(match row.get_ref(i)? {
                    ValueRef::Null => json!(["null"]),
                    ValueRef::Integer(v) => json!(["integer", v]),
                    ValueRef::Real(v) => json!(["real", v.to_bits()]),
                    ValueRef::Text(v) => json!(["text", v]),
                    ValueRef::Blob(v) => json!(["blob", v]),
                });
            }
            rows.insert(serde_json::to_string(&cells)?);
        }
    }
    if !rows.is_empty() {
        state.push(
            json!({"path":path,"table":table,"owner_columns":owner_columns,"columns":columns,"rows":rows}),
        );
    }
    Ok(())
}

fn table_exists(conn: &Connection, name: &str) -> Result<bool> {
    let count: i64 = conn.query_row(
        "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1",
        [name],
        |r| r.get(0),
    )?;
    Ok(count > 0)
}

fn table_has_columns(conn: &Connection, table: &str, columns: &[&str]) -> Result<bool> {
    if !table_exists(conn, table)? {
        return Ok(false);
    }
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let names = stmt
        .query_map([], |r| r.get::<_, String>(1))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(columns.iter().all(|column| names.iter().any(|name| name == column)))
}

fn validate_database(root: &Path, path: &Path) -> Result<()> {
    safe_path(root, path, false)?;
    for suffix in ["-wal", "-journal"] {
        let sidecar = PathBuf::from(format!("{}{suffix}", path.to_string_lossy()));
        if sidecar.try_exists()? {
            safe_path(root, &sidecar, false)?;
        }
    }
    Ok(())
}

fn is_uuid(s: &str) -> bool {
    s.len() == 36
        && s.bytes().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}
fn versioned(name: &str, prefix: &str) -> bool {
    name.strip_prefix(prefix)
        .and_then(|s| s.strip_suffix(".sqlite"))
        .is_some_and(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
}
fn checked_rollout(root: &Path, path: &Path) -> Result<PathBuf> {
    // Codex can store \\?\C:\... while read_dir returns C:\... . Use the
    // store's spelling for validation, confirmation stamps and deduplication.
    #[cfg(windows)]
    if !path.starts_with(root)
        && matches!(path.components().next(), Some(Component::Prefix(p))
            if matches!(p.kind(), std::path::Prefix::VerbatimDisk(_)))
    {
        // Do not let Win32 normalization hide components or redirect the target.
        ensure!(
            !path.components().any(|c| matches!(c, Component::CurDir | Component::ParentDir)),
            "Non-normalized source path"
        );
        let plain = crate::text::plain_path(path.to_path_buf());
        let checked = if plain.starts_with(root) {
            safe_path(root, &plain, false)?
        } else {
            // Canonicalization can also restore the on-disk case of the home
            // directory. Translate only the trusted store prefix, not any of
            // the candidate's components, so safe_path still inspects links.
            let resolved_root = crate::text::plain_path(root.canonicalize()?);
            let relative = plain.strip_prefix(&resolved_root).with_context(|| {
                format!("Source path escapes known harness store: {}", path.display())
            })?;
            safe_path(root, &root.join(relative), false)?
        };
        ensure!(
            checked.canonicalize()? == path.canonicalize()?,
            "Codex rollout changes identity without its verbatim prefix"
        );
        return Ok(checked);
    }
    safe_path(root, path, false)
}

fn collect_rollouts(
    root: &Path,
    path: &Path,
    id: &str,
    out: &mut Vec<PathBuf>,
    stamps: &mut BTreeSet<PathBuf>,
) -> Result<()> {
    safe_path(root, path, true)?;
    for e in std::fs::read_dir(path)? {
        let e = e?;
        let p = e.path();
        let m = std::fs::symlink_metadata(&p)?;
        ensure!(
            !m.file_type().is_symlink(),
            "Codex session store contains a symlink: {}",
            p.display()
        );
        if m.is_dir() {
            collect_rollouts(root, &p, id, out, stamps)?;
        } else if p.file_name().and_then(|s| s.to_str()).is_some_and(|s| {
            s.ends_with(&format!("{id}.jsonl")) || s.ends_with(&format!("{id}.jsonl.zst"))
        }) {
            safe_path(root, &p, false)?;
            stamps.insert(p.clone());
            out.push(p);
        }
    }
    Ok(())
}

pub(super) fn execute(home: &Path, p: &Plan) -> Result<()> {
    // Re-run identity/capability discovery at the point of mutation; no raw-SQL fallback exists.
    let executable = crate::harnesses::native_delete_executable(home, &p.agent)?;
    ensure!(
        executable.path == p.executable,
        "Harness executable changed; obtain a fresh deletion preview"
    );
    let mut command = Command::new(&executable.path);
    command
        .current_dir(home)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env("HOME", home)
        .env("USERPROFILE", home)
        .env("CODEX_HOME", home.join(".codex"))
        .env("XDG_DATA_HOME", home.join(".local/share"))
        .env("XDG_CONFIG_HOME", home.join(".config"))
        .env("XDG_STATE_HOME", home.join(".local/state"))
        .env("XDG_CACHE_HOME", home.join(".cache"))
        .env("OPENCODE_CONFIG_DIR", home.join(".config/opencode"));
    for key in [
        "OPENCODE_CONFIG",
        "OPENCODE_CONFIG_CONTENT",
        "OPENCODE_SERVER_URL",
        "OPENCODE_SERVER_USERNAME",
        "OPENCODE_SERVER_PASSWORD",
        "CODEX_REMOTE_URL",
    ] {
        command.env_remove(key);
    }
    command.args(native_args(p));
    let output = command
        .output()
        .with_context(|| format!("Running {} native permanent deletion", p.agent))?;
    ensure!(output.status.success(),"{} native deletion failed ({}): {}. No cache rows were removed; obtain a new preview before another attempt",p.agent,output.status,String::from_utf8_lossy(&output.stderr).trim());
    Ok(())
}

fn native_args(p: &Plan) -> Vec<String> {
    if p.agent == "codex" {
        vec!["delete".into(), p.id.clone(), "--force".into()]
    } else if p.opencode_v2 {
        // A private standalone server: v2 otherwise leaves `opencode serve --service` running.
        vec!["session".into(), "delete".into(), p.id.clone(), "--standalone".into()]
    } else {
        vec!["session".into(), "delete".into(), p.id.clone()]
    }
}

pub(super) fn verify(_home: &Path, p: &Plan) -> Result<()> {
    for (path, table, columns) in &p.databases {
        let conn = crate::db::open_readonly(path)?;
        let where_clause = columns
            .iter()
            .map(|column| format!("{column}=?1"))
            .collect::<Vec<_>>()
            .join(" OR ");
        let sql = format!("SELECT count(*) FROM {table} WHERE {where_clause}");
        for id in &p.ids {
            let count: i64 = conn.query_row(&sql, [id], |r| r.get(0))?;
            ensure!(
                count == 0,
                "Native deletion left {table} rows for {id} in {}; source cleanup is incomplete",
                path.display()
            );
        }
    }
    for path in &p.rollouts {
        ensure!(
            std::fs::symlink_metadata(path)
                .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound),
            "Native deletion left rollout {}; source cleanup is incomplete",
            path.display()
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const UUID: &str = "735b37da-cf2f-44b5-8d25-e3a768f5eac0";

    fn chat(agent: &str, id: &str) -> Chat {
        Chat {
            uid: format!("{agent}:{id}"),
            agent: agent.into(),
            id: id.into(),
            source: format!("{agent}:{id}"),
            title: "Synthetic fixture".into(),
            version: "1".into(),
        }
    }
    fn inspected(home: &Path, chat: &Chat) -> super::super::Plan {
        // Inventory tests never discover or invoke a harness CLI.
        inspect(home, chat, std::env::current_exe().unwrap(), false).unwrap()
    }
    fn version(home: &Path, chat: &Chat) -> String {
        super::super::token(chat, &inspected(home, chat)).unwrap()
    }
    fn version_v2(home: &Path, chat: &Chat) -> String {
        let plan = inspect(home, chat, std::env::current_exe().unwrap(), true).unwrap();
        super::super::token(chat, &plan).unwrap()
    }

    #[test]
    fn opencode_v1_delete_args_stay_unchanged() {
        let plan = Plan {
            agent: "opencode".into(),
            executable: PathBuf::new(),
            id: "target".into(),
            ids: vec!["target".into()],
            databases: vec![],
            rollouts: vec![],
            opencode_v2: false,
            state: vec![],
        };
        assert_eq!(native_args(&plan), vec!["session", "delete", "target"]);
    }

    #[test]
    fn codex_confirmation_tracks_only_owned_rows_and_exact_rollouts() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        // On Windows a user's home path can also differ from the on-disk case.
        #[cfg(windows)]
        std::fs::create_dir(temp.path().join("Home")).unwrap();
        let home = home.as_path();
        let root = home.join(".codex");
        let directory = root.join("sessions/2026/10/15");
        std::fs::create_dir_all(&directory).unwrap();
        let rollout = directory.join(format!("rollout-{UUID}.jsonl"));
        std::fs::write(&rollout, "synthetic rollout").unwrap();
        let state = Connection::open(root.join("state_5.sqlite")).unwrap();
        state.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE threads(id TEXT PRIMARY KEY,rollout_path TEXT,title TEXT,updated_at_ms INTEGER);").unwrap();
        // Windows Codex records the verbatim spelling, unlike the directory scan.
        #[cfg(windows)]
        let stored = rollout.canonicalize().unwrap();
        #[cfg(not(windows))]
        let stored = &rollout;
        state
            .execute(
                "INSERT INTO threads VALUES(?1,?2,'Target',1)",
                params![UUID, stored.to_str().unwrap()],
            )
            .unwrap();
        state
            .execute(
                "INSERT INTO threads VALUES('neighbor',NULL,'Neighbor',1)",
                [],
            )
            .unwrap();
        let history = Connection::open(root.join("thread_history_1.sqlite")).unwrap();
        history.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE thread_items(thread_id TEXT,item_type TEXT,item_json TEXT,rollout_ordinal INTEGER);").unwrap();
        history
            .execute(
                "INSERT INTO thread_items VALUES(?1,'userMessage','target content',0)",
                [UUID],
            )
            .unwrap();
        let mut target = chat("codex", UUID);
        target.source = format!("codex:{}", stored.display());
        let original = version(home, &target);
        assert!(
            !original.contains("target content"),
            "confirmation metadata must not disclose transcript bodies"
        );

        state
            .execute(
                "UPDATE threads SET title='Other activity',updated_at_ms=2 WHERE id='neighbor'",
                [],
            )
            .unwrap();
        history
            .execute(
                "INSERT INTO thread_items VALUES('neighbor','userMessage','unrelated history',0)",
                [],
            )
            .unwrap();
        std::fs::write(root.join("unrelated-config"), "other activity").unwrap();
        std::fs::create_dir_all(root.join("sessions/2026/10/16")).unwrap();
        std::fs::write(directory.join("other.jsonl"), "unrelated rollout").unwrap();
        assert_eq!(original, version(home, &target));
        let manifest = inspected(home, &target);
        assert_eq!(
            manifest
                .targets
                .iter()
                .filter(|target| target.ends_with(".jsonl"))
                .map(Path::new)
                .collect::<Vec<_>>(),
            vec![rollout.as_path()],
            "the thread row, indexed source and directory scan contribute one rollout"
        );
        assert_eq!(
            manifest.stamps.len(),
            2,
            "only executable and exact target rollout are stamped"
        );

        state
            .execute(
                "UPDATE threads SET title='Changed without updating timestamp' WHERE id=?1",
                [UUID],
            )
            .unwrap();
        let row_changed = version(home, &target);
        assert_ne!(original, row_changed);
        history
            .execute(
                "UPDATE thread_items SET item_json='changed target content' WHERE thread_id=?1",
                [UUID],
            )
            .unwrap();
        let history_changed = version(home, &target);
        assert_ne!(row_changed, history_changed);
        std::fs::write(&rollout, "changed synthetic rollout content").unwrap();
        let rollout_changed = version(home, &target);
        assert_ne!(history_changed, rollout_changed);
        let archived = root.join("archived_sessions");
        std::fs::create_dir(&archived).unwrap();
        std::fs::write(
            archived.join(format!("rollout-{UUID}.jsonl")),
            "target archive",
        )
        .unwrap();
        let archive_changed = version(home, &target);
        assert_ne!(rollout_changed, archive_changed);
        let mut reindexed = target;
        reindexed.version = "2".into();
        assert_ne!(
            archive_changed,
            version(home, &reindexed),
            "index source version remains part of confirmation"
        );
    }

    #[cfg(windows)]
    #[test]
    fn verbatim_codex_rollout_rejects_siblings_and_traversal() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().join(".codex");
        std::fs::create_dir_all(root.join("sessions")).unwrap();
        let sibling = home.path().join(".codex-other");
        std::fs::create_dir(&sibling).unwrap();
        let outside = sibling.join("rollout.jsonl");
        std::fs::write(&outside, "outside").unwrap();
        assert!(checked_rollout(&root, &outside.canonicalize().unwrap()).is_err());

        let inside = root.join("rollout.jsonl");
        std::fs::write(&inside, "inside").unwrap();
        // PathBuf::push on a verbatim path would normalize away the parent.
        let mut traversal = root.canonicalize().unwrap().into_os_string();
        traversal.push(r"\sessions\..\rollout.jsonl");
        assert!(checked_rollout(&root, Path::new(&traversal)).is_err());
    }

    #[cfg(windows)]
    #[test]
    fn verbatim_codex_rollout_rejects_links_even_within_store() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().join(".codex");
        let real = root.join("real");
        std::fs::create_dir_all(&real).unwrap();
        std::fs::write(real.join("rollout.jsonl"), "inside").unwrap();
        if let Err(e) = std::os::windows::fs::symlink_dir(&real, root.join("link")) {
            // Without Developer Mode Windows requires elevation for symlinks.
            assert_eq!(e.raw_os_error(), Some(1314), "{e}");
            assert!(Command::new("cmd.exe")
                .args(["/d", "/c", "mklink", "/J", "link", "real"])
                .current_dir(&root)
                .status()
                .unwrap()
                .success());
        }
        let via_link = root.canonicalize().unwrap().join(r"link\rollout.jsonl");
        assert!(via_link.is_file());
        let err = checked_rollout(&root, &via_link).unwrap_err();
        assert!(err.to_string().contains("Refusing symlink"), "{err}");
    }

    #[test]
    fn opencode_confirmation_tracks_descendants_messages_parts_and_ownership() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().join(".local/share/opencode");
        std::fs::create_dir_all(&root).unwrap();
        let db = Connection::open(root.join("opencode.db")).unwrap();
        db.execute_batch("PRAGMA journal_mode=WAL;
            CREATE TABLE session(id TEXT PRIMARY KEY,parent_id TEXT,title TEXT,time_updated INTEGER);
            CREATE TABLE message(id TEXT PRIMARY KEY,session_id TEXT,data TEXT);
            CREATE TABLE part(id TEXT PRIMARY KEY,session_id TEXT,message_id TEXT,data TEXT);
            INSERT INTO session VALUES('target',NULL,'Target',1),('child','target','Child',1),('neighbor',NULL,'Neighbor',1);
            INSERT INTO message VALUES('message','child','child message'),('other','neighbor','other message');
            INSERT INTO part VALUES('part','child','message','child part'),('other','neighbor','other','other part');").unwrap();
        let target = chat("opencode", "target");
        let original = version(home.path(), &target);
        assert_eq!(inspected(home.path(), &target).ids, vec!["child", "target"]);

        db.execute_batch(
            "UPDATE session SET title='Unrelated update',time_updated=2 WHERE id='neighbor';
            UPDATE message SET data='unrelated message update' WHERE session_id='neighbor';
            INSERT INTO part VALUES('another','neighbor','other','unrelated new part');",
        )
        .unwrap();
        assert_eq!(original, version(home.path(), &target));
        assert_eq!(inspected(home.path(), &target).stamps.len(), 1);

        db.execute(
            "UPDATE part SET data='changed child part' WHERE id='part'",
            [],
        )
        .unwrap();
        let part_changed = version(home.path(), &target);
        assert_ne!(original, part_changed);
        db.execute(
            "UPDATE message SET data='changed child message' WHERE id='message'",
            [],
        )
        .unwrap();
        let message_changed = version(home.path(), &target);
        assert_ne!(part_changed, message_changed);
        db.execute(
            "INSERT INTO session VALUES('grandchild','child','Grandchild',1)",
            [],
        )
        .unwrap();
        let descendant_changed = version(home.path(), &target);
        assert_ne!(message_changed, descendant_changed);
        assert_eq!(
            inspected(home.path(), &target).ids,
            vec!["child", "grandchild", "target"]
        );
        db.execute(
            "UPDATE part SET message_id='different-owner' WHERE id='part'",
            [],
        )
        .unwrap();
        assert_ne!(descendant_changed, version(home.path(), &target));
        db.execute("DROP TABLE part", []).unwrap();
        assert!(
            inspect(home.path(), &target, std::env::current_exe().unwrap(), false).is_err(),
            "unknown required schema must refuse preflight"
        );
    }

    #[test]
    fn opencode_v2_confirmation_tracks_v2_descendants_rows_and_cli_generation() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().join(".local/share/opencode");
        std::fs::create_dir_all(&root).unwrap();
        let db = Connection::open(root.join("opencode.db")).unwrap();
        db.execute_batch("PRAGMA journal_mode=WAL;
            CREATE TABLE session_v2(id TEXT PRIMARY KEY,parent_id TEXT,title TEXT,time_updated INTEGER);
            CREATE TABLE session_message(id TEXT PRIMARY KEY,session_id TEXT,data TEXT);
            CREATE TABLE session_part(message_id TEXT,session_id TEXT,ordinal INTEGER,data TEXT);
            INSERT INTO session_v2 VALUES('target',NULL,'Target',1),('child','target','Child',1),('neighbor',NULL,'Neighbor',1);
            INSERT INTO session_message VALUES('message','child','child message'),('other','neighbor','other message');
            INSERT INTO session_part VALUES('message','child',0,'child part'),('other','neighbor',0,'other part');").unwrap();
        let target = chat("opencode", "target");
        let executable = std::env::current_exe().unwrap();
        let original = version_v2(home.path(), &target);
        let plan = inspect(home.path(), &target, executable.clone(), true).unwrap();
        let Operation::Native(native) = &plan.operation else {
            panic!("expected a native deletion plan");
        };
        assert!(native.opencode_v2, "v2 CLI on a v2 store uses v2 deletion");
        assert_eq!(plan.ids, vec!["child", "target"]);
        assert_eq!(
            native.databases.iter().map(|(_, table, _)| table.as_str()).collect::<Vec<_>>(),
            vec!["session_v2", "session_message", "session_part"]
        );
        assert!(plan.targets.iter().all(|t| t.contains("session_v2[id=")));
        assert_eq!(
            native_args(native),
            vec!["session", "delete", "target", "--standalone"]
        );

        db.execute_batch(
            "UPDATE session_v2 SET title='Unrelated update',time_updated=2 WHERE id='neighbor';
            UPDATE session_message SET data='unrelated message update' WHERE session_id='neighbor';
            INSERT INTO session_part VALUES('other','neighbor',1,'unrelated new part');",
        )
        .unwrap();
        assert_eq!(original, version_v2(home.path(), &target));
        db.execute("UPDATE session_part SET data='changed child part' WHERE message_id='message'", [])
            .unwrap();
        let part_changed = version_v2(home.path(), &target);
        assert_ne!(original, part_changed);
        db.execute("UPDATE session_message SET data='changed child message' WHERE id='message'", [])
            .unwrap();
        let message_changed = version_v2(home.path(), &target);
        assert_ne!(part_changed, message_changed);
        db.execute("INSERT INTO session_v2 VALUES('grandchild','child','Grandchild',1)", [])
            .unwrap();
        let descendant_changed = version_v2(home.path(), &target);
        assert_ne!(message_changed, descendant_changed);
        assert_eq!(
            inspect(home.path(), &target, executable.clone(), true).unwrap().ids,
            vec!["child", "grandchild", "target"]
        );

        // The CLI generation and the store generation must match.
        assert!(
            inspect(home.path(), &target, executable.clone(), false).is_err(),
            "a v1 CLI must refuse a v2 store"
        );
        db.execute("DROP TABLE session_part", []).unwrap();
        assert!(
            inspect(home.path(), &target, executable, true).is_err(),
            "unknown required v2 schema must refuse preflight"
        );
    }

    #[test]
    fn opencode_v2_cli_refuses_a_v1_store() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().join(".local/share/opencode");
        std::fs::create_dir_all(&root).unwrap();
        let db = Connection::open(root.join("opencode.db")).unwrap();
        db.execute_batch("
            CREATE TABLE session(id TEXT PRIMARY KEY,parent_id TEXT,title TEXT,time_updated INTEGER);
            CREATE TABLE message(id TEXT PRIMARY KEY,session_id TEXT,data TEXT);
            CREATE TABLE part(id TEXT PRIMARY KEY,session_id TEXT,message_id TEXT,data TEXT);
            INSERT INTO session VALUES('target',NULL,'Target',1);").unwrap();
        let target = chat("opencode", "target");
        assert!(
            inspect(home.path(), &target, std::env::current_exe().unwrap(), true).is_err(),
            "a v2 CLI must refuse an un-upgraded v1 store"
        );
    }

    #[test]
    fn opencode_v2_confirmation_and_verification_cover_session_owned_tables() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().join(".local/share/opencode");
        std::fs::create_dir_all(&root).unwrap();
        let db = Connection::open(root.join("opencode.db")).unwrap();
        db.execute_batch(
            "PRAGMA journal_mode=WAL;
            CREATE TABLE session_v2(id TEXT PRIMARY KEY,parent_id TEXT,title TEXT,time_updated INTEGER);
            CREATE TABLE session_message(id TEXT PRIMARY KEY,session_id TEXT,data TEXT);
            CREATE TABLE session_part(message_id TEXT,session_id TEXT,ordinal INTEGER,data TEXT);
            CREATE TABLE session_inbox(id TEXT PRIMARY KEY,session_id TEXT,payload TEXT);
            CREATE TABLE instruction_entry(session_id TEXT,key TEXT,value TEXT);
            CREATE TABLE instruction_state(session_id TEXT PRIMARY KEY,state TEXT);
            CREATE TABLE blob_ref(session_id TEXT,message_id TEXT,hash TEXT,seq INTEGER);
            CREATE TABLE blob_ref_v2(session_id TEXT,message_id TEXT,blob_id TEXT,seq INTEGER);
            CREATE TABLE codemode_repl_session(session_id TEXT PRIMARY KEY,visible_seq INTEGER);
            CREATE TABLE codemode_repl_blob_ref(session_id TEXT,hash TEXT);
            CREATE TABLE job(notification_id TEXT PRIMARY KEY,id TEXT,session_id TEXT,child_session_id TEXT,status TEXT);
            CREATE TABLE session_asset(id TEXT PRIMARY KEY,session_id TEXT);
            INSERT INTO session_v2 VALUES('target',NULL,'Target',1),('child','target','Child',1),('neighbor',NULL,'Neighbor',1);
            INSERT INTO session_message VALUES('message','child','child message'),('other','neighbor','other message');
            INSERT INTO session_part VALUES('message','child',0,'child part'),('other','neighbor',0,'other part');
            INSERT INTO session_inbox VALUES('inbox','target','{}'),('other-inbox','neighbor','{}');
            INSERT INTO instruction_entry VALUES('child','k','v'),('neighbor','k','v');
            INSERT INTO instruction_state VALUES('target','s'),('neighbor','s');
            INSERT INTO blob_ref VALUES('target','message','h',0),('neighbor','other','h2',0);
            INSERT INTO blob_ref_v2 VALUES('child','message','b',0),('neighbor','other','b2',0);
            INSERT INTO codemode_repl_session VALUES('target',1),('neighbor',1);
            INSERT INTO codemode_repl_blob_ref VALUES('child','rh'),('neighbor','rh2');
            INSERT INTO job VALUES('n1','j1','target',NULL,'running'),('n2','j2','neighbor','child','running'),('n3','j3','neighbor',NULL,'done');
            INSERT INTO session_asset VALUES('a1','target'),('a2','neighbor');",
        )
        .unwrap();
        let target = chat("opencode", "target");
        let executable = std::env::current_exe().unwrap();
        let original = version_v2(home.path(), &target);
        let plan = inspect(home.path(), &target, executable, true).unwrap();
        let Operation::Native(native) = &plan.operation else {
            panic!("expected a native deletion plan");
        };
        assert_eq!(
            native.databases.iter().map(|(_, table, _)| table.as_str()).collect::<Vec<_>>(),
            vec![
                "session_v2",
                "session_message",
                "session_part",
                "session_inbox",
                "instruction_entry",
                "instruction_state",
                "blob_ref",
                "blob_ref_v2",
                "codemode_repl_session",
                "codemode_repl_blob_ref",
                "job",
                "session_asset",
            ]
        );

        db.execute_batch(
            "UPDATE session_inbox SET payload='changed' WHERE id='other-inbox';
             UPDATE job SET status='changed' WHERE id='j3';
             INSERT INTO session_asset VALUES('a3','neighbor');",
        )
        .unwrap();
        assert_eq!(
            original,
            version_v2(home.path(), &target),
            "neighbor-owned session rows must not change the confirmation token"
        );
        db.execute("UPDATE job SET child_session_id='grandchild' WHERE id='j1'", [])
            .unwrap();
        let changed = version_v2(home.path(), &target);
        assert_ne!(original, changed, "target job ownership changes must invalidate confirmation");
        assert!(
            verify(home.path(), native).is_err(),
            "leftover session-owned rows must fail verification"
        );

        db.execute_batch(
            "DELETE FROM session_v2 WHERE id IN ('target','child');
             DELETE FROM session_message WHERE session_id IN ('target','child');
             DELETE FROM session_part WHERE session_id IN ('target','child');
             DELETE FROM session_inbox WHERE session_id IN ('target','child');
             DELETE FROM instruction_entry WHERE session_id IN ('target','child');
             DELETE FROM instruction_state WHERE session_id IN ('target','child');
             DELETE FROM blob_ref WHERE session_id IN ('target','child');
             DELETE FROM blob_ref_v2 WHERE session_id IN ('target','child');
             DELETE FROM codemode_repl_session WHERE session_id IN ('target','child');
             DELETE FROM codemode_repl_blob_ref WHERE session_id IN ('target','child');
             DELETE FROM job WHERE session_id IN ('target','child') OR child_session_id IN ('target','child');
             DELETE FROM session_asset WHERE session_id IN ('target','child');",
        )
        .unwrap();
        verify(home.path(), native).unwrap();

        db.execute("INSERT INTO job VALUES('n4','j4','neighbor','child','running')", [])
            .unwrap();
        assert!(
            verify(home.path(), native).is_err(),
            "a leftover job referencing a deleted child session must fail verification"
        );
    }

    #[test]
    fn row_fingerprint_is_order_independent_and_preserves_sqlite_types() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(
            "CREATE TABLE thread_items(thread_id TEXT,item_json);
            INSERT INTO thread_items VALUES('target','first'),('target','second');",
        )
        .unwrap();
        let ids = vec!["target".into()];
        let path = Path::new("/synthetic/history.sqlite");
        let mut original = vec![];
        snapshot_rows(&db, path, "thread_items", &["thread_id"], &ids, &mut original).unwrap();
        db.execute_batch("DELETE FROM thread_items; INSERT INTO thread_items VALUES('target','second'),('target','first');").unwrap();
        let mut reordered = vec![];
        snapshot_rows(&db, path, "thread_items", &["thread_id"], &ids, &mut reordered).unwrap();
        assert_eq!(original, reordered);
        db.execute(
            "UPDATE thread_items SET item_json=CAST(item_json AS BLOB) WHERE item_json='first'",
            [],
        )
        .unwrap();
        let mut blob = vec![];
        snapshot_rows(&db, path, "thread_items", &["thread_id"], &ids, &mut blob).unwrap();
        assert_ne!(original, blob);
    }
}
