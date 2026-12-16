use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::Command;

// SQLite stores (OpenCode, Cursor, Codex state/history) are deliberately not copied:
// rsync cannot provide a consistent SQLite/WAL snapshot. Codex has a JSONL fallback.
const DIRS: &[&str] = &[".claude/projects", ".codex/sessions", ".omp/agent/sessions", ".pi/agent/sessions"];

#[derive(Clone, Deserialize, Serialize)]
pub struct Host {
    pub host: String,
    pub remote_home: Option<String>,
    pub synced_ms: Option<i64>,
    pub error: Option<String>,
}

pub(crate) fn atomic_json(path: &Path, value: &impl Serialize) -> Result<()> {
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    let result = (|| -> Result<()> {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        serde_json::to_writer(&mut file, value)?;
        file.sync_all()?;
        std::fs::rename(&tmp, path)?;
        Ok(())
    })();
    if result.is_err() { let _ = std::fs::remove_file(&tmp); }
    result
}

fn basic(host: &str) -> Result<()> {
    anyhow::ensure!(
        !host.is_empty() && !host.starts_with('-')
            && !host.chars().any(|c| c.is_whitespace() || c.is_control() || c == '/'),
        "invalid SSH host: use a nonempty destination without whitespace, '/' or a leading '-'"
    );
    anyhow::ensure!(host != "." && host != "..", "invalid SSH host");
    Ok(())
}

/// Split an SSH destination into the ssh target and an optional port.
/// Accepts `host`, `user@host`, `host:port`, `user@host:port` and `[ipv6]:port`.
pub(crate) fn destination(host: &str) -> Result<(String, Option<u16>)> {
    basic(host)?;
    let (user, rest) = match host.split_once('@') {
        Some((u, r)) => (Some(u), r),
        None => (None, host),
    };
    anyhow::ensure!(
        !rest.contains('@') && !rest.is_empty() && user.is_none_or(|u| !u.is_empty()),
        "invalid SSH destination: {host}"
    );
    let (target_host, port) = if rest.starts_with('[') {
        let close = rest.find(']').with_context(|| format!("invalid bracketed IPv6 SSH destination: {host}"))?;
        anyhow::ensure!(close > 1, "invalid bracketed IPv6 SSH destination: {host}");
        let after = &rest[close + 1..];
        if after.is_empty() {
            (&rest[1..close], None)
        } else if let Some(p) = after.strip_prefix(':') {
            (&rest[1..close], Some(port_number(p, host)?))
        } else {
            anyhow::bail!("invalid SSH destination: {host}");
        }
    } else if rest.matches(':').count() == 1 {
        let (h, p) = rest.rsplit_once(':').expect("one colon");
        (h, Some(port_number(p, host)?))
    } else {
        (rest, None)
    };
    anyhow::ensure!(!target_host.is_empty() && target_host != "." && target_host != "..", "invalid SSH host");
    let target = match user {
        Some(u) => format!("{u}@{target_host}"),
        None => target_host.to_owned(),
    };
    Ok((target, port))
}

fn port_number(p: &str, host: &str) -> Result<u16> {
    let n: u16 = p.parse().with_context(|| format!("invalid SSH port in {host}"))?;
    anyhow::ensure!(n > 0, "invalid SSH port in {host}");
    Ok(n)
}

fn validate(host: &str) -> Result<()> {
    destination(host).map(|_| ())
}

pub(crate) fn validate_host(host: &str) -> Result<()> { validate(host) }

/// Interactive or batch ssh argv for a destination, including an explicit port.
fn ssh_argv(host: &str, tty: bool, batch: bool) -> Result<Vec<String>> {
    let (target, port) = destination(host)?;
    let mut argv = vec!["ssh".to_owned()];
    if tty {
        argv.push("-t".to_owned());
    }
    if batch {
        argv.extend(["-o".to_owned(), "BatchMode=yes".to_owned(), "-o".to_owned(), "ConnectTimeout=8".to_owned()]);
    }
    if let Some(port) = port {
        argv.extend(["-p".to_owned(), port.to_string()]);
    }
    argv.push(target);
    Ok(argv)
}

/// A local command that runs `script` on the remote host over ssh.
pub fn ssh_command(host: &str, script: &str, tty: bool) -> Result<String> {
    let mut argv = ssh_argv(host, tty, false)?;
    argv.push(script.to_owned());
    Ok(crate::text::shell_join(&argv))
}

fn root(db: &Path) -> PathBuf { db.parent().unwrap_or(Path::new(".")).join("remote") }

pub fn mirror(db: &Path, host: &str) -> Result<PathBuf> {
    validate(host)?;
    let slug: String = host.chars().map(|c| if c.is_ascii_alphanumeric() || "._-".contains(c) { c } else { '_' }).collect();
    let dir = root(db).join(slug);
    if dir.join("host.json").exists() {
        let saved: Host = serde_json::from_slice(&std::fs::read(dir.join("host.json"))?)?;
        anyhow::ensure!(saved.host == host, "SSH host mirror name conflicts with {}", saved.host);
    }
    Ok(dir)
}

fn lock(dir: &Path) -> Result<std::fs::File> {
    std::fs::create_dir_all(dir)?;
    let lock = std::fs::OpenOptions::new().write(true).create(true).truncate(false).open(dir.join("sync.lock"))?;
    fs2::FileExt::try_lock_exclusive(&lock).context("remote host sync is already running")?;
    Ok(lock)
}

pub fn hosts(db: &Path) -> Result<Vec<Host>> {
    let mut hosts = Vec::new();
    let dir = root(db);
    if !dir.exists() { return Ok(hosts); }
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        if !entry.file_type()?.is_dir() { continue; }
        let path = entry.path().join("host.json");
        if path.is_file() { hosts.push(serde_json::from_slice(&std::fs::read(path)?)?); }
    }
    hosts.sort_by(|a, b| a.host.cmp(&b.host));
    Ok(hosts)
}

pub fn status(db: &Path) -> Result<Value> {
    let conn = crate::db::open(db)?;
    let mut rows = Vec::new();
    for h in hosts(db)? {
        let sessions: i64 = conn.query_row("SELECT count(*) FROM sessions WHERE host=?", [&h.host], |r| r.get(0))?;
        let mut row = serde_json::to_value(h)?;
        row["sessions"] = json!(sessions); rows.push(row);
    }
    Ok(json!({"hosts":rows}))
}

pub(crate) fn quote(s: &str) -> String { format!("'{}'", s.replace('\'', "'\\''")) }

pub fn sync(db: &Path, host: &str) -> Result<Value> {
    let dir = mirror(db, host)?;
    let _lock = lock(&dir)?;
    // Recheck identity after locking, including a colliding destination created concurrently.
    mirror(db, host)?;
    let mut meta = if dir.join("host.json").is_file() {
        serde_json::from_slice(&std::fs::read(dir.join("host.json"))?)?
    } else { Host { host: host.to_owned(), remote_home: None, synced_ms: None, error: None } };
    let result = (|| -> Result<Value> {
        let dirs = crate::prs::path_dirs();
        let ssh = crate::prs::resolve(&dirs, if cfg!(windows) { "ssh.exe" } else { "ssh" }).context("ssh is not installed on PATH")?;
        let rsync = crate::prs::resolve(&dirs, if cfg!(windows) { "rsync.exe" } else { "rsync" }).context("rsync is not installed locally on PATH")?;
        let mut script = "printf '%s\\n' \"$HOME\"; if command -v rsync >/dev/null 2>&1; then printf 'RSYNC\\n'; else printf 'NO_RSYNC\\n'; fi;".to_owned();
        for path in DIRS { script.push_str(&format!(" if [ -d \"$HOME/{path}\" ]; then printf '%s\\n' {}; fi;", quote(path))); }
        let (target, port) = destination(host)?;
        let mut argv = ssh_argv(host, false, true)?;
        argv.push(script);
        let out = Command::new(ssh).args(&argv[1..]).output().with_context(|| format!("connecting to {host}"))?;
        anyhow::ensure!(out.status.success(), "ssh {host}: {}", String::from_utf8_lossy(&out.stderr).trim());
        let text = String::from_utf8(out.stdout).context("SSH returned invalid UTF-8")?;
        let mut lines = text.lines();
        let remote_home = lines.next().context("SSH did not report remote HOME")?;
        anyhow::ensure!(remote_home.starts_with('/') && !remote_home.chars().any(|c| c.is_control()), "SSH reported an invalid remote HOME");
        anyhow::ensure!(lines.next() == Some("RSYNC"), "rsync is not installed on {host}");
        meta.remote_home = Some(remote_home.to_owned());
        let existing: Vec<_> = lines.collect();
        anyhow::ensure!(existing.iter().all(|d| DIRS.contains(d)), "SSH reported an unexpected history directory");
        let home = dir.join("home"); std::fs::create_dir_all(&home)?;
        for path in DIRS {
            let dest = home.join(path);
            if !existing.contains(path) {
                if dest.exists() { std::fs::remove_dir_all(&dest)?; }
                continue;
            }
            std::fs::create_dir_all(&dest)?;
            let source_path = format!("{}/{path}/", remote_home.trim_end_matches('/'));
            let source = format!("{target}:{}", crate::text::shell_join(&[source_path]));
            let rsh = match port {
                Some(p) => format!("ssh -o BatchMode=yes -o ConnectTimeout=8 -p {p}"),
                None => "ssh -o BatchMode=yes -o ConnectTimeout=8".to_owned(),
            };
            let out = Command::new(&rsync).args(["-a", "--delete", "--prune-empty-dirs", "-e", &rsh, "--"])
                .arg(source).arg(format!("{}/", dest.display())).output().with_context(|| format!("syncing {path} from {host}"))?;
            anyhow::ensure!(out.status.success(), "rsync {host} {path}: {}", String::from_utf8_lossy(&out.stderr).trim());
        }
        fn count(dir: &Path) -> Result<usize> {
            let mut n = 0;
            for entry in std::fs::read_dir(dir)? { let entry = entry?; let ty = entry.file_type()?; if ty.is_dir() { n += count(&entry.path())?; } else if ty.is_file() { n += 1; } }
            Ok(n)
        }
        meta.synced_ms = Some(crate::library::now_ms()); meta.error = None;
        eprintln!("Remote sync skips SQLite-backed OpenCode/Cursor stores and Codex state databases; Codex JSONL sessions are mirrored.");
        Ok(json!({"host":host,"ok":true,"synced_ms":meta.synced_ms,"remote_home":remote_home,"files":count(&home)?}))
    })();
    if let Err(e) = &result { meta.error = Some(format!("{e:#}")); }
    atomic_json(&dir.join("host.json"), &meta)?;
    result
}

/// Distinct remote project folders seen in the host's indexed chats.
pub fn folders(db: &Path, host: &str) -> Result<Value> {
    validate(host)?;
    let conn = crate::db::open(db)?;
    let mut stmt = conn.prepare("SELECT project_root, count(*) FROM sessions WHERE host=? AND project_root<>'' GROUP BY project_root ORDER BY count(*) DESC, project_root")?;
    let folders = stmt
        .query_map([host], |r| Ok(json!({"path": r.get::<_, String>(0)?, "chats": r.get::<_, i64>(1)?})))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let remote_home = hosts(db)?.into_iter().find(|h| h.host == host).and_then(|h| h.remote_home);
    Ok(json!({"host": host, "remote_home": remote_home, "folders": folders}))
}

pub fn forget(db: &Path, host: &str) -> Result<Value> {
    let dir = mirror(db, host)?;
    let _operation = crate::operation_lock(db)?;
    let _sync = lock(&dir)?;
    mirror(db, host)?;
    let mut conn = crate::db::open(db)?;
    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    tx.execute("DELETE FROM sessions_fts WHERE rowid IN (SELECT rowid FROM sessions WHERE host=?)", [host])?;
    tx.execute("DELETE FROM sessions WHERE host=?", [host])?;
    tx.execute("DELETE FROM sources WHERE host=?", [host])?;
    tx.commit()?;
    std::fs::remove_dir_all(dir)?;
    Ok(json!({"ok":true}))
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn destinations_parse_hosts_ports_and_users() {
        assert_eq!(destination("host").unwrap(), ("host".to_owned(), None));
        assert_eq!(destination("user@host").unwrap(), ("user@host".to_owned(), None));
        assert_eq!(destination("host:2222").unwrap(), ("host".to_owned(), Some(2222)));
        assert_eq!(destination("user@host:22").unwrap(), ("user@host".to_owned(), Some(22)));
        assert_eq!(destination("[::1]:2200").unwrap(), ("::1".to_owned(), Some(2200)));
        assert_eq!(destination("::1").unwrap(), ("::1".to_owned(), None));
        for bad in ["", "-oProxy", "a b", "a/b", "host:abc", "host:0", "host:70000", "user@", "@host", "host:"] {
            assert!(destination(bad).is_err(), "{bad}");
        }
        assert_eq!(ssh_command("user@host:2222", "echo hi", true).unwrap(), "ssh -t -p 2222 user@host 'echo hi'");
        assert_eq!(ssh_command("host", "echo hi", false).unwrap(), "ssh host 'echo hi'");
    }
}
