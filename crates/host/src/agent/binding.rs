//! The uniform binding surface behind `redil agent`: ACP (Hermes, agy), Codex
//! app-server, and Claude stream-json all produce the same events and take the
//! same four operations.

use at_a2a::{Question, StopReason};
use serde_json::Value;
use tokio::process::{ChildStdin, ChildStdout};
use tokio::sync::mpsc;

use super::acp::{Acp, Allows};
use super::claude::Claude;
use super::codex::Codex;
use super::run::{AgentOptions, Harness};

#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    Text(String),
    /// Text for the transcript only, never part of the reply.
    Note(String),
    /// Session id learned after start (Claude prints it on the first turn's `system/init`).
    Session(String),
    Tool {
        id: String,
        title: String,
        status: Option<String>,
    },
    /// `request` is the binding's opaque handle to hand back to [`Session::answer`] or [`Session::decline`].
    Permission {
        request: Value,
        question: Question,
    },
    TurnEnded(StopReason),
    Exited(String),
}

pub enum Session {
    Acp(Acp),
    Codex(Codex),
    Claude(Claude),
}

impl Session {
    pub async fn prompt(&self, text: &str) -> anyhow::Result<()> {
        match self {
            Session::Acp(acp) => acp.prompt(text).await,
            Session::Codex(codex) => codex.prompt(text).await,
            Session::Claude(claude) => claude.prompt(text).await,
        }
    }

    pub async fn answer(&self, request: Value, choice: &str) -> anyhow::Result<()> {
        match self {
            Session::Acp(acp) => acp.answer(request, choice).await,
            Session::Codex(codex) => codex.answer(request, choice).await,
            Session::Claude(claude) => claude.answer(request, choice).await,
        }
    }

    pub async fn decline(&self, request: Value) -> anyhow::Result<()> {
        match self {
            Session::Acp(acp) => acp.decline(request).await,
            Session::Codex(codex) => codex.decline(request).await,
            Session::Claude(claude) => claude.decline(request).await,
        }
    }

    pub async fn cancel(&self) -> anyhow::Result<()> {
        match self {
            Session::Acp(acp) => acp.cancel().await,
            Session::Codex(codex) => codex.cancel().await,
            Session::Claude(claude) => claude.cancel().await,
        }
    }
}

pub struct Started {
    pub session: Session,
    pub id: String,
    pub events: mpsc::Receiver<Event>,
}

pub async fn start(
    harness: Harness,
    stdout: ChildStdout,
    stdin: ChildStdin,
    options: &AgentOptions,
) -> anyhow::Result<Started> {
    match harness {
        Harness::Hermes | Harness::Agy => {
            let (acp, id, events) = Acp::start_with(
                stdout,
                stdin,
                &options.cwd,
                options.resume.as_deref(),
                options.model.as_deref(),
                allows(options),
            )
            .await?;
            Ok(Started {
                session: Session::Acp(acp),
                id,
                events,
            })
        }
        Harness::Codex => {
            let (codex, id, events) = if options.read_only {
                Codex::start_reading(stdout, stdin, &options.cwd, options.model.as_deref()).await?
            } else {
                Codex::start_with(stdout, stdin, &options.cwd, options.resume.as_deref(), options.model.as_deref(), options.access).await?
            };
            Ok(Started {
                session: Session::Codex(codex),
                id,
                events,
            })
        }
        Harness::Claude => {
            let (claude, id, events) =
                Claude::start_with(stdout, stdin, &options.cwd, options.resume.as_deref(), options.access)
                    .await?;
            Ok(Started {
                session: Session::Claude(claude),
                id,
                events,
            })
        }
    }
}

/// What an ACP driver answers itself. A Hermes TUI never asks before an edit.
/// agy asks for every command and edit headless, whatever its mode, so under a
/// goal's *stay on the branch* or *go full* its driver answers what the preset
/// would let a terminal do on the branch.
fn allows(options: &AgentOptions) -> Allows {
    use at_proto::Access::{Branch, Full};
    if options.read_only {
        return Allows::Nothing;
    }
    match (options.harness, options.access) {
        (Harness::Hermes, _) => Allows::Edits,
        (Harness::Agy, Some(Branch | Full)) => crate::adapters::by_agent(options.harness.name())
            .map_or(Allows::Nothing, |adapter| Allows::OnBranch { adapter, tree: options.cwd.clone() }),
        _ => Allows::Nothing,
    }
}

/// The harness's command line, or `options.command` as given when non-empty.
pub fn command_line(options: &AgentOptions) -> Vec<String> {
    if !options.command.is_empty() {
        return options.command.clone();
    }
    let mut command = match options.harness {
        Harness::Hermes | Harness::Agy => {
            let mut argv = vec![options.harness.name().to_string()];
            argv.extend(options.harness_args.iter().cloned());
            argv.push("acp".to_string());
            argv
        }
        Harness::Codex => {
            let mut argv = vec!["codex".to_string()];
            argv.extend(options.harness_args.iter().cloned());
            argv.push("app-server".to_string());
            argv
        }
        Harness::Claude => {
            let mut argv = vec![
                "claude".to_string(),
                "-p".to_string(),
                "--input-format".to_string(),
                "stream-json".to_string(),
                "--output-format".to_string(),
                "stream-json".to_string(),
                "--verbose".to_string(),
                "--permission-prompt-tool".to_string(),
                "stdio".to_string(),
            ];
            argv.extend(options.harness_args.iter().cloned());
            if let Some(model) = &options.model {
                argv.push("--model".to_string());
                argv.push(model.clone());
            }
            if let Some(resume) = &options.resume {
                argv.push("--resume".to_string());
                argv.push(resume.clone());
            }
            argv
        }
    };
    command.shrink_to_fit();
    command
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

    fn options(harness: Harness) -> AgentOptions {
        AgentOptions {
            harness,
            socket: PathBuf::from("/s"),
            cwd: PathBuf::from("/w"),
            model: None,
            resume: None,
            command: Vec::new(),
            harness_args: Vec::new(),
            task_file: None,
            access: None,
            read_only: false,
        }
    }

    #[test]
    fn claude_command_carries_the_stdio_prompt_tool_model_and_resume() {
        let mut opts = options(Harness::Claude);
        opts.model = Some("claude-sonnet-4-6".into());
        opts.resume = Some("sess-9".into());
        assert_eq!(
            command_line(&opts),
            [
                "claude",
                "-p",
                "--input-format",
                "stream-json",
                "--output-format",
                "stream-json",
                "--verbose",
                "--permission-prompt-tool",
                "stdio",
                "--model",
                "claude-sonnet-4-6",
                "--resume",
                "sess-9",
            ]
        );
    }

    #[test]
    fn codex_command_is_app_server() {
        let mut opts = options(Harness::Codex);
        assert_eq!(command_line(&opts), ["codex", "app-server"]);
        opts.model = Some("o3".into());
        opts.resume = Some("thr-1".into());
        assert_eq!(command_line(&opts), ["codex", "app-server"]);
        opts.harness_args = vec!["-c".into(), "features.hooks=true".into()];
        assert_eq!(
            command_line(&opts),
            ["codex", "-c", "features.hooks=true", "app-server"]
        );
    }

    #[test]
    fn the_command_line_per_harness_and_access() {
        use at_proto::Access::{Branch, Full};
        struct Row {
            harness: Harness,
            access: Option<at_proto::Access>,
            harness_args: &'static [&'static str],
            want: &'static [&'static str],
        }
        const CLAUDE_BRANCH: [&str; 13] = [
            "claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json",
            "--verbose", "--permission-prompt-tool", "stdio",
            "--permission-mode", "acceptEdits", "--settings", "/s.json",
        ];
        const CLAUDE_FULL: [&str; 13] = [
            "claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json",
            "--verbose", "--permission-prompt-tool", "stdio",
            "--permission-mode", "bypassPermissions", "--settings", "/s.json",
        ];
        let table = [
            Row { harness: Harness::Hermes, access: Some(Branch), harness_args: &[], want: &["hermes", "acp"] },
            Row { harness: Harness::Hermes, access: Some(Full), harness_args: &["--yolo"], want: &["hermes", "--yolo", "acp"] },
            Row { harness: Harness::Hermes, access: None, harness_args: &[], want: &["hermes", "acp"] },
            Row {
                harness: Harness::Codex,
                access: Some(Branch),
                harness_args: &["-c", "features.hooks=true"],
                want: &["codex", "-c", "features.hooks=true", "app-server"],
            },
            Row {
                harness: Harness::Claude,
                access: Some(Branch),
                harness_args: &["--permission-mode", "acceptEdits", "--settings", "/s.json"],
                want: &CLAUDE_BRANCH,
            },
            Row {
                harness: Harness::Claude,
                access: Some(Full),
                harness_args: &["--permission-mode", "bypassPermissions", "--settings", "/s.json"],
                want: &CLAUDE_FULL,
            },
        ];
        for row in table {
            let mut opts = options(row.harness);
            opts.access = row.access;
            opts.harness_args = row.harness_args.iter().map(|arg| (*arg).to_owned()).collect();
            assert_eq!(command_line(&opts), row.want, "{:?} {:?}", row.harness, row.access);
        }
        let ungoverned = command_line(&options(Harness::Claude));
        assert!(!ungoverned.iter().any(|arg| arg == "--permission-mode"));
    }

    #[test]
    fn what_an_acp_driver_answers_itself_per_harness_and_access() {
        use at_proto::Access::{Ask, Branch, Full};
        let answers = |harness: Harness, access: Option<at_proto::Access>, read_only: bool| {
            let mut opts = options(harness);
            opts.access = access;
            opts.read_only = read_only;
            match allows(&opts) {
                Allows::Nothing => "nothing",
                Allows::Edits => "edits",
                Allows::OnBranch { adapter, tree } => {
                    assert_eq!((adapter.agent(), tree), ("agy", PathBuf::from("/w")));
                    "on the branch"
                }
            }
        };
        for access in [None, Some(Ask), Some(Branch), Some(Full)] {
            assert_eq!(answers(Harness::Hermes, access, false), "edits");
            assert_eq!(answers(Harness::Hermes, access, true), "nothing");
            assert_eq!(answers(Harness::Agy, access, true), "nothing", "a thinker is held to reading");
        }
        assert_eq!(answers(Harness::Agy, None, false), "nothing");
        assert_eq!(answers(Harness::Agy, Some(Ask), false), "nothing");
        assert_eq!(answers(Harness::Agy, Some(Branch), false), "on the branch");
        assert_eq!(answers(Harness::Agy, Some(Full), false), "on the branch");
    }

    #[test]
    fn acp_commands_are_unchanged() {
        assert_eq!(command_line(&options(Harness::Hermes)), ["hermes", "acp"]);
        assert_eq!(command_line(&options(Harness::Agy)), ["agy", "acp"]);
        let mut hermes = options(Harness::Hermes);
        hermes.harness_args = vec!["--yolo".into()];
        hermes.model = Some("m1".into());
        hermes.resume = Some("s1".into());
        assert_eq!(command_line(&hermes), ["hermes", "--yolo", "acp"]);
    }
}
