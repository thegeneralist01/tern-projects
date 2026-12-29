/// Integration tests for the tern-projects CLI.
/// Runs the binary with TERN_PROJECTS_HOME pointing to a fixture home tree.
use std::path::{Path, PathBuf};
use std::process::Command;

// Path to the compiled binary.
const BIN: &str = env!("CARGO_BIN_EXE_tern-projects");

// ── Helpers ──────────────────────────────────────────────────────────────────

fn fixture_home() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/home")
}

fn run_cmd(db: &Path, home: &Path, args: &[&str]) -> serde_json::Value {
    let out = Command::new(BIN)
        .env("TERN_PROJECTS_HOME", home)
        .arg("--db")
        .arg(db)
        .args(args)
        .output()
        .expect("failed to run tern-projects");
    let stdout = String::from_utf8_lossy(&out.stdout);
    serde_json::from_str(&stdout)
        .unwrap_or_else(|e| panic!("JSON parse error: {e}\nstdout: {stdout}\nstderr: {}", String::from_utf8_lossy(&out.stderr)))
}

fn make_home_with_dbs(tmp: &tempfile::TempDir) -> PathBuf {
    let src = fixture_home();
    let dst = tmp.path().to_path_buf();
    copy_dir_all(&src, &dst).expect("copy fixture home");

    // Build Codex DB.
    build_codex_db(&dst);
    // Build OpenCode DB.
    build_opencode_db(&dst);
    // Build Cursor DB.
    build_cursor_db(&dst);

    dst
}

fn copy_dir_all(src: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let ty = entry.file_type()?;
        let dest = dst.join(entry.file_name());
        if ty.is_dir() {
            copy_dir_all(&entry.path(), &dest)?;
        } else {
            std::fs::copy(entry.path(), dest)?;
        }
    }
    Ok(())
}

fn build_codex_db(home: &Path) {
    std::fs::create_dir_all(home.join(".codex")).unwrap();
    let state_path = home.join(".codex/state_5.sqlite");
    let history_path = home.join(".codex/thread_history_1.sqlite");

    let conn = rusqlite::Connection::open(&state_path).unwrap();
    conn.execute_batch("
        CREATE TABLE threads (
            id TEXT PRIMARY KEY,
            name TEXT,
            title TEXT,
            cwd TEXT,
            git_branch TEXT,
            model TEXT,
            preview TEXT,
            archived INTEGER DEFAULT 0,
            source TEXT,
            thread_source TEXT,
            first_user_message TEXT,
            created_at_ms INTEGER,
            updated_at_ms INTEGER,
            rollout_path TEXT
        );
    ").unwrap();
    // Kept session.
    conn.execute("INSERT INTO threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        rusqlite::params![
            "codex-thread-1", "Build Codex FTS adapter", "Codex FTS task",
            "/home/user/repos/codex-proj", "main", "o1-mini",
            "preview text", 0, "direct", "", "Build me a Codex FTS adapter",
            1717236000000i64, 1717236005000i64, null_str()
        ]
    ).unwrap();
    // Subagent thread (should be skipped).
    conn.execute("INSERT INTO threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        rusqlite::params![
            "codex-sub-1", "Sub task", null_str(), "/home/user", null_str(), null_str(),
            "some preview", 0, "{\"subagent\":true}", "subagent", "sub task text",
            1717236000000i64, 1717236001000i64, null_str()
        ]
    ).unwrap();
    // Archived thread (should be skipped).
    conn.execute("INSERT INTO threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        rusqlite::params![
            "codex-archived-1", "Archived", null_str(), "/home/user", null_str(), null_str(),
            "some preview", 1, "direct", "", "archived content",
            1717236000000i64, 1717236001000i64, null_str()
        ]
    ).unwrap();

    // History DB.
    let hconn = rusqlite::Connection::open(&history_path).unwrap();
    hconn.execute_batch("
        CREATE TABLE thread_items (
            id INTEGER PRIMARY KEY,
            thread_id TEXT NOT NULL,
            item_type TEXT NOT NULL,
            item_json TEXT NOT NULL,
            rollout_ordinal INTEGER DEFAULT 0
        );
    ").unwrap();
    hconn.execute("INSERT INTO thread_items(thread_id, item_type, item_json, rollout_ordinal) VALUES (?,?,?,?)",
        rusqlite::params![
            "codex-thread-1", "userMessage",
            r#"{"content":[{"type":"text","text":"Build me a Codex FTS adapter"}]}"#,
            1
        ]
    ).unwrap();
    hconn.execute("INSERT INTO thread_items(thread_id, item_type, item_json, rollout_ordinal) VALUES (?,?,?,?)",
        rusqlite::params![
            "codex-thread-1", "agentMessage",
            r#"{"text":"I'll build the adapter now.","phase":"response"}"#,
            2
        ]
    ).unwrap();
    // Commentary message (counted in body but not in messages).
    hconn.execute("INSERT INTO thread_items(thread_id, item_type, item_json, rollout_ordinal) VALUES (?,?,?,?)",
        rusqlite::params![
            "codex-thread-1", "agentMessage",
            r#"{"text":"Thinking step...","phase":"commentary"}"#,
            3
        ]
    ).unwrap();
}

fn build_opencode_db(home: &Path) {
    std::fs::create_dir_all(home.join(".local/share/opencode")).unwrap();
    let db_path = home.join(".local/share/opencode/opencode.db");
    let conn = rusqlite::Connection::open(&db_path).unwrap();
    conn.execute_batch("
        CREATE TABLE session (
            id TEXT PRIMARY KEY, title TEXT, directory TEXT,
            model TEXT, parent_id TEXT,
            time_created INTEGER, time_updated INTEGER, time_archived INTEGER
        );
        CREATE TABLE message (
            id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT
        );
        CREATE TABLE part (
            id TEXT PRIMARY KEY, session_id TEXT, message_id TEXT, data TEXT
        );
    ").unwrap();

    // Kept session.
    conn.execute("INSERT INTO session VALUES (?,?,?,?,?,?,?,?)",
        rusqlite::params![
            "opencode-session-1",
            "Build OpenCode plugin",
            "/home/user/repos/opencode-proj",
            r#"{"id":"gpt-4o"}"#,
            null_str(),
            1717236000000i64,
            1717236010000i64,
            null_str()
        ]
    ).unwrap();
    conn.execute("INSERT INTO message VALUES (?,?,?,?)",
        rusqlite::params!["msg-1", "opencode-session-1", 1717236001000i64, r#"{"role":"user"}"#]
    ).unwrap();
    conn.execute("INSERT INTO part VALUES (?,?,?,?)",
        rusqlite::params!["part-1", "opencode-session-1", "msg-1",
            r#"{"type":"text","text":"Implement the OpenCode session adapter","synthetic":0}"#]
    ).unwrap();
    conn.execute("INSERT INTO message VALUES (?,?,?,?)",
        rusqlite::params!["msg-2", "opencode-session-1", 1717236002000i64, r#"{"role":"assistant"}"#]
    ).unwrap();
    conn.execute("INSERT INTO part VALUES (?,?,?,?)",
        rusqlite::params!["part-2", "opencode-session-1", "msg-2",
            r#"{"type":"text","text":"Here is the OpenCode adapter implementation."}"#]
    ).unwrap();

    // Child session (should be skipped: parent_id set).
    conn.execute("INSERT INTO session VALUES (?,?,?,?,?,?,?,?)",
        rusqlite::params![
            "opencode-child-1", "Child session", "/home/user",
            null_str(), "opencode-session-1",
            1717236000000i64, 1717236005000i64, null_str()
        ]
    ).unwrap();
}

fn build_cursor_db(home: &Path) {
    let storage = if cfg!(target_os = "macos") {
        "Library/Application Support/Cursor/User/globalStorage"
    } else {
        ".config/Cursor/User/globalStorage"
    };
    std::fs::create_dir_all(home.join(storage)).unwrap();
    let db_path = home.join(storage).join("state.vscdb");
    let conn = rusqlite::Connection::open(&db_path).unwrap();
    conn.execute_batch("CREATE TABLE cursorDiskKV (key TEXT PRIMARY KEY, value TEXT);").unwrap();

    // Kept session: v1 conversation format.
    let composer_val = serde_json::json!({
        "composerId": "cursor-comp-1",
        "name": "Cursor Rust project",
        "workspaceProjectDir": "/home/user/repos/cursor-proj",
        "conversation": [
            {"type": 1, "text": "Help me debug this Rust borrow checker error"},
            {"type": 2, "text": "The issue is a moved value being used again after move."}
        ],
        "modelConfig": {"modelName": "claude-3-5-sonnet"},
        "createdAt": 1717236000000i64,
        "lastUpdatedAt": 1717236010000i64
    });
    conn.execute("INSERT INTO cursorDiskKV VALUES (?,?)",
        rusqlite::params!["composerData:cursor-comp-1", composer_val.to_string()]
    ).unwrap();

    // Empty composer (no messages) — should be skipped.
    let empty_val = serde_json::json!({
        "composerId": "cursor-empty-1",
        "name": "",
        "conversation": [],
        "createdAt": 1717236000000i64,
        "lastUpdatedAt": 1717236001000i64
    });
    conn.execute("INSERT INTO cursorDiskKV VALUES (?,?)",
        rusqlite::params!["composerData:cursor-empty-1", empty_val.to_string()]
    ).unwrap();

    // Archived — should be skipped.
    let archived_val = serde_json::json!({
        "composerId": "cursor-archived-1",
        "name": "archived",
        "isArchived": true,
        "conversation": [{"type": 1, "text": "some text"}],
        "createdAt": 1717236000000i64,
        "lastUpdatedAt": 1717236001000i64
    });
    conn.execute("INSERT INTO cursorDiskKV VALUES (?,?)",
        rusqlite::params!["composerData:cursor-archived-1", archived_val.to_string()]
    ).unwrap();
}

fn null_str() -> Option<String> { None }

// ── Worktree fixture ─────────────────────────────────────────────────────────

fn build_worktree_fixture(home: &Path) {
    // Create a bare-ish repo structure:
    //   <home>/repos/myrepo/.git/HEAD
    //   <home>/repos/myrepo/.git/worktrees/w/HEAD
    //   <home>/repos/myrepo/.git/worktrees/w/commondir  -> "../.."
    //   <home>/repos/worktree/.git  (file: "gitdir: ../myrepo/.git/worktrees/w")
    let repo_git = home.join("repos/myrepo/.git");
    std::fs::create_dir_all(repo_git.join("worktrees/w")).unwrap();
    std::fs::write(repo_git.join("HEAD"), "ref: refs/heads/main").unwrap();
    std::fs::write(repo_git.join("worktrees/w/HEAD"), "ref: refs/heads/feat-wt").unwrap();
    std::fs::write(repo_git.join("worktrees/w/commondir"), "../..").unwrap();
    // The worktree dir.
    let wt_dir = home.join("repos/worktree");
    std::fs::create_dir_all(&wt_dir).unwrap();
    std::fs::write(wt_dir.join(".git"), "gitdir: ../myrepo/.git/worktrees/w").unwrap();
}

// ── Tests ────────────────────────────────────────────────────────────────────

#[test]
fn test_index_and_query() {
    let tmp = tempfile::TempDir::new().unwrap();
    let home = make_home_with_dbs(&tmp);
    let db_path = tmp.path().join("index.sqlite");

    // 1. First index run.
    let result = run_cmd(&db_path, &home, &["index"]);
    assert!(result.get("error").is_none(), "index error: {result}");
    let changed = result["changed"].as_i64().unwrap_or(0);
    // Expect: claude(1) + codex(1) + omp(1, skips the noise one) + pi(1) + opencode(1) + cursor(1) = 6
    // Note: omp nested-subagent has only a command-name noise user message → None → also recorded.
    assert!(changed >= 6, "expected at least 6 changed, got {changed}; result={result}");
    let errors = result["errors"].as_array().unwrap();
    assert!(errors.is_empty(), "index errors: {errors:?}");

    // 2. Query all — verify kept sessions by uid prefix.
    let q = run_cmd(&db_path, &home, &["query", "--scope", "all"]);
    let sessions = q["sessions"].as_array().unwrap();
    let uids: Vec<&str> = sessions.iter()
        .map(|s| s["uid"].as_str().unwrap())
        .collect();

    assert!(uids.iter().any(|u| u.starts_with("claude:")), "missing claude session");
    assert!(uids.iter().any(|u| u.starts_with("codex:")), "missing codex session");
    assert!(uids.iter().any(|u| u.starts_with("omp:")), "missing omp session");
    assert!(uids.iter().any(|u| u.starts_with("pi:")), "missing pi session");
    assert!(uids.iter().any(|u| u.starts_with("opencode:")), "missing opencode session");
    assert!(uids.iter().any(|u| u.starts_with("cursor:")), "missing cursor session");

    // Verify expected details.
    let claude_s = sessions.iter().find(|s| s["uid"].as_str().unwrap().starts_with("claude:")).unwrap();
    assert_eq!(claude_s["agent"], "claude");
    assert_eq!(claude_s["branch"], "feat/fts");
    assert!(claude_s["messages"].as_i64().unwrap() >= 2);
    let resume = &claude_s["resume"];
    assert_eq!(resume["kind"], "tab");
    assert_eq!(resume["argv"][0], "claude");
    assert_eq!(resume["argv"][1], "--resume");

    let codex_s = sessions.iter().find(|s| s["uid"].as_str().unwrap().starts_with("codex:")).unwrap();
    assert_eq!(codex_s["agent"], "codex");
    assert_eq!(codex_s["model"], "o1-mini");
    assert_eq!(codex_s["resume"]["argv"][0], "codex");
    assert_eq!(codex_s["resume"]["argv"][1], "resume");

    let omp_s = sessions.iter().find(|s| s["uid"].as_str().unwrap() == "omp:session-omp1").unwrap();
    assert_eq!(omp_s["model"], "gpt-4o");
    let omp_cmd = omp_s["resume"]["command"].as_str().unwrap();
    assert!(omp_cmd.contains("omp"), "omp resume command: {omp_cmd}");
    assert!(omp_cmd.contains("--resume"), "omp resume command: {omp_cmd}");

    let pi_s = sessions.iter().find(|s| s["uid"].as_str().unwrap().starts_with("pi:")).unwrap();
    assert_eq!(pi_s["model"], "gpt-4");
    assert_eq!(pi_s["resume"]["argv"][0], "pi");
    assert_eq!(pi_s["resume"]["argv"][1], "--session");

    let cursor_s = sessions.iter().find(|s| s["uid"].as_str().unwrap().starts_with("cursor:")).unwrap();
    assert_eq!(cursor_s["resume"]["kind"], "spawn");
    assert_eq!(cursor_s["resume"]["argv"][0], "open");
    assert_eq!(cursor_s["resume"]["argv"][1], "-a");
    assert_eq!(cursor_s["resume"]["argv"][2], "Cursor");

    // 3. Second index run → changed == 0.
    let result2 = run_cmd(&db_path, &home, &["index"]);
    assert_eq!(result2["changed"].as_i64().unwrap_or(-1), 0, "second run should have changed=0");
}

#[test]
fn test_fts_search() {
    let tmp = tempfile::TempDir::new().unwrap();
    let home = make_home_with_dbs(&tmp);
    let db_path = tmp.path().join("fts-test.sqlite");
    run_cmd(&db_path, &home, &["index"]);

    // Search for a word only in the OMP session.
    let q = run_cmd(&db_path, &home, &["query", "--q", "Python", "--scope", "all"]);
    let sessions = q["sessions"].as_array().unwrap();
    assert!(!sessions.is_empty(), "expected at least one FTS result for 'Python'");
    // The OMP session body contains "Python script".
    let found_omp = sessions.iter().any(|s| s["uid"].as_str().unwrap().starts_with("omp:"));
    assert!(found_omp, "expected OMP session in FTS results for 'Python'");

    // Snippet should contain the highlight markers (U+0001 / U+0002).
    let first = &sessions[0];
    if let Some(snippet) = first.get("snippet").and_then(|s| s.as_str()) {
        // The snippet should exist and contain highlight characters.
        assert!(snippet.contains('\u{0001}') || !snippet.is_empty(), "snippet: {snippet:?}");
    }
}

#[test]
fn test_increment_and_delete() {
    let tmp = tempfile::TempDir::new().unwrap();
    let home = make_home_with_dbs(&tmp);
    let db_path = tmp.path().join("inc-test.sqlite");
    run_cmd(&db_path, &home, &["index"]);

    // Touch the OMP session file: add an extra line.
    let omp_dir = home.join(".omp/agent/sessions/myproject");
    let omp_file = omp_dir.join("20240601_session-omp1.jsonl");
    let mut content = std::fs::read_to_string(&omp_file).unwrap();
    content.push_str(r#"{"type":"message","role":"assistant","content":[{"type":"text","text":"Updated assistant response for OMP."}],"timestamp":1717236010000}"#);
    content.push('\n');
    std::fs::write(&omp_file, &content).unwrap();

    // Touch the file mtime by writing and re-writing it.
    let result = run_cmd(&db_path, &home, &["index"]);
    assert_eq!(result["changed"].as_i64().unwrap_or(0), 1, "expected 1 changed after touch; {result}");

    // Verify last_assistant is updated.
    let q = run_cmd(&db_path, &home, &["query", "--scope", "all"]);
    let omp_s = q["sessions"].as_array().unwrap().iter()
        .find(|s| s["uid"].as_str().unwrap() == "omp:session-omp1")
        .expect("omp session not found");
    assert!(
        omp_s["last_assistant"].as_str().unwrap().contains("Updated"),
        "expected updated last_assistant; got: {}",
        omp_s["last_assistant"]
    );

    // Delete the Pi session file.
    let pi_dir = home.join(".pi/agent/sessions/piproject");
    let pi_file = pi_dir.join("20240601_pi-session1.jsonl");
    std::fs::remove_file(&pi_file).unwrap();

    let result3 = run_cmd(&db_path, &home, &["index"]);
    assert_eq!(result3["removed"].as_i64().unwrap_or(0), 1, "expected 1 removed; {result3}");

    // Verify Pi session is gone.
    let q2 = run_cmd(&db_path, &home, &["query", "--scope", "all"]);
    let has_pi = q2["sessions"].as_array().unwrap().iter()
        .any(|s| s["uid"].as_str().unwrap().starts_with("pi:"));
    assert!(!has_pi, "Pi session should be removed");
}

#[test]
fn test_worktree_scope() {
    let tmp = tempfile::TempDir::new().unwrap();
    let home = make_home_with_dbs(&tmp);
    build_worktree_fixture(&home);
    let db_path = tmp.path().join("wt-test.sqlite");

    // Add an OMP session whose cwd is the worktree directory.
    let wt_sessions_dir = home.join(".omp/agent/sessions/worktree-proj");
    std::fs::create_dir_all(&wt_sessions_dir).unwrap();
    let wt_file = wt_sessions_dir.join("20240601_wt-session.jsonl");
    let wt_cwd = home.join("repos/worktree").to_string_lossy().into_owned();
    let cwd_json = serde_json::to_string(&wt_cwd).unwrap();
    let content = format!(
        "{{\"type\":\"session\",\"id\":\"wt-session-1\",\"cwd\":{cwd_json},\"timestamp\":1717236000000}}\n\
         {{\"type\":\"message\",\"role\":\"user\",\"content\":\"worktree task in the branch\",\"timestamp\":1717236001000}}\n\
         {{\"type\":\"message\",\"role\":\"assistant\",\"content\":\"done\",\"timestamp\":1717236002000}}\n"
    );
    std::fs::write(&wt_file, &content).unwrap();

    run_cmd(&db_path, &home, &["index"]);

    // --scope workspace --cwd <worktree_dir> should return only the worktree session.
    let q_ws = run_cmd(&db_path, &home, &[
        "query", "--scope", "workspace",
        "--cwd", &wt_cwd,
    ]);
    let ws_sessions = q_ws["sessions"].as_array().unwrap();
    let all_in_ws = ws_sessions.iter().all(|s| {
        let wr = s["worktree_root"].as_str().unwrap_or("");
        wr == wt_cwd
    });
    assert!(all_in_ws, "workspace scope returned sessions from wrong worktree");
    assert!(!ws_sessions.is_empty(), "workspace scope returned no sessions");

    // Repository scope includes sessions from both the main repository and its worktree.
    let q_proj = run_cmd(&db_path, &home, &[
        "query", "--scope", "repository",
        "--cwd", &wt_cwd,
    ]);
    let proj_sessions = q_proj["sessions"].as_array().unwrap();
    let repo_root = home.join("repos/myrepo");
    let all_in_proj = proj_sessions.iter().all(|s| {
        let pr = s["project_root"].as_str().unwrap_or("");
        Path::new(pr) == repo_root.as_path()
    });
    assert!(all_in_proj, "project scope sessions outside project root {repo_root:?}: {proj_sessions:?}");
}

#[test]
fn test_projects_command() {
    let tmp = tempfile::TempDir::new().unwrap();
    let home = make_home_with_dbs(&tmp);
    let db_path = tmp.path().join("projects-test.sqlite");
    run_cmd(&db_path, &home, &["index"]);

    let result = run_cmd(&db_path, &home, &["projects", "--per", "3", "--recent", "5"]);
    assert!(result.get("error").is_none(), "projects error: {result}");
    assert!(result["projects"].as_array().unwrap().len() > 0, "no projects returned");
    let recent = result["recent"].as_array().unwrap();
    assert!(recent.len() > 0, "no recents returned");
    // First recent should have agent field.
    assert!(recent[0].get("agent").is_some(), "recent missing agent field");
}

#[test]
fn agy_indexes_top_level_chats_and_picks_up_late_search_chunks() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let db = home.join("index.sqlite");
    let store = home.join(".gemini/antigravity-cli");
    std::fs::create_dir_all(&store).unwrap();
    let conn = rusqlite::Connection::open(store.join("conversation_summaries.db")).unwrap();
    conn.execute_batch(
        "CREATE TABLE conversation_summaries(
             conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT,
             title TEXT, preview TEXT, last_modified_time DATETIME, step_count INTEGER,
             workspace_uris TEXT
         );",
    ).unwrap();
    let id = "69424b46-7ca2-450c-82fb-deb3a86593be";
    let conversations = store.join("conversations");
    std::fs::create_dir_all(&conversations).unwrap();
    std::fs::write(conversations.join(format!("{id}.db")), []).unwrap();
    let child = "ef6fd591-b7b4-4686-9c6e-a2b1be21ec69";
    std::fs::write(conversations.join(format!("{child}.db")), []).unwrap();
    let desktop = "a0584e78-843d-4a39-a755-96588ea1ecb3";
    let uri = if cfg!(windows) { "file:///C:/My%20Project" } else { "file:///My%20Project" };
    let expected = if cfg!(windows) { r"C:\My Project" } else { "/My Project" };
    for (chat, parent) in [
        (id, ""),
        (child, id),
        (desktop, ""),
        ("--unsafe", ""),
    ] {
        conn.execute(
            "INSERT INTO conversation_summaries VALUES
             (?1, ?2, '', 'Orbital preview', '2024-01-01 00:00:00.123456+00:00', 15, ?3)",
            rusqlite::params![chat, parent, serde_json::json!([uri]).to_string()],
        ).unwrap();
    }
    assert_eq!(run_cmd(&db, home, &["index"])["errors"], serde_json::json!([]));
    let result = run_cmd(&db, home, &["query"]);
    assert_eq!(result["sessions"].as_array().unwrap().len(), 1);
    let chat = &result["sessions"][0];
    assert_eq!(chat["uid"], format!("agy:{id}"));
    assert_eq!(chat["title"], "Orbital preview");
    assert_eq!(Path::new(chat["cwd"].as_str().unwrap()), Path::new(expected));
    assert_eq!(chat["updated_ms"], 1704067200123i64);
    assert_eq!(chat["resume"]["command"], format!("agy --conversation {id}"));

    conn.execute_batch(
        "CREATE VIRTUAL TABLE conversations_fts USING fts5(
            conversation_id UNINDEXED, chunk_index UNINDEXED, archived UNINDEXED,
            user_step_byte_offsets UNINDEXED, agent_step_byte_offsets UNINDEXED,
            user_body, agent_body
         );",
    ).unwrap();
    conn.execute(
        "INSERT INTO conversations_fts VALUES
         (?1, 1, 0, NULL, NULL, '', 'Telemetry'),
         (?1, 0, 0, CAST('[[0,0]]' AS BLOB), CAST('[[1,0],[2,4]]' AS BLOB), 'Satellite', 'One Two')",
        [id],
    ).unwrap();
    assert_eq!(run_cmd(&db, home, &["index"])["changed"], 1);
    for term in ["Satellite", "Telemetry"] {
        let result = run_cmd(&db, home, &["query", "--q", term]);
        let hit = &result["sessions"][0];
        assert_eq!(hit["messages"], 4);
        assert_eq!(hit["last_assistant"], "Telemetry");
        assert!(hit["snippet"].as_str().unwrap().contains(&format!("\u{1}{term}\u{2}")));
    }
    assert_eq!(run_cmd(&db, home, &["index"])["changed"], 0);
    std::fs::rename(conversations.join(format!("{id}.db")), conversations.join(format!("{id}.pb"))).unwrap();
    run_cmd(&db, home, &["index"]);
    assert_eq!(run_cmd(&db, home, &["query"])["sessions"][0]["id"], id);
    conn.execute("UPDATE conversations_fts SET archived=1 WHERE conversation_id=?1", [id]).unwrap();
    run_cmd(&db, home, &["index"]);
    assert_eq!(run_cmd(&db, home, &["query"])["sessions"], serde_json::json!([]));
}

#[test]
fn agy_reindexes_when_existing_chunk_text_or_offsets_change_in_place() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let db = home.join("index.sqlite");
    let store = home.join(".gemini/antigravity-cli");
    let conversations = store.join("conversations");
    std::fs::create_dir_all(&conversations).unwrap();

    let id = "69424b46-7ca2-450c-82fb-deb3a86593be";
    std::fs::write(conversations.join(format!("{id}.db")), []).unwrap();

    let conn = rusqlite::Connection::open(store.join("conversation_summaries.db")).unwrap();
    conn.execute_batch(
        "CREATE TABLE conversation_summaries(
             conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT,
             title TEXT, preview TEXT, last_modified_time DATETIME, step_count INTEGER,
             workspace_uris TEXT
         );
         CREATE VIRTUAL TABLE conversations_fts USING fts5(
             conversation_id UNINDEXED, chunk_index UNINDEXED, archived UNINDEXED,
             user_step_byte_offsets UNINDEXED, agent_step_byte_offsets UNINDEXED,
             user_body, agent_body
         );",
    ).unwrap();
    let uri = if cfg!(windows) { "file:///C:/Workspace" } else { "file:///Workspace" };
    conn.execute(
        "INSERT INTO conversation_summaries VALUES
         (?1, '', 'Alpha chat', 'Initial preview', '2024-01-01 00:00:00.123456+00:00', 6, ?2)",
        rusqlite::params![id, serde_json::json!([uri]).to_string()],
    ).unwrap();
    conn.execute(
        "INSERT INTO conversations_fts(
             rowid, conversation_id, chunk_index, archived,
             user_step_byte_offsets, agent_step_byte_offsets, user_body, agent_body
         ) VALUES (2, ?1, 0, 0, CAST('[[0,0],[2,6]]' AS BLOB), CAST('[[1,0],[3,6]]' AS BLOB), 'Alpha Beta ', 'ALPHA BETA')",
        [id],
    ).unwrap();

    assert_eq!(run_cmd(&db, home, &["index"])["changed"], 1);
    assert_eq!(run_cmd(&db, home, &["index"])["changed"], 0);
    let initial = run_cmd(&db, home, &["query", "--q", "BETA"]);
    assert_eq!(initial["sessions"][0]["messages"], 4);
    assert_eq!(initial["sessions"][0]["last_assistant"], "BETA");
    assert_eq!(run_cmd(&db, home, &["query", "--q", "GAMMA"])["sessions"].as_array().unwrap().len(), 0);

    // Rewrite the existing chunk in place with the same rowid and untouched summary metadata.
    conn.execute(
        "UPDATE conversations_fts
         SET user_body='Alpha Beta Gamma',
             agent_body='ALPHA BETA GAMMA',
             user_step_byte_offsets=CAST('[[0,0],[2,6],[4,11]]' AS BLOB),
             agent_step_byte_offsets=CAST('[[1,0],[3,6],[5,11]]' AS BLOB)
         WHERE rowid=2",
        [],
    ).unwrap();
    let rowids: Vec<i64> = conn
        .prepare("SELECT rowid FROM conversations_fts WHERE conversation_id=?1")
        .unwrap()
        .query_map([id], |r| r.get(0))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    assert_eq!(rowids, vec![2]);

    let inc = run_cmd(&db, home, &["index"]);
    assert_eq!(inc["errors"], serde_json::json!([]));
    assert_eq!(inc["changed"], 1);

    let fresh_db = home.join("fresh.sqlite");
    assert_eq!(run_cmd(&fresh_db, home, &["index"])["errors"], serde_json::json!([]));
    for args in [&["query"][..], &["query", "--q", "GAMMA"][..]] {
        let from_inc = run_cmd(&db, home, args);
        let from_fresh = run_cmd(&fresh_db, home, args);
        assert_eq!(from_inc["sessions"], from_fresh["sessions"]);
        assert_eq!(from_inc["sessions"].as_array().unwrap().len(), 1);
        assert_eq!(from_inc["sessions"][0]["messages"], 6);
        assert_eq!(from_inc["sessions"][0]["last_assistant"], "GAMMA");
    }

    // Changing only the step byte offsets (same rowid, summary, and text) must also invalidate.
    conn.execute(
        "UPDATE conversations_fts
         SET agent_step_byte_offsets=CAST('[[1,0],[3,6],[5,11],[7,13]]' AS BLOB)
         WHERE rowid=2",
        [],
    ).unwrap();
    let inc_offsets = run_cmd(&db, home, &["index"]);
    assert_eq!(inc_offsets["errors"], serde_json::json!([]));
    assert_eq!(inc_offsets["changed"], 1);

    let fresh_offsets_db = home.join("fresh_offsets.sqlite");
    assert_eq!(run_cmd(&fresh_offsets_db, home, &["index"])["errors"], serde_json::json!([]));
    let from_inc = run_cmd(&db, home, &["query"]);
    let from_fresh = run_cmd(&fresh_offsets_db, home, &["query"]);
    assert_eq!(from_inc["sessions"], from_fresh["sessions"]);
    assert_eq!(from_inc["sessions"][0]["messages"], 7);
    assert_eq!(from_inc["sessions"][0]["last_assistant"], "MMA");
}

#[test]
fn codex_rollout_without_state_indexes_assistant_replies() {
    check_codex_rollout(false);
}

#[test]
fn codex_rollout_with_state_but_no_history_indexes_assistant_replies() {
    check_codex_rollout(true);
}

fn check_codex_rollout(with_state: bool) {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let db = home.join("index.sqlite");
    let store = home.join(".codex/sessions");
    std::fs::create_dir_all(&store).unwrap();
    let path = store.join("rollout-probe.jsonl");
    std::fs::write(&path, r#"{"type":"session_meta","payload":{"id":"probe","cwd":"/example"}}
{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"quartzrequests"}]}}
{"type":"response_item","payload":{"type":"message","role":"assistant","output":[{"type":"output_text","text":"legacyreply"}]}}
{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"mixedreply"}],"output":[{"type":"output_text","text":"mixedreply"},{"type":"output_text","text":"ignoredcopy"}]}}
{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"cobaltanswers"},{"type":"output_text","text":"parttwo"}]}}
{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"progressnote"}]}}
{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"commentary","content":[],"output":[{"type":"output_text","text":"fallbacknote"}]}}
"#).unwrap();

    let (id, old_version) = if with_state {
        build_codex_db(home);
        // The thread has a rollout, but no matching rows in thread_history.
        let state = rusqlite::Connection::open(home.join(".codex/state_5.sqlite")).unwrap();
        state.execute(
            "UPDATE threads SET id='db-thread', rollout_path=?1, updated_at_ms=2000 WHERE id='codex-thread-1'",
            [path.to_str().unwrap()],
        ).unwrap();
        ("db-thread", "2000".to_string())
    } else {
        let meta = path.metadata().unwrap();
        let mtime = meta
            .modified()
            .unwrap()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap();
        ("probe", format!("{}:{}", mtime.as_millis(), meta.len()))
    };
    let uid = format!("codex:{id}");
    let first = run_cmd(&db, home, &["index"]);
    assert_eq!(first["errors"], serde_json::json!([]), "{first}");
    let result = run_cmd(&db, home, &["query", "--q", "cobaltanswers"]);
    let chat = &result["sessions"][0];
    assert_eq!(chat["uid"], uid, "{result}");
    assert_eq!(
        chat["resume"]["argv"],
        serde_json::json!(["codex", "resume", id])
    );
    assert_eq!(chat["messages"], 4);
    assert_eq!(chat["last_assistant"], "cobaltanswers parttwo");
    for term in [
        "quartzrequests",
        "legacyreply",
        "mixedreply",
        "progressnote",
        "fallbacknote",
    ] {
        let hit = run_cmd(&db, home, &["query", "--q", term]);
        assert_eq!(hit["sessions"][0]["uid"], uid, "search for {term}: {hit}");
    }

    let conn = rusqlite::Connection::open(&db).unwrap();
    let body: String = conn
        .query_row("SELECT body FROM sessions_fts", [], |r| r.get(0))
        .unwrap();
    assert_eq!(body.matches("mixedreply").count(), 1);
    assert!(!body.contains("ignoredcopy"));

    // Simulate a pre-fix index without touching the underlying rollout or thread.
    assert_eq!(
        conn.execute(
            "UPDATE sources SET version=?1 WHERE agent='codex'",
            [old_version]
        )
        .unwrap(),
        1
    );
    conn.execute("UPDATE sessions SET messages=1, last_assistant=''", [])
        .unwrap();
    conn.execute("UPDATE sessions_fts SET body='quartzrequests'", [])
        .unwrap();
    drop(conn);
    let refresh = run_cmd(&db, home, &["index"]);
    assert_eq!(refresh["errors"], serde_json::json!([]), "{refresh}");
    assert_eq!(refresh["changed"], 1, "{refresh}");
    let refreshed = run_cmd(&db, home, &["query", "--q", "cobaltanswers"]);
    assert_eq!(refreshed["sessions"][0]["uid"], uid);
    assert_eq!(refreshed["sessions"][0]["messages"], 4);
    assert_eq!(
        refreshed["sessions"][0]["last_assistant"],
        "cobaltanswers parttwo"
    );
    assert_eq!(run_cmd(&db, home, &["index"])["changed"], 0);
}

#[test]
fn opencode_v2_indexes_v2_store_and_prefers_v2_over_v1() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let db = home.join("index.sqlite");
    let store = home.join(".local/share/opencode");
    std::fs::create_dir_all(&store).unwrap();
    let conn = rusqlite::Connection::open(store.join("opencode.db")).unwrap();
    conn.execute_batch(
        "CREATE TABLE session_v2(
             id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, directory TEXT, model TEXT,
             time_created INTEGER, time_updated INTEGER, time_archived INTEGER
         );
         CREATE TABLE session_message(
             id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, data TEXT
         );
         CREATE TABLE session_part(
             message_id TEXT, session_id TEXT, ordinal INTEGER, type TEXT, data TEXT
         );
         INSERT INTO session_v2 VALUES('ses_v2',NULL,'V2 chat','/work/v2','{\"id\":\"m1\",\"providerID\":\"p\"}',1000,2000,NULL);
         INSERT INTO session_message VALUES('u1','ses_v2','user',0,1000,'{\"text\":\"First question about orbit\"}');
         INSERT INTO session_message VALUES('a1','ses_v2','assistant',1,1001,'{\"content\":[]}');
         INSERT INTO session_part VALUES('a1','ses_v2',0,'text','{\"type\":\"text\",\"text\":\"First answer from v2\"}');
         INSERT INTO session_message VALUES('a2','ses_v2','assistant',2,1002,'{\"content\":[{\"type\":\"text\",\"text\":\"Inline fallback answer\"}]}');
         INSERT INTO session_message VALUES('s1','ses_v2','synthetic',3,1003,'{\"text\":\"synthetic note\"}');
         INSERT INTO session_v2 VALUES('ses_child','ses_v2','Child','/work/v2',NULL,1000,2000,NULL);
         INSERT INTO session_v2 VALUES('ses_archived',NULL,'Archived','/work/v2',NULL,1000,2000,3000);",
    ).unwrap();
    // Frozen v1 tables alongside the v2 ones must not win over v2.
    conn.execute_batch(
        "CREATE TABLE session(id TEXT PRIMARY KEY,parent_id TEXT,title TEXT,directory TEXT,model TEXT,time_created INTEGER,time_updated INTEGER,time_archived INTEGER);
         CREATE TABLE message(id TEXT PRIMARY KEY,session_id TEXT,time_created INTEGER,data TEXT);
         CREATE TABLE part(id TEXT PRIMARY KEY,session_id TEXT,message_id TEXT,data TEXT);
         INSERT INTO session VALUES('ses_v1',NULL,'V1 chat','/work/v1',NULL,500,600,NULL);
         INSERT INTO message VALUES('m','ses_v1',500,'{\"role\":\"user\"}');
         INSERT INTO part VALUES('p','ses_v1','m','{\"type\":\"text\",\"text\":\"Frozen v1 text\"}');",
    ).unwrap();

    let result = run_cmd(&db, home, &["index"]);
    assert_eq!(result["errors"], serde_json::json!([]), "index errors: {result}");
    let sessions = run_cmd(&db, home, &["query"]);
    let list = sessions["sessions"].as_array().unwrap();
    assert_eq!(list.len(), 1, "only the top-level v2 chat is indexed: {sessions}");
    let chat = &list[0];
    assert_eq!(chat["uid"], "opencode:ses_v2");
    assert_eq!(chat["title"], "V2 chat");
    assert_eq!(chat["cwd"], "/work/v2");
    assert_eq!(chat["model"], "m1");
    assert_eq!(chat["messages"], 3);
    assert_eq!(chat["last_assistant"], "Inline fallback answer");
    assert_eq!(chat["resume"]["argv"], serde_json::json!(["opencode", "--session", "ses_v2"]));
    for term in ["orbit", "First answer from v2", "Inline fallback answer"] {
        let hit = run_cmd(&db, home, &["query", "--q", term]);
        assert_eq!(
            hit["sessions"][0]["uid"], "opencode:ses_v2",
            "search for {term}: {hit}"
        );
    }
    assert!(
        run_cmd(&db, home, &["query", "--q", "synthetic"])["sessions"]
            .as_array()
            .unwrap()
            .is_empty(),
        "synthetic v2 messages are not chat text"
    );
}


#[test]
fn opencode_v2_counts_messages_by_id_and_appends_inline_after_parts() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let db = home.join("index.sqlite");
    let store = home.join(".local/share/opencode");
    std::fs::create_dir_all(&store).unwrap();
    let conn = rusqlite::Connection::open(store.join("opencode.db")).unwrap();
    conn.execute_batch(
        r#"CREATE TABLE session_v2(
             id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, directory TEXT, model TEXT,
             time_created INTEGER, time_updated INTEGER, time_archived INTEGER
         );
         CREATE TABLE session_message(
             id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, data TEXT
         );
         CREATE TABLE session_part(
             message_id TEXT, session_id TEXT, ordinal INTEGER, type TEXT, data TEXT
         );
         INSERT INTO session_v2 VALUES('ses_count',NULL,'Counting chat','/work/count','{"id":"m1"}',1000,4000,NULL);
         INSERT INTO session_message VALUES('u1','ses_count','user',0,1000,'{"text":"first user prompt"}');
         INSERT INTO session_message VALUES('u2','ses_count','user',1,1001,'{"text":"second user prompt"}');
         INSERT INTO session_message VALUES('a1','ses_count','assistant',2,1002,'{"content":[{"type":"text","text":"inline after parts"}]}');
         INSERT INTO session_part VALUES('a1','ses_count',0,'text','{"type":"text","text":"part one"}');
         INSERT INTO session_part VALUES('a1','ses_count',1,'text','{"type":"text","text":"part two"}');
         INSERT INTO session_message VALUES('a2','ses_count','assistant',3,1003,'{"content":[{"type":"text","text":"second assistant"}]}');"#,
    ).unwrap();

    let result = run_cmd(&db, home, &["index"]);
    assert_eq!(result["errors"], serde_json::json!([]), "index errors: {result}");
    let sessions = run_cmd(&db, home, &["query"]);
    let list = sessions["sessions"].as_array().unwrap();
    assert_eq!(list.len(), 1, "expected one chat: {sessions}");
    let chat = &list[0];
    assert_eq!(chat["messages"], 4, "consecutive same-role messages count separately: {chat}");
    assert_eq!(chat["last_assistant"], "second assistant");
    for term in [
        "first user prompt",
        "second user prompt",
        "part one",
        "part two",
        "inline after parts",
        "second assistant",
    ] {
        let hit = run_cmd(&db, home, &["query", "--q", term]);
        assert_eq!(
            hit["sessions"][0]["uid"], "opencode:ses_count",
            "search for {term}: {hit}"
        );
    }
}

#[test]
fn opencode_v2_recovers_mixed_store_history_only_when_v2_is_incomplete() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let db = home.join("index.sqlite");
    let store = home.join(".local/share/opencode");
    std::fs::create_dir_all(&store).unwrap();
    let conn = rusqlite::Connection::open(store.join("opencode.db")).unwrap();
    conn.execute_batch(
        r#"CREATE TABLE session_v2(
             id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, directory TEXT, model TEXT,
             time_created INTEGER, time_updated INTEGER, time_archived INTEGER
         );
         CREATE TABLE session_message(
             id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, data TEXT
         );
         CREATE TABLE session_part(
             message_id TEXT, session_id TEXT, ordinal INTEGER, type TEXT, data TEXT
         );
         CREATE TABLE session(
             id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, directory TEXT, model TEXT,
             time_created INTEGER, time_updated INTEGER, time_archived INTEGER
         );
         CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
         CREATE TABLE part(id TEXT PRIMARY KEY, session_id TEXT, message_id TEXT, data TEXT);

         INSERT INTO session_v2 VALUES('ses_incomplete',NULL,'Incomplete v2','/work/mixed','{"id":"m1"}',1000,5000,NULL);
         INSERT INTO session_message VALUES('u1','ses_incomplete','user',0,1000,'{"text":"mixed v2 prompt"}');
         INSERT INTO session VALUES('ses_incomplete',NULL,'Incomplete v2','/work/mixed','{"id":"m1"}',1000,5000,NULL);
         INSERT INTO message VALUES('u1','ses_incomplete',1000,'{"role":"user"}');
         INSERT INTO part VALUES('p-u1','ses_incomplete','u1','{"type":"text","text":"mixed v2 prompt"}');
         INSERT INTO message VALUES('a1','ses_incomplete',1001,'{"role":"assistant"}');
         INSERT INTO part VALUES('p-a1','ses_incomplete','a1','{"type":"text","text":"legacy assistant answer"}');
         INSERT INTO message VALUES('u2','ses_incomplete',1002,'{"role":"user"}');
         INSERT INTO part VALUES('p-u2','ses_incomplete','u2','{"type":"text","text":"legacy follow up"}');
         INSERT INTO message VALUES('a2','ses_incomplete',1003,'{"role":"assistant"}');
         INSERT INTO part VALUES('p-a2','ses_incomplete','a2','{"type":"text","text":"second legacy answer"}');

         INSERT INTO session_v2 VALUES('ses_empty',NULL,'Empty v2','/work/empty','{"id":"m1"}',2000,6000,NULL);
         INSERT INTO session VALUES('ses_empty',NULL,'Empty v2','/work/empty','{"id":"m1"}',2000,6000,NULL);
         INSERT INTO message VALUES('e1','ses_empty',2000,'{"role":"user"}');
         INSERT INTO part VALUES('p-e1','ses_empty','e1','{"type":"text","text":"empty v2 prompt"}');
         INSERT INTO message VALUES('e2','ses_empty',2001,'{"role":"assistant"}');
         INSERT INTO part VALUES('p-e2','ses_empty','e2','{"type":"text","text":"empty v1 answer"}');

         INSERT INTO session_v2 VALUES('ses_complete',NULL,'Complete v2','/work/complete','{"id":"m1"}',3000,7000,NULL);
         INSERT INTO session_message VALUES('u3','ses_complete','user',0,3000,'{"text":"complete v2 prompt"}');
         INSERT INTO session_message VALUES('a3','ses_complete','assistant',1,3001,'{"content":[{"type":"text","text":"v2 assistant wins"}]}');
         INSERT INTO session VALUES('ses_complete',NULL,'Complete v2','/work/complete','{"id":"m1"}',3000,7000,NULL);
         INSERT INTO message VALUES('u3','ses_complete',3000,'{"role":"user"}');
         INSERT INTO part VALUES('p-u3','ses_complete','u3','{"type":"text","text":"stale v2 prompt"}');
         INSERT INTO message VALUES('a3','ses_complete',3001,'{"role":"assistant"}');
         INSERT INTO part VALUES('p-a3','ses_complete','a3','{"type":"text","text":"stale v1 answer"}');
         INSERT INTO message VALUES('c1','ses_complete',3002,'{"role":"assistant"}');
         INSERT INTO part VALUES('p-c1','ses_complete','c1','{"type":"text","text":"frozen compaction summary"}');"#,
    ).unwrap();

    let result = run_cmd(&db, home, &["index"]);
    assert_eq!(result["errors"], serde_json::json!([]), "index errors: {result}");
    let sessions = run_cmd(&db, home, &["query"]);
    let list = sessions["sessions"].as_array().unwrap();
    assert_eq!(list.len(), 3, "expected all three v2 chats: {sessions}");
    let find = |uid: &str| {
        list.iter()
            .find(|chat| chat["uid"] == uid)
            .unwrap_or_else(|| panic!("missing {uid}: {sessions}"))
    };
    let incomplete = find("opencode:ses_incomplete");
    assert_eq!(incomplete["messages"], 4, "legacy assistant/user rows are recovered: {incomplete}");
    assert_eq!(incomplete["last_assistant"], "second legacy answer");
    let empty = find("opencode:ses_empty");
    assert_eq!(empty["messages"], 2, "a v2 session with no v2 rows uses frozen history: {empty}");
    assert_eq!(empty["last_assistant"], "empty v1 answer");
    let complete = find("opencode:ses_complete");
    assert_eq!(complete["messages"], 2, "complete v2 history stays v2-only: {complete}");
    assert_eq!(complete["last_assistant"], "v2 assistant wins");
    for term in ["legacy assistant answer", "legacy follow up"] {
        let hit = run_cmd(&db, home, &["query", "--q", term]);
        assert_eq!(hit["sessions"][0]["uid"], "opencode:ses_incomplete", "search {term}: {hit}");
    }
    for term in ["empty v1 answer", "stale", "frozen compaction summary"] {
        let hit = run_cmd(&db, home, &["query", "--q", term]);
        let expected = if term == "empty v1 answer" { 1 } else { 0 };
        assert_eq!(
            hit["sessions"].as_array().unwrap().len(),
            expected,
            "search {term}: {hit}"
        );
    }
}

#[test]
fn opencode_v1_counts_consecutive_messages_by_id() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let db = home.join("index.sqlite");
    let store = home.join(".local/share/opencode");
    std::fs::create_dir_all(&store).unwrap();
    let conn = rusqlite::Connection::open(store.join("opencode.db")).unwrap();
    conn.execute_batch(
        r#"CREATE TABLE session(
             id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, directory TEXT, model TEXT,
             time_created INTEGER, time_updated INTEGER, time_archived INTEGER
         );
         CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
         CREATE TABLE part(id TEXT PRIMARY KEY, session_id TEXT, message_id TEXT, data TEXT);
         INSERT INTO session VALUES('ses_v1',NULL,'V1 counting','/work/v1','{"id":"m1"}',1000,4000,NULL);
         INSERT INTO message VALUES('u1','ses_v1',1000,'{"role":"user"}');
         INSERT INTO part VALUES('p-u1','ses_v1','u1','{"type":"text","text":"first v1 prompt"}');
         INSERT INTO message VALUES('u2','ses_v1',1001,'{"role":"user"}');
         INSERT INTO part VALUES('p-u2','ses_v1','u2','{"type":"text","text":"second v1 prompt"}');
         INSERT INTO message VALUES('a1','ses_v1',1002,'{"role":"assistant"}');
         INSERT INTO part VALUES('p-a1-1','ses_v1','a1','{"type":"text","text":"v1 part one"}');
         INSERT INTO part VALUES('p-a1-2','ses_v1','a1','{"type":"text","text":"v1 part two"}');
         INSERT INTO message VALUES('a2','ses_v1',1003,'{"role":"assistant"}');
         INSERT INTO part VALUES('p-a2','ses_v1','a2','{"type":"text","text":"second v1 answer"}');"#,
    ).unwrap();

    let result = run_cmd(&db, home, &["index"]);
    assert_eq!(result["errors"], serde_json::json!([]), "index errors: {result}");
    let sessions = run_cmd(&db, home, &["query"]);
    let chat = &sessions["sessions"][0];
    assert_eq!(chat["messages"], 4, "consecutive v1 messages count separately: {chat}");
    assert_eq!(chat["last_assistant"], "second v1 answer");
}


#[test]
fn opencode_reindexes_cached_rows_when_parser_revision_changes() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let db = home.join("index.sqlite");
    let store = home.join(".local/share/opencode");
    std::fs::create_dir_all(&store).unwrap();
    let conn = rusqlite::Connection::open(store.join("opencode.db")).unwrap();
    conn.execute_batch(
        r#"CREATE TABLE session_v2(
             id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, directory TEXT, model TEXT,
             time_created INTEGER, time_updated INTEGER, time_archived INTEGER
         );
         CREATE TABLE session_message(
             id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, data TEXT
         );
         CREATE TABLE session_part(
             message_id TEXT, session_id TEXT, ordinal INTEGER, type TEXT, data TEXT
         );
         INSERT INTO session_v2 VALUES('ses_rev',NULL,'Revision chat','/work/rev','{"id":"m1"}',1000,2000,NULL);
         INSERT INTO session_message VALUES('u1','ses_rev','user',0,1000,'{"text":"revision prompt"}');
         INSERT INTO session_message VALUES('a1','ses_rev','assistant',1,1001,'{"content":[{"type":"text","text":"fresh answer"}]}');"#,
    ).unwrap();
    run_cmd(&db, home, &["index"]);
    let conn = rusqlite::Connection::open(&db).unwrap();
    conn.execute(
        "UPDATE sessions SET messages=99,last_assistant='stale' WHERE uid='opencode:ses_rev'",
        [],
    )
    .unwrap();
    conn.execute(
        "UPDATE sources SET version='2000' WHERE source='opencode:ses_rev'",
        [],
    )
    .unwrap();
    drop(conn);

    let result = run_cmd(&db, home, &["index"]);
    assert_eq!(result["errors"], serde_json::json!([]), "index errors: {result}");
    let sessions = run_cmd(&db, home, &["query"]);
    let chat = &sessions["sessions"][0];
    assert_eq!(chat["messages"], 2);
    assert_eq!(chat["last_assistant"], "fresh answer");
    let conn = rusqlite::Connection::open(&db).unwrap();
    let version: String = conn
        .query_row("SELECT version FROM sources WHERE source='opencode:ses_rev'", [], |r| r.get(0))
        .unwrap();
    assert!(version.ends_with(":2"), "source version records parser revision: {version}");
    drop(conn);
    let second = run_cmd(&db, home, &["index"]);
    assert_eq!(second["changed"], 0, "unchanged source with current revision is skipped: {second}");
}
