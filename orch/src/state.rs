use std::{
    collections::{HashMap, HashSet},
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::SystemTime,
};

use crate::cache;
use crate::store::{
    DesiredState, LinkSource, PrLink, Store, TaskRecord,
};

/// Default age (seconds) past which a working activity status is considered stale.
/// Tunable via `ORCH_BUSY_STALE_SECS` env var. 30 minutes is comfortably
/// larger than the longest Claude turn we'd expect in practice.
pub const DEFAULT_BUSY_STALE_SECS: u64 = 1800;

pub fn busy_stale_secs() -> u64 {
    std::env::var("ORCH_BUSY_STALE_SECS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(DEFAULT_BUSY_STALE_SECS)
}

pub fn atomic_write(path: &Path, content: &str) -> bool {
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, content).is_ok()
        && fs::rename(&tmp, path).is_ok()
}

#[derive(Debug, Clone)]
pub struct TmuxSession {
    pub name: String,
    pub attached: bool,
    pub has_active_process: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TmuxPane {
    pub id: String,
    pub command: String,
    pub active: bool,
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub enum CodexStatus {
    #[default]
    None,
    Commented,
    ThumbsUp,
}

#[derive(Debug, Clone, Default)]
pub struct PrData {
    pub number: u32,
    pub title: String,
    pub ci_pass: Option<bool>,
    pub approved: bool,
    pub codex: CodexStatus,
    /// `OPEN | CLOSED | MERGED`. Empty when never fetched.
    pub state: String,
    /// `MERGEABLE | CONFLICTING | UNKNOWN`. None when never fetched.
    pub mergeable: Option<String>,
    pub head_branch: String,
    /// Head commit SHA — used to invalidate the diff cache.
    pub head_sha: String,
    pub additions: u32,
    pub deletions: u32,
    pub changed_files: u32,
    /// GitHub `updatedAt` ISO 8601.
    pub updated_at: String,
    /// PR description / body (markdown).
    pub body: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TaskStatus {
    Ready,
    Working,
    Unknown,
    Idle,
    Attached,
    Paused,
    /// Retained for backward-compatible status-cache reads.
    Error,
}

#[derive(Debug, Clone)]
pub struct Task {
    pub name: String,
    pub record: TaskRecord,
    pub status: TaskStatus,
}

// Loading

pub fn tasks_dir() -> PathBuf {
    dirs::home_dir().unwrap_or_default().join("tasks")
}

pub fn is_task_markdown(path: &Path) -> bool {
    path.extension().is_some_and(|ext| ext == "md")
        && path
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| !name.starts_with('.'))
}

pub fn load_task_names(dir: &Path) -> Vec<String> {
    let Ok(entries) = fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut names: Vec<_> = entries
        .flatten()
        .filter(|e| is_task_markdown(&e.path()))
        .filter_map(|e| {
            e.path()
                .file_stem()
                .and_then(|s| s.to_str().map(String::from))
        })
        .collect();
    names.sort();
    names
}

pub fn load_tmux_sessions() -> HashMap<String, TmuxSession> {
    let output = Command::new("tmux")
        .args([
            "list-sessions",
            "-F",
            "#{session_name} #{session_attached}",
        ])
        .stderr(Stdio::null())
        .output()
        .ok();
    let Some(output) = output.filter(|o| o.status.success()) else {
        return HashMap::new();
    };

    let active_sessions = load_pane_info();

    String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| {
            let mut parts = line.splitn(3, ' ');
            let name = parts.next()?.to_string();
            let attached = parts.next()? != "0";
            let has_active_process =
                active_sessions.contains(&name);
            Some((
                name.clone(),
                TmuxSession {
                    name,
                    attached,
                    has_active_process,
                },
            ))
        })
        .collect()
}

fn is_worker_process(cmd: &str) -> bool {
    cmd == "claude" || cmd == "node" || cmd.starts_with("codex")
}

fn is_shell_process(cmd: &str) -> bool {
    matches!(
        cmd.trim_start_matches('-'),
        "bash" | "fish" | "nu" | "sh" | "zsh"
    )
}

pub fn load_tmux_panes(expected_session: &str) -> Vec<TmuxPane> {
    let output = Command::new("tmux")
        .args([
            "list-panes",
            "-a",
            "-F",
            "#{pane_id}\t#{session_name}\t#{pane_current_command}\t#{pane_active}",
        ])
        .stderr(Stdio::null())
        .output()
        .ok();
    let Some(output) = output.filter(|o| o.status.success()) else {
        return Vec::new();
    };
    parse_tmux_panes(
        &String::from_utf8_lossy(&output.stdout),
        expected_session,
    )
}

fn parse_tmux_panes(output: &str, expected_session: &str) -> Vec<TmuxPane> {
    output
        .lines()
        .filter_map(|line| {
            let mut parts = line.splitn(4, '\t');
            let id = parts.next()?.to_string();
            let session = parts.next()?;
            let command = parts.next()?.to_string();
            let active = parts.next()? == "1";
            session_matches(session, expected_session).then_some(TmuxPane {
                id,
                command,
                active,
            })
        })
        .collect()
}

pub fn pause_worker_panes(
    session_name: &str,
    worktree: &str,
) -> Result<Option<String>, String> {
    let panes = load_tmux_panes(session_name);
    let worktree = expand_home(worktree);
    let mut paused_pane = None;

    for pane in panes.iter().filter(|p| is_worker_process(&p.command)) {
        let mut command = Command::new("tmux");
        command.args(["respawn-pane", "-k", "-t", &pane.id]);
        if !worktree.is_empty() {
            command.args(["-c", &worktree]);
        }
        let ok = command
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|status| status.success());
        if !ok {
            return Err(format!("failed to stop worker in pane {}", pane.id));
        }
        paused_pane.get_or_insert_with(|| pane.id.clone());
    }

    Ok(paused_pane)
}

pub fn start_worker_in_session(
    session_name: &str,
    preferred_pane: Option<&str>,
    worker_cmd: &str,
) -> Result<String, String> {
    let panes = load_tmux_panes(session_name);
    if panes.iter().any(|p| is_worker_process(&p.command)) {
        return Err("worker already running".into());
    }

    let pane = preferred_pane
        .and_then(|id| {
            panes
                .iter()
                .find(|p| p.id == id && is_shell_process(&p.command))
        })
        .or_else(|| {
            panes
                .iter()
                .find(|p| p.active && is_shell_process(&p.command))
        })
        .or_else(|| panes.iter().find(|p| is_shell_process(&p.command)))
        .ok_or_else(|| "no idle shell pane in tmux session".to_string())?;

    let cleared = Command::new("tmux")
        .args(["send-keys", "-t", &pane.id, "C-u"])
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    let started = Command::new("tmux")
        .args(["send-keys", "-t", &pane.id, worker_cmd, "Enter"])
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    if !cleared || !started {
        return Err(format!("failed to start worker in pane {}", pane.id));
    }

    Ok(pane.id.clone())
}

/// Check if a tmux session name matches an expected name,
/// accounting for numeric prefixes (e.g. "3-task-foo" matches
/// "task-foo").
pub fn session_matches(actual: &str, expected: &str) -> bool {
    actual == expected
        || actual.ends_with(&format!("-{expected}"))
}

/// Strip the leading `N-` numeric prefix from a tmux session name
/// (e.g. "3-task-foo" → "task-foo", "task-foo" → "task-foo").
pub fn strip_numeric_prefix(name: &str) -> &str {
    name.trim_start_matches(|c: char| c.is_ascii_digit() || c == '-')
}

/// Single tmux list-panes call to detect which sessions have an active
/// worker process. Busy state comes from the marker file written by
/// Claude Code's UserPromptSubmit hook (see `orch busy`).
fn load_pane_info() -> HashSet<String> {
    let output = Command::new("tmux")
        .args([
            "list-panes", "-a", "-F",
            "#{session_name} #{pane_current_command}",
        ])
        .stderr(Stdio::null())
        .output()
        .ok();
    let Some(output) = output.filter(|o| o.status.success()) else {
        return HashSet::new();
    };

    let mut active = HashSet::new();
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        let (session, cmd) = match line.split_once(' ') {
            Some(parts) => parts,
            None => continue,
        };
        if is_worker_process(cmd) {
            active.insert(session.to_string());
        }
    }
    active
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AgentActivity {
    Ready,
    Working,
    Unknown,
}

pub fn activity_dir() -> PathBuf {
    let runtime = std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    // Keep the existing directory so live sessions survive the schema change.
    runtime.join("orch").join("busy")
}

/// Expand a leading `~/` against the user's home directory.
pub fn expand_home(p: &str) -> String {
    let home = dirs::home_dir().unwrap_or_default();
    p.replace("~", &home.to_string_lossy())
}

/// True if `marker_cwd` is the same as or nested inside `worktree`.
fn marker_in_worktree(marker_cwd: &str, worktree: &str) -> bool {
    let a = expand_home(marker_cwd);
    let b = expand_home(worktree);
    let b = b.trim_end_matches('/');
    if b.is_empty() {
        return false;
    }
    a == b || a.starts_with(&format!("{b}/"))
}

pub fn worktree_activity(worktree: &str, stale_secs: u64) -> AgentActivity {
    worktree_activity_in(&activity_dir(), worktree, stale_secs)
}

fn worktree_activity_in(
    dir: &Path,
    worktree: &str,
    stale_secs: u64,
) -> AgentActivity {
    worktree_activity_snapshot_in(dir, worktree, stale_secs).0
}

fn worktree_activity_snapshot_in(
    dir: &Path,
    worktree: &str,
    stale_secs: u64,
) -> (AgentActivity, Option<u64>) {
    if worktree.is_empty() {
        return (AgentActivity::Unknown, None);
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return (AgentActivity::Unknown, None);
    };
    let now = SystemTime::now();
    let mut saw_ready = false;
    let mut saw_unknown = false;
    let mut ready_at = None;
    for entry in entries.flatten() {
        let Ok(meta) = entry.metadata() else { continue; };
        let Ok(modified) = meta.modified() else { continue; };
        let Ok(content) = fs::read_to_string(entry.path()) else { continue; };
        let Ok(parsed) =
            serde_json::from_str::<serde_json::Value>(&content) else { continue; };
        let Some(cwd) = parsed["cwd"].as_str() else { continue; };
        if !marker_in_worktree(cwd, worktree) {
            continue;
        }
        let age = now
            .duration_since(modified)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        match parsed["state"].as_str() {
            Some("ready") => {
                saw_ready = true;
                let mtime = modified
                    .duration_since(SystemTime::UNIX_EPOCH)
                    .ok()
                    .map(|d| d.as_secs());
                ready_at = ready_at.max(parsed["updated_at"].as_u64().or(mtime));
            }
            Some("working") | None if age < stale_secs => {
                return (AgentActivity::Working, None);
            }
            Some("working") | None => {}
            _ if age < stale_secs => saw_unknown = true,
            _ => {}
        }
    }

    if saw_ready && !saw_unknown {
        (AgentActivity::Ready, ready_at)
    } else {
        (AgentActivity::Unknown, None)
    }
}

pub fn sweep_stale_activity(stale_secs: u64) {
    sweep_stale_activity_in(&activity_dir(), stale_secs);
}

fn sweep_stale_activity_in(dir: &Path, stale_secs: u64) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let now = SystemTime::now();
    for entry in entries.flatten() {
        let Ok(meta) = entry.metadata() else { continue; };
        let Ok(modified) = meta.modified() else { continue; };
        let age = now
            .duration_since(modified)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        if age >= stale_secs {
            let is_ready = fs::read_to_string(entry.path())
                .ok()
                .and_then(|content| {
                    serde_json::from_str::<serde_json::Value>(&content).ok()
                })
                .and_then(|parsed| {
                    parsed["state"].as_str().map(|state| state == "ready")
                })
                .unwrap_or(false);
            if is_ready {
                continue;
            }
            let _ = fs::remove_file(entry.path());
        }
    }
}

/// Compute the runtime task badge from a v2 record + tmux observation.
/// Output is the cache contract the TUI consumes: persisted intent in
/// `desired_state` × live tmux × latest agent activity.
pub fn derive_status(
    record: &TaskRecord,
    sessions: &HashMap<String, TmuxSession>,
    busy_stale_secs: u64,
) -> TaskStatus {
    let session = find_session(&record.tmux.session_name, sessions);

    let Some(session) = session else {
        return if record.desired_state == DesiredState::Paused {
            TaskStatus::Paused
        } else {
            TaskStatus::Idle
        };
    };

    if !session.has_active_process {
        return TaskStatus::Paused;
    }

    if session.attached {
        return TaskStatus::Attached;
    }

    match worktree_activity(&record.worktree.path, busy_stale_secs) {
        AgentActivity::Ready => TaskStatus::Ready,
        AgentActivity::Working => TaskStatus::Working,
        AgentActivity::Unknown => TaskStatus::Unknown,
    }
}

fn find_session<'a>(
    session_name: &str,
    sessions: &'a HashMap<String, TmuxSession>,
) -> Option<&'a TmuxSession> {
    if session_name.is_empty() {
        return None;
    }
    if let Some(s) = sessions.get(session_name) {
        return Some(s);
    }
    sessions
        .values()
        .find(|s| strip_numeric_prefix(&s.name) == session_name)
}

/// Open task slugs in registry order. The v2 store is the single source
/// of truth; an empty registry yields an empty list.
pub fn ordered_open_slugs() -> Vec<String> {
    let store = Store::default();
    let Some(registry) = store.load_registry() else {
        return Vec::new();
    };
    registry
        .open_order
        .iter()
        .filter_map(|id| store.load_record(*id))
        .filter(|r| r.desired_state != DesiredState::Closed)
        .map(|r| r.slug)
        .collect()
}

pub fn load_tasks(
    sessions: &HashMap<String, TmuxSession>,
    busy_stale_secs: u64,
) -> Vec<Task> {
    let store = Store::default();
    let Some(registry) = store.load_registry() else {
        return Vec::new();
    };
    registry
        .open_order
        .iter()
        .filter_map(|id| store.load_record(*id))
        .filter(|r| r.desired_state != DesiredState::Closed)
        .map(|record| {
            let status = derive_status(&record, sessions, busy_stale_secs);
            Task {
                name: record.slug.clone(),
                record,
                status,
            }
        })
        .collect()
}

/// Ensure every `tasks/<name>.md` has an open v2 record. Populates
/// `record.worktree.path` if `$ORCH_REPO/task-<name>` exists on disk.
/// Reopens a closed record when its task file exists again.
/// Does NOT populate `tmux.session_name` — empty session signals
/// "unspawned" to the orchestrator.
pub fn ensure_state_files() {
    let store = Store::default();
    let Some(mut registry) = store.load_registry() else {
        return;
    };

    let dir = tasks_dir();
    let repo = std::env::var("ORCH_REPO").ok();
    let now = cache::now_epoch();

    let known_slugs: HashSet<String> = registry
        .open_order
        .iter()
        .chain(registry.closed_order.iter())
        .filter_map(|id| store.load_record(*id))
        .map(|r| r.slug)
        .collect();

    let mut registry_changed = false;
    for name in load_task_names(&dir) {
        if known_slugs.contains(&name) {
            // Existing record — reopen if the task file exists again, and
            // backfill a missing/stale worktree from $ORCH_REPO.
            if let Some(mut record) = store.load_record_by_slug(&name) {
                if record.desired_state == DesiredState::Closed {
                    record.desired_state = DesiredState::New;
                    record.closed_at = None;
                    record.archived_task_file = None;
                    registry.closed_order.retain(|id| *id != record.id);
                    if !registry.open_order.contains(&record.id) {
                        registry.open_order.push(record.id);
                    }
                    registry_changed = true;
                }
                record.task_file = dir.join(format!("{name}.md"));
                if worktree_missing(&record.worktree.path) {
                    if let Some(wt) = repo_worktree_for(&repo, &name) {
                        record.worktree.path = wt;
                    }
                }
                record.updated_at = now;
                store.save_record(&record);
            }
        } else {
            // New .md added since last daemon scan — allocate a record.
            let id = registry.allocate_id();
            registry.open_order.push(id);
            registry_changed = true;
            let mut record = TaskRecord {
                id,
                slug: name.clone(),
                task_file: dir.join(format!("{name}.md")),
                created_at: now,
                updated_at: now,
                ..Default::default()
            };
            if let Some(wt) = repo_worktree_for(&repo, &name) {
                record.worktree.path = wt;
            }
            store.save_record(&record);
        }
    }
    if registry_changed {
        store.save_registry(&registry);
    }
}

fn worktree_missing(worktree: &str) -> bool {
    worktree.is_empty() || !Path::new(&expand_home(worktree)).exists()
}

/// Ensure the task has a worktree. Missing worktrees are created from a
/// clean, fast-forwarded `$ORCH_REPO/main`. Existing dirty worktrees are
/// allowed only for already-started tasks, so resume preserves WIP but new
/// tasks don't silently reuse stale local changes.
pub fn prepare_task_worktree(
    name: &str,
    recorded_worktree: &str,
    allow_existing_dirty: bool,
) -> Result<String, String> {
    let repo = std::env::var("ORCH_REPO")
        .map_err(|_| "ORCH_REPO not set".to_string())?;
    let repo = PathBuf::from(repo);
    let worktree = if recorded_worktree.is_empty() {
        repo.join(format!("task-{name}"))
    } else {
        PathBuf::from(expand_home(recorded_worktree))
    };

    if worktree.exists() {
        if git_has_changes(&worktree)? && !allow_existing_dirty {
            return Err(format!(
                "worktree already exists and is dirty: {}\n\
                 inspect it or remove it before spawning a new worker",
                worktree.display()
            ));
        }
        return Ok(worktree.to_string_lossy().to_string());
    }

    refresh_main_worktree(&repo)?;
    create_task_worktree(&repo, name)?;
    if !worktree.exists() {
        return Err(format!(
            "worktree was not created at expected path: {}",
            worktree.display()
        ));
    }
    Ok(worktree.to_string_lossy().to_string())
}

fn refresh_main_worktree(repo: &Path) -> Result<(), String> {
    let main = repo.join("main");
    if !main.exists() {
        return Err(format!("main worktree missing: {}", main.display()));
    }
    if git_has_changes(&main)? {
        return Err(format!(
            "main worktree is dirty: {}\n\
             commit/stash/reset it before spawning a new worker",
            main.display()
        ));
    }
    run_git(&main, &["fetch", "origin", "main"])?;
    run_git(&main, &["merge", "--ff-only", "origin/main"])
}

fn create_task_worktree(repo: &Path, name: &str) -> Result<(), String> {
    let main = repo.join("main");
    let worktree = repo.join(format!("task-{name}"));
    let branch = format!("task-{name}");
    let worktree_str = worktree
        .to_str()
        .ok_or_else(|| "non-utf8 worktree path".to_string())?;
    let output = Command::new("git")
        .current_dir(&main)
        .args([
            "worktree",
            "add",
            "-b",
            &branch,
            worktree_str,
            "main",
        ])
        .output()
        .map_err(|e| format!("git worktree add failed: {e}"))?;
    if output.status.success() {
        return Ok(());
    }
    Err(command_error("git worktree add", &output))
}

fn git_has_changes(path: &Path) -> Result<bool, String> {
    let output = Command::new("git")
        .args(["status", "--porcelain=v1"])
        .current_dir(path)
        .output()
        .map_err(|e| format!("git status failed: {e}"))?;
    if !output.status.success() {
        return Err(command_error("git status", &output));
    }
    Ok(!String::from_utf8_lossy(&output.stdout).trim().is_empty())
}

fn run_git(path: &Path, args: &[&str]) -> Result<(), String> {
    let output = Command::new("git")
        .args(args)
        .current_dir(path)
        .output()
        .map_err(|e| format!("git {} failed: {e}", args.join(" ")))?;
    if output.status.success() {
        return Ok(());
    }
    Err(command_error(&format!("git {}", args.join(" ")), &output))
}

fn command_error(command: &str, output: &std::process::Output) -> String {
    let stderr = String::from_utf8_lossy(&output.stderr);
    let stdout = String::from_utf8_lossy(&output.stdout);
    let msg = if !stderr.trim().is_empty() {
        stderr.trim()
    } else {
        stdout.trim()
    };
    if msg.is_empty() {
        format!("{command} exited with {}", output.status)
    } else {
        format!("{command}: {msg}")
    }
}

#[cfg(test)]
fn ensure_state_files_at(store: &Store, dir: &Path, repo: Option<String>, now: u64) {
    let Some(mut registry) = store.load_registry() else {
        return;
    };

    let known_slugs: HashSet<String> = registry
        .open_order
        .iter()
        .chain(registry.closed_order.iter())
        .filter_map(|id| store.load_record(*id))
        .map(|r| r.slug)
        .collect();

    let mut registry_changed = false;
    for name in load_task_names(dir) {
        if known_slugs.contains(&name) {
            if let Some(mut record) = store.load_record_by_slug(&name) {
                if record.desired_state == DesiredState::Closed {
                    record.desired_state = DesiredState::New;
                    record.closed_at = None;
                    record.archived_task_file = None;
                    registry.closed_order.retain(|id| *id != record.id);
                    if !registry.open_order.contains(&record.id) {
                        registry.open_order.push(record.id);
                    }
                    registry_changed = true;
                }
                record.task_file = dir.join(format!("{name}.md"));
                if worktree_missing(&record.worktree.path) {
                    if let Some(wt) = repo_worktree_for(&repo, &name) {
                        record.worktree.path = wt;
                    }
                }
                record.updated_at = now;
                store.save_record(&record);
            }
        } else {
            let id = registry.allocate_id();
            registry.open_order.push(id);
            registry_changed = true;
            let mut record = TaskRecord {
                id,
                slug: name.clone(),
                task_file: dir.join(format!("{name}.md")),
                created_at: now,
                updated_at: now,
                ..Default::default()
            };
            if let Some(wt) = repo_worktree_for(&repo, &name) {
                record.worktree.path = wt;
            }
            store.save_record(&record);
        }
    }
    if registry_changed {
        store.save_registry(&registry);
    }
}

fn repo_worktree_for(repo: &Option<String>, name: &str) -> Option<String> {
    let repo = repo.as_ref()?;
    let wt = format!("{repo}/task-{name}");
    Path::new(&wt).exists().then_some(wt)
}

/// Reconcile PR state: discover open PRs by branch via `jj op log` and
/// update `record.links.prs`. Manual-sourced PR links are preserved.
pub fn reconcile_prs() {
    let repo_dir = match std::env::var("ORCH_REPO") {
        Ok(r) => format!("{r}/main"),
        Err(_) => return,
    };

    let output = Command::new("gh")
        .args([
            "pr", "list", "--state", "open", "--limit", "1000",
            "--json", "number,headRefName",
        ])
        .current_dir(&repo_dir)
        .stderr(Stdio::null())
        .output()
        .ok();

    let Some(output) = output.filter(|o| o.status.success()) else {
        return;
    };
    let Ok(prs) =
        serde_json::from_slice::<Vec<serde_json::Value>>(&output.stdout)
    else {
        return;
    };

    let mut branch_to_prs: HashMap<String, Vec<u32>> = HashMap::new();
    let mut open_pr_numbers = HashSet::new();
    for pr in &prs {
        let branch = pr["headRefName"].as_str().unwrap_or("");
        let number = pr["number"].as_u64().unwrap_or(0) as u32;
        if !branch.is_empty() && number > 0 {
            open_pr_numbers.insert(number);
            branch_to_prs
                .entry(branch.to_string())
                .or_default()
                .push(number);
        }
    }

    let store = Store::default();
    for record in store.load_open_records() {
        let worktree = expand_home(&record.worktree.path);
        if worktree.is_empty() {
            continue;
        }
        let wt_path = Path::new(&worktree);
        if !wt_path.join(".jj").exists() {
            continue;
        }

        let op_output = Command::new("jj")
            .args([
                "op", "log",
                "--repository", &worktree,
                "--no-graph",
                "-T", "description ++ \"\\n\"",
            ])
            .stderr(Stdio::null())
            .output()
            .ok();

        let pushed_branches: HashSet<String> = op_output
            .filter(|o| o.status.success())
            .map(|o| {
                let mut branches = HashSet::new();
                for line in String::from_utf8_lossy(&o.stdout).lines() {
                    if let Some(rest) = line.strip_prefix("push bookmark ") {
                        if let Some(name) = rest.split(" to git remote").next() {
                            branches.insert(name.trim().to_string());
                        }
                    }
                    if let Some(rest) = line.strip_prefix("push bookmarks ") {
                        if let Some(names) = rest.split(" to git remote").next() {
                            for name in names.split(", ") {
                                branches.insert(name.trim().to_string());
                            }
                        }
                    }
                }
                branches
            })
            .unwrap_or_default();

        if pushed_branches.is_empty() {
            continue;
        }

        let mut discovered: Vec<u32> = Vec::new();
        for branch in &pushed_branches {
            if let Some(nums) = branch_to_prs.get(branch) {
                discovered.extend(nums);
            }
        }
        discovered.sort();
        discovered.dedup();

        let reconciled = reconciled_prs(
            &record.links.prs,
            &discovered,
            &open_pr_numbers,
        );
        let current: Vec<_> = record.links.prs.iter().map(|pr| pr.number).collect();
        let expected: Vec<_> = reconciled.iter().map(|pr| pr.number).collect();
        if current == expected {
            continue;
        }
        store.update_record_by_slug(&record.slug, |record| {
            record.links.prs = reconciled.clone();
            record.updated_at = cache::now_epoch();
        });
    }
}

fn reconciled_prs(
    current: &[PrLink],
    discovered: &[u32],
    open_pr_numbers: &HashSet<u32>,
) -> Vec<PrLink> {
    let mut prs: Vec<_> = discovered
        .iter()
        .map(|&number| PrLink {
            number,
            source: LinkSource::BranchDiscovery,
            ..Default::default()
        })
        .collect();
    for manual in current.iter().filter(|pr| {
        pr.source == LinkSource::Manual
            && open_pr_numbers.contains(&pr.number)
    }) {
        if !prs.iter().any(|pr| pr.number == manual.number) {
            prs.push(manual.clone());
        }
    }
    prs
}

/// Try `git worktree remove --force`. Close is already an explicit cleanup
/// action, so dirty task worktrees should not linger as stale entries. If git
/// says "not a working tree" (already disowned), the directory is a pure orphan
/// with no git state, so `rm -rf` it. Other errors propagate.
pub fn remove_worktree(path: &Path) -> Result<(), String> {
    let repo = std::env::var("ORCH_REPO")
        .map_err(|_| "ORCH_REPO not set".to_string())?;
    let main = format!("{repo}/main");
    let path_str = path.to_str().ok_or_else(|| "non-utf8 path".to_string())?;
    let output = Command::new("git")
        .args(["worktree", "remove", "--force", path_str])
        .current_dir(&main)
        .stderr(Stdio::piped())
        .output()
        .map_err(|e| e.to_string())?;

    if output.status.success() {
        return Ok(());
    }

    let stderr = String::from_utf8_lossy(&output.stderr);
    let msg = stderr.trim().to_string();

    if msg.contains("is not a working tree")
        && !path.join(".git").exists()
        && !path.join(".jj").exists()
    {
        fs::remove_dir_all(path).map_err(|e| e.to_string())?;
        return Ok(());
    }

    Err(msg)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::{self, DesiredState, TaskRecord, TmuxInfo, WorktreeInfo};

    #[test]
    fn load_task_names_ignores_hidden_markdown_files() {
        let dir = std::env::temp_dir().join("orch-test-load-task-names");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("foo.md"), "# Foo\n").unwrap();
        fs::write(dir.join(".new_summary.md"), "# Summary\n").unwrap();

        assert_eq!(load_task_names(&dir), vec!["foo"]);

        let _ = fs::remove_dir_all(&dir);
    }

    fn record_with(session: &str, worktree: &str) -> TaskRecord {
        TaskRecord {
            id: 1,
            slug: "x".into(),
            tmux: TmuxInfo {
                session_name: session.into(),
                ..Default::default()
            },
            worktree: WorktreeInfo {
                path: worktree.into(),
                ..Default::default()
            },
            ..Default::default()
        }
    }

    #[test]
    fn atomic_write_creates_file() {
        let dir = std::env::temp_dir().join("orch-test-atomic");
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("test.json");

        assert!(atomic_write(&path, r#"{"ok": true}"#));
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            r#"{"ok": true}"#,
        );
        assert!(!path.with_extension("tmp").exists());
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn derive_status_no_session_idle() {
        let record = TaskRecord::default();
        let sessions = HashMap::new();
        assert_eq!(
            derive_status(&record, &sessions, DEFAULT_BUSY_STALE_SECS),
            TaskStatus::Idle,
        );
    }

    #[test]
    fn derive_status_paused_when_no_session() {
        let record = TaskRecord {
            desired_state: DesiredState::Paused,
            ..Default::default()
        };
        assert_eq!(
            derive_status(&record, &HashMap::new(), DEFAULT_BUSY_STALE_SECS),
            TaskStatus::Paused,
        );
    }

    #[test]
    fn derive_status_attached() {
        let record = record_with("task-foo", "");
        let mut sessions = HashMap::new();
        sessions.insert(
            "task-foo".into(),
            TmuxSession {
                name: "task-foo".into(),
                attached: true,
                has_active_process: true,
            },
        );
        assert_eq!(
            derive_status(&record, &sessions, DEFAULT_BUSY_STALE_SECS),
            TaskStatus::Attached,
        );
    }

    #[test]
    fn derive_status_no_active_process_is_paused() {
        let record = record_with("task-foo", "");
        let mut sessions = HashMap::new();
        sessions.insert(
            "task-foo".into(),
            TmuxSession {
                name: "task-foo".into(),
                attached: false,
                has_active_process: false,
            },
        );
        assert_eq!(
            derive_status(&record, &sessions, DEFAULT_BUSY_STALE_SECS),
            TaskStatus::Paused,
        );
    }

    #[test]
    fn parse_tmux_panes_filters_session_and_preserves_commands() {
        let panes = parse_tmux_panes(
            "%1\t1-task-foo\tcodex-x86_64\t0\n\
             %2\t1-task-foo\tzsh\t1\n\
             %3\ttask-bar\tclaude\t1\n",
            "task-foo",
        );
        assert_eq!(
            panes,
            vec![
                TmuxPane {
                    id: "%1".into(),
                    command: "codex-x86_64".into(),
                    active: false,
                },
                TmuxPane {
                    id: "%2".into(),
                    command: "zsh".into(),
                    active: true,
                },
            ],
        );
    }

    #[test]
    fn derive_status_unknown_without_activity() {
        let record = record_with("task-foo", "/tmp/orch-test-no-marker");
        let mut sessions = HashMap::new();
        sessions.insert(
            "task-foo".into(),
            TmuxSession {
                name: "task-foo".into(),
                attached: false,
                has_active_process: true,
            },
        );
        assert_eq!(
            derive_status(&record, &sessions, DEFAULT_BUSY_STALE_SECS),
            TaskStatus::Unknown,
        );
    }

    #[test]
    fn find_session_by_suffix() {
        let mut sessions = HashMap::new();
        sessions.insert(
            "1-task-foo".into(),
            TmuxSession {
                name: "1-task-foo".into(),
                attached: false,
                has_active_process: false,
            },
        );
        assert!(sessions.get("task-foo").is_none());
        let found = find_session("task-foo", &sessions);
        assert!(found.is_some());
        assert_eq!(found.unwrap().name, "1-task-foo");
    }

    #[test]
    fn marker_in_worktree_exact_and_nested() {
        assert!(marker_in_worktree("/tmp/wt", "/tmp/wt"));
        assert!(marker_in_worktree("/tmp/wt/sub", "/tmp/wt"));
        assert!(!marker_in_worktree("/tmp/other", "/tmp/wt"));
        assert!(!marker_in_worktree("/tmp/wtx", "/tmp/wt"));
    }

    #[test]
    fn marker_in_worktree_handles_tilde() {
        let home = dirs::home_dir().unwrap();
        let home_str = home.to_string_lossy().to_string();
        let abs_wt = format!("{home_str}/code/wt-foo");
        assert!(marker_in_worktree(&abs_wt, "~/code/wt-foo"));
        assert!(marker_in_worktree("~/code/wt-foo", &abs_wt));
    }

    #[test]
    fn marker_in_worktree_empty_worktree() {
        assert!(!marker_in_worktree("/tmp/anything", ""));
    }

    #[test]
    fn worktree_activity_aggregates_session_statuses() {
        let dir = std::env::temp_dir().join("orch-test-activity-status");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let wt = "/tmp/test-wt";
        let working_status = dir.join("test-sid-1");
        let ready_status = dir.join("test-sid-2");
        fs::write(
            &working_status,
            format!(r#"{{"state": "working", "cwd": "{wt}"}}"#),
        )
        .unwrap();
        std::thread::sleep(std::time::Duration::from_millis(10));
        fs::write(
            &ready_status,
            format!(
                r#"{{"state": "ready", "cwd": "{wt}", "updated_at": 10}}"#,
            ),
        )
        .unwrap();

        assert_eq!(
            worktree_activity_in(&dir, wt, 60),
            AgentActivity::Working,
        );
        assert_eq!(
            worktree_activity_snapshot_in(&dir, wt, 60).1,
            None,
        );
        assert_eq!(
            worktree_activity_in(&dir, "/tmp/other", 60),
            AgentActivity::Unknown,
        );

        fs::write(
            &working_status,
            format!(
                r#"{{"state": "ready", "cwd": "{wt}", "updated_at": 20}}"#,
            ),
        )
        .unwrap();
        assert_eq!(
            worktree_activity_in(&dir, wt, 60),
            AgentActivity::Ready,
        );
        assert_eq!(
            worktree_activity_in(&dir, wt, 0),
            AgentActivity::Ready,
        );
        assert_eq!(
            worktree_activity_snapshot_in(&dir, wt, 60).1,
            Some(20),
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn sweep_stale_activity_preserves_ready() {
        let dir = std::env::temp_dir().join("orch-test-sweep-activity");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let ready_status = dir.join("ready-sid");
        let working_status = dir.join("working-sid");
        fs::write(&ready_status, r#"{"state": "ready", "cwd": "/tmp/wt"}"#)
            .unwrap();
        fs::write(
            &working_status,
            r#"{"state": "working", "cwd": "/tmp/wt"}"#,
        )
        .unwrap();

        sweep_stale_activity_in(&dir, 0);

        assert!(ready_status.exists());
        assert!(!working_status.exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn busy_stale_secs_reads_env() {
        unsafe {
            std::env::set_var("ORCH_BUSY_STALE_SECS", "120");
        }
        assert_eq!(busy_stale_secs(), 120);
        unsafe {
            std::env::remove_var("ORCH_BUSY_STALE_SECS");
        }
        assert_eq!(busy_stale_secs(), DEFAULT_BUSY_STALE_SECS);
    }

    #[test]
    fn is_worker_process_checks() {
        assert!(is_worker_process("claude"));
        assert!(is_worker_process("node"));
        assert!(is_worker_process("codex"));
        assert!(is_worker_process("codex-cli"));
        assert!(!is_worker_process("nvim"));
        assert!(!is_worker_process("zsh"));
    }

    #[test]
    fn reconciled_prs_preserves_open_manual_links() {
        let current = vec![
            PrLink {
                number: 100,
                source: LinkSource::Manual,
                ..Default::default()
            },
            PrLink {
                number: 101,
                source: LinkSource::Manual,
                ..Default::default()
            },
            PrLink {
                number: 200,
                source: LinkSource::BranchDiscovery,
                ..Default::default()
            },
        ];
        let open_pr_numbers = HashSet::from([100, 300, 400]);
        let prs = reconciled_prs(&current, &[300, 400], &open_pr_numbers);

        let nums: Vec<_> = prs.iter().map(|pr| pr.number).collect();
        assert_eq!(nums, vec![300, 400, 100]);
    }

    #[test]
    fn reconciled_prs_keeps_manual_only_links_stable() {
        let current = vec![PrLink {
            number: 100,
            source: LinkSource::Manual,
            ..Default::default()
        }];

        assert_eq!(
            reconciled_prs(&current, &[], &HashSet::from([100])),
            current,
        );
    }

    #[test]
    fn ensure_state_reopens_closed_task_and_links_worktree() {
        let root = std::env::temp_dir()
            .join("orch-test-reopen-task")
            .join(".orch");
        let tasks = std::env::temp_dir().join("orch-test-reopen-task-tasks");
        let repo = std::env::temp_dir().join("orch-test-reopen-task-repo");
        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&tasks);
        let _ = fs::remove_dir_all(&repo);
        fs::create_dir_all(&tasks).unwrap();
        fs::create_dir_all(repo.join("task-foo")).unwrap();
        fs::write(tasks.join("foo.md"), "# Foo\n").unwrap();

        let store = Store::at(root.clone());
        let mut registry = store::Registry::new();
        let id = registry.allocate_id();
        registry.closed_order = vec![id];
        store.save_registry(&registry);
        store.save_record(&TaskRecord {
            id,
            slug: "foo".into(),
            desired_state: DesiredState::Closed,
            closed_at: Some(10),
            archived_task_file: Some(PathBuf::from("/tmp/old.md")),
            worktree: store::WorktreeInfo {
                path: "/tmp/missing-orch-worktree".into(),
                ..Default::default()
            },
            ..Default::default()
        });

        ensure_state_files_at(
            &store,
            &tasks,
            Some(repo.to_string_lossy().to_string()),
            20,
        );

        let registry = store.load_registry().unwrap();
        assert_eq!(registry.open_order, vec![id]);
        assert!(registry.closed_order.is_empty());

        let record = store.load_record_by_slug("foo").unwrap();
        assert_eq!(record.desired_state, DesiredState::New);
        assert_eq!(record.closed_at, None);
        assert_eq!(record.archived_task_file, None);
        assert_eq!(
            record.worktree.path,
            repo.join("task-foo").to_string_lossy().to_string()
        );

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&tasks);
        let _ = fs::remove_dir_all(&repo);
    }
}
