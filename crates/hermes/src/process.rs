//! The pane's own Hermes process, found through `/proc`.
//!
//! herdr puts `HERDR_SESSION` and `HERDR_PANE_ID` in every pane's environment,
//! and everything started there inherits them. Hermes runs per profile
//! (`hermes -p nails`), each with its own `state.db`, so the profile has to
//! come from the process: the TUI's node child carries the `HERMES_HOME` Hermes
//! resolved and `HERMES_TUI_ACTIVE_SESSION_FILE`, where the TUI writes the
//! session it is on whenever that changes. The classic CLI has neither, so its
//! profile is resolved from its argv the way Hermes does.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

/// Linux reports `/proc/<pid>/stat` starttime in clock ticks; devbox is 100 Hz.
const TICKS_PER_SECOND: f64 = 100.0;
const ACTIVE_SESSION_FILE: &str = "HERMES_TUI_ACTIVE_SESSION_FILE";

/// What the pane's Hermes says about itself.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Agent {
    /// The profile's home; its `state.db` holds the pane's sessions.
    pub home: PathBuf,
    /// Unix seconds the process started.
    pub started: Option<f64>,
    pub cwd: Option<String>,
    /// The session the TUI is on now, when it still has its active-session file.
    pub session: Option<String>,
}

/// One process in the pane, read from `/proc`.
#[derive(Debug, Clone)]
pub(crate) struct Process {
    pub pid: u32,
    /// Clock ticks since boot; orders processes by age.
    pub start_ticks: u64,
    pub argv: Vec<String>,
    pub env: HashMap<String, String>,
}

pub(crate) fn find(herdr_session: &str, pane_id: &str) -> Option<Agent> {
    let root = default_root()?;
    let mut processes = in_pane(herdr_session, pane_id);
    processes.sort_by_key(|process| process.start_ticks);
    let sticky = std::fs::read_to_string(root.join("active_profile")).ok();
    let (process, home) = pick(&processes, &root, sticky.as_deref())?;
    let session = process
        .env
        .get(ACTIVE_SESSION_FILE)
        .and_then(|file| std::fs::read_to_string(file).ok())
        .and_then(|text| active_session(&text));
    // The TUI's node child runs from Hermes's checkout; `HERMES_CWD` is the pane's folder.
    let cwd = process.env.get("HERMES_CWD").cloned().or_else(|| {
        std::fs::read_link(format!("/proc/{}/cwd", process.pid))
            .ok()
            .map(|path| path.to_string_lossy().into_owned())
    });
    Some(Agent { home, started: started_at(process.start_ticks), cwd, session })
}

pub(crate) fn default_root() -> Option<PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(PathBuf::from(home).join(".hermes"))
}

/// The process that speaks for the pane's Hermes, oldest first: a TUI (its
/// environment names the profile home), else a classic CLI by its argv.
pub(crate) fn pick<'a>(processes: &'a [Process], root: &Path, sticky: Option<&str>) -> Option<(&'a Process, PathBuf)> {
    let tui = processes.iter().find_map(|process| {
        process.env.get(ACTIVE_SESSION_FILE)?;
        let home = process.env.get("HERMES_HOME")?;
        Some((process, PathBuf::from(home)))
    });
    tui.or_else(|| {
        let process = processes.iter().find(|process| is_hermes(&process.argv))?;
        let home = home_for(&process.argv, process.env.get("HERMES_HOME").map(String::as_str), root, sticky);
        Some((process, home))
    })
}

/// The `hermes` script, or the Python launcher that runs Hermes's checkout.
fn is_hermes(argv: &[String]) -> bool {
    let program = argv.first().map(|arg| arg.rsplit('/').next().unwrap_or(arg));
    program == Some("hermes") || argv.iter().any(|arg| arg.contains("/hermes-agent"))
}

/// Hermes's own order (`_apply_profile_override`): the `-p` flag, then a
/// `HERMES_HOME` that already names a profile, then the sticky profile.
pub(crate) fn home_for(argv: &[String], env_home: Option<&str>, root: &Path, sticky: Option<&str>) -> PathBuf {
    if let Some(name) = profile_flag(argv) {
        return profile_dir(root, &name);
    }
    if let Some(home) = env_home.filter(|home| Path::new(home).parent().and_then(Path::file_name) == Some("profiles".as_ref())) {
        return PathBuf::from(home);
    }
    if let Some(name) = sticky.map(str::trim).filter(|name| !name.is_empty() && *name != "default") {
        return profile_dir(root, name);
    }
    env_home.map_or_else(|| root.to_path_buf(), PathBuf::from)
}

fn profile_dir(root: &Path, name: &str) -> PathBuf {
    if name == "default" {
        root.to_path_buf()
    } else {
        root.join("profiles").join(name)
    }
}

fn profile_flag(argv: &[String]) -> Option<String> {
    let mut args = argv.iter();
    while let Some(arg) = args.next() {
        if arg == "--" {
            break;
        }
        let value = if arg == "-p" || arg == "--profile" {
            args.next().map(String::as_str)
        } else {
            arg.strip_prefix("--profile=")
        };
        if let Some(value) = value {
            let name = value.trim().to_lowercase();
            if !name.is_empty() && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_') {
                return Some(name);
            }
        }
    }
    None
}

/// `{"session_id":"local-…"}` as the TUI writes it.
pub(crate) fn active_session(text: &str) -> Option<String> {
    let value: serde_json::Value = serde_json::from_str(text).ok()?;
    let id = value.get("session_id")?.as_str()?.trim();
    (!id.is_empty()).then(|| id.to_owned())
}

fn in_pane(herdr_session: &str, pane_id: &str) -> Vec<Process> {
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return Vec::new();
    };
    entries
        .filter_map(Result::ok)
        .filter_map(|entry| entry.file_name().to_str()?.parse::<u32>().ok())
        .filter_map(|pid| {
            let env = environ(pid)?;
            let here = env.get("HERDR_SESSION").map(String::as_str) == Some(herdr_session)
                && env.get("HERDR_PANE_ID").map(String::as_str) == Some(pane_id);
            if !here {
                return None;
            }
            Some(Process { pid, start_ticks: start_ticks(pid)?, argv: argv(pid), env })
        })
        .collect()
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

fn start_ticks(pid: u32) -> Option<u64> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // Field 2 (comm) is parenthesized and may hold spaces, so count from after it.
    stat.rsplit_once(')')?.1.split_whitespace().nth(19)?.parse().ok()
}

fn started_at(ticks: u64) -> Option<f64> {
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

    fn process(start_ticks: u64, argv: &[&str], env: &[(&str, &str)]) -> Process {
        Process {
            pid: 1,
            start_ticks,
            argv: argv.iter().map(|arg| (*arg).to_owned()).collect(),
            env: env.iter().map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect(),
        }
    }

    fn launcher(args: &[&'static str]) -> Vec<&'static str> {
        let mut argv = vec!["python3", "-I", "-c", "sys.path.insert(0, '/home/u/.hermes/hermes-agent')"];
        argv.extend_from_slice(args);
        argv
    }

    const ROOT: &str = "/home/u/.hermes";

    #[test]
    fn the_tui_child_names_the_profile_home() {
        let processes = [
            process(10, &["bash"], &[]),
            process(20, &launcher(&["-p", "nails", "--tui"]), &[]),
            process(
                22,
                &["node", "entry.js"],
                &[("HERMES_HOME", "/home/u/.hermes/profiles/nails"), (ACTIVE_SESSION_FILE, "/tmp/a.json")],
            ),
        ];
        let (picked, home) = pick(&processes, Path::new(ROOT), None).expect("a hermes");
        assert_eq!(picked.start_ticks, 22);
        assert_eq!(home, PathBuf::from("/home/u/.hermes/profiles/nails"));
    }

    #[test]
    fn a_classic_cli_resolves_its_profile_flag() {
        let processes = [process(10, &["bash"], &[]), process(20, &launcher(&["-p", "Nails"]), &[])];
        let (picked, home) = pick(&processes, Path::new(ROOT), Some("datfit")).expect("a hermes");
        assert_eq!(picked.start_ticks, 20);
        assert_eq!(home, PathBuf::from("/home/u/.hermes/profiles/nails"));
    }

    #[test]
    fn a_tool_command_that_mentions_hermes_is_not_the_agent() {
        let processes = [
            process(10, &["bash"], &[]),
            process(30, &["bash", "-c", "export AI_AGENT=hermes-agent; cd /x && ls"], &[]),
        ];
        assert!(pick(&processes, Path::new(ROOT), None).is_none());
    }

    #[test]
    fn profile_resolution_follows_hermes() {
        let root = Path::new(ROOT);
        let none: Vec<String> = Vec::new();
        assert_eq!(home_for(&none, None, root, None), PathBuf::from(ROOT));
        assert_eq!(home_for(&none, None, root, Some("nails\n")), PathBuf::from("/home/u/.hermes/profiles/nails"));
        assert_eq!(home_for(&none, None, root, Some("default")), PathBuf::from(ROOT));
        assert_eq!(
            home_for(&none, Some("/home/u/.hermes/profiles/datfit"), root, Some("nails")),
            PathBuf::from("/home/u/.hermes/profiles/datfit")
        );
        let flag = vec!["hermes".to_owned(), "--profile=default".to_owned()];
        assert_eq!(home_for(&flag, None, root, Some("nails")), PathBuf::from(ROOT));
        let after_dashes = vec!["hermes".to_owned(), "--".to_owned(), "-p".to_owned(), "nails".to_owned()];
        assert_eq!(home_for(&after_dashes, None, root, None), PathBuf::from(ROOT));
    }

    #[test]
    fn the_active_session_file_reads_its_id() {
        assert_eq!(active_session(r#"{"session_id":"local-64a4"}"#), Some("local-64a4".to_owned()));
        assert_eq!(active_session(r#"{"session_id":""}"#), None);
        assert_eq!(active_session("not json"), None);
    }
}
