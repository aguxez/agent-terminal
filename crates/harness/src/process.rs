//! The processes of one pane, found through `/proc`.
//!
//! herdr puts `HERDR_SESSION` and `HERDR_PANE_ID` in every pane's environment,
//! and herdr-core puts `HC_TERMINAL_SOCKET` and `HC_TERMINAL_ID` in every
//! terminal's; everything started there inherits them. On core a terminal does
//! not report its harness's session, so an adapter finds its harness's own
//! process here and asks that process which session it is on.
//!
//! Finding a process means reading every `/proc/<pid>/environ` on the box, and
//! the zen view asks per pane four times a second, so [`find`] caches the
//! process it picked per pane and revalidates it against its starttime (a
//! reused pid starts later than the one that was cached).

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{LazyLock, Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// Linux reports `/proc/<pid>/stat` starttime in clock ticks; devbox is 100 Hz.
const TICKS_PER_SECOND: f64 = 100.0;
/// A pane with no such process yet is rescanned at most this often, so a pane
/// that never gets one still costs one scan a second instead of four.
const MISS_RESCAN: Duration = Duration::from_secs(1);

/// One process in the pane, read from `/proc`.
#[derive(Debug, Clone)]
pub struct Process {
    pub pid: u32,
    /// Clock ticks since boot; orders processes by age.
    pub start_ticks: u64,
    pub argv: Vec<String>,
    pub env: HashMap<String, String>,
}

impl Process {
    /// The executable's name as typed: `claude` for `claude` and for `/usr/bin/claude`.
    pub fn program(&self) -> Option<&str> {
        self.argv.first().map(|arg| arg.rsplit('/').next().unwrap_or(arg))
    }

    /// The same process is still there: a reused pid has a later starttime.
    pub fn running(&self) -> bool {
        start_ticks(self.pid) == Some(self.start_ticks)
    }
}

/// A herdr pane's processes carry its session and pane id; a herdr-core
/// terminal's carry the core's socket and the terminal's address.
pub fn runs_in(env: &HashMap<String, String>, scope: &str, pane_id: &str) -> bool {
    let is = |key: &str, value: &str| env.get(key).map(String::as_str) == Some(value);
    (is("HERDR_SESSION", scope) && is("HERDR_PANE_ID", pane_id))
        || (is("HC_TERMINAL_SOCKET", scope) && is("HC_TERMINAL_ID", pane_id))
}

/// Every process of the pane, oldest first.
pub fn in_pane(scope: &str, pane_id: &str) -> Vec<Process> {
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return Vec::new();
    };
    let mut processes: Vec<Process> = entries
        .filter_map(Result::ok)
        .filter_map(|entry| entry.file_name().to_str()?.parse::<u32>().ok())
        .filter_map(|pid| {
            let env = environ(pid)?;
            if !runs_in(&env, scope, pane_id) {
                return None;
            }
            Some(Process { pid, start_ticks: start_ticks(pid)?, argv: argv(pid), env })
        })
        .collect();
    processes.sort_by_key(|process| process.start_ticks);
    processes
}

/// Whether `pid` shows up among the pane's processes within `within`. One just
/// spawned shows no environment until its exec is over, though `spawn` has
/// returned, so a test waits for its stand-in here.
pub fn appears_in_pane(scope: &str, pane_id: &str, pid: u32, within: Duration) -> bool {
    let began = Instant::now();
    loop {
        if in_pane(scope, pane_id).iter().any(|process| process.pid == pid) {
            return true;
        }
        if began.elapsed() >= within {
            return false;
        }
        std::thread::yield_now();
    }
}

type Key = (String, String, &'static str);

struct Cached {
    process: Option<Process>,
    seen: Instant,
}

static PANES: LazyLock<Mutex<HashMap<Key, Cached>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

fn panes() -> MutexGuard<'static, HashMap<Key, Cached>> {
    PANES.lock().unwrap_or_else(|error| error.into_inner())
}

/// The pane's process that `pick` chooses from the pane's processes (oldest
/// first), cached per pane and `kind` until it exits. `kind` names the harness,
/// so two adapters asking about one pane do not share an answer.
pub fn find(scope: &str, pane_id: &str, kind: &'static str, pick: impl FnOnce(&[Process]) -> Option<usize>) -> Option<Process> {
    let key = (scope.to_owned(), pane_id.to_owned(), kind);
    let cached = panes().get(&key).map(|cached| (cached.process.clone(), cached.seen));
    match cached {
        Some((Some(process), _)) if process.running() => return Some(process),
        Some((None, seen)) if seen.elapsed() < MISS_RESCAN => return None,
        _ => {}
    }
    let processes = in_pane(scope, pane_id);
    let process = pick(&processes).and_then(|at| processes.into_iter().nth(at));
    panes().insert(key, Cached { process: process.clone(), seen: Instant::now() });
    process
}

/// The files a process holds open, by what `/proc/<pid>/fd` links to.
pub fn open_files(pid: u32) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(format!("/proc/{pid}/fd")) else {
        return Vec::new();
    };
    entries.filter_map(Result::ok).filter_map(|entry| std::fs::read_link(entry.path()).ok()).collect()
}

pub fn cwd(pid: u32) -> Option<String> {
    std::fs::read_link(format!("/proc/{pid}/cwd")).ok().map(|path| path.to_string_lossy().into_owned())
}

fn environ(pid: u32) -> Option<HashMap<String, String>> {
    let bytes = std::fs::read(format!("/proc/{pid}/environ")).ok()?;
    Some(
        bytes
            .split(|byte| *byte == 0)
            .filter_map(|pair| {
                let pair = std::str::from_utf8(pair).ok()?;
                let (key, value) = pair.split_once('=')?;
                Some((key.to_owned(), value.to_owned()))
            })
            .collect(),
    )
}

fn argv(pid: u32) -> Vec<String> {
    std::fs::read(format!("/proc/{pid}/cmdline"))
        .map(|bytes| {
            bytes
                .split(|byte| *byte == 0)
                .filter(|arg| !arg.is_empty())
                .map(|arg| String::from_utf8_lossy(arg).into_owned())
                .collect()
        })
        .unwrap_or_default()
}

pub fn start_ticks(pid: u32) -> Option<u64> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // Field 2 (comm) is parenthesized and may hold spaces, so count from after it.
    stat.rsplit_once(')')?.1.split_whitespace().nth(19)?.parse().ok()
}

/// Unix seconds a process with these start ticks began.
pub fn started_at(ticks: u64) -> Option<f64> {
    let boot: f64 = std::fs::read_to_string("/proc/stat")
        .ok()?
        .lines()
        .find_map(|line| line.strip_prefix("btime "))?
        .trim()
        .parse()
        .ok()?;
    Some(boot + ticks as f64 / TICKS_PER_SECOND)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn env(pairs: &[(&str, &str)]) -> HashMap<String, String> {
        pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
    }

    #[test]
    fn a_pane_is_found_by_herdr_or_by_herdr_core_variables() {
        let herdr = env(&[("HERDR_SESSION", "pi"), ("HERDR_PANE_ID", "w1:p1")]);
        let core = env(&[("HC_TERMINAL_SOCKET", "/run/user/1/herdr-core/default.sock"), ("HC_TERMINAL_ID", "t3")]);
        assert!(runs_in(&herdr, "pi", "w1:p1"));
        assert!(!runs_in(&herdr, "pi", "w1:p2"));
        assert!(runs_in(&core, "/run/user/1/herdr-core/default.sock", "t3"));
        assert!(!runs_in(&core, "/run/user/1/herdr-core/other.sock", "t3"), "terminal ids repeat across cores");
    }

    #[test]
    fn a_program_is_named_without_its_directory() {
        let process = |argv: &[&str]| Process { pid: 1, start_ticks: 1, argv: argv.iter().map(|arg| (*arg).to_owned()).collect(), env: HashMap::new() };
        assert_eq!(process(&["claude"]).program(), Some("claude"));
        assert_eq!(process(&["/home/u/.local/bin/claude", "--resume", "x"]).program(), Some("claude"));
        assert_eq!(process(&[]).program(), None);
    }

    /// A stand-in for a harness in a core terminal, so the cache is exercised
    /// against real `/proc` entries.
    struct StandIn {
        child: std::process::Child,
    }

    impl StandIn {
        fn start(terminal: &str) -> Self {
            let child = std::process::Command::new("sleep")
                .arg("30")
                .env("HC_TERMINAL_SOCKET", "at-harness-test.sock")
                .env("HC_TERMINAL_ID", terminal)
                .spawn()
                .expect("stand-in");
            assert!(appears_in_pane("at-harness-test.sock", terminal, child.id(), Duration::from_secs(10)), "the stand-in is up");
            StandIn { child }
        }

        fn stop(&mut self) {
            self.child.kill().expect("kill");
            self.child.wait().expect("reap");
        }
    }

    impl Drop for StandIn {
        fn drop(&mut self) {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }

    fn sleeper(processes: &[Process]) -> Option<usize> {
        processes.iter().position(|process| process.program() == Some("sleep"))
    }

    #[test]
    fn a_restarted_process_replaces_the_cached_one() {
        let mut first = StandIn::start("cached");
        let found = find("at-harness-test.sock", "cached", "test", sleeper).expect("the terminal's process");
        assert_eq!(found.pid, first.child.id());
        assert!(found.running());
        assert_eq!(find("at-harness-test.sock", "cached", "test", |_| None).expect("served from the cache").pid, found.pid);
        first.stop();
        assert!(!found.running());
        let second = StandIn::start("cached");
        let replaced = find("at-harness-test.sock", "cached", "test", sleeper).expect("the restarted process");
        assert_eq!(replaced.pid, second.child.id(), "a dead process invalidates the cached one");
    }

    #[test]
    fn open_files_lists_what_a_process_holds() {
        let path = std::env::temp_dir().join(format!("at-harness-open-{}", std::process::id()));
        let file = std::fs::File::create(&path).expect("create");
        let held = open_files(std::process::id());
        drop(file);
        let _ = std::fs::remove_file(&path);
        assert!(held.contains(&path.canonicalize().unwrap_or(path.clone())) || held.iter().any(|held| held.file_name() == path.file_name()));
    }
}
