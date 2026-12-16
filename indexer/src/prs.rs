use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

pub(crate) fn resolve(dirs: &[PathBuf], name: &str) -> Option<PathBuf> {
    dirs.iter().filter(|dir| dir.is_absolute()).map(|dir| dir.join(name)).find(|path| {
        let Ok(meta) = path.metadata() else { return false };
        if !meta.is_file() { return false; }
        #[cfg(unix)] { use std::os::unix::fs::PermissionsExt; meta.permissions().mode() & 0o111 != 0 }
        #[cfg(not(unix))] { true }
    })
}

pub(crate) fn path_dirs() -> Vec<PathBuf> {
    std::env::var_os("PATH").map(|v| std::env::split_paths(&v).filter(|p| p.is_absolute()).collect()).unwrap_or_default()
}

fn executable(home: &Path) -> Option<PathBuf> {
    let mut dirs = path_dirs();
    #[cfg(not(windows))] {
        dirs.extend([home.join(".local/bin"), home.join(".nix-profile/bin")]);
        if let Some(user) = std::env::var_os("USER") { dirs.push(Path::new("/etc/profiles/per-user").join(user).join("bin")); }
        dirs.extend(["/run/current-system/sw/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].map(PathBuf::from));
    }
    #[cfg(windows)] let _ = home;
    resolve(&dirs, if cfg!(windows) { "gh.exe" } else { "gh" })
}

fn github_repo(url: &str) -> Option<String> {
    let path = url.trim().strip_prefix("https://github.com/")
        .or_else(|| url.trim().strip_prefix("git@github.com:"))
        .or_else(|| url.trim().strip_prefix("ssh://git@github.com/"))?;
    let path = path.trim_end_matches('/').strip_suffix(".git").unwrap_or(path.trim_end_matches('/'));
    let parts: Vec<_> = path.split('/').collect();
    (parts.len() == 2 && parts.iter().all(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c))))
        .then(|| path.to_owned())
}

fn git(root: &str, args: &[&str]) -> Option<String> {
    let out = Command::new("git").arg("-C").arg(root).args(args).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

#[derive(Clone, Deserialize, Serialize)]
struct Cache { fetched_ms: i64, prs: Vec<Value> }

fn checks(value: &Value) -> Option<&'static str> {
    let entries = value.as_array()?;
    if entries.is_empty() { return None; }
    let has = |key: &str, states: &[&str]| entries.iter().any(|e| e[key].as_str().is_some_and(|s| states.contains(&s)));
    if has("conclusion", &["FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE"]) || has("state", &["FAILURE", "ERROR"]) {
        Some("failing")
    } else if has("status", &["QUEUED", "IN_PROGRESS", "PENDING", "WAITING", "REQUESTED"]) || has("state", &["PENDING", "EXPECTED"]) {
        Some("pending")
    } else { Some("passing") }
}

fn fetch(gh: &Path, repo: &str) -> Result<Vec<Value>> {
    let mut child = Command::new(gh).args(["pr", "list", "-R", repo, "--state", "all", "--limit", "60", "--json", "number,title,state,isDraft,headRefName,url,updatedAt,reviewDecision,statusCheckRollup,author"])
        .env("GH_PROMPT_DISABLED", "1").stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().context("starting gh")?;
    let mut stdout = child.stdout.take().context("gh stdout")?;
    let mut stderr = child.stderr.take().context("gh stderr")?;
    let output = std::thread::spawn(move || { let mut b = Vec::new(); stdout.read_to_end(&mut b).map(|_| b) });
    let errors = std::thread::spawn(move || { let mut b = Vec::new(); stderr.read_to_end(&mut b).map(|_| b) });
    let start = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait()? { break Some(status); }
        if start.elapsed() >= Duration::from_secs(15) { let _ = child.kill(); let _ = child.wait(); break None; }
        std::thread::sleep(Duration::from_millis(20));
    };
    let status = status.context("gh timed out after 15 seconds")?;
    let out = output.join().map_err(|_| anyhow::anyhow!("reading gh output"))??;
    let err = errors.join().map_err(|_| anyhow::anyhow!("reading gh error"))??;
    anyhow::ensure!(status.success(), "gh: {}", String::from_utf8_lossy(&err).trim());
    let raw: Vec<Value> = serde_json::from_slice(&out).context("invalid gh PR JSON")?;
    Ok(raw.into_iter().map(|p| json!({
        "number":p["number"], "title":p["title"], "state":p["state"], "draft":p["isDraft"], "url":p["url"],
        "branch":p["headRefName"], "updated_ms":p["updatedAt"].as_str().and_then(crate::text::iso_ms).unwrap_or(0),
        "review":p["reviewDecision"].as_str().filter(|s| !s.is_empty()), "checks":checks(&p["statusCheckRollup"]), "author":p["author"]["login"]
    })).collect())
}

pub fn list(db: &Path, home: &Path, roots: &[String], refresh: bool) -> Result<Value> {
    let gh = executable(home);
    let dir = db.parent().unwrap_or(Path::new("."));
    std::fs::create_dir_all(dir)?;
    let lock = std::fs::OpenOptions::new().write(true).create(true).truncate(false).open(dir.join("prs-cache.lock"))?;
    fs2::FileExt::lock_exclusive(&lock)?;
    let cache_path = dir.join("prs-cache.json");
    let mut cache: BTreeMap<String, Cache> = std::fs::read(&cache_path).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
    let mut repos = Vec::with_capacity(roots.len());
    for root in roots {
        let top = git(root, &["rev-parse", "--show-toplevel"]);
        let branch = top.as_ref().and_then(|_| git(root, &["symbolic-ref", "--short", "-q", "HEAD"]));
        let repo = top.as_ref().and_then(|_| git(root, &["remote", "get-url", "origin"])).as_deref().and_then(github_repo);
        repos.push(json!({"root":root,"repo":repo,"branch":branch,"error":null,"current":null,"open":[],"by_branch":{}}));
    }
    let now = crate::library::now_ms();
    let mut fetches = HashMap::new();
    if let Some(gh) = gh.as_ref() {
        for repo in repos.iter().filter_map(|r| r["repo"].as_str()) {
            if fetches.contains_key(repo) || (!refresh && cache.get(repo).is_some_and(|c| now - c.fetched_ms < 120_000)) { continue; }
            let name = repo.to_owned(); let gh = gh.clone();
            fetches.insert(repo.to_owned(), std::thread::spawn(move || fetch(&gh, &name)));
        }
    }
    let mut failures = HashMap::new();
    let mut state = if gh.is_some() { "ok" } else { "missing" };
    let mut message = if gh.is_none() { Some("GitHub CLI (gh) is not installed".to_owned()) } else { None };
    let mut dirty = false;
    for (repo, task) in fetches {
        match task.join().unwrap_or_else(|_| Err(anyhow::anyhow!("gh worker failed"))) {
            Ok(prs) => { cache.insert(repo, Cache { fetched_ms: crate::library::now_ms(), prs }); dirty = true; }
            Err(e) => {
                let error = format!("{e:#}"); let lower = error.to_lowercase();
                if lower.contains("gh auth login") || lower.contains("not logged in") { state = "unauthenticated"; }
                else if state != "unauthenticated" { state = "error"; }
                message = Some(error.clone()); failures.insert(repo, error);
            }
        }
    }
    if dirty { crate::remote::atomic_json(&cache_path, &cache)?; }
    for row in &mut repos {
        let Some(repo) = row["repo"].as_str().map(str::to_owned) else { continue };
        row["error"] = json!(failures.get(&repo));
        let Some(cached) = cache.get(&repo) else { continue };
        let mut sorted: Vec<_> = cached.prs.iter().collect();
        sorted.sort_by_key(|p| std::cmp::Reverse(p["updated_ms"].as_i64().unwrap_or(0)));
        row["open"] = json!(sorted.iter().filter(|p| p["state"] == "OPEN").take(10).collect::<Vec<_>>());
        let mut by = serde_json::Map::new();
        for p in sorted {
            if let Some(branch) = p["branch"].as_str() {
                let replace = by.get(branch).is_none_or(|old: &Value| old["state"] != "OPEN" && p["state"] == "OPEN");
                if replace { by.insert(branch.to_owned(), p.clone()); }
            }
        }
        row["current"] = row["branch"].as_str().and_then(|b| by.get(b)).cloned().unwrap_or(Value::Null);
        row["by_branch"] = Value::Object(by);
    }
    Ok(json!({"gh":state,"message":message,"repos":repos}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn resolver_uses_only_absolute_executable_candidates() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join(if cfg!(windows) { "gh.exe" } else { "gh" });
        std::fs::write(&file, "test").unwrap();
        #[cfg(unix)] { use std::os::unix::fs::PermissionsExt; std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap(); }
        assert_eq!(resolve(&[PathBuf::from("relative"), dir.path().to_owned()], file.file_name().unwrap().to_str().unwrap()), Some(file));
    }
}
