//! The host's writes to the board as a headless worker's profile, always
//! through the `vb` CLI: its `--as <profile>` keeps the per-profile claim
//! token in the same claim file `renew_claim` renews from.

use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use at_a2a::TaskId;
use serde::Deserialize;
use tokio::io::AsyncWriteExt as _;

const CLI_TIMEOUT: Duration = Duration::from_secs(30);
/// How much of an answer's first line a task's result keeps.
const RESULT_LINE: usize = 300;

const VIA_LABEL: &str = "via";

/// The path a task the host made came through, where the board should say.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Via {
    /// A lead's `redil a2a send`.
    A2a,
}

impl Via {
    fn value(self) -> &'static str {
        match self {
            Self::A2a => "a2a",
        }
    }
}

/// The CLI and the board it is pointed at.
#[derive(Debug, Clone)]
pub struct Vb {
    cli: String,
    url: String,
}

/// What the CLI printed as JSON: the task a write returns, or on a refusal
/// (exit 1) a `reason` and a `message`.
#[derive(Debug, Default, Deserialize)]
struct Said {
    task: Option<SaidTask>,
    reason: Option<String>,
    message: Option<String>,
}

#[derive(Debug, Deserialize)]
struct SaidTask {
    id: String,
}

struct Ran {
    ok: bool,
    said: Said,
    plain: String,
}

impl Ran {
    fn reason(&self) -> &str {
        self.said.reason.as_deref().unwrap_or_default()
    }

    fn refusal(&self) -> String {
        self.said.message.clone().unwrap_or_else(|| self.plain.clone())
    }
}

impl Vb {
    pub fn new(cli: impl Into<String>, url: impl Into<String>) -> Self {
        Self { cli: cli.into(), url: url.into() }
    }

    /// A task for `channel` made as the lead, naming the worker it is for.
    /// `via` is the path it was made through, kept as its `via` label.
    pub async fn create(&self, lead: &str, channel: &str, text: &str, goal: Option<&str>, for_profile: Option<&str>, via: Option<Via>) -> Result<TaskId> {
        let mut args = vec!["tasks".to_owned(), "create".into(), channel.into(), "-".into()];
        if let Some(goal) = goal {
            args.push("--label".into());
            args.push(format!("goal={goal}"));
        }
        if let Some(via) = via {
            args.push("--label".into());
            args.push(format!("{VIA_LABEL}={}", via.value()));
        }
        if let Some(worker) = for_profile {
            args.push("--for".into());
            args.push(worker.into());
        }
        let ran = self.run(lead, &args, &[], Some(text)).await?;
        if !ran.ok {
            bail!("creating a task failed: {}", ran.refusal());
        }
        let task = ran.said.task.ok_or_else(|| anyhow!("the board's answer to a created task names no task"))?;
        Ok(TaskId(task.id))
    }

    /// `false` when someone else holds the task, it is finished, or it is not
    /// ready: the worker has nothing to do, which is not a failure.
    pub async fn claim(&self, profile: &str, task: &TaskId) -> Result<bool> {
        let ran = self.run(profile, &["tasks".into(), "claim".into(), task.0.clone()], &[], None).await?;
        if ran.ok {
            return Ok(true);
        }
        match ran.reason() {
            // `task_claimed` and `task_finished` are measured; the last two are
            // guesses for a claim on a task that is not ready, not yet measured.
            "task_claimed" | "task_finished" | "task_not_ready" | "task_blocked" => Ok(false),
            _ => bail!("claiming task {} failed: {}", task.0, ran.refusal()),
        }
    }

    pub async fn complete(&self, profile: &str, task: &TaskId, result: &str) -> Result<()> {
        let args = ["tasks".into(), "complete".into(), task.0.clone()];
        let result = if result.trim().is_empty() { "done" } else { result };
        let ran = self.run(profile, &args, &[result.into()], None).await?;
        settled(&ran, "completed", task)
    }

    pub async fn fail(&self, profile: &str, task: &TaskId, reason: &str) -> Result<()> {
        let args = ["tasks".into(), "fail".into(), task.0.clone()];
        let reason = if reason.trim().is_empty() { "failed" } else { reason };
        let ran = self.run(profile, &args, &[reason.into()], None).await?;
        settled(&ran, "failed", task)
    }

    /// A task this profile does not hold is as released as it can be.
    pub async fn release(&self, profile: &str, task: &TaskId) -> Result<()> {
        let ran = self.run(profile, &["tasks".into(), "release".into(), task.0.clone()], &[], None).await?;
        if ran.ok || ran.reason() == "claim_not_held" {
            return Ok(());
        }
        bail!("releasing task {} failed: {}", task.0, ran.refusal())
    }

    pub async fn reply(&self, profile: &str, task: &TaskId, text: &str) -> Result<()> {
        let args = ["reply".into(), task.0.clone(), "--file".into(), "-".into()];
        let ran = self.run(profile, &args, &[], Some(text)).await?;
        if !ran.ok {
            bail!("replying to task {} failed: {}", task.0, ran.refusal());
        }
        Ok(())
    }

    pub async fn label(&self, profile: &str, task: &TaskId, key: &str, value: &str) -> Result<()> {
        let ran = self.run(profile, &["label".into(), task.0.clone(), format!("{key}={value}")], &[], None).await?;
        if !ran.ok {
            bail!("labelling task {} {key}={value} failed: {}", task.0, ran.refusal());
        }
        Ok(())
    }

    /// Holds the task for the person, ending the claim. A task already on hold
    /// is as held as it gets.
    pub async fn block(&self, profile: &str, task: &TaskId, reason: &str, kind: &str) -> Result<()> {
        let args = ["tasks".into(), "block".into(), task.0.clone(), "--kind".into(), kind.into()];
        let ran = self.run(profile, &args, &[reason.into()], None).await?;
        if ran.ok || ran.reason() == "task_blocked" {
            return Ok(());
        }
        bail!("holding task {} failed: {}", task.0, ran.refusal())
    }

    /// `positional` follows `--`, so free text that starts with `-` is not read
    /// as an option.
    async fn run(&self, profile: &str, args: &[String], positional: &[String], stdin: Option<&str>) -> Result<Ran> {
        let mut command = tokio::process::Command::new(Path::new(&self.cli));
        command.args(args).args(["--as", profile, "--url", &self.url, "--json"]);
        if !positional.is_empty() {
            command.arg("--").args(positional);
        }
        let mut child = command
            .env("BOARD_URL", &self.url)
            .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .with_context(|| format!("running {}", self.cli))?;
        let stdin_pipe = child.stdin.take();
        let exchange = async {
            if let (Some(text), Some(mut pipe)) = (stdin, stdin_pipe) {
                match pipe.write_all(text.as_bytes()).await {
                    // A CLI that exits before reading all of it closes the
                    // pipe; whether it did the work is its exit status's to say.
                    Err(error) if error.kind() == std::io::ErrorKind::BrokenPipe => {}
                    written => written.context("writing to the CLI")?,
                }
            }
            child.wait_with_output().await.with_context(|| format!("running {}", self.cli))
        };
        let output = tokio::time::timeout(CLI_TIMEOUT, exchange)
            .await
            .map_err(|_| anyhow!("{} did not answer within {}s", self.cli, CLI_TIMEOUT.as_secs()))??;
        let out = String::from_utf8_lossy(&output.stdout);
        let err = String::from_utf8_lossy(&output.stderr);
        // A refusal's JSON arrives on either stream.
        let said = [&out, &err]
            .into_iter()
            .flat_map(|stream| stream.lines())
            .find_map(|line| serde_json::from_str::<Said>(line.trim()).ok())
            .unwrap_or_default();
        let plain = err
            .lines()
            .chain(out.lines())
            .map(str::trim)
            .find(|line| !line.is_empty())
            .map_or_else(|| format!("it exited {}", output.status), str::to_owned);
        Ok(Ran { ok: output.status.success(), said, plain })
    }
}

/// A finish the task already has is done: the board refuses a second one with
/// `claim_not_held` and says it is "<end> already".
fn settled(ran: &Ran, end: &str, task: &TaskId) -> Result<()> {
    let already = ran.said.message.as_deref().is_some_and(|message| message.contains(&format!("{end} already")));
    if ran.ok || (ran.reason() == "claim_not_held" && already) {
        return Ok(());
    }
    bail!("task {} did not become {end}: {}", task.0, ran.refusal())
}

/// The answer's first line, then the commits the worker's branch holds over the
/// lead's, in full, which is what `goals::shas` and `all_in_main` read. Words
/// of the answer that `shas` would take for a commit (`1234567`, `20261127`)
/// are left out: a phantom commit never lands in main.
pub fn result_line(answer: &str, commits: &[String]) -> String {
    let first: String = answer.lines().next().unwrap_or_default().chars().take(RESULT_LINE).collect();
    let prose = without_shas(&first);
    match (prose.is_empty(), commits.is_empty()) {
        (true, true) => "done".to_owned(),
        (true, false) => format!("commits: {}", commits.join(" ")),
        (false, true) => prose,
        (false, false) => format!("{prose} — commits: {}", commits.join(" ")),
    }
}

fn without_shas(line: &str) -> String {
    let mut kept = String::new();
    let mut word = String::new();
    let flush = |word: &mut String, kept: &mut String| {
        if !word.is_empty() && crate::board::goals::shas(word).is_empty() {
            kept.push_str(word);
        }
        word.clear();
    };
    for character in line.chars() {
        if character.is_ascii_alphanumeric() {
            word.push(character);
        } else {
            flush(&mut word, &mut kept);
            kept.push(character);
        }
    }
    flush(&mut word, &mut kept);
    kept.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::board::goals;
    use crate::testing::{recording_vb, write_script};

    fn scratch(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("at-as-profile-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        dir
    }

    /// A `vb` that records its arguments and stdin, prints `stdout`, exits `exit`.
    fn scripted_vb(dir: &Path, stdout: &str, exit: u8) -> std::path::PathBuf {
        let script = dir.join("vb");
        write_script(
            &script,
            &format!(
                "#!/bin/sh\nprintf '%s\\n' \"$@\" > {rec}\ncat > {stdin}\nprintf '%s\\n' '{stdout}'\nexit {exit}\n",
                rec = dir.join("args").display(),
                stdin = dir.join("stdin").display(),
            ),
        );
        script
    }

    fn args(dir: &Path) -> Vec<String> {
        std::fs::read_to_string(dir.join("args")).expect("recorded").lines().map(str::to_owned).collect()
    }

    #[tokio::test]
    async fn create_runs_as_the_lead_with_the_goal_label() {
        let dir = scratch("create");
        let cli = scripted_vb(&dir, r#"{"task":{"id":"12"},"outcome":"created"}"#, 0);
        let vb = Vb::new(cli.display().to_string(), "U");
        let id = vb.create("lead-1", "ch", "do it\nnow", Some("g1"), None, None).await.expect("created");
        assert_eq!(id, TaskId("12".into()));
        assert_eq!(args(&dir).join(" "), "tasks create ch - --label goal=g1 --as lead-1 --url U --json");
        assert_eq!(std::fs::read_to_string(dir.join("stdin")).expect("stdin"), "do it\nnow");
    }

    #[tokio::test]
    async fn create_names_the_worker_with_for() {
        let dir = scratch("for");
        let cli = scripted_vb(&dir, r#"{"task":{"id":"3"}}"#, 0);
        let vb = Vb::new(cli.display().to_string(), "U");
        vb.create("lead-1", "ch", "t", Some("g1"), Some("w1"), None).await.expect("created");
        let seen = args(&dir).join(" ");
        assert!(seen.contains("--for w1"), "{seen}");
        assert!(seen.contains("--as lead-1"), "{seen}");
    }

    #[tokio::test]
    async fn create_labels_the_path_it_came_through() {
        let dir = scratch("via");
        let cli = scripted_vb(&dir, r#"{"task":{"id":"4"}}"#, 0);
        let vb = Vb::new(cli.display().to_string(), "U");
        vb.create("lead-1", "ch", "t", Some("g1"), None, Some(Via::A2a)).await.expect("created");
        assert_eq!(args(&dir).join(" "), "tasks create ch - --label goal=g1 --label via=a2a --as lead-1 --url U --json");
        vb.create("lead-1", "ch", "t", None, None, Some(Via::A2a)).await.expect("created");
        assert_eq!(args(&dir).join(" "), "tasks create ch - --label via=a2a --as lead-1 --url U --json");
    }

    #[tokio::test]
    async fn claim_refused_is_false_not_error() {
        let dir = scratch("claim");
        let cli = scripted_vb(&dir, r#"{"status":"error","reason":"task_claimed","message":"Cannot claim task #2. Someone holds it."}"#, 1);
        let vb = Vb::new(cli.display().to_string(), "U");
        assert!(!vb.claim("w2", &TaskId("2".into())).await.expect("a refusal is an answer"));
        assert_eq!(args(&dir).join(" "), "tasks claim 2 --as w2 --url U --json");
        let broken = scripted_vb(&dir, r#"{"status":"error","reason":"message_not_found","message":"gone"}"#, 1);
        let vb = Vb::new(broken.display().to_string(), "U");
        assert!(vb.claim("w2", &TaskId("2".into())).await.is_err());
    }

    #[tokio::test]
    async fn complete_twice_is_ok() {
        let dir = scratch("complete");
        let cli = scripted_vb(
            &dir,
            r#"{"status":"error","reason":"claim_not_held","message":"You hold no claim on task #2 as w1. It is completed already."}"#,
            1,
        );
        let vb = Vb::new(cli.display().to_string(), "U");
        vb.complete("w1", &TaskId("2".into()), "done").await.expect("already completed");
        assert!(vb.fail("w1", &TaskId("2".into()), "r").await.is_err(), "a completed task did not fail");
        vb.release("w1", &TaskId("2".into())).await.expect("nothing held is released");
    }

    #[tokio::test]
    async fn reply_reads_the_text_from_stdin() {
        let dir = scratch("reply");
        let record = dir.join("rec");
        let cli = recording_vb(&dir, &record, 0);
        let vb = Vb::new(cli.display().to_string(), "http://x/api/board");
        vb.reply("w1", &TaskId("2".into()), "hi").await.expect("posted");
        let seen = std::fs::read_to_string(&record).expect("recorded");
        assert!(seen.contains("reply\n2\n--file\n-\n--as\nw1\n"), "{seen}");
        assert!(seen.ends_with("BOARD_URL=http://x/api/board\n"), "{seen}");
    }

    #[tokio::test]
    async fn a_cli_that_exits_without_reading_stdin_is_judged_by_its_exit() {
        let dir = scratch("epipe");
        let cli = dir.join("vb");
        write_script(&cli, "#!/bin/sh\nexit 0\n");
        let vb = Vb::new(cli.display().to_string(), "U");
        // Far more than a pipe holds, so the write is still going when the CLI exits.
        let text = "x".repeat(4 << 20);
        vb.reply("w1", &TaskId("2".into()), &text).await.expect("the exit status says it was posted");
        write_script(&cli, "#!/bin/sh\necho '{\"reason\":\"bad\",\"message\":\"refused\"}'\nexit 1\n");
        let error = vb.reply("w1", &TaskId("2".into()), &text).await.expect_err("a refusal");
        assert!(format!("{error:#}").contains("refused"), "{error:#}");
    }

    #[test]
    fn result_line_keeps_every_commit_readable() {
        let commits = vec!["0123456789abcdef0123456789abcdef01234567".to_owned(), "fedcba9876543210fedcba9876543210fedcba98".to_owned()];
        assert_eq!(goals::shas(&result_line("Fixed the parser.\nmore", &commits)), commits);
        let long = format!("{}\nsecond", "word ".repeat(200));
        let line = result_line(&long, &commits);
        assert_eq!(goals::shas(&line), commits);
        assert!(line.chars().count() < 300 + 12 + 2 * 41);
        assert_eq!(result_line("Done", &[]), "Done");
    }

    #[test]
    fn result_line_drops_words_that_only_look_like_commits() {
        let commits = vec!["0123456789abcdef0123456789abcdef01234567".to_owned()];
        let reply = "Fixed issue 1234567 in 20261127 (deadbeef1)";
        let line = result_line(reply, &commits);
        assert_eq!(goals::shas(&line), commits);
        assert!(line.starts_with("Fixed issue in"), "{line}");
        assert!(goals::shas(&result_line(reply, &[])).is_empty());
        let cut = format!("{}{}", "x ".repeat(147), "a1".repeat(30));
        assert!(goals::shas(&result_line(&cut, &[])).is_empty(), "a cut hex run is no commit");
        assert_eq!(result_line("", &[]), "done");
        assert_eq!(result_line("1234567", &commits), format!("commits: {}", commits[0]));
    }

    #[tokio::test]
    async fn free_text_goes_after_dashes_and_is_never_empty() {
        let dir = scratch("dashes");
        let cli = scripted_vb(&dir, r#"{"task":{"id":"2"}}"#, 0);
        let vb = Vb::new(cli.display().to_string(), "U");
        vb.complete("w1", &TaskId("2".into()), "- fixed it").await.expect("completed");
        assert_eq!(args(&dir).join(" "), "tasks complete 2 --as w1 --url U --json -- - fixed it");
        vb.complete("w1", &TaskId("2".into()), "  ").await.expect("completed");
        assert_eq!(args(&dir).last().map(String::as_str), Some("done"));
        vb.fail("w1", &TaskId("2".into()), "--bad").await.expect("failed");
        assert_eq!(args(&dir).join(" "), "tasks fail 2 --as w1 --url U --json -- --bad");
        vb.fail("w1", &TaskId("2".into()), "").await.expect("failed");
        assert_eq!(args(&dir).last().map(String::as_str), Some("failed"));
    }

    fn git(dir: &Path, args: &[&str]) {
        let ok = std::process::Command::new("git")
            .current_dir(dir)
            .args(["-c", "user.name=t", "-c", "user.email=t@t"])
            .args(args)
            .output()
            .map(|out| out.status.success())
            .unwrap_or(false);
        assert!(ok, "git {args:?}");
    }

    #[tokio::test]
    async fn commits_lists_the_branch_over_head() {
        let dir = scratch("git");
        git(&dir, &["init", "-q", "-b", "main"]);
        git(&dir, &["commit", "-q", "--allow-empty", "-m", "base"]);
        git(&dir, &["checkout", "-q", "-b", "board/w1"]);
        git(&dir, &["commit", "-q", "--allow-empty", "-m", "one"]);
        git(&dir, &["commit", "-q", "--allow-empty", "-m", "two"]);
        git(&dir, &["checkout", "-q", "main"]);
        let found = crate::board::worktree::commits(&dir.display().to_string(), "board/w1").await.expect("listed");
        assert_eq!(found.len(), 2);
        assert!(found.iter().all(|sha| sha.len() == 40));
        let log = std::process::Command::new("git").current_dir(&dir).args(["log", "--reverse", "--format=%H", "board/w1"]).output().expect("log");
        let expected: Vec<String> = String::from_utf8_lossy(&log.stdout).lines().skip(1).map(str::to_owned).collect();
        assert_eq!(found, expected);
        assert!(crate::board::worktree::commits(&dir.display().to_string(), "board/none").await.is_err());
    }

    /// The real CLI against a board this test started.
    ///
    /// ```sh
    /// AT_TEST_VB=$HOME/.local/bin/vb cargo test -p redil -- --ignored vb_round_trip
    /// ```
    #[tokio::test]
    #[ignore = "starts a real vb serve: name its binary in AT_TEST_VB"]
    async fn vb_round_trip_on_a_real_board() {
        let Some(vb_path) = std::env::var_os("AT_TEST_VB").map(std::path::PathBuf::from) else {
            eprintln!("AT_TEST_VB is not set: name the vb binary of a local @vercel/board 0.54.0");
            return;
        };
        let dir = scratch("real");
        let board = crate::board::served::Served::start(&vb_path, &dir);
        board.wait_ready().await;
        let vb = Vb::new(vb_path.display().to_string(), board.url.clone());
        let task = vb.create("lead-1", "ch", "do the thing", Some("g1"), None, Some(Via::A2a)).await.expect("created");
        assert!(vb.claim("w1", &task).await.expect("claim"));
        let held = board.cli(&vb_path, &["read", &task.0, "--json"]);
        let principal = held.split(r#""principal":""#).nth(1).and_then(|rest| rest.split('"').next()).expect("a principal");
        assert!(held.contains(&format!(r#""claim":{{"actor":"{principal}+w1""#)), "{held}");
        assert!(held.contains(r#""via":"a2a""#), "{held}");
        assert!(!vb.claim("w2", &task).await.expect("a second claim is refused"));
        vb.reply("w1", &task, "working").await.expect("reply");
        vb.complete("w1", &task, "- done 0123456").await.expect("complete");
        vb.complete("w1", &task, "- done 0123456").await.expect("complete twice");
        assert!(!vb.claim("w1", &task).await.expect("a finished task is refused"));
        let shown = board.cli(&vb_path, &["read", &task.0, "--json"]);
        assert!(shown.contains(r#""state":"completed""#), "{shown}");
        assert!(shown.contains("- done 0123456"), "{shown}");
        let other = vb.create("lead-1", "ch", "second", None, Some("w1"), None).await.expect("created");
        assert!(vb.claim("w1", &other).await.expect("claim"));
        vb.release("w1", &other).await.expect("release");
        vb.release("w1", &other).await.expect("release twice");
        assert!(vb.claim("w1", &other).await.expect("claim again"));
        vb.fail("w1", &other, "boom").await.expect("fail");
        vb.fail("w1", &other, "boom").await.expect("fail twice");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
