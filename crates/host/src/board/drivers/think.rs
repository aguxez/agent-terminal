//! One question to a headless agent that reads a workspace and changes
//! nothing (goal #8283). It runs as the host's own child, in a tree thrown
//! away afterwards, with no board binding and no pane: the host asks it once
//! over its driver socket, refuses whatever it asks to do, and takes its reply.
//! A folder outside git has no tree to throw away: the agent reads the folder
//! itself, which only its reading hold keeps as it was.

use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use at_a2a::{FromDriver, Message, Part, Role, StopReason, TaskId, ToDriver};
use tokio::time::timeout;

use super::conn::{connect_ready, socket_for};
use super::{driver_effort_args, read_only_args, task_file_for, Drivers};
use crate::agent::client::{DriverReader, DriverWriter};
use crate::board::worktree;
use crate::runtime::core::hc;

const ANSWER_WITHIN: Duration = Duration::from_secs(10 * 60);

/// What is asked, of which harness, about which checkout.
pub struct Question<'a> {
    /// Names its socket and tree: the thought's root.
    pub id: &'a str,
    pub kind: &'a str,
    pub model: Option<&'a str>,
    pub effort: Option<&'a str>,
    pub checkout: &'a str,
    pub prompt: String,
}

impl Drivers {
    /// The agent's reply to `question`.
    pub async fn think(&self, question: Question<'_>) -> Result<String> {
        let mut harness_args = read_only_args(question.kind).ok_or_else(|| anyhow!("{} cannot be held to reading", question.kind))?;
        harness_args.extend(driver_effort_args(question.kind, question.effort, false));
        let name = format!("think-{}", question.id);
        let throwaway = (!crate::checkout::plain(question.checkout).await).then(|| self.shared.dir.join(format!("{name}.tree")));
        if let Some(tree) = &throwaway {
            worktree::detached(question.checkout, tree).await.context("making it a tree to read")?;
        }
        let tree = throwaway.as_deref().unwrap_or_else(|| Path::new(question.checkout));
        let socket = socket_for(&self.shared.dir, &name);
        let launch = hc::DriverLaunch { env: Vec::new(), harness_args, access: None };
        let mut argv = hc::governed_driver_argv(&self.shared.exe, question.kind, &socket, &tree.to_string_lossy(), question.model, None, Some(&launch));
        argv.push("--read-only".to_owned());
        let answered = ask(&argv, &socket, &name, question.prompt, self.ready_within).await;
        for left in [socket.clone(), task_file_for(&socket), socket.with_extension("sock.log")] {
            // The driver removes its own socket; these are what it cannot.
            let _ = std::fs::remove_file(left);
        }
        if let Some(tree) = &throwaway {
            if let Err(error) = worktree::discard(question.checkout, tree).await {
                eprintln!("board: removing {} failed: {error:#}", tree.display());
            }
        }
        answered
    }
}

async fn ask(argv: &[String], socket: &Path, name: &str, prompt: String, ready_within: Duration) -> Result<String> {
    let (program, args) = argv.split_first().context("no driver command")?;
    let mut driver = tokio::process::Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .with_context(|| format!("starting {program}"))?;
    let answered = async {
        let (_, mut reader, mut writer) = connect_ready(socket, ready_within).await?;
        let task = TaskId(name.to_owned());
        let message = Message { message_id: name.to_owned(), task: task.clone(), role: Role::User, parts: vec![Part::Text { text: prompt }] };
        writer.send(&ToDriver::Send { task, message }).await?;
        timeout(ANSWER_WITHIN, reply(&mut reader, &mut writer))
            .await
            .map_err(|_| anyhow!("it did not answer within {} min", ANSWER_WITHIN.as_secs() / 60))?
    }
    .await;
    if let Err(error) = driver.kill().await {
        eprintln!("board: ending the driver of {name} failed: {error}");
    }
    answered
}

/// Reads the turn out, refusing every request the agent makes of it.
async fn reply(reader: &mut DriverReader, writer: &mut DriverWriter) -> Result<String> {
    loop {
        match reader.next().await?.context("the driver closed before an answer")? {
            FromDriver::Asked { task, question } => {
                let refusal = match question.options.iter().find(|choice| !choice.allow) {
                    Some(choice) => ToDriver::Answer { question: question.id.clone(), choice: choice.id.clone() },
                    None => ToDriver::Cancel { task },
                };
                writer.send(&refusal).await?;
            }
            FromDriver::AnswerRefused { task, .. } => writer.send(&ToDriver::Cancel { task }).await?,
            FromDriver::TurnEnded { stop, reply, .. } => {
                let text: Vec<&str> = reply
                    .parts
                    .iter()
                    .filter_map(|part| match part {
                        Part::Text { text } => Some(text.trim()),
                        Part::Data { .. } => None,
                    })
                    .filter(|text| !text.is_empty())
                    .collect();
                if stop != StopReason::EndTurn || text.is_empty() {
                    bail!("its turn ended without an answer");
                }
                return Ok(text.join("\n"));
            }
            FromDriver::Refused { reason, .. } | FromDriver::Exited { reason } => bail!("{reason}"),
            FromDriver::Ready { .. } | FromDriver::Status { .. } => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt as _;
    use std::path::PathBuf;

    use super::*;
    use crate::board::as_profile::Vb;
    use crate::board::client::Client;

    /// A driver that asks to write once, then answers with what it was told
    /// and how it was started.
    const DRIVER: &str = r#"#!/usr/bin/env -S python3 -I
import json, socket, sys
args = sys.argv[1:]
server = socket.socket(socket.AF_UNIX)
server.bind(args[args.index("--socket") + 1])
server.listen(1)
host = server.accept()[0].makefile("rw")
def say(message):
    host.write(json.dumps(message) + "\n")
    host.flush()
say({"type": "ready", "harness": args[1], "session": "s", "open": None})
task = json.loads(host.readline())["task"]
say({"type": "asked", "task": task, "question": {"id": "q", "title": "write?", "options": [
    {"id": "yes", "label": "Yes", "allow": True}, {"id": "no", "label": "No", "allow": False}]}})
choice = json.loads(host.readline())["choice"]
text = "%s %s %s %s" % (choice, args[1], " ".join(a for a in args if a == "--read-only"), args[args.index("--cwd") + 1])
say({"type": "turn_ended", "task": task, "stop": "end_turn", "reply": {
    "message_id": "m", "task": task, "role": "agent", "parts": [{"kind": "text", "text": text}]}})
host.readline()
"#;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("redil-think-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("repo")).expect("mkdir");
        dir
    }

    fn git(dir: &Path, args: &[&str]) -> String {
        let ran = std::process::Command::new("git").current_dir(dir).args(args).output().expect("git");
        assert!(ran.status.success(), "git {args:?}");
        String::from_utf8_lossy(&ran.stdout).into_owned()
    }

    /// Drivers over the fake driver, keeping their files in `dir`.
    fn drivers(dir: &Path) -> Drivers {
        let exe = dir.join("driver.py");
        std::fs::write(&exe, DRIVER).expect("the driver");
        std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755)).expect("executable");
        let url = "http://127.0.0.1:9/api/board";
        Drivers::new(Vb::new("true", url), Client::for_test(url, "local:user:ada"), dir.to_path_buf(), exe, None)
    }

    fn question<'a>(checkout: &'a str) -> Question<'a> {
        Question { id: "70", kind: "codex", model: None, effort: None, checkout, prompt: "think".into() }
    }

    #[tokio::test]
    async fn a_thought_is_answered_by_a_reading_agent_whose_every_ask_is_refused() {
        let dir = scratch("repo");
        let repo = dir.join("repo");
        git(&repo, &["init", "-q", "-b", "main"]);
        git(&repo, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "i"]);
        let reply = drivers(&dir).think(question(&repo.to_string_lossy())).await.expect("a reply");
        assert_eq!(reply, format!("no codex --read-only {}", dir.join("think-70.tree").display()));
        assert_eq!(git(&repo, &["worktree", "list"]).lines().count(), 1, "its tree is gone");
        assert!(!dir.join("think-70.sock").exists() && !dir.join("think-70.tree").exists());
        std::fs::remove_dir_all(&dir).expect("cleanup");
    }

    #[tokio::test]
    async fn a_thought_about_a_folder_outside_git_reads_the_folder_and_leaves_it() {
        let dir = scratch("plain");
        let notes = dir.join("repo");
        std::fs::write(notes.join("idea.md"), "idea\n").expect("a file");
        let reply = drivers(&dir).think(question(&notes.to_string_lossy())).await.expect("a reply");
        assert_eq!(reply, format!("no codex --read-only {}", notes.display()));
        assert_eq!(std::fs::read_to_string(notes.join("idea.md")).expect("still there"), "idea\n");
        assert_eq!(std::fs::read_dir(&notes).expect("the folder").count(), 1, "nothing was put in it");
        assert!(!dir.join("think-70.tree").exists());
        std::fs::remove_dir_all(&dir).expect("cleanup");
    }
}
