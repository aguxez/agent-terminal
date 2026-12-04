//! The guard: one decision, made the same way for every harness, on whether a
//! shell command crosses a hard line (decision BX: force-push, merge to main,
//! delete data, production or secrets, and, under *stay on the branch*,
//! anything off the branch).
//!
//! The decision is pure: the command's words, the folder it runs in, the
//! goal's [`Context`], the [`Policy`] of named deploys and secrets, and the
//! person's [`Grants`]. What is checked out (`head`, `branches`) is read by
//! the host and handed in. Each adapter only says how its harness words a hook
//! ([`Adapter::hook_call`](crate::Adapter::hook_call)) and how it takes a
//! refusal ([`Adapter::hook_deny`](crate::Adapter::hook_deny)).

use std::path::PathBuf;

use at_proto::{Access, DoneMeans};
use serde::{Deserialize, Serialize};

mod shell;
mod walk;

pub const ENV_GOAL: &str = "AT_GUARD_GOAL";
pub const ENV_TASK: &str = "AT_GUARD_TASK";
pub const ENV_ACCESS: &str = "AT_GUARD_ACCESS";
pub const ENV_DONE: &str = "AT_GUARD_DONE";
pub const ENV_BRANCH: &str = "AT_GUARD_BRANCH";
pub const ENV_WORKTREE: &str = "AT_GUARD_WORKTREE";
pub const ENV_GRANTS: &str = "AT_GUARD_GRANTS";
pub const ENV_POLICY: &str = "AT_GUARD_POLICY";
pub const ENV_LOG: &str = "AT_GUARD_LOG";
/// A file holding the task the agent works on now, for an agent that outlives
/// one task: a headless driver writes it as each task arrives. It also marks
/// the agent as one that cannot reach the board itself.
pub const ENV_TASK_FILE: &str = "AT_GUARD_TASK_FILE";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum HardLine {
    ForcePush,
    MergeToMain,
    DeleteData,
    ProductionOrSecrets,
    OffBranch,
}

impl HardLine {
    /// The word `hardline=<kind>` carries on the board.
    pub fn kind(self) -> &'static str {
        match self {
            Self::ForcePush => "force-push",
            Self::MergeToMain => "merge-to-main",
            Self::DeleteData => "delete-data",
            Self::ProductionOrSecrets => "production-or-secrets",
            Self::OffBranch => "off-branch",
        }
    }

    /// The line a `hardline=<kind>` label names.
    pub fn from_kind(kind: &str) -> Option<Self> {
        [Self::ForcePush, Self::MergeToMain, Self::DeleteData, Self::ProductionOrSecrets, Self::OffBranch].into_iter().find(|line| line.kind() == kind.trim())
    }

    fn means(self) -> &'static str {
        match self {
            Self::ForcePush => "a force-push rewrites history others may build on",
            Self::MergeToMain => "this goal's done does not mean merging into main",
            Self::DeleteData => "it deletes data that is not this goal's own work",
            Self::ProductionOrSecrets => "it touches production or a secret",
            Self::OffBranch => "this goal stays on its own branch and worktree",
        }
    }
}

/// What the launch tells the guard about the goal an agent works on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Context {
    pub goal: String,
    pub task: Option<String>,
    pub access: Access,
    pub done: DoneMeans,
    /// The goal's branch.
    pub branch: String,
    pub worktree: PathBuf,
}

impl Context {
    /// None when the environment names no goal: the agent is not on one and
    /// the guard has nothing to hold it to. An error when it names a goal but
    /// its terms do not read, which refuses rather than guesses.
    pub fn from_env(get: impl Fn(&str) -> Option<String>) -> Result<Option<Self>, String> {
        let Some(goal) = get(ENV_GOAL).filter(|goal| !goal.is_empty()) else {
            return Ok(None);
        };
        let need = |name: &str| get(name).filter(|v| !v.is_empty()).ok_or_else(|| format!("{name} is not set"));
        let access = match need(ENV_ACCESS)?.as_str() {
            "ask" => Access::Ask,
            "branch" => Access::Branch,
            "full" => Access::Full,
            other => return Err(format!("{ENV_ACCESS} is {other:?}, not ask, branch or full")),
        };
        let done = match need(ENV_DONE)?.as_str() {
            "merge" => DoneMeans::Merge,
            "pr" => DoneMeans::Pr,
            "draft" => DoneMeans::Draft,
            "report" => DoneMeans::Report,
            other => return Err(format!("{ENV_DONE} is {other:?}, not merge, pr, draft or report")),
        };
        let worktree = PathBuf::from(need(ENV_WORKTREE)?);
        if !worktree.is_absolute() {
            return Err(format!("{ENV_WORKTREE} is not an absolute path"));
        }
        Ok(Some(Self { goal, task: get(ENV_TASK).filter(|t| !t.is_empty()), access, done, branch: need(ENV_BRANCH)?, worktree }))
    }
}

/// The deploys, units and credential paths the guard holds as production or
/// secrets. No harness knows which host is production, so the host says.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(default)]
pub struct Policy {
    /// Words a deploy command starts with: `terraform apply`. The words after
    /// the program may have flags between them.
    pub deploy: Vec<String>,
    /// Units whose `systemctl restart|stop|reload` is refused, `.service` or not.
    pub units: Vec<String>,
    /// File names (`.env`) or path tails (`.config/pass-cli`) that are secrets.
    pub secrets: Vec<String>,
}

impl Default for Policy {
    fn default() -> Self {
        let own = |words: &[&str]| words.iter().map(|word| (*word).to_owned()).collect();
        Self {
            deploy: own(&[
                "ansible-playbook",
                "terraform apply",
                "terraform destroy",
                "tofu apply",
                "tofu destroy",
                "kubectl apply",
                "kubectl delete",
                "helm install",
                "helm upgrade",
                "helm uninstall",
                "fly deploy",
                "flyctl deploy",
                "fly secrets",
                "flyctl secrets",
            ]),
            units: own(&["osewa", "herdr", "open-design"]),
            secrets: own(&[".env", ".config/pass-cli", "credstore", ".ssh", ".aws/credentials", ".netrc", ".git-credentials"]),
        }
    }
}

/// The person's answers to refusals, in a file the host writes per goal.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Grants {
    pub allow_once: Vec<AllowOnce>,
    pub widen: Vec<Widen>,
}

/// One command allowed once; the entry is spent by the run that uses it. A
/// `command` names it exactly as typed; without one it is any command of that
/// `line` on `task` (what the person answered on a hard-line question).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AllowOnce {
    /// Names the entry, so a run that spends it leaves a mark the host can match.
    pub id: String,
    pub line: HardLine,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
}

/// A line lifted for what matches: a refused command that contains
/// `matching`, or that runs in a folder under it; with no `matching`, the
/// whole line, for as long as the file lives.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Widen {
    pub line: HardLine,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub matching: Option<String>,
}

/// A shell command about to run, as a harness's hook said it, with what the
/// host read of its checkout.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Call {
    pub command: String,
    /// Where it runs; None when the hook does not say, which reads as the
    /// goal's worktree.
    pub cwd: Option<PathBuf>,
    /// The branch checked out where it runs.
    pub head: Option<String>,
    /// The local branches there, to tell `git checkout <branch>` from `git checkout <file>`.
    pub branches: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    /// Runs. `spent` are the `allow_once` entries this run uses up.
    Allow { spent: Vec<usize> },
    Refuse(HardLine),
}

pub fn decide(call: &Call, ctx: &Context, policy: &Policy, grants: &Grants) -> Verdict {
    let mut spent = Vec::new();
    for refusal in walk::refusals(call, ctx, policy) {
        let once = grants.allow_once.iter().position(|g| {
            g.line == refusal.line && g.command.as_ref().is_none_or(|command| *command == call.command) && g.task.as_ref().is_none_or(|task| ctx.task.as_ref() == Some(task))
        });
        if let Some(index) = once {
            if !spent.contains(&index) {
                spent.push(index);
            }
            continue;
        }
        let widened = grants.widen.iter().any(|g| {
            g.line == refusal.line
                && g.matching.as_ref().is_none_or(|matching| refusal.text.contains(matching) || refusal.cwd.as_ref().is_some_and(|cwd| cwd.starts_with(matching)))
        });
        if !widened {
            return Verdict::Refuse(refusal.line);
        }
    }
    Verdict::Allow { spent }
}

/// What the agent is told when a command is refused: the line, and how to ask.
pub fn refusal_words(line: HardLine, ctx: &Context) -> String {
    let task = ctx.task.as_deref().unwrap_or("<your task>");
    let kind = line.kind();
    format!(
        "Refused: hard line {kind} ({}). Do not run it again or find another way round it. \
         Ask the person: first `vb label {task} hardline={kind}`, then \
         `vb tasks block {task} \"<what you need to run and why>\" --kind awaiting_approval`. An approval lets you run it once.",
        line.means()
    )
}

/// What a headless agent is told when a command is refused: it has no board
/// to ask on, so it ends its turn with the ask and its host asks the person.
pub fn headless_refusal_words(line: HardLine) -> String {
    let kind = line.kind();
    format!(
        "Refused: hard line {kind} ({}). Do not run it again or find another way round it. \
         End your turn now and say what you need to run and why: the person is asked, and an approval lets you run it once.",
        line.means()
    )
}

/// One shell command a harness is about to run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HookCall {
    pub command: String,
    pub cwd: Option<PathBuf>,
}

/// Files one of a harness's own tools is about to write.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HookWrite {
    /// Empty when the payload names none.
    pub paths: Vec<PathBuf>,
    /// The harness's own folder for this conversation, where it writes its
    /// plans and notes: writing there is not leaving the goal's tree.
    pub own: Option<PathBuf>,
}

/// What an adapter made of a hook's stdin.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Hook {
    Shell(HookCall),
    /// A file tool: under *stay on the branch* the guard asks about a write
    /// that leaves the tree ([`on_branch`](crate::permission::on_branch)).
    /// Only a harness whose mode writes there unasked reads one.
    Write(HookWrite),
    /// Any other tool that runs no shell command: not the guard's to judge.
    NotShell,
    /// The payload did not read, so the guard cannot say what runs.
    Unreadable,
}

/// What a hook program writes back for its harness.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HookAnswer {
    pub stdout: String,
    pub stderr: String,
    pub exit: i32,
}

impl HookAnswer {
    pub fn allow() -> Self {
        Self { stdout: String::new(), stderr: String::new(), exit: 0 }
    }

    /// Exit 2 with the reason on stderr: the harness refuses the call and shows the reason.
    pub fn exit_two(reason: &str) -> Self {
        Self { stdout: String::new(), stderr: reason.to_owned(), exit: 2 }
    }

    pub fn json(stdout: serde_json::Value) -> Self {
        Self { stdout: stdout.to_string(), stderr: String::new(), exit: 0 }
    }
}

/// Reads a hook payload that names its tool at `tool`, the command at
/// `command` and, when it says, the folder at `cwd` (JSON pointers). Every
/// adapter's payload has this shape under different names.
pub fn read_hook(payload: &str, tool: &str, shell_tools: &[&str], command: &str, cwd: Option<&str>) -> Hook {
    let Ok(value) = serde_json::from_str::<serde_json::Value>(payload) else {
        return Hook::Unreadable;
    };
    let Some(name) = value.pointer(tool).and_then(serde_json::Value::as_str) else {
        return Hook::Unreadable;
    };
    if !shell_tools.contains(&name) {
        return Hook::NotShell;
    }
    let Some(command) = value.pointer(command).and_then(serde_json::Value::as_str) else {
        return Hook::Unreadable;
    };
    let cwd = cwd.and_then(|pointer| value.pointer(pointer)).and_then(serde_json::Value::as_str).map(PathBuf::from);
    Hook::Shell(HookCall { command: command.to_owned(), cwd })
}
