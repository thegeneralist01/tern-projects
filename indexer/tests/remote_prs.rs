#![cfg(unix)]
use serde_json::{json, Value};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

const BIN: &str = env!("CARGO_BIN_EXE_tern-projects");
struct Env { temp: tempfile::TempDir, home: PathBuf, db: PathBuf, bin: PathBuf }
impl Env {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("local project"); let bin = temp.path().join("bin");
        std::fs::create_dir_all(&home).unwrap(); std::fs::create_dir_all(&bin).unwrap();
        let db = temp.path().join("data/index.sqlite");
        Self { temp, home, db, bin }
    }
    fn executable(&self, name: &str, body: &str) {
        let path = self.bin.join(name); std::fs::write(&path, format!("#!/bin/sh\nset -eu\n{body}\n")).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    fn command(&self) -> Command {
        let mut cmd = Command::new(BIN);
        cmd.env("TERN_PROJECTS_HOME", &self.home).env("HOME", &self.home).env("PATH", format!("{}:/usr/bin:/bin", self.bin.display()))
            .env("FIXTURE", self.temp.path()).arg("--db").arg(&self.db);
        cmd
    }
    fn request_raw(&self, request: Value) -> Output {
        let mut child = self.command().arg("library").stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
        child.stdin.take().unwrap().write_all(request.to_string().as_bytes()).unwrap(); child.wait_with_output().unwrap()
    }
    fn request(&self, request: Value) -> Value {
        let out = self.request_raw(request); assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        serde_json::from_slice(&out.stdout).unwrap()
    }
    fn index(&self) -> Value {
        let out = self.command().arg("index").output().unwrap(); assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        let v: Value = serde_json::from_slice(&out.stdout).unwrap(); assert_eq!(v["errors"], json!([])); v
    }
    fn query(&self, scope: &str, cwd: &str) -> Value {
        let out = self.command().args(["query", "--scope", scope, "--cwd", cwd]).output().unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr)); serde_json::from_slice(&out.stdout).unwrap()
    }
    fn git(&self, name: &str, origin: &str, branch: &str) -> PathBuf {
        let dir = self.temp.path().join(name); std::fs::create_dir_all(&dir).unwrap();
        for args in [vec!["init", "-q"], vec!["symbolic-ref", "HEAD", branch], vec!["remote", "add", "origin", origin]] {
            assert!(Command::new("git").arg("-C").arg(&dir).args(args).status().unwrap().success());
        }
        dir
    }
}
fn pr(number: i64, branch: &str, state: &str, updated: &str, rollup: Value) -> Value {
    json!({"number":number,"title":format!("PR {number}"),"state":state,"isDraft":number==2,"headRefName":branch,"url":format!("https://github.com/acme/demo/pull/{number}"),"updatedAt":updated,"reviewDecision":"APPROVED","statusCheckRollup":rollup,"author":{"login":"alice"}})
}

#[test]
fn prs_map_branches_summarize_checks_cache_refresh_and_preserve_on_auth_failure() {
    let e = Env::new();
    e.executable("gh", "printf 'call\\n' >> \"$FIXTURE/calls\"\nif [ -f \"$FIXTURE/fail\" ]; then echo 'not logged in: run gh auth login' >&2; exit 1; fi\ncat \"$FIXTURE/prs.json\"");
    let a = e.git("a", "git@github.com:acme/demo.git", "refs/heads/feature");
    let b = e.git("b", "ssh://git@github.com/acme/demo", "refs/heads/draft");
    let c = e.git("c", "https://example.com/acme/demo.git", "refs/heads/main");
    let roots = json!([a,b,c]);
    let prs = json!([
        pr(1,"feature","MERGED","2025-01-03T00:00:00Z",json!([])),
        pr(2,"draft","OPEN","2025-01-02T00:00:00Z",json!([{"status":"IN_PROGRESS"}])),
        pr(3,"feature","OPEN","2025-01-01T00:00:00Z",json!([{"conclusion":"SUCCESS"},{"state":"ERROR"}])),
        pr(4,"pass","OPEN","2024-12-31T00:00:00Z",json!([{"state":"SUCCESS"}])),
        pr(5,"none","OPEN","2024-12-30T00:00:00Z",json!([]))
    ]);
    std::fs::write(e.temp.path().join("prs.json"), prs.to_string()).unwrap();
    let request = json!({"op":"prs","roots":roots});
    let v = e.request(request.clone());
    assert_eq!(v["gh"], "ok"); assert_eq!(v["repos"][0]["current"]["number"],3);
    assert_eq!(v["repos"][0]["current"]["checks"],"failing");
    assert_eq!(v["repos"][1]["current"]["draft"],true); assert_eq!(v["repos"][1]["current"]["checks"],"pending");
    assert_eq!(v["repos"][0]["by_branch"]["pass"]["checks"],"passing");
    assert_eq!(v["repos"][0]["by_branch"]["none"]["checks"],Value::Null);
    assert_eq!(v["repos"][0]["open"][0]["number"],2); assert_eq!(v["repos"][2]["repo"],Value::Null);
    assert_eq!(v["repos"][0]["current"]["updated_ms"],1735689600000i64);
    assert_eq!(v["repos"][0]["current"]["author"],"alice");
    assert_eq!(std::fs::read_to_string(e.temp.path().join("calls")).unwrap(),"call\n");
    e.request(request.clone()); assert_eq!(std::fs::read_to_string(e.temp.path().join("calls")).unwrap(),"call\n");
    e.request(json!({"op":"prs","roots":roots,"refresh":true}));
    let cache_path = e.db.parent().unwrap().join("prs-cache.json");
    let mut cache: Value = serde_json::from_slice(&std::fs::read(&cache_path).unwrap()).unwrap(); cache["acme/demo"]["fetched_ms"] = json!(0);
    std::fs::write(cache_path,cache.to_string()).unwrap();
    e.request(request.clone());
    assert_eq!(std::fs::read_to_string(e.temp.path().join("calls")).unwrap(),"call\ncall\ncall\n");
    std::fs::write(e.temp.path().join("fail"),"").unwrap();
    let v = e.request(json!({"op":"prs","roots":roots,"refresh":true}));
    assert_eq!(v["gh"],"unauthenticated"); assert_eq!(v["repos"][0]["current"]["number"],3);
    assert!(v["repos"][0]["error"].as_str().unwrap().contains("gh auth login"));
}

fn history(home: &Path, id: &str, cwd: &str) {
    let dir = home.join(".omp/agent/sessions/project"); std::fs::create_dir_all(&dir).unwrap();
    let records = [json!({"type":"session","id":id,"cwd":cwd,"timestamp":1735689600000i64}),
        json!({"type":"message","timestamp":1735689600001i64,"message":{"role":"user","content":"Remote fixture question"}}),
        json!({"type":"message","timestamp":1735689600002i64,"message":{"role":"assistant","content":"Remote fixture answer"}})];
    std::fs::write(dir.join(format!("{id}.jsonl")),records.iter().map(Value::to_string).collect::<Vec<_>>().join("\n")).unwrap();
}
fn remote_tools(e: &Env) {
    e.executable("ssh", "for arg do script=$arg; done\nHOME=\"$FIXTURE/remote home\" /bin/sh -c \"$script\"");
    e.executable("rsync", "if [ \"${1:-}\" = '--version' ]; then exit 0; fi\nif [ -f \"$FIXTURE/rsync-fail\" ]; then echo 'fixture transfer failed' >&2; exit 1; fi\nprev=''\nfor arg do src=$prev; prev=$arg; done\ndest=$prev\nsrc=${src#*:}\neval \"src=$src\"\n/bin/mkdir -p \"$dest\"\n/bin/cp -R \"$src.\" \"$dest\"");
}

#[test]
fn remote_sync_index_scope_resume_preview_delete_and_forget() {
    let e = Env::new(); remote_tools(&e);
    let remote_home = e.temp.path().join("remote home");
    let cwd = e.home.to_str().unwrap(); history(&remote_home,"same-id",cwd); history(&e.home,"same-id",cwd);
    let sync = e.request(json!({"op":"remote-sync","host":"alice@build"}));
    assert_eq!(sync["ok"],true); assert_eq!(sync["files"],1); assert_eq!(sync["remote_home"],json!(remote_home));
    e.index();
    let q = e.query("all",""); let sessions = q["sessions"].as_array().unwrap(); assert_eq!(q["total"],2);
    let remote = sessions.iter().find(|s| s["host"]=="alice@build").unwrap();
    assert_eq!(remote["uid"],"omp:same-id@alice@build"); assert_eq!(remote["project_root"],cwd);
    assert_eq!(remote["resume"]["kind"],"remote"); assert_eq!(remote["resume"]["host"],"alice@build");
    assert!(remote["resume"]["ssh"].as_str().unwrap().starts_with("ssh -t alice@build "));
    assert!(remote["resume"]["command"].as_str().unwrap().contains(remote_home.to_str().unwrap()));
    assert!(!remote["resume"]["command"].as_str().unwrap().contains("alice_build/home"));
    assert_eq!(sessions.iter().find(|s|s["host"]=="").unwrap()["uid"],"omp:same-id");
    assert_eq!(e.query("workspace",cwd)["total"],1); assert_eq!(e.query("repository",cwd)["total"],1);
    e.index(); assert_eq!(e.query("all","")["total"],2);
    let status = e.request(json!({"op":"remote-status"})); assert_eq!(status["hosts"][0]["sessions"],1);
    let preview = e.request(json!({"op":"transcript","uid":"omp:same-id@alice@build"}));
    assert!(preview["turns"].as_array().unwrap().iter().any(|t|t["markdown"].as_str().unwrap().contains("fixture question")));
    for request in [json!({"op":"delete-preview","uid":"omp:same-id@alice@build"}),json!({"op":"delete","uid":"omp:same-id@alice@build","expected_source":"anything","expected_version":"anything"})] {
        let out = e.request_raw(request); assert!(!out.status.success()); assert!(String::from_utf8_lossy(&out.stderr).contains("Remote chats cannot"));
    }
    let project = e.request(json!({"op":"project-save","id":null,"name":"Local","icon":"folder","folders":[cwd],"cwd":cwd}));
    let id = project["project"]["id"].as_str().unwrap();
    let snap = e.request(json!({"op":"snapshot","view":"mine","per":20,"recent":20}));
    assert_eq!(snap["projects"][0]["count"],1); assert_eq!(snap["recent"].as_array().unwrap().len(),2);
    let scoped = e.request(json!({"op":"snapshot","view":"mine","per":20,"recent":20,"recent_cwd":cwd}));
    assert_eq!(scoped["recent"].as_array().unwrap().len(),1);
    e.request(json!({"op":"chat-update","uid":"omp:same-id@alice@build","pinned":true,"assignment":{"mode":"project","project_id":id}}));
    let snap = e.request(json!({"op":"snapshot","view":"mine","per":20,"recent":20}));
    let card = snap["projects"].as_array().unwrap().iter().find(|p| p["id"] == id).unwrap();
    assert_eq!(card["count"],2); assert_eq!(snap["pinned"][0]["host"],"alice@build");
    e.request(json!({"op":"chat-update","uid":"omp:same-id@alice@build","archived":true}));
    assert_eq!(e.request(json!({"op":"archived","limit":20,"offset":0}))["sessions"][0]["host"],"alice@build");
    let mirror = e.db.parent().unwrap().join("remote/alice_build"); assert!(mirror.is_dir());
    let held = std::fs::OpenOptions::new().write(true).open(mirror.join("sync.lock")).unwrap();
    fs2::FileExt::lock_exclusive(&held).unwrap();
    let busy = e.request_raw(json!({"op":"remote-sync","host":"alice@build"}));
    assert!(!busy.status.success());
    assert!(String::from_utf8_lossy(&busy.stderr).contains("sync is already running"));
    drop(held);
    assert_eq!(e.request(json!({"op":"remote-forget","host":"alice@build"}))["ok"],true);
    assert!(!mirror.exists()); assert_eq!(e.query("all","")["total"],1);
    let library = rusqlite::Connection::open(e.db.parent().unwrap().join("library.sqlite")).unwrap();
    assert_eq!(library.query_row("SELECT count(*) FROM chat_state WHERE uid='omp:same-id@alice@build'",[],|r|r.get::<_,i64>(0)).unwrap(),1);
}

#[test]
fn remote_failures_record_status_and_invalid_hosts_fail_closed() {
    let e = Env::new(); remote_tools(&e); history(&e.temp.path().join("remote home"),"one","/remote/project");
    std::fs::write(e.temp.path().join("rsync-fail"),"").unwrap();
    let out = e.request_raw(json!({"op":"remote-sync","host":"builder"})); assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("fixture transfer failed"));
    let status = e.request(json!({"op":"remote-status"})); assert!(status["hosts"][0]["error"].as_str().unwrap().contains("fixture transfer failed"));
    for host in ["", "-option", "space host", "bad\nhost", ".."] {
        assert!(!e.request_raw(json!({"op":"remote-sync","host":host})).status.success());
    }
    e.executable("ssh", "echo 'Permission denied (publickey)' >&2; exit 255");
    let out = e.request_raw(json!({"op":"remote-sync","host":"auth-failure"}));
    assert!(String::from_utf8_lossy(&out.stderr).contains("Permission denied"));
    e.executable("ssh", "printf '/home/test\\nNO_RSYNC\\n'");
    let out = e.request_raw(json!({"op":"remote-sync","host":"no-rsync"}));
    assert!(String::from_utf8_lossy(&out.stderr).contains("rsync is not installed on no-rsync"));
}


#[test]
fn hybrid_project_matches_local_and_remote_folders_and_launches_remotely() {
    let e = Env::new(); remote_tools(&e);
    let remote_home = e.temp.path().join("remote home");
    history(&remote_home, "r1", "/srv/app");
    history(&remote_home, "r2", "/srv/app/sub");
    history(&remote_home, "r3", "/srv/other");
    history(&e.home, "l1", e.home.to_str().unwrap());
    history(&e.home, "l2", "/srv/app");
    let host = "alice@build:2222";
    let sync = e.request(json!({"op":"remote-sync","host":host}));
    assert_eq!(sync["ok"], true);
    e.index();
    let local = e.home.to_str().unwrap();
    let remote_folder = format!("ssh://{host}/srv/app");
    let project = e.request(json!({"op":"project-save","id":null,"name":"Hybrid","icon":"folder","folders":[local, remote_folder, format!("ssh://{host}/srv/app/")],"cwd":local}));
    let folders = project["project"]["folders"].as_array().unwrap();
    assert_eq!(folders.len(), 2);
    assert_eq!(folders[1], json!(remote_folder));
    assert!(folders[0].as_str().unwrap().ends_with("local project"));
    let id = project["project"]["id"].as_str().unwrap();
    // A local-only project must not inherit another project's remote folder rules.
    let other = e.request(json!({"op":"project-save","id":null,"name":"Local only","icon":"folder","folders":[local],"cwd":local}));
    assert_eq!(other["project"]["count"], 1);
    let snap = e.request(json!({"op":"snapshot","view":"mine","per":20,"recent":20}));
    let card = snap["projects"].as_array().unwrap().iter().find(|p| p["id"] == id).unwrap();
    assert_eq!(card["count"], 3, "local l1 + remote r1/r2; local l2 at /srv/app and remote r3 stay out");
    let uids: Vec<_> = card["sessions"].as_array().unwrap().iter().map(|s| s["uid"].as_str().unwrap()).collect();
    assert!(uids.contains(&"omp:l1")); assert!(uids.contains(&"omp:r1@alice@build:2222")); assert!(uids.contains(&"omp:r2@alice@build:2222"));
    assert!(!uids.contains(&"omp:l2")); assert!(!uids.contains(&"omp:r3@alice@build:2222"));
    let folders = e.request(json!({"op":"remote-folders","host":host}));
    assert_eq!(folders["folders"][0]["path"], "/srv/app");
    assert_eq!(folders["folders"][0]["chats"], 1);
    assert!(folders["folders"].as_array().unwrap().iter().any(|f| f["path"] == "/srv/app/sub"));
    // Local launch of a hybrid project uses only local folders and accepts a local primary
    // (it gets as far as local CLI discovery, which this fixture does not install).
    let local_plan = e.request_raw(json!({"op":"launch-plan","harness":"omp","project_id":id,"primary":local}));
    assert!(!String::from_utf8_lossy(&local_plan.stderr).contains("Primary folder is not a local folder"));
    let remote_primary = e.request_raw(json!({"op":"launch-plan","harness":"omp","project_id":id,"primary":format!("ssh://{host}/srv/app")}));
    assert!(!remote_primary.status.success());
    assert!(String::from_utf8_lossy(&remote_primary.stderr).contains("not a local folder"));
    // Remote fresh chat wraps the harness in ssh, honoring the port.
    let plan = e.request(json!({"op":"remote-launch","harness":"claude","host":host,"path":"/srv/app"}));
    let cmd = plan["command"].as_str().unwrap();
    assert!(cmd.starts_with("ssh -t -p 2222 alice@build "), "{cmd}");
    assert!(cmd.contains("cd /srv/app && claude"), "{cmd}");
    assert_eq!(plan["cwd"], json!(local));
    assert_eq!(plan["warnings"], json!([]));
    assert!(!e.request_raw(json!({"op":"remote-launch","harness":"claude","host":"bad host","path":"/srv/app"})).status.success());
    assert!(!e.request_raw(json!({"op":"remote-launch","harness":"claude","host":host,"path":"relative"})).status.success());
    assert!(!e.request_raw(json!({"op":"remote-launch","harness":"unknown","host":host,"path":"/srv/app"})).status.success());
    // Removing the local folder retains previously matched remote chats under the project.
    let saved = e.request(json!({"op":"project-save","id":id,"name":"Hybrid","icon":"folder","folders":[remote_folder],"cwd":local}));
    // Retained membership keeps l1 alongside the remote chats that still match; r3 never joined.
    assert_eq!(saved["project"]["count"], 3);
    let library = rusqlite::Connection::open(e.db.parent().unwrap().join("library.sqlite")).unwrap();
    let retained: i64 = library.query_row("SELECT count(*) FROM project_chats WHERE project_id=?1", [id.parse::<i64>().unwrap()], |r| r.get(0)).unwrap();
    assert_eq!(retained, 3);
}

#[test]
fn agy_launches_with_each_extra_folder_and_can_be_the_default() {
    let e = Env::new();
    e.executable("agy", r#"
        [ "$1" = --help ] || exit 1
        echo 'Usage of agy:
  --conversation  Resume by ID
  --add-dir       Add a directory (repeatable)'
    "#);
    let primary = e.home.canonicalize().unwrap();
    let extra = primary.join("other folder");
    let third = primary.join("third");
    std::fs::create_dir_all(&extra).unwrap();
    std::fs::create_dir_all(&third).unwrap();
    let saved = e.request(json!({"op":"settings-update","default_harness":"agy"}));
    assert_eq!(saved["settings"]["default_harness"], "agy");
    let project = e.request(json!({"op":"project-save","name":"Example","icon":"folder",
                                   "folders":[primary, extra, third]}));
    let plan = e.request(json!({"op":"launch-plan","harness":"agy","project_id":project["project"]["id"]}));
    assert_eq!(plan["cwd"], json!(primary));
    assert_eq!(plan["argv"], json!([e.bin.join("agy"), "--add-dir", extra, "--add-dir", third]));
    assert_eq!(plan["warnings"], json!([]));
    let remote = e.request(json!({"op":"remote-launch","harness":"agy","host":"build","path":"/srv/app"}));
    assert!(remote["command"].as_str().unwrap().contains("cd /srv/app && agy"));
}
