use serde_json::{json, Value};
use std::{
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
};
const BIN: &str = env!("CARGO_BIN_EXE_tern-projects");

fn command(db: &Path, home: &Path, args: &[&str], request: Option<&Value>) -> Output {
    let mut cmd = Command::new(BIN);
    cmd.env("TERN_PROJECTS_HOME", home)
        .arg("--db")
        .arg(db)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if request.is_some() {
        cmd.stdin(Stdio::piped());
    }
    let mut child = cmd.spawn().unwrap();
    if let Some(request) = request {
        child
            .stdin
            .take()
            .unwrap()
            .write_all(request.to_string().as_bytes())
            .unwrap();
    }
    child.wait_with_output().unwrap()
}
fn run(db: &Path, home: &Path, args: &[&str]) -> Value {
    let out = command(db, home, args, None);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    serde_json::from_slice(&out.stdout).unwrap()
}
fn library(db: &Path, home: &Path, request: Value) -> Value {
    let out = command(db, home, &["library"], Some(&request));
    assert!(
        out.status.success(),
        "request {request}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    serde_json::from_slice(&out.stdout).unwrap()
}
fn fails(db: &Path, home: &Path, request: Value) -> String {
    let out = command(db, home, &["library"], Some(&request));
    assert!(
        !out.status.success(),
        "unexpected success: {}",
        String::from_utf8_lossy(&out.stdout)
    );
    String::from_utf8(out.stderr).unwrap()
}
fn seed(home: &Path, id: &str, cwd: &Path, updated: i64) -> PathBuf {
    let dir = home.join(".omp/agent/sessions/fixture");
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join(format!("{id}.jsonl"));
    let records = [
        json!({"type":"session","id":id,"cwd":cwd,"timestamp":updated-1}),
        json!({"type":"message","timestamp":updated,"message":{"role":"user","content":[{"type":"text","text":"shared searchable needle"}]}}),
    ];
    std::fs::write(
        &file,
        records
            .iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
            + "\n",
    )
    .unwrap();
    file
}
fn snapshot(db: &Path, home: &Path) -> Value {
    library(
        db,
        home,
        json!({"op":"snapshot","view":"mine","per":25,"recent":15}),
    )
}
fn project<'a>(snapshot: &'a Value, id: &str) -> &'a Value {
    snapshot["projects"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == id)
        .unwrap()
}
fn create(db: &Path, home: &Path, name: &str, folders: Value) -> String {
    library(
        db,
        home,
        json!({"op":"project-save","name":name,"icon":"folder","folders":folders}),
    )["project"]["id"]
        .as_str()
        .unwrap()
        .to_owned()
}
fn uids(value: &Value) -> Vec<&str> {
    value
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["uid"].as_str().unwrap())
        .collect()
}

#[test]
fn unread_chat_flags_survive_rebuild_and_clear_independently() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    std::fs::create_dir_all(&home).unwrap();
    let source = seed(&home, "unread", &home, 100);
    seed(&home, "other", &home, 200);
    let original = std::fs::read(&source).unwrap();
    run(&db, &home, &["index"]);
    let initial = snapshot(&db, &home);
    assert!(initial["recent"].as_array().unwrap().iter().all(|chat| chat["unread"] == false));
    library(&db, &home, json!({"op":"chat-update","uid":"omp:unread","pinned":true}));
    // Recreate the shipping v3 schema with an existing annotation before upgrading.
    let conn = rusqlite::Connection::open(temp.path().join("library.sqlite")).unwrap();
    conn.execute_batch("ALTER TABLE chat_state DROP COLUMN unread_ms; PRAGMA user_version=3;").unwrap();
    library(&db, &home, json!({"op":"chat-update","uid":"omp:unread","unread":true}));
    assert_eq!(conn.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 4);
    drop(conn);
    let marked = run(&db, &home, &["query", "--q", "needle"]);
    let chats = marked["sessions"].as_array().unwrap();
    assert_eq!(chats.iter().find(|chat| chat["uid"] == "omp:unread").unwrap()["unread"], true);
    assert_eq!(chats.iter().find(|chat| chat["uid"] == "omp:other").unwrap()["unread"], false);
    std::fs::remove_file(&db).unwrap();
    run(&db, &home, &["index"]);
    assert_eq!(snapshot(&db, &home)["pinned"][0]["unread"], true);
    library(&db, &home, json!({"op":"chat-update","uid":"omp:unread","unread":false}));
    let read = snapshot(&db, &home);
    assert_eq!(read["pinned"][0]["uid"], "omp:unread");
    assert_eq!(read["pinned"][0]["pinned"], true);
    assert_eq!(read["pinned"][0]["unread"], false);
    assert_eq!(std::fs::read(source).unwrap(), original);
}

#[test]
fn membership_overrides_pins_archive_and_rebuild_are_consistent() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("cache/index.sqlite");
    let app = home.join("app");
    let sub = app.join("sub");
    let other = home.join("app-old");
    let backend = home.join("backend");
    let empty = home.join("empty");
    for path in [&sub, &other, &backend, &empty] {
        std::fs::create_dir_all(path).unwrap();
    }
    let source = seed(&home, "app", &app, 100);
    seed(&home, "sub", &sub, 200);
    seed(&home, "other", &other, 300);
    seed(&home, "back", &backend, 400);
    let original = std::fs::read(&source).unwrap();
    run(&db, &home, &["index"]);
    let a = create(&db, &home, "A", json!([app, app.join("."), backend]));
    let b = create(&db, &home, "B", json!([sub]));
    let c = create(&db, &home, "C", json!([empty]));
    let snap = snapshot(&db, &home);
    let folders = project(&snap, &a)["folders"].as_array().unwrap();
    assert!(
        folders.iter()
            .map(|folder| std::fs::canonicalize(folder.as_str().unwrap()).unwrap())
            .eq([app.canonicalize().unwrap(), backend.canonicalize().unwrap()]),
        "project folders must resolve to app, then backend: {folders:?}"
    );
    assert_eq!(
        uids(&project(&snap, &a)["sessions"]),
        ["omp:back", "omp:sub", "omp:app"]
    );
    assert_eq!(uids(&project(&snap, &b)["sessions"]), ["omp:sub"]);
    assert_eq!(project(&snap, &c)["count"], 0);
    let before = run(&db, &home, &["query", "--q", "needle"])["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["uid"] == "omp:sub")
        .unwrap()
        .clone();
    library(
        &db,
        &home,
        json!({"op":"chat-update","uid":"omp:sub","assignment":{"mode":"project","project_id":c}}),
    );
    let snap = snapshot(&db, &home);
    assert_eq!(project(&snap, &a)["count"], 2);
    assert_eq!(project(&snap, &b)["count"], 0);
    let moved = &project(&snap, &c)["sessions"][0];
    assert_eq!(moved["cwd"], before["cwd"]);
    assert_eq!(moved["resume"], before["resume"]);
    let filtered = run(&db, &home, &["query", "--project-id", &c, "--q", "needle"]);
    assert_eq!(filtered["total"], 1);
    library(
        &db,
        &home,
        json!({"op":"chat-update","uid":"omp:sub","assignment":{"mode":"none"}}),
    );
    let snap = snapshot(&db, &home);
    assert_eq!(project(&snap, &c)["count"], 0);
    assert!(uids(&snap["recent"]).contains(&"omp:sub"));
    library(
        &db,
        &home,
        json!({"op":"chat-update","uid":"omp:sub","assignment":{"mode":"automatic"}}),
    );
    library(
        &db,
        &home,
        json!({"op":"chat-update","uid":"omp:app","pinned":true}),
    );
    library(
        &db,
        &home,
        json!({"op":"settings-update","default_harness":"omp","icon_style":"monochrome"}),
    );
    let snap = snapshot(&db, &home);
    assert_eq!(uids(&snap["pinned"]), ["omp:app"]);
    assert!(uids(&snap["recent"]).contains(&"omp:app"));
    library(
        &db,
        &home,
        json!({"op":"chat-update","uid":"omp:app","archived":true}),
    );
    let snap = snapshot(&db, &home);
    assert!(uids(&snap["pinned"]).is_empty());
    assert!(!uids(&snap["recent"]).contains(&"omp:app"));
    assert_eq!(project(&snap, &a)["count"], 2);
    assert_eq!(run(&db, &home, &["query", "--q", "needle"])["total"], 3);
    assert_eq!(
        uids(&library(&db, &home, json!({"op":"archived","limit":50,"offset":0}))["sessions"]),
        ["omp:app"]
    );
    assert_eq!(std::fs::read(&source).unwrap(), original);
    // Destroy only the cache, then rebuild. Durable annotations must remain.
    std::fs::remove_file(&db).unwrap();
    run(&db, &home, &["index"]);
    let snap = snapshot(&db, &home);
    assert_eq!(snap["settings"]["default_harness"], "omp");
    assert_eq!(snap["settings"]["icon_style"], "monochrome");
    assert_eq!(project(&snap, &a)["count"], 2);
    library(
        &db,
        &home,
        json!({"op":"chat-update","uid":"omp:app","archived":false}),
    );
    assert_eq!(uids(&snapshot(&db, &home)["pinned"]), ["omp:app"]);
    let error = fails(
        &db,
        &home,
        json!({"op":"project-save","id":a,"name":" ","icon":"folder","folders":[app]}),
    );
    assert!(error.contains("Name"));
    assert_eq!(project(&snapshot(&db, &home), &a)["name"], "A");
    library(
        &db,
        &home,
        json!({"op":"chat-update","uid":"omp:sub","assignment":{"mode":"project","project_id":c}}),
    );
    library(&db, &home, json!({"op":"project-remove","id":c}));
    assert!(source.exists());
    let after_removal = snapshot(&db, &home);
    assert_eq!(project(&after_removal, &a)["count"], 3);
    assert_eq!(project(&after_removal, &b)["count"], 1);
    library(
        &db,
        &home,
        json!({"op":"settings-update","default_harness":null}),
    );
    assert!(snapshot(&db, &home)["settings"]["default_harness"].is_null());
}

#[test]
fn curated_filter_precedes_fts_count_and_paging() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let app = home.join("app");
    let other = home.join("other");
    std::fs::create_dir_all(&app).unwrap();
    std::fs::create_dir_all(&other).unwrap();
    for i in 0..115 {
        seed(
            &home,
            &format!("s{i:03}"),
            if i < 60 { &other } else { &app },
            1000 - i,
        );
    }
    run(&db, &home, &["index"]);
    let project = create(&db, &home, "Paged", json!([app]));
    for text in ["", "needle"] {
        let first = run(
            &db,
            &home,
            &[
                "query",
                "--project-id",
                &project,
                "--q",
                text,
                "--limit",
                "50",
            ],
        );
        let second = run(
            &db,
            &home,
            &[
                "query",
                "--project-id",
                &project,
                "--q",
                text,
                "--limit",
                "50",
                "--offset",
                "50",
            ],
        );
        assert_eq!(first["total"], 55);
        assert_eq!(second["total"], 55);
        let first = uids(&first["sessions"]);
        let second = uids(&second["sessions"]);
        assert_eq!(first.first(), Some(&"omp:s060"));
        assert_eq!(first.last(), Some(&"omp:s109"));
        assert_eq!(
            second,
            ["omp:s110", "omp:s111", "omp:s112", "omp:s113", "omp:s114"]
        );
    }
}

#[test]
fn library_schema_and_folder_validation_fail_without_overwrite() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    std::fs::create_dir_all(&home).unwrap();
    let db = temp.path().join("index.sqlite");
    run(&db, &home, &["index"]);
    let error = fails(
        &db,
        &home,
        json!({"op":"project-save","name":"Invalid","icon":"folder","folders":[home.join("missing")]}),
    );
    assert!(error.contains("directory"));
    assert_eq!(snapshot(&db, &home)["projects"], json!([]));
    let lib = temp.path().join("library.sqlite");
    let conn = rusqlite::Connection::open(&lib).unwrap();
    conn.pragma_update(None, "user_version", 99).unwrap();
    drop(conn);
    assert!(fails(
        &db,
        &home,
        json!({"op":"snapshot","view":"mine","per":25,"recent":15})
    )
    .contains("version 99"));
    let conn = rusqlite::Connection::open(lib).unwrap();
    assert_eq!(
        conn.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        99
    );
}

#[test]
fn migration_includes_live_wal_and_refuses_existing_destinations() {
    let temp = tempfile::tempdir().unwrap();
    let old = temp.path().join("legacy");
    let home = temp.path().join("home");
    std::fs::create_dir_all(&old).unwrap();
    let source = old.join("index.sqlite");
    let conn = rusqlite::Connection::open(&source).unwrap();
    conn.execute_batch("PRAGMA journal_mode=WAL;PRAGMA wal_autocheckpoint=0;CREATE TABLE proof(value TEXT);INSERT INTO proof VALUES('in WAL');").unwrap();
    let db = temp.path().join("new/index.sqlite");
    run(
        &db,
        &home,
        &["migrate-data", "--from", old.to_str().unwrap()],
    );
    let dest = rusqlite::Connection::open(&db).unwrap();
    assert_eq!(
        dest.query_row("SELECT value FROM proof", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "in WAL"
    );
    let out = command(
        &db,
        &home,
        &["migrate-data", "--from", old.to_str().unwrap()],
        None,
    );
    assert!(!out.status.success());
    assert_eq!(
        dest.query_row("SELECT value FROM proof", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "in WAL"
    );
    assert_eq!(
        conn.query_row("SELECT value FROM proof", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "in WAL"
    );
}

#[test]
fn project_folder_moves_preserve_chats_search_and_explicit_choices() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let old = home.join("original");
    let sub = old.join("sub");
    let moved = home.join("renamed");
    let other = home.join("other");
    for folder in [&sub, &other] {
        std::fs::create_dir_all(folder).unwrap();
    }
    #[cfg(unix)]
    let transcript_cwd = {
        let alias = temp.path().join("home-alias");
        std::os::unix::fs::symlink(&home, &alias).unwrap();
        alias.join("original")
    };
    #[cfg(not(unix))]
    let transcript_cwd = old.clone();
    let source = seed(&home, "original", &transcript_cwd, 100);
    let original_bytes = std::fs::read(&source).unwrap();
    seed(&home, "child", &sub, 200);
    seed(&home, "archived", &old, 300);
    seed(&home, "excluded", &old, 400);
    seed(&home, "assigned-away", &old, 500);
    run(&db, &home, &["index"]);
    let a = create(&db, &home, "Original", json!([old]));
    let b = create(&db, &home, "Overlapping", json!([sub]));
    let c = create(&db, &home, "Other", json!([other]));
    for (uid, patch) in [
        ("omp:original", json!({"pinned":true})),
        ("omp:archived", json!({"archived":true})),
        ("omp:excluded", json!({"assignment":{"mode":"none"}})),
        ("omp:assigned-away", json!({"assignment":{"mode":"project","project_id":c}})),
    ] {
        let mut request = patch;
        request["op"] = json!("chat-update");
        request["uid"] = json!(uid);
        library(&db, &home, request);
    }
    library(&db, &home, json!({
        "op":"project-save","id":a,"name":"New label","icon":"code","folders":[old]
    }));
    assert_eq!(uids(&project(&snapshot(&db, &home), &a)["sessions"]), ["omp:child", "omp:original"]);
    std::fs::rename(&old, &moved).unwrap();
    // Edit both overlapping projects: retention must not turn automatic membership
    // into a single-project override.
    for (id, folders) in [(&a, json!([moved])), (&b, json!([moved.join("sub")]))] {
        library(&db, &home, json!({
            "op":"project-save","id":id,"name":"Moved","icon":"folder","folders":folders
        }));
    }
    // Reusing the old path must not attach unrelated new chats to the moved project.
    std::fs::create_dir_all(&old).unwrap();
    seed(&home, "reused-old-path", &old, 600);
    seed(&home, "new-location", &moved, 700);
    run(&db, &home, &["index"]);
    for rebuild in [false, true] {
        if rebuild {
            let conn = rusqlite::Connection::open(&db).unwrap();
            conn.pragma_update(None, "user_version", 99).unwrap();
            drop(conn);
            run(&db, &home, &["index"]);
        }
        let snap = snapshot(&db, &home);
        assert_eq!(uids(&project(&snap, &a)["sessions"]), ["omp:new-location", "omp:child", "omp:original"]);
        assert_eq!(uids(&project(&snap, &b)["sessions"]), ["omp:child"]);
        assert_eq!(uids(&project(&snap, &c)["sessions"]), ["omp:assigned-away"]);
        assert_eq!(uids(&snap["pinned"]), ["omp:original"]);
        for text in ["", "needle"] {
            let result = run(&db, &home, &["query", "--project-id", &a, "--q", text, "--limit", "2"]);
            assert_eq!(result["total"], 3);
            assert_eq!(uids(&result["sessions"]), ["omp:new-location", "omp:child"]);
            let tail = run(&db, &home, &["query", "--project-id", &a, "--q", text, "--limit", "2", "--offset", "2"]);
            assert_eq!(uids(&tail["sessions"]), ["omp:original"]);
        }
    }
    library(&db, &home, json!({"op":"chat-update","uid":"omp:archived","archived":false}));
    assert_eq!(project(&snapshot(&db, &home), &a)["count"], 4);
    library(&db, &home, json!({"op":"chat-update","uid":"omp:original","assignment":{"mode":"none"}}));
    assert_eq!(project(&snapshot(&db, &home), &a)["count"], 3);
    library(&db, &home, json!({"op":"chat-update","uid":"omp:original","assignment":{"mode":"automatic"}}));
    assert_eq!(project(&snapshot(&db, &home), &a)["count"], 4);
    assert_eq!(std::fs::read(source).unwrap(), original_bytes);
    library(&db, &home, json!({"op":"project-remove","id":a}));
    let conn = rusqlite::Connection::open(temp.path().join("library.sqlite")).unwrap();
    assert_eq!(conn.query_row("SELECT count(*) FROM project_chats WHERE project_id=?",
        [&a], |r| r.get::<_, i64>(0)).unwrap(), 0);
    assert_eq!(uids(&project(&snapshot(&db, &home), &b)["sessions"]), ["omp:child"]);
}

#[test]
fn rematch_project_chats_rescopes_without_losing_annotations() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let old = home.join("old");
    let current = home.join("current");
    let other = home.join("other");
    for folder in [&old, &current, &other] {
        std::fs::create_dir_all(folder).unwrap();
    }
    let mut sources = Vec::new();
    for (name, folder, updated) in [
        ("automatic", &old, 100), ("pinned", &old, 200),
        ("manual", &old, 300), ("archived", &old, 400),
        ("current", &current, 500),
    ] {
        let path = seed(&home, name, folder, updated);
        let bytes = std::fs::read(&path).unwrap();
        sources.push((path, bytes));
    }
    run(&db, &home, &["index"]);
    let a = create(&db, &home, "Corrected", json!([old]));
    let b = create(&db, &home, "Other", json!([old]));
    for patch in [
        json!({"uid":"omp:pinned","pinned":true}),
        json!({"uid":"omp:archived","archived":true}),
        json!({"uid":"omp:manual","assignment":{"mode":"project","project_id":a}}),
    ] {
        let mut request = patch;
        request["op"] = json!("chat-update");
        library(&db, &home, request);
    }
    for (id, folder) in [(&a, &current), (&b, &other)] {
        library(&db, &home, json!({
            "op":"project-save","id":id,"name":"Changed","icon":"folder","folders":[folder]
        }));
    }
    let conn = rusqlite::Connection::open(temp.path().join("library.sqlite")).unwrap();
    let created = conn.query_row("SELECT created_ms FROM projects WHERE id=?", [&a],
        |r| r.get::<_, i64>(0)).unwrap();
    let annotations = "SELECT json_group_array(json_array(uid,assignment,project_id,pinned_ms,archived_ms))
        FROM (SELECT * FROM chat_state ORDER BY uid)";
    let before: String = conn.query_row(annotations, [], |r| r.get(0)).unwrap();
    library(&db, &home, json!({
        "op":"project-rematch-chats","id":a,"expected_created_ms":created
    }));
    let snap = snapshot(&db, &home);
    let mut actual = uids(&project(&snap, &a)["sessions"]);
    actual.sort_unstable();
    assert_eq!(actual, ["omp:current", "omp:manual"]);
    assert_eq!(project(&snap, &a)["created_ms"], created);
    let mut other_matches = uids(&project(&snap, &b)["sessions"]);
    other_matches.sort_unstable();
    assert_eq!(other_matches, ["omp:automatic", "omp:pinned"]);
    assert_eq!(uids(&snap["pinned"]), ["omp:pinned"]);
    assert_eq!(conn.query_row(annotations, [], |r| r.get::<_, String>(0)).unwrap(), before);

    let cache = rusqlite::Connection::open(&db).unwrap();
    cache.pragma_update(None, "user_version", 99).unwrap();
    drop(cache);
    run(&db, &home, &["index"]);
    let reopened = snapshot(&db, &home);
    let mut after_rebuild = uids(&project(&reopened, &a)["sessions"]);
    after_rebuild.sort_unstable();
    assert_eq!(after_rebuild, ["omp:current", "omp:manual"]);
    for (path, bytes) in sources {
        assert_eq!(std::fs::read(path).unwrap(), bytes);
    }
}

#[test]
fn rematch_project_chats_refuses_stale_projects_and_rolls_back_failures() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let old = home.join("old");
    let current = home.join("current");
    for folder in [&old, &current] {
        std::fs::create_dir_all(folder).unwrap();
    }
    seed(&home, "one", &old, 100);
    seed(&home, "two", &old, 200);
    run(&db, &home, &["index"]);
    let id = create(&db, &home, "Corrected", json!([old]));
    library(&db, &home, json!({
        "op":"project-save","id":id,"name":"Corrected","icon":"folder","folders":[current]
    }));
    let conn = rusqlite::Connection::open(temp.path().join("library.sqlite")).unwrap();
    let created = conn.query_row("SELECT created_ms FROM projects WHERE id=?", [&id],
        |r| r.get::<_, i64>(0)).unwrap();
    fails(&db, &home, json!({
        "op":"project-rematch-chats","id":id,"expected_created_ms":created - 1
    }));
    fails(&db, &home, json!({
        "op":"project-rematch-chats","id":"999","expected_created_ms":created
    }));
    conn.execute_batch("CREATE TRIGGER reject_rematch BEFORE DELETE ON project_chats
        WHEN (SELECT count(*) FROM project_chats WHERE project_id=OLD.project_id)=1
        BEGIN SELECT RAISE(FAIL,'fixture rematch rejection'); END;").unwrap();
    assert!(fails(&db, &home, json!({
        "op":"project-rematch-chats","id":id,"expected_created_ms":created
    })).contains("fixture rematch rejection"));
    let snap = snapshot(&db, &home);
    let mut actual = uids(&project(&snap, &id)["sessions"]);
    actual.sort_unstable();
    assert_eq!(actual, ["omp:one", "omp:two"]);
    assert_eq!(conn.query_row("SELECT count(*) FROM project_chats WHERE project_id=?",
        [&id], |r| r.get::<_, i64>(0)).unwrap(), 2);
}

#[test]
fn legacy_library_migration_preserves_projects_annotations_and_settings() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let folder = home.join("project");
    std::fs::create_dir_all(&folder).unwrap();
    let db = temp.path().join("index.sqlite");
    seed(&home, "legacy", &folder, 100);
    run(&db, &home, &["index"]);
    // An actual v1 library, not a re-labeled v2 database.
    let conn = rusqlite::Connection::open(temp.path().join("library.sqlite")).unwrap();
    conn.execute_batch("
        CREATE TABLE projects(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL,icon TEXT NOT NULL,created_ms INTEGER NOT NULL);
        CREATE TABLE project_folders(project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,position INTEGER NOT NULL,path TEXT NOT NULL,PRIMARY KEY(project_id,position),UNIQUE(project_id,path));
        CREATE TABLE chat_state(uid TEXT PRIMARY KEY,assignment TEXT NOT NULL DEFAULT 'automatic',project_id INTEGER REFERENCES projects(id) ON DELETE SET NULL,pinned_ms INTEGER,archived_ms INTEGER);
        CREATE TABLE settings(key TEXT PRIMARY KEY,value TEXT NOT NULL);
        INSERT INTO projects VALUES(1,'Legacy','code',100);
        INSERT INTO chat_state VALUES('omp:legacy','automatic',NULL,100,NULL);
        INSERT INTO settings VALUES('default_harness','\"omp\"');
        PRAGMA user_version=1;").unwrap();
    conn.execute("INSERT INTO project_folders VALUES(1,0,?)", [folder.to_str().unwrap()]).unwrap();
    drop(conn);
    let snap = snapshot(&db, &home);
    assert_eq!(project(&snap, "1")["name"], "Legacy");
    assert_eq!(uids(&snap["pinned"]), ["omp:legacy"]);
    assert_eq!(snap["settings"]["default_harness"], "omp");
    let moved = home.join("moved");
    std::fs::rename(&folder, &moved).unwrap();
    library(&db, &home, json!({"op":"project-save","id":"1","name":"Moved","icon":"code","folders":[moved]}));
    assert_eq!(uids(&project(&snapshot(&db, &home), "1")["sessions"]), ["omp:legacy"]);
}

#[test]
fn custom_commands_round_trip_and_validate() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    std::fs::create_dir_all(&home).unwrap();
    let db = temp.path().join("index.sqlite");
    let saved = library(
        &db,
        &home,
        json!({
            "op":"settings-update",
            "default_harness":"custom:omp-astra",
            "custom_commands":[{"id":"omp-astra","name":"omp-astra","command":"omp-astra --profile work"}]
        }),
    );
    assert_eq!(saved["settings"]["default_harness"], "custom:omp-astra");
    assert_eq!(saved["settings"]["custom_commands"][0]["command"], "omp-astra --profile work");
    let reread = library(
        &db,
        &home,
        json!({"op":"settings-update","icon_style":"color"}),
    );
    assert_eq!(reread["settings"]["default_harness"], "custom:omp-astra");
    assert_eq!(reread["settings"]["custom_commands"][0]["name"], "omp-astra");
    assert!(fails(
        &db,
        &home,
        json!({"op":"settings-update","default_harness":"custom:missing"})
    )
    .contains("Custom command not found"));
    assert!(fails(
        &db,
        &home,
        json!({"op":"settings-update","custom_commands":[{"id":"bad id","name":"x","command":"y"}]})
    )
    .contains("Custom command id is invalid"));
    assert!(fails(
        &db,
        &home,
        json!({"op":"settings-update","custom_commands":[{"id":"x","name":"x","command":"bad\ncmd"}]})
    )
    .contains("Custom command is invalid"));
    let terminal = library(
        &db,
        &home,
        json!({"op":"settings-update","default_harness":"terminal"}),
    );
    assert_eq!(terminal["settings"]["default_harness"], "terminal");
    let cleared = library(
        &db,
        &home,
        json!({"op":"settings-update","default_harness":null,"custom_commands":[]}),
    );
    assert!(cleared["settings"]["default_harness"].is_null());
    assert!(cleared["settings"]["custom_commands"].as_array().unwrap().is_empty());
}

#[test]
fn malformed_legacy_library_is_not_migrated_or_overwritten() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    std::fs::create_dir_all(&home).unwrap();
    let db = temp.path().join("index.sqlite");
    let conn = rusqlite::Connection::open(temp.path().join("library.sqlite")).unwrap();
    conn.execute_batch("CREATE TABLE projects(id INTEGER PRIMARY KEY,name TEXT);
        INSERT INTO projects VALUES(1,'Keep me'); PRAGMA user_version=1;").unwrap();
    assert!(fails(&db, &home, json!({"op":"snapshot","view":"mine","per":25,"recent":15}))
        .contains("malformed library schema"));
    assert_eq!(conn.query_row("SELECT name FROM projects", [], |r| r.get::<_, String>(0)).unwrap(), "Keep me");
    assert_eq!(conn.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 1);
    assert_eq!(conn.query_row(
        "SELECT count(*) FROM sqlite_master WHERE name='project_chats'", [],
        |r| r.get::<_, i64>(0)).unwrap(), 0);
}

#[test]
fn failed_folder_change_rolls_back_retained_membership() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let old = home.join("old");
    let new = home.join("new");
    for folder in [&old, &new] {
        std::fs::create_dir_all(folder).unwrap();
    }
    let db = temp.path().join("index.sqlite");
    seed(&home, "original", &old, 100);
    run(&db, &home, &["index"]);
    let id = create(&db, &home, "Original", json!([old]));
    let conn = rusqlite::Connection::open(temp.path().join("library.sqlite")).unwrap();
    conn.execute_batch("CREATE TRIGGER reject_folder BEFORE INSERT ON project_folders
        BEGIN SELECT RAISE(ABORT,'fixture rejection'); END;").unwrap();
    assert!(fails(&db, &home, json!({
        "op":"project-save","id":id,"name":"Changed","icon":"code","folders":[new]
    })).contains("fixture rejection"));
    let snap = snapshot(&db, &home);
    assert_eq!(project(&snap, &id)["name"], "Original");
    assert_eq!(uids(&project(&snap, &id)["sessions"]), ["omp:original"]);
    assert_eq!(conn.query_row("SELECT count(*) FROM project_chats", [], |r| r.get::<_, i64>(0)).unwrap(), 0);
}

fn ignored(value: &Value) -> Vec<&str> {
    value["ignored_sources"]
        .as_array()
        .unwrap()
        .iter()
        .map(|rule| rule["path"].as_str().unwrap())
        .collect()
}
fn total(db: &Path, home: &Path) -> Value {
    run(db, home, &["query", "--q", "needle"])["total"].clone()
}

#[test]
fn source_ignores_hide_everywhere_and_survive_migration_rebuild_and_unignore() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let repo = home.join("repo");
    let sub = repo.join("sub");
    let worktree = home.join("wt");
    let sibling = home.join("repo-sibling");
    let mixed = home.join("mixed");
    let gone = home.join("gone");
    for folder in [&sub, &worktree, &sibling, &mixed] {
        std::fs::create_dir_all(folder).unwrap();
    }
    // `wt` is a linked worktree of `repo`; `gone` never exists on disk.
    std::fs::create_dir_all(repo.join(".git/worktrees/w")).unwrap();
    std::fs::write(repo.join(".git/HEAD"), "ref: refs/heads/main").unwrap();
    std::fs::write(repo.join(".git/worktrees/w/HEAD"), "ref: refs/heads/wt").unwrap();
    std::fs::write(repo.join(".git/worktrees/w/commondir"), "../..").unwrap();
    std::fs::write(worktree.join(".git"), "gitdir: ../repo/.git/worktrees/w").unwrap();
    let source = seed(&home, "root", &repo, 100);
    let original = std::fs::read(&source).unwrap();
    seed(&home, "sub", &sub, 200);
    seed(&home, "wt", &worktree, 300);
    seed(&home, "sibling", &sibling, 400);
    seed(&home, "mixed", &mixed, 500);
    seed(&home, "gone", &gone.join("deep"), 600);
    run(&db, &home, &["index"]);
    fn path(p: &Path) -> String {
        p.to_str().unwrap().to_owned()
    }
    // A real v2 library: explicit, retained, pinned and archived state.
    let lib = temp.path().join("library.sqlite");
    let conn = rusqlite::Connection::open(&lib).unwrap();
    conn.execute_batch("
        CREATE TABLE projects(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL,icon TEXT NOT NULL,created_ms INTEGER NOT NULL);
        CREATE TABLE project_folders(project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,position INTEGER NOT NULL,path TEXT NOT NULL,PRIMARY KEY(project_id,position),UNIQUE(project_id,path));
        CREATE TABLE chat_state(uid TEXT PRIMARY KEY,assignment TEXT NOT NULL DEFAULT 'automatic',project_id INTEGER REFERENCES projects(id) ON DELETE SET NULL,pinned_ms INTEGER,archived_ms INTEGER);
        CREATE TABLE settings(key TEXT PRIMARY KEY,value TEXT NOT NULL);
        CREATE TABLE project_chats(project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,uid TEXT NOT NULL,PRIMARY KEY(project_id,uid));
        INSERT INTO projects VALUES(1,'Repo','code',300),(2,'Mixed','code',200),(3,'Gone','code',100);
        INSERT INTO chat_state VALUES('omp:sub','automatic',NULL,100,NULL),('omp:wt','automatic',NULL,NULL,100),('omp:mixed','project',1,NULL,NULL);
        INSERT INTO project_chats VALUES(2,'omp:gone');
        INSERT INTO settings VALUES('icon_style','\"monochrome\"');
        PRAGMA user_version=2;").unwrap();
    for (id, folder) in [(1, &repo), (2, &mixed), (3, &gone)] {
        conn.execute("INSERT INTO project_folders VALUES(?,0,?)", rusqlite::params![id, path(folder)]).unwrap();
    }
    let before = snapshot(&db, &home);
    assert_eq!(conn.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 4);
    assert_eq!(before["ignored_sources"], json!([]));
    assert_eq!(before["settings"]["icon_style"], "monochrome");
    assert_eq!(uids(&before["pinned"]), ["omp:sub"]);
    assert_eq!(uids(&project(&before, "1")["sessions"]), ["omp:mixed", "omp:sub", "omp:root"]);
    assert_eq!(uids(&project(&before, "2")["sessions"]), ["omp:gone"]);
    assert_eq!(uids(&project(&before, "3")["sessions"]), ["omp:gone"]);

    let error = fails(&db, &home, json!({"op":"source-ignore","path":"repo"}));
    assert!(error.contains("working directory"), "{error}");
    assert!(ignored(&library(&db, &home, json!({"op":"source-ignores"}))).is_empty());
    #[cfg(windows)]
    {
        let error = fails(&db, &home, json!({"op":"source-ignore","path":"Z:relative","cwd":home}));
        assert!(error.contains("absolute path"), "{error}");
        assert!(ignored(&library(&db, &home, json!({"op":"source-ignores"}))).is_empty());
    }
    library(&db, &home, json!({"op":"source-ignore","path":"repo","cwd":home}));
    library(&db, &home, json!({"op":"source-ignore","path":"~/gone"}));
    let rules = library(&db, &home, json!({"op":"source-ignore","path":sub.join(".")}));
    assert_eq!(ignored(&rules), [path(&gone), path(&repo), path(&sub)]);

    let snap = snapshot(&db, &home);
    assert_eq!(ignored(&snap), ignored(&rules));
    assert!(uids(&snap["pinned"]).is_empty());
    assert_eq!(uids(&snap["recent"]), ["omp:mixed", "omp:sibling"]);
    // Explicit chats keep an all-ignored project visible; an empty one hides.
    assert_eq!(uids(&project(&snap, "1")["sessions"]), ["omp:mixed"]);
    assert_eq!(project(&snap, "1")["count"], 1);
    assert_eq!(project(&snap, "2")["count"], 0);
    assert!(snap["projects"].as_array().unwrap().iter().all(|p| p["id"] != "3"));
    let discovered = library(&db, &home, json!({"op":"snapshot","view":"discovered","per":25,"recent":15}));
    let roots: Vec<_> = discovered["projects"].as_array().unwrap().iter().map(|g| g["root"].as_str().unwrap()).collect();
    assert_eq!(roots, [path(&mixed), path(&sibling)]);
    for text in ["", "needle"] {
        let first = run(&db, &home, &["query", "--q", text, "--limit", "1"]);
        let rest = run(&db, &home, &["query", "--q", text, "--limit", "1", "--offset", "1"]);
        assert_eq!((first["total"].clone(), rest["total"].clone()), (json!(2), json!(2)));
        assert_eq!(uids(&first["sessions"]), ["omp:mixed"]);
        assert_eq!(uids(&rest["sessions"]), ["omp:sibling"]);
    }
    assert_eq!(run(&db, &home, &["query", "--project-id", "1", "--q", "needle"])["total"], 1);
    let archived = library(&db, &home, json!({"op":"archived","limit":50,"offset":0}));
    assert_eq!(archived["total"], 0);
    // Saving a hidden project still returns it.
    let saved = library(&db, &home, json!({"op":"project-save","id":"3","name":"Gone","icon":"code","folders":[gone]}));
    assert_eq!(saved["project"]["id"], "3");
    assert_eq!(saved["project"]["hidden"], true);

    // Removing one rule leaves an overlapping descendant rule in force.
    let rules = library(&db, &home, json!({"op":"source-unignore","path":path(&repo)}));
    assert_eq!(ignored(&rules), [path(&gone), path(&sub)]);
    let snap = snapshot(&db, &home);
    assert_eq!(uids(&project(&snap, "1")["sessions"]), ["omp:mixed", "omp:root"]);
    assert!(uids(&snap["pinned"]).is_empty());
    assert_eq!(uids(&library(&db, &home, json!({"op":"archived","limit":50,"offset":0}))["sessions"]), ["omp:wt"]);
    // Future chats and index rebuilds keep the rules.
    std::fs::create_dir_all(sub.join("new")).unwrap();
    seed(&home, "later", &sub.join("new"), 700);
    run(&db, &home, &["index"]);
    assert_eq!(total(&db, &home), 3);
    std::fs::remove_file(&db).unwrap();
    run(&db, &home, &["index"]);
    assert_eq!(ignored(&library(&db, &home, json!({"op":"source-ignores"}))), [path(&gone), path(&sub)]);
    assert_eq!(total(&db, &home), 3);

    assert!(fails(&db, &home, json!({"op":"source-unignore","path":path(&repo)})).contains("no longer exists"));
    for rule in [&gone, &sub] {
        library(&db, &home, json!({"op":"source-unignore","path":path(rule)}));
    }
    let after = snapshot(&db, &home);
    assert_eq!(after["ignored_sources"], json!([]));
    assert_eq!(total(&db, &home), 6);
    assert_eq!(after["pinned"], before["pinned"]);
    assert_eq!(project(&after, "2")["sessions"], project(&before, "2")["sessions"]);
    assert_eq!(project(&after, "3")["sessions"], project(&before, "3")["sessions"]);
    assert_eq!(conn.query_row("SELECT count(*) FROM project_chats", [], |r| r.get::<_, i64>(0)).unwrap(), 1);
    assert_eq!(std::fs::read(&source).unwrap(), original);
    // Folder edits while hidden must retain automatic memberships underneath
    // the visibility filter, including chats indexed after the rule was added.
    library(&db, &home, json!({"op":"source-ignore","path":repo}));
    library(&db, &home, json!({"op":"project-save","id":"1","name":"Repo","icon":"code","folders":[sibling]}));
    library(&db, &home, json!({"op":"source-unignore","path":path(&repo)}));
    assert_eq!(uids(&project(&snapshot(&db, &home), "1")["sessions"]),
        ["omp:later", "omp:mixed", "omp:sibling", "omp:sub", "omp:root"]);
}

#[cfg(unix)]
#[test]
fn source_ignore_through_removed_alias_keeps_hiding_both_forms() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let app = home.join("app");
    let other = home.join("other");
    for folder in [&app, &other] {
        std::fs::create_dir_all(folder).unwrap();
    }
    let alias = temp.path().join("alias");
    std::os::unix::fs::symlink(&home, &alias).unwrap();
    seed(&home, "real", &app, 100);
    seed(&home, "via-alias", &alias.join("app"), 200);
    seed(&home, "other", &other, 300);
    run(&db, &home, &["index"]);
    let rule = alias.join("app").to_str().unwrap().to_owned();
    library(&db, &home, json!({"op":"source-ignore","path":rule}));
    std::fs::remove_file(&alias).unwrap();
    let result = run(&db, &home, &["query", "--q", "needle"]);
    assert_eq!(uids(&result["sessions"]), ["omp:other"]);
    assert_eq!(result["total"], 1);
    // The exact listed path removes the rule after its alias is gone.
    assert_eq!(ignored(&library(&db, &home, json!({"op":"source-ignores"}))), [rule.as_str()]);
    library(&db, &home, json!({"op":"source-unignore","path":rule}));
    assert_eq!(total(&db, &home), 3);
}

fn scoped_recents(db: &Path, home: &Path, cwd: Option<&Path>) -> Vec<String> {
    let mut request = json!({"op":"snapshot","view":"mine","per":25,"recent":15});
    if let Some(cwd) = cwd {
        request["recent_cwd"] = json!(cwd);
    }
    library(db, home, request)["recent"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["uid"].as_str().unwrap().to_owned())
        .collect()
}

#[test]
fn recents_scope_to_the_panel_folder_like_worktree_search() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let repo = home.join("repo");
    let sub = repo.join("sub");
    let other = home.join("other");
    let empty = home.join("empty");
    for folder in [&sub, &other, &empty, &repo.join(".git")] {
        std::fs::create_dir_all(folder).unwrap();
    }
    // A repository marker is enough for Worktree scope: chats started in `repo` and in
    // `repo/sub` share one worktree root without running Git.
    std::fs::write(repo.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
    for i in 0..10 {
        seed(&home, &format!("root{i}"), &repo, 100 + i);
        seed(&home, &format!("sub{i}"), &sub, 200 + i);
    }
    for i in 0..3 {
        seed(&home, &format!("other{i}"), &other, 300 + i);
    }
    run(&db, &home, &["index"]);
    // Absent `recent_cwd` keeps the global newest-first list, capped at 15.
    let all = scoped_recents(&db, &home, None);
    assert_eq!(all.len(), 15);
    assert_eq!(all.first().map(String::as_str), Some("omp:other2"));
    assert!(all.iter().any(|uid| uid == "omp:other0"));
    // This folder keeps the 15 newest chats under the repository worktree, including
    // chats started in its subfolders, exactly as Search's Worktree scope does.
    let scoped = scoped_recents(&db, &home, Some(&sub));
    assert_eq!(scoped.len(), 15);
    assert!(scoped
        .iter()
        .all(|uid| uid.starts_with("omp:sub") || uid.starts_with("omp:root")));
    assert_eq!(scoped.first().map(String::as_str), Some("omp:sub9"));
    let search = run(
        &db,
        &home,
        &[
            "query",
            "--scope",
            "workspace",
            "--cwd",
            sub.to_str().unwrap(),
            "--limit",
            "15",
            "--q",
            "",
        ],
    );
    assert_eq!(scoped, uids(&search["sessions"]));
    assert_eq!(
        scoped_recents(&db, &home, Some(&other)),
        ["omp:other2", "omp:other1", "omp:other0"]
    );
    assert!(scoped_recents(&db, &home, Some(&empty)).is_empty());
    // Archived chats stay out of both scopes, and the global list still hides them.
    library(
        &db,
        &home,
        json!({"op":"chat-update","uid":"omp:sub9","archived":true}),
    );
    assert_eq!(
        scoped_recents(&db, &home, Some(&sub)).first().map(String::as_str),
        Some("omp:sub8")
    );
    assert!(!scoped_recents(&db, &home, None)
        .iter()
        .any(|uid| uid == "omp:sub9"));
}

#[cfg(unix)]
#[test]
fn folder_scopes_find_chats_through_a_symlinked_panel_folder() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let repo = home.join("repo");
    let plain = home.join("plain");
    for folder in [&repo.join("sub"), &plain, &repo.join(".git")] {
        std::fs::create_dir_all(folder).unwrap();
    }
    std::fs::write(repo.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
    // Harnesses record the resolved directory, as Claude Code records /private/tmp for /tmp.
    seed(&home, "repo", &repo.join("sub").canonicalize().unwrap(), 100);
    seed(&home, "plain", &plain.canonicalize().unwrap(), 200);
    run(&db, &home, &["index"]);
    // The panel follows the shell, which keeps the symlinked spelling.
    let alias = temp.path().join("alias");
    std::os::unix::fs::symlink(&home, &alias).unwrap();
    assert_eq!(scoped_recents(&db, &home, Some(&alias.join("plain"))), ["omp:plain"]);
    let sub = alias.join("repo/sub");
    assert_eq!(scoped_recents(&db, &home, Some(&sub)), ["omp:repo"]);
    for scope in ["workspace", "repository"] {
        let search = run(&db, &home, &["query", "--scope", scope, "--cwd", sub.to_str().unwrap(), "--q", ""]);
        assert_eq!(uids(&search["sessions"]), ["omp:repo"], "{scope} scope");
    }
}

#[test]
fn scoped_recents_hide_ignored_sources_before_the_cap() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let repo = home.join("repo");
    let sub = repo.join("sub");
    let other = home.join("other");
    for folder in [&sub, &other, &repo.join(".git")] {
        std::fs::create_dir_all(folder).unwrap();
    }
    std::fs::write(repo.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
    for i in 0..20 {
        seed(&home, &format!("sub{i}"), &sub, 200 + i);
    }
    for i in 0..3 {
        seed(&home, &format!("root{i}"), &repo, 100 + i);
        seed(&home, &format!("other{i}"), &other, 300 + i);
    }
    run(&db, &home, &["index"]);
    assert_eq!(scoped_recents(&db, &home, Some(&sub)).len(), 15);
    library(
        &db,
        &home,
        json!({"op":"source-ignore","path":sub.to_str().unwrap()}),
    );
    // The 20 newest chats in the worktree are ignored, so the cap must count what is
    // left instead of truncating first and then hiding every row.
    let scoped = scoped_recents(&db, &home, Some(&sub));
    assert_eq!(scoped, ["omp:root2", "omp:root1", "omp:root0"]);
    let search = run(
        &db,
        &home,
        &[
            "query",
            "--scope",
            "workspace",
            "--cwd",
            sub.to_str().unwrap(),
            "--limit",
            "15",
            "--q",
            "",
        ],
    );
    assert_eq!(search["total"], 3);
    assert_eq!(scoped, uids(&search["sessions"]));
    // The global list hides them too, and it also fills its cap after filtering.
    let all = scoped_recents(&db, &home, None);
    assert_eq!(all.len(), 6);
    assert!(all.iter().all(|uid| !uid.starts_with("omp:sub")));
    assert_eq!(all.first().map(String::as_str), Some("omp:other2"));
}

#[cfg(windows)]
#[test]
fn discovered_groups_windows_separator_spellings_of_one_folder() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let app = home.join("app");
    std::fs::create_dir_all(&app).unwrap();
    let forward = PathBuf::from(app.to_string_lossy().replace('\\', "/"));
    seed(&home, "forward", &forward, 200);
    seed(&home, "backward", &app, 100);
    run(&db, &home, &["index"]);
    let discovered = library(
        &db,
        &home,
        json!({"op":"snapshot","view":"discovered","per":25,"recent":15}),
    );
    let groups = discovered["projects"].as_array().unwrap();
    assert_eq!(groups.len(), 1, "{discovered}");
    assert_eq!(groups[0]["root"], forward.to_string_lossy().as_ref());
    assert_eq!(groups[0]["label"], "app");
    assert_eq!(groups[0]["count"], 2);
    assert_eq!(uids(&groups[0]["sessions"]), ["omp:forward", "omp:backward"]);
    let search = run(
        &db,
        &home,
        &["query", "--scope", "repository", "--cwd", app.to_str().unwrap(), "--limit", "10", "--q", ""],
    );
    assert_eq!(uids(&search["sessions"]), ["omp:forward", "omp:backward"]);
    assert_eq!(scoped_recents(&db, &home, Some(&app)), ["omp:forward", "omp:backward"]);
}

#[cfg(windows)]
#[test]
fn scoped_queries_match_windows_paths_with_non_ascii_uppercase() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let db = temp.path().join("index.sqlite");
    let folder = home.join("Élodie").join("app");
    std::fs::create_dir_all(&folder).unwrap();
    let forward = PathBuf::from(folder.to_string_lossy().replace('\\', "/"));
    seed(&home, "accent", &forward, 200);
    run(&db, &home, &["index"]);
    let search = run(
        &db,
        &home,
        &["query", "--scope", "repository", "--cwd", folder.to_str().unwrap(), "--limit", "10", "--q", ""],
    );
    assert_eq!(uids(&search["sessions"]), ["omp:accent"], "{search}");
    assert_eq!(scoped_recents(&db, &home, Some(&folder)), ["omp:accent"]);
}
