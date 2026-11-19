//! Background processes: shell commands an agent started and left running (a
//! dev server, a watcher), which can outlive the turn that started them. Each
//! adapter says which commands its harness started and has not seen end, and
//! how many its own screen counts; this module turns that into [`Processes`].

use std::time::{SystemTime, UNIX_EPOCH};

use at_proto::{Process, Processes};

/// Characters kept of a command; the phone clamps the row to two lines.
const COMMAND_CHARS: usize = 200;
/// Characters kept of an output line.
const ACTIVITY_CHARS: usize = 120;

/// A command the harness started in the background and has not seen end.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Started {
    pub command: String,
    /// Unix seconds it started, when the harness logged it.
    pub started: Option<i64>,
    pub activity: Option<String>,
}

/// The newest `live` of `started` (oldest first), each with its clock at `now`.
/// `live` is the harness's own count, which wins over its log: a harness that
/// restarted lost its processes, and an old log can miss an end.
pub fn processes(live: u32, mut started: Vec<Started>, now: i64) -> Processes {
    let keep = usize::try_from(live).unwrap_or(usize::MAX);
    let extra = started.len().saturating_sub(keep);
    started.drain(..extra);
    let shown = started
        .into_iter()
        .map(|process| Process {
            command: command(&process.command),
            elapsed: process.started.and_then(|at| u32::try_from(now - at).ok()),
            activity: process.activity,
        })
        .collect();
    Processes { live, shown }
}

/// The command on one line, clipped.
pub fn command(text: &str) -> String {
    clip(&flat(text), COMMAND_CHARS)
}

/// The last line of output with anything on it, clipped.
pub fn last_line(output: &str) -> Option<String> {
    let line = output.lines().rev().map(flat).find(|line| !line.is_empty())?;
    Some(clip(&line, ACTIVITY_CHARS))
}

pub fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| i64::try_from(since.as_secs()).unwrap_or(0))
}

/// Whitespace runs as one space, colour codes and other control characters dropped.
fn flat(text: &str) -> String {
    let mut plain = String::with_capacity(text.len());
    let mut chars = text.chars();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            // CSI: `ESC [` parameters, then one final byte in `@`..=`~`.
            if chars.next() == Some('[') {
                for c in chars.by_ref() {
                    if ('@'..='~').contains(&c) {
                        break;
                    }
                }
            }
        } else if !c.is_control() || c.is_whitespace() {
            plain.push(c);
        }
    }
    plain.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn clip(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        text.to_owned()
    } else {
        let mut short: String = text.chars().take(max - 1).collect();
        short.push('…');
        short
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn started(command: &str, at: i64) -> Started {
        Started { command: command.to_owned(), started: Some(at), activity: None }
    }

    #[test]
    fn the_harness_count_keeps_the_newest_started() {
        let found = processes(1, vec![started("old", 100), started("sleep 240", 150)], 160);
        assert_eq!(found, Processes { live: 1, shown: vec![Process { command: "sleep 240".into(), elapsed: Some(10), activity: None }] });
        assert_eq!(processes(0, vec![started("old", 100)], 160), Processes::default());
    }

    #[test]
    fn a_count_above_what_the_log_names_still_counts() {
        let found = processes(3, vec![started("npm run dev", 100)], 100);
        assert_eq!(found.live, 3);
        assert_eq!(found.shown.len(), 1);
    }

    #[test]
    fn commands_and_output_read_as_one_clipped_line() {
        assert_eq!(command("cd web &&\n  npm run dev"), "cd web && npm run dev");
        assert_eq!(command(&"x".repeat(300)).chars().count(), COMMAND_CHARS);
        assert_eq!(last_line("tick 1\ntick 2\n\n  \n"), Some("tick 2".into()));
        assert_eq!(last_line("\x1b[32mready\x1b[0m in 412 ms"), Some("ready in 412 ms".into()));
        assert_eq!(last_line("\n \n"), None);
    }
}
