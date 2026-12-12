//! The gateway contract between the phone app and `redil`.
//!
//! Transport: one TCP connection that the app opens to its local end of an
//! osewa port forward, which reaches `127.0.0.1:GATEWAY_PORT` on the host.
//! Each message is one JSON object on one line (`\n`-terminated). The client
//! speaks first with `ClientMsg::Hello`; the server answers `ServerMsg::Welcome`
//! then `ServerMsg::Fleet`, and streams changes after that.
//!
//! Forwards do not survive an osewa reconnect, so a client that reconnects
//! starts over with `Hello` and gets a full `Fleet`. Nothing is replayed.

use serde::{Deserialize, Serialize};

pub const PROTO_VERSION: u16 = 1;
pub const GATEWAY_PORT: u16 = 7461;
pub const PAIR_PORT: u16 = 7462;
/// Scheme of the pairing link inside the QR code: `redil://pair?d=<base64url(JSON PairCode)>`.
pub const PAIR_SCHEME: &str = "redil";

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct PaneId(pub String);

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct WorkspaceId(pub String);

/// Monotonic per host process; lets the client drop stale updates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Revision(pub u64);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentStatus {
    Idle,
    Working,
    Blocked,
    Done,
}

/// The harnesses an adapter exists for. Anything else is `Other` with herdr's name.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "name", content = "raw")]
pub enum Harness {
    Hermes,
    Claude,
    Codex,
    #[serde(rename = "agy")]
    Antigravity,
    Other(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum PaneKind {
    Shell,
    Agent {
        harness: Harness,
        status: AgentStatus,
        /// herdr's completion_seq: the done check clears once the app reports it opened.
        completion_seq: u64,
        /// herdr's state_change_seq; while blocked it names the question's episode.
        state_change_seq: u64,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pane {
    pub id: PaneId,
    /// 1-based tab position inside its workspace, as herdr shows it.
    pub tab: u16,
    pub kind: PaneKind,
    /// Task title with herdr's status glyphs stripped; may be empty.
    pub title: String,
    /// The pane's grid size in herdr, when known. The raw view opens at this size.
    pub size: Option<GridSize>,
    /// Set once the app has opened this agent after its latest completion (the done check is cleared).
    pub seen: bool,
    /// Subagents the agent runs; they can outlive its own turn.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub subagents: u32,
    /// The agent's place in its workspace's channel, when the host runs a board
    /// and the agent is bound to it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub member: Option<Member>,
}

/// An agent's place in a channel (decision BG).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Member {
    /// The channel's lead: the agent the person started there, not one the
    /// host started for it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub lead: bool,
    /// A worker the host started under `lead`'s pane for a ready task.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worker_of: Option<PaneId>,
    /// The task this agent put on hold for the person: it counts in Next like
    /// a question, and Next opens the channel on it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hold: Option<TaskId>,
    /// The open goal the agent works on: the one it leads, else the one whose
    /// task it holds, else the one it was started for.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub goal: Option<TaskId>,
    /// The lead of `goal` who is told of a message the app sends this agent
    /// (decision CN): set while the agent holds a task of that goal and does
    /// not lead it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tells: Option<PaneId>,
}

fn is_zero(count: &u32) -> bool {
    *count == 0
}

fn is_zero_at(at: &i64) -> bool {
    *at == 0
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct GridSize {
    pub cols: u16,
    pub rows: u16,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Workspace {
    pub id: WorkspaceId,
    pub label: String,
    /// herdr's worktree.repo_key; workspaces sharing it are one project.
    pub repo: Option<String>,
    pub linked_worktree: bool,
    /// Absolute folder new tabs start in: the checkout for a repo, else the first pane's folder.
    #[serde(default)]
    pub path: Option<String>,
    pub panes: Vec<Pane>,
    /// The workspace's channel, when the host runs a board. Every workspace
    /// the board serves has one, members or not.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel: Option<ChannelSummary>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ChannelId(pub String);

/// A board task's number, as the board names it (`#6` is `"6"`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct TaskId(pub String);

/// What the workspace menu's Channel row says: `1 needs you` while a task is
/// on hold, else the number of tasks in play.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelSummary {
    pub id: ChannelId,
    /// Tasks on hold for the person.
    pub on_hold: u32,
    /// Tasks not finished: waiting, ready, working or on hold.
    pub in_play: u32,
    /// The channel's open goals, oldest first, so Home draws the workspace's
    /// row without reading its log (decisions CH, CI). Workspaces sharing a
    /// channel carry the same ones.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub goals: Vec<GoalSummary>,
}

/// An open goal as Home draws it. `title` and a question's `text` carry
/// mentions as a channel entry's text does (`@[<pane id>]`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GoalSummary {
    pub id: TaskId,
    /// The goal's first line.
    pub title: String,
    /// As [`ChannelGoal::state`] reads it.
    pub state: TaskState,
    /// Its lead while it has one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lead: Option<Author>,
    /// Its tasks that are done.
    pub done: u32,
    /// Its tasks, whatever their state.
    pub tasks: u32,
    /// The questions that wait for the person, oldest first. A question the
    /// host holds back until the check-back time is not one yet.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub questions: Vec<GoalQuestion>,
}

/// One task of a goal held on a question for the person.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GoalQuestion {
    /// The task on hold: the goal itself when its lead asks.
    pub task: TaskId,
    /// Who asked.
    pub by: Author,
    /// The question's first line.
    pub text: String,
    /// When it was asked, unix seconds; None when the host cannot say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<i64>,
}

/// Who wrote something in a channel.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum Author {
    /// The person, from this phone or any other client of the board.
    You,
    /// A bound agent. `pane` is None once its terminal is gone; `profile` is
    /// its board name, for an agent the fleet no longer holds.
    Agent {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pane: Option<PaneId>,
        profile: String,
    },
    /// Anyone else the board knows, by its handle.
    Someone { handle: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TaskState {
    /// Waiting on other tasks (`needs`).
    Waiting,
    /// Ready, nobody holds it yet.
    Ready,
    /// Claimed and being worked on.
    Working,
    /// On hold for the person.
    Blocked,
    Done,
    Failed,
    Canceled,
}

/// A task's hold: the question its holder asked the person.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Hold {
    pub by: Author,
    pub text: String,
    /// The hold was lifted; the question stays, without its buttons.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub answered: bool,
    /// When it was asked, unix seconds like `ChannelEntry.at`, so several
    /// questions order oldest first (decision CK); None when the host cannot
    /// say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<i64>,
}

/// One entry of a channel's log, in the board's order.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum ChannelEntry {
    /// A message. `thread` is the root it replies in, None at the top level.
    /// In `text` a mention of a member the fleet holds is `@[<pane id>]`, which
    /// the app draws as the member's name; any other mention is `@<name>`.
    Message {
        id: String,
        by: Author,
        at: i64,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thread: Option<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        media: Vec<Media>,
    },
    /// A task, where it was posted. Its line changes in place as it moves.
    Task {
        id: TaskId,
        by: Author,
        at: i64,
        /// The task's first line.
        title: String,
        /// The rest of its text: the thread's one sentence of detail.
        #[serde(default, skip_serializing_if = "String::is_empty")]
        detail: String,
        state: TaskState,
        /// Who holds it while working or on hold.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        holder: Option<Author>,
        /// The tasks it waits on.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        needs: Vec<TaskId>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        hold: Option<Hold>,
        /// The holder's one line on what it did, once done or failed.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        result: Option<String>,
        /// When it was last done, failed or canceled, for the log's time order.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        finished_at: Option<i64>,
        /// The goal it belongs to (decision BO): it sits inline in that goal's
        /// thread, not in the channel's own log.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        goal: Option<TaskId>,
    },
    /// A goal (decision BO): the person's top-level message, which the host
    /// made a task with a lead of its own.
    Goal(ChannelGoal),
    /// What the host did: the quiet mono lines.
    Host { at: i64, did: HostDid },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum HostDid {
    /// The host started `workers` under `lead` for ready tasks.
    Started { lead: PaneId, workers: Vec<PaneId> },
    /// The host ended `worker` once `lead`'s checkout had its work (decision
    /// BM). Its pane is gone, so `name` is what the strip called it then.
    Ended { lead: PaneId, worker: PaneId, name: String },
    /// The person sent `words` straight to `worker` while it held `task` of
    /// `goal` (decision CN). `name` is what the app called the worker then.
    Wrote { goal: TaskId, task: TaskId, worker: PaneId, name: String, words: String },
}

/// A message the app sent to a worker, as its goal's lead hears of it
/// (decision CN). The message itself reaches the worker at once; only this
/// notice can wait or fail.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LeadNotice {
    /// Names the notice across updates, and in `ClientMsg::TellLead`.
    pub id: String,
    /// The worker the message went to.
    pub pane: PaneId,
    /// When the host started sending the message on, unix seconds.
    pub at: i64,
    /// The `Send`'s text.
    pub text: String,
    pub goal: TaskId,
    pub task: TaskId,
    /// The goal's lead, None while the goal has none running.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lead: Option<PaneId>,
    /// What the app calls `lead`, kept because its pane may be gone.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lead_name: Option<String>,
    pub state: NoticeState,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum NoticeState {
    /// Not told yet: the lead is mid-turn, on a question, or not up.
    Telling,
    Told,
    /// The host gave up; `ClientMsg::TellLead` tries again.
    Failed { reason: String },
}

/// A goal's entry in a channel's log (decision BO). The app draws the
/// message, then the goal's line under it; a tap opens its thread (`thread` =
/// `id` on a message, `goal` = `id` on a task).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelGoal {
    pub id: TaskId,
    pub by: Author,
    pub at: i64,
    pub text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub media: Vec<Media>,
    /// `Waiting` here means waiting for a free lead (`waiting` says how
    /// many goals run); `Blocked` means the goal or one of its tasks is
    /// on hold for the person.
    pub state: TaskState,
    /// Its lead while it has one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lead: Option<Author>,
    /// The tasks of this goal, whatever their state.
    pub tasks: u32,
    /// While `Waiting`: the goals that run in the channel, the cap it waits behind.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waiting: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hold: Option<Hold>,
    /// The closer's one line, once done.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<String>,
    /// Who closed it, once done or canceled.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub closed: Option<GoalCloser>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<i64>,
    /// What it was sent with (decision BX); None for a goal sent before terms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terms: Option<GoalTerms>,
    /// The lead's saying the goal back (decision BX): a reply in its thread.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub readback: Option<ReadBack>,
    /// Its lead went idle without finishing it (decision BY).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub stalled: bool,
    /// The goal's one hard-line question (decisions BX, BY), while a task of
    /// it is held on one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hardline: Option<Box<HardLineAsk>>,
    /// Once done: what the host itself can vouch for (decision BY), never the
    /// lead's own words.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receipt: Option<Receipt>,
}

/// A task held on a hard line (decision BX): the agent stopped at `kind` and
/// asks the person. While `parked` the host holds the question back until
/// the check-back time, `until`, and the goal's other tasks carry on; once it
/// is not parked the goal reads blocked and the question is asked now.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HardLineAsk {
    pub task: TaskId,
    /// `force-push`, `merge-to-main`, `delete-data`, `production-or-secrets`, `off-branch`.
    pub kind: String,
    /// The agent's own words, from its block.
    pub words: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub parked: bool,
    /// The check-back time, unix seconds, while parked; None is `no rush`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until: Option<i64>,
    /// When the task was blocked, unix seconds like `ChannelEntry.at`, so the
    /// log draws the question where it was asked; 0 when the host cannot say.
    #[serde(default, skip_serializing_if = "is_zero_at")]
    pub at: i64,
}

/// What the person answers a hard-line question (decision BX).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HardLineAnswer {
    /// No: the task is unblocked with `denied: <the post's words>`.
    Deny,
    /// Yes, once: a single-use grant for that line on that task.
    AllowOnce,
    /// Yes, and for the rest of this goal.
    Widen,
}

/// The terms a goal is sent with (decision BX): what done means, how far its
/// agents may go without asking, and when the person looks back.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct GoalTerms {
    pub done: DoneMeans,
    pub access: Access,
    /// The check-back time, unix seconds; None is `no rush`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub back: Option<i64>,
    /// When a hard line asks.
    pub ask: AskWhen,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DoneMeans {
    /// Merge it once it's green.
    Merge,
    /// Open a PR for me to review.
    Pr,
    /// Leave it as a draft.
    Draft,
    /// Just report back.
    Report,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Access {
    /// Ask before each command.
    Ask,
    /// Stay on the branch: anything it can undo.
    Branch,
    /// Go full, short of the hard lines.
    Full,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AskWhen {
    /// At the check-back time (the default).
    AtBack,
    RightAway,
}

/// The read-back (decision BX): the lead's reply `id` in the goal's thread,
/// and when the person said Looks right to it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadBack {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agreed: Option<i64>,
}

/// A finished goal's facts, as the host found them (decision BY). A check the
/// host could not find out is None, and the app leaves it out.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Receipt {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pr: Option<PullRequest>,
    /// Whether the checks passed on the work's last commit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tests: Option<Checks>,
    /// The size of the change against `main`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diff: Option<DiffSize>,
    /// The commit the work landed as in `main`, once it did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commit: Option<String>,
    /// The hard lines the goal went past, from the grants the host wrote and
    /// the agents used, never from the lead's words.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub past: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullRequest {
    pub number: u32,
    pub url: String,
    pub state: PullState,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PullState {
    Draft,
    Open,
    Merged,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Checks {
    Passed,
    Failed,
    /// The repo runs none.
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffSize {
    pub files: u32,
    pub added: u32,
    pub removed: u32,
}

/// Who closed a goal (decision BO).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "by")]
pub enum GoalCloser {
    /// Its lead. The lead ends with its goal, so `name` is what the strip
    /// called it then (`hermes 03`).
    Lead { name: String },
    /// The person, from this phone or any other client: the goal reads `canceled`.
    You,
    /// The host, once every task of it was done and `commit` was in `main`.
    Itself { commit: String },
}

/// What a workspace's canvas draws that its log does not say (goal #8283),
/// built from the whole channel, whatever page of the log the phone holds.
/// Sent after a watched channel's `Channel` and again when it changes; each
/// one replaces the last.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Canvas {
    /// Every open goal and every finished one still on the shelf, oldest first.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub goals: Vec<GoalStanding>,
    /// The notes not discarded, oldest first: loose, brought in, and those
    /// handed to an open goal.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes: Vec<CanvasNote>,
    /// What headless agents were asked about the notes, oldest first.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub thoughts: Vec<Thought>,
}

/// Where a goal stands with the person. A finished goal is on the shelf, as a
/// parked one is; a finished one with nothing in `waits` is news while `fresh`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GoalStanding {
    pub id: TaskId,
    /// The goal's first line, with mentions as a channel entry writes them.
    pub title: String,
    /// As [`ChannelGoal::state`] reads it.
    pub state: TaskState,
    pub at: i64,
    /// Its lead went idle without finishing it; `moved_at` says how long ago
    /// anything happened in it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub stalled: bool,
    /// When the person parked it: no agents run for it until it is brought back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parked: Option<i64>,
    /// Done by its agents, not yet by the person.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waits: Option<Waits>,
    /// When the person marked it reviewed or read.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reviewed: Option<i64>,
    /// Finished news the person has not put away.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub fresh: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<i64>,
    /// The closer's one line, once finished.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pr: Option<PullRequest>,
    /// When anything last happened in it, unix seconds.
    pub moved_at: i64,
    /// What happened in it, oldest first, the newest few. The app counts the
    /// ones after the time the person last had the goal open.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub moves: Vec<Move>,
    /// Other goals linked to this one, oldest first.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub links: Vec<TaskId>,
}

/// What a finished goal still asks of the person, from what it was sent to end in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Waits {
    /// A pull request to review.
    Review,
    /// Drafts to read.
    Read,
}

/// One thing that happened in a goal.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Move {
    pub at: i64,
    pub what: Moved,
    /// The task it happened to; None when it happened to the goal itself.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task: Option<TaskId>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Moved {
    Started,
    Done,
    Failed,
    /// A question waits since then.
    Asked,
    /// The goal finished.
    Finished,
}

/// What the person does to a goal from its card or the shelf. Each is kept as
/// a label on the goal, so a restarted host reads it back.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GoalAct {
    /// Tell its idle lead to pick up where it stopped.
    Nudge,
    /// End its lead and start a fresh one, which reads the goal so far.
    Restart,
    /// End its agents and keep everything; none start until `Unpark`.
    Park,
    Unpark,
    /// Mark a finished goal that waits on the person as reviewed or read.
    Reviewed,
    /// Take a finished goal's news off the count.
    PutAway,
}

/// A note of a workspace: a thought typed or said, something brought in from
/// another app, or an agent's finding.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CanvasNote {
    /// The board message it is.
    pub id: String,
    pub by: Author,
    pub at: i64,
    pub text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub media: Vec<Media>,
    /// The goal it was handed to; None while loose.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub goal: Option<TaskId>,
    /// That goal's lead has heard of it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub told: bool,
    /// Set for a note shared in from another app.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub brought: Option<Brought>,
}

/// What a phone shared into Redil from another app.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BroughtIn {
    pub kind: BroughtKind,
    /// The app it came from, by its label, when Android says.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BroughtKind {
    Text,
    Link,
    File,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Brought {
    #[serde(flatten)]
    pub what: BroughtIn,
    /// Still waiting in the tray: not filed in a goal nor put on the canvas.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub waiting: bool,
    /// The open goal whose title it reads closest to, while it waits.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suggested: Option<TaskId>,
}

/// What the person does with notes. Nothing is deleted.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "do")]
pub enum NoteAct {
    /// Off the canvas, until `Restore`. Also dismisses a thought, by its id.
    Discard,
    Restore,
    /// Hand them to an open goal, whose lead is told.
    File { goal: TaskId },
    /// Back to where they were before `File`.
    Unfile,
    /// Move something brought in from the tray to the canvas.
    Place,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ThinkKind {
    /// Think the notes through and say what it makes of them.
    Think,
    /// Propose bundles of them.
    Sort,
}

/// One request to a headless agent that reads the notes and the workspace and
/// changes nothing. The person's follow-up is a `Post` in the thread `id`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Thought {
    pub id: String,
    pub at: i64,
    pub kind: ThinkKind,
    /// The notes it was asked about.
    pub notes: Vec<String>,
    pub state: ThoughtState,
    /// The agent that answered last.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub by: Option<Author>,
    /// For `Think`: what was said, oldest first.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub said: Vec<Said>,
    /// For `Sort`: the newest proposal. Nothing moves until the person acts.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub bundles: Vec<Bundle>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "is")]
pub enum ThoughtState {
    /// An agent is reading, or is about to.
    Thinking,
    Answered,
    /// It could not answer; a follow-up tries again.
    Failed { reason: String },
}

/// One thing said in a thought.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Said {
    pub at: i64,
    pub by: Author,
    pub kind: SaidKind,
    pub text: String,
    /// The open goal this belongs to, which the app offers to add the notes to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub goal: Option<TaskId>,
    /// The answers an `Asks` offers; the person may also say their own.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub choices: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SaidKind {
    /// The person's follow-up.
    You,
    Option,
    Risk,
    Asks,
    Then,
    /// Words in none of those shapes.
    Plain,
}

/// A proposal of `Sort`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Bundle {
    pub notes: Vec<String>,
    pub into: BundleInto,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "is")]
pub enum BundleInto {
    /// They belong to this open goal.
    Goal { goal: TaskId },
    /// They could be one new goal.
    New { title: String },
    /// Ideas to keep as notes.
    Keep,
}

/// A role a channel starts agents for (decision BO).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentRole {
    Lead,
    Workers,
}

/// A model a harness runs: Hermes names a provider with it
/// (`anthropic · claude-opus-5-5`), the others the id alone.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Model {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    pub id: String,
}

/// What one role of a channel starts on.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RoleChoice {
    /// A launcher's kind.
    pub harness: String,
    /// None: the harness's own default model.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<Model>,
    /// None: the harness's own default effort.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
}

/// The reasoning efforts a harness offers beside its model (decision CE).
/// `levels` are the harness's levels for its default model and for any model
/// not named in `by_model`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Efforts {
    pub levels: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub by_model: Vec<ModelEfforts>,
}

/// The efforts one model takes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelEfforts {
    pub model: Model,
    pub levels: Vec<String>,
}

/// A role as the channel's settings show it: what the next goal starts on,
/// and whether the channel set it or it is the host's default.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RoleSetting {
    pub choice: RoleChoice,
    /// The channel's own setting; false for the host default.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub own: bool,
}

/// An agent the host can start in a workspace, as the workspace menu lists it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Launcher {
    /// herdr's agent kind; also the executable.
    pub kind: String,
    pub args: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Fleet {
    pub revision: Revision,
    pub workspaces: Vec<Workspace>,
}

/// Whether a slash name runs one of the harness's own commands or loads a skill.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SlashKind {
    Command,
    Skill,
}

/// One entry of the slash list above the composer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SlashCommand {
    /// Without the leading `/`.
    pub name: String,
    pub description: String,
    pub kind: SlashKind,
}

/// One blocked episode of one agent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Question {
    pub pane: PaneId,
    pub episode: u64,
    pub text: String,
    pub kind: QuestionKind,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum QuestionKind {
    /// `more` holds the harness's other ways to allow (Hermes: `Allow this
    /// session`, `Always allow`), answered with `Answer::Pick` into it;
    /// `Answer::Allow` always means once (decision AM).
    Approve {
        command: Option<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        more: Vec<String>,
    },
    Choose { options: Vec<String> },
    Text,
    /// A password, secret or code the harness masks as it is typed. `need`
    /// names it for a title (`your sudo password`); `lines` are the
    /// harness's own prompt lines. Answered with `Answer::Reply`, which the
    /// host types into the pane and never logs or echoes.
    Secret { need: String, lines: Vec<String> },
    /// No adapter could read the prompt: the last lines of the pane.
    Unreadable { tail: Vec<String> },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind", content = "value")]
pub enum Answer {
    Allow,
    Deny,
    /// 0-based index into `QuestionKind::Choose::options`.
    Pick(u16),
    Reply(String),
}

/// One entry of the zen view.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum Turn {
    /// `queued` means the harness holds it for a later turn; `at` is then unknown.
    You {
        text: String,
        at: Option<i64>,
        answered: bool,
        #[serde(default)]
        queued: bool,
        /// Photos, videos and files sent with the message, in the order they were sent.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        media: Vec<Media>,
    },
    /// Markdown as the harness wrote it. `complete` is false while it is still arriving.
    Agent {
        text: String,
        complete: bool,
        /// Photos and videos the reply names, in order of appearance (the host reads them out of the text).
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        media: Vec<Media>,
    },
    Tool { verb: String, title: String },
    /// Something the harness told the agent on its own: a background job ended, a subagent reported.
    Note { text: String },
    /// The harness summarised the turns above to free context; they stay readable.
    Compacted { at: Option<i64> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MediaKind {
    Photo,
    Video,
    /// Anything picked from the phone's files (Open Design decision AY): the
    /// agent gets its path, the chat shows its name and size.
    File,
}

/// A photo, video or file in a message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Media {
    /// Lowercase hex SHA-256 of the file: the phone keys its previews by it,
    /// and Hermes files its own copy of an image under it.
    pub id: String,
    pub kind: MediaKind,
    /// Set for a `File` only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<FileInfo>,
}

/// A file as it was picked on the phone.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileInfo {
    pub name: String,
    pub bytes: u64,
}

/// A file named in a `Send`: which upload it is, and the name it was picked with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SentFile {
    /// The upload name, also listed in the `Send`'s `media`.
    pub upload: String,
    pub name: String,
}

/// The extensions an upload may carry, and what each one is.
pub fn media_kind(ext: &str) -> Option<MediaKind> {
    match ext {
        "jpg" | "jpeg" | "png" | "webp" | "heic" | "gif" => Some(MediaKind::Photo),
        "mp4" | "mov" | "webm" | "3gp" | "mkv" => Some(MediaKind::Video),
        _ => None,
    }
}

pub fn is_media_id(id: &str) -> bool {
    id.len() == 64 && id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// `<media id>.<known ext>`: the photo and video names a host accepts, so a
/// name can never leave the uploads folder.
pub fn upload_kind(name: &str) -> Option<MediaKind> {
    let (id, ext) = name.split_once('.')?;
    if !is_media_id(id) {
        return None;
    }
    media_kind(ext)
}

/// `<media id>.<ext>` with an extension of 1 to 16 lowercase letters or
/// digits: the names a host accepts for a file, so a name can never leave the
/// uploads folder. Never `part`, which marks an upload still arriving.
pub fn is_upload_name(name: &str) -> bool {
    name.split_once('.').is_some_and(|(id, ext)| {
        is_media_id(id)
            && ext != "part"
            && (1..=16).contains(&ext.len())
            && ext.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    })
}

/// Raw bytes per `Upload` chunk; base64 makes the line a third longer.
pub const UPLOAD_CHUNK: usize = 192 * 1024;

/// The host refuses an upload past this size.
pub const UPLOAD_MAX: u64 = 64 * 1024 * 1024;

/// A file sent from the phone's files goes up to this size (decision AY).
/// Decimal, so it agrees with the sizes the phone shows (`25 MB`).
pub const FILE_MAX: u64 = 25_000_000;

/// One subagent a harness shows while it runs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Subagent {
    /// The task it was given, as the harness clipped it.
    pub goal: String,
    pub elapsed: Option<u32>,
    /// What it is doing now (its last tool or note).
    pub activity: Option<String>,
}

/// The subagents a pane shows. `live` counts them even when the harness
/// collapsed its list and `shown` is empty.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Subagents {
    pub live: u32,
    pub shown: Vec<Subagent>,
}

/// A shell command the agent started in the background and left running (a
/// dev server, a watcher); it can outlive the turn that started it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Process {
    pub command: String,
    pub elapsed: Option<u32>,
    /// Its last line of output, when the harness keeps one.
    pub activity: Option<String>,
}

/// The background processes a pane's agent runs. `live` counts them even when
/// the harness names fewer than run.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Processes {
    pub live: u32,
    pub shown: Vec<Process>,
}

impl Processes {
    pub fn is_empty(&self) -> bool {
        self.live == 0
    }
}

/// The harness's own status bar while a turn runs, as its adapter read it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Busy {
    /// The harness's word for what it is doing (`contemplating…`); None when its bar shows no word.
    pub verb: Option<String>,
    /// Seconds into this turn when the bar was read; None when the bar shows no clock.
    pub elapsed: Option<u32>,
    /// What else the bar says, in its order: model, context (`opus 5.5`, `22% context`).
    pub extras: Vec<String>,
}

/// What may reach a phone while the app is closed (decision AL), one switch
/// each per phone. Finished agents never notify, so there is no kind for them; a finished
/// goal does.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NotifyKind {
    /// `QuestionKind::Approve`.
    Approvals,
    /// `Choose`, `Text` and `Unreadable`.
    Questions,
    /// `Secret`: says what is needed; the value is only typed in the app.
    Secrets,
    /// A turn that stopped with an error, or a goal that failed.
    Failed,
    /// A task or goal an agent put on hold for the person (Open Design AL's redraw,
    /// goal #1488): Reply or Resume from the shade.
    Holds,
    /// A goal its lead completed (goal #17042).
    Done,
}

impl NotifyKind {
    /// The word on the wire, which is also the channel's name in a log line and
    /// in the dev outbox's file names. One source, so the two cannot drift.
    pub fn as_str(self) -> &'static str {
        match self {
            NotifyKind::Approvals => "approvals",
            NotifyKind::Questions => "questions",
            NotifyKind::Secrets => "secrets",
            NotifyKind::Failed => "failed",
            NotifyKind::Holds => "holds",
            NotifyKind::Done => "done",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PushPlatform {
    /// Firebase Cloud Messaging data messages.
    Android,
    /// APNs alerts with `mutable-content`, opened by the Notification Service Extension.
    Ios,
    /// Delivered over the gateway link while the app has it open; never sent
    /// through a push service.
    Desktop,
}

/// One phone's (or desktop's) notification setup. A registration with the same `key`
/// replaces the old one (a new token, changed switches).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushRegistration {
    pub platform: PushPlatform,
    /// The FCM registration token, or the APNs device token in hex. A desktop
    /// has none: any non-empty string.
    pub token: String,
    /// The phone's X25519 public key for notifications, base64 of the raw 32
    /// bytes. Separate from its osewa key, which only signs.
    pub key: String,
    /// The phone's osewa public key, base64 of the raw 32 bytes: the line of
    /// the host's devices file this registration belongs to. A registration
    /// whose device is no longer enrolled is dropped (unpair, forget).
    pub device: String,
    /// The kinds switched on; anything else is never sent to this phone.
    pub kinds: Vec<NotifyKind>,
}

/// The plaintext of one notification, JSON, sealed into a `PushEnvelope`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "note")]
pub enum PushNote {
    /// An agent waits on you. `agent` and `place` are the app's own names
    /// (`claude 01`, `screens › tab 1`), so the shade matches the sheet.
    /// `host` and `session` say which herdr session the pane is in, because a
    /// phone paired with several hosts sees the same pane ids on each; `at` is
    /// when the host sealed it, in Unix seconds, so a captured note is stale.
    Asked { host: String, session: String, at: u64, harness: Harness, agent: String, place: String, question: Question },
    /// The episode was answered (anywhere) or moved on: drop its notification.
    Resolved { host: String, session: String, at: u64, pane: PaneId, episode: u64 },
    /// The agent's turn stopped with an error; `text` is the harness's reason when it gave one.
    Failed { host: String, session: String, at: u64, harness: Harness, agent: String, place: String, pane: PaneId, text: Option<String> },
    /// An agent put a task, or a goal (`goal`), on hold for the person in
    /// `channel`. `agent` is its board profile (`hermes-8`), `place` is
    /// `<workspace> › #6`, `text` the hold's question. Reply posts to the
    /// task's thread and lifts the hold; Resume lifts it with no words.
    Held {
        host: String,
        session: String,
        at: u64,
        channel: ChannelId,
        task: TaskId,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        goal: bool,
        harness: Harness,
        agent: String,
        place: String,
        text: String,
    },
    /// That hold was lifted (anywhere) or its task moved on: drop its notification.
    HoldLifted { host: String, session: String, at: u64, channel: ChannelId, task: TaskId },
    /// A goal failed, or its lead did not start; `reason` is the board's.
    /// `agent` is its lead's board profile when it had one, `place`
    /// `<workspace> › #30`.
    GoalFailed {
        host: String,
        session: String,
        at: u64,
        channel: ChannelId,
        goal: TaskId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent: Option<String>,
        place: String,
        reason: Option<String>,
    },
    /// A goal its lead completed, or that settled by itself; `result` is the
    /// board's. `agent` and `place` as `GoalFailed`'s.
    GoalDone {
        host: String,
        session: String,
        at: u64,
        channel: ChannelId,
        goal: TaskId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent: Option<String>,
        place: String,
        result: Option<String>,
    },
}

/// A `PushNote` sealed to one phone, so Google and Apple carry only ciphertext.
/// X25519 between a fresh host key (`epk`) and the phone's `PushRegistration::key`;
/// HKDF-SHA256 over the shared secret, salt `epk ‖ phone key`, info
/// `PUSH_INFO`, gives a 32-byte key; ChaCha20-Poly1305 with `nonce` and
/// `PUSH_INFO` as associated data seals the note's JSON (`ct` holds the tag).
/// Every field is standard base64.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushEnvelope {
    pub v: u16,
    pub epk: String,
    pub nonce: String,
    pub ct: String,
}

pub const PUSH_VERSION: u16 = 1;
pub const PUSH_INFO: &[u8] = b"redil push v1";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "type")]
pub enum ClientMsg {
    /// `session` names the herdr session this connection serves; without one,
    /// or when that session is not running, the host's own. `Welcome` says which.
    Hello {
        proto: u16,
        client: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        session: Option<String>,
    },
    /// Asks for the host's running herdr sessions; answered by `Sessions`.
    ListSessions,
    /// Start streaming zen turns (and the question, if any) for one pane.
    Watch { pane: PaneId },
    Unwatch { pane: PaneId },
    Answer { pane: PaneId, episode: u64, answer: Answer },
    /// Composer text: sent to the agent as a prompt (Enter included), with the
    /// uploads named in `media`, which must have finished before this message.
    /// With a `request`, a send that does not reach the agent is answered by
    /// `SendFailed` carrying it; without one, by `Refused`.
    Send {
        pane: PaneId,
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        media: Vec<String>,
        /// The uploads in `media` that are files, with the names they were picked with.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        files: Vec<SentFile>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        request: Option<u32>,
    },
    /// One chunk of a photo, video or file, in order: `offset` is where `data`
    /// (base64) starts in the file, and `last` closes it. Same connection as
    /// the `Send` that names it.
    Upload { name: String, offset: u64, data: String, last: bool },
    /// Ask for the preview of a photo or video the host named in a `Media`.
    /// Only an id the host holds is answered (`Preview` or `PreviewFailed`).
    FetchPreview { id: String },
    /// The user opened this agent; clears its done check.
    Opened { pane: PaneId, completion_seq: u64 },
    /// Start a launcher's agent in a new tab of this workspace. `request` comes back in the answer.
    Start { request: u32, workspace: WorkspaceId, kind: String },
    /// Start a 1-on-1 session in a new tab of this workspace using the lead
    /// harness, model and effort configured for it. Answered by `Started` or
    /// `StartFailed`.
    StartLead { request: u32, workspace: WorkspaceId },
    /// Interrupt the agent's running turn with the harness's own interrupt keys.
    Stop { pane: PaneId },
    /// Stop an agent for good: herdr closes its pane, and a tab or workspace it empties.
    Terminate { request: u32, pane: PaneId },
    CloseWorkspace { request: u32, workspace: WorkspaceId },
    /// Open a new workspace at `cwd` (absolute, or `~/…` on the host), named `label`
    /// or, without one, the way herdr names it. Nobody's focus moves.
    CreateWorkspace {
        request: u32,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        label: Option<String>,
    },
    /// Branch a project's main checkout into a new git worktree, opened as a new
    /// workspace in herdr's own folder for it; nobody's focus moves. `base` is the
    /// ref to branch from (HEAD without one). With `start`, a launcher's kind, that
    /// agent starts in the worktree's first pane.
    CreateWorktree {
        request: u32,
        workspace: WorkspaceId,
        branch: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        base: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        start: Option<String>,
    },
    /// Start streaming a channel's log (`ServerMsg::Channel`).
    WatchChannel { channel: ChannelId },
    UnwatchChannel { channel: ChannelId },
    /// The page of a watched channel's log before message `before`, the oldest
    /// board message the client holds (decision BN): `ServerMsg::ChannelOlder`
    /// or `ServerMsg::ChannelOlderFailed` answers it.
    ReadOlder { channel: ChannelId, before: String },
    /// Post to a channel as the person: at the top level, or in `thread`.
    /// The text writes each mention as `@[<pane id>]`, the same token the log
    /// carries, and `mentions` lists those panes; the host writes them the way
    /// the board stores a mention. `media`/`files` as in `Send`. With
    /// `resume`, `thread` is a task on hold and the reply lifts the hold.
    Post {
        request: u32,
        channel: ChannelId,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thread: Option<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        mentions: Vec<PaneId>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        media: Vec<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        files: Vec<SentFile>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        resume: bool,
        /// At the top level: the goal's terms (decision BX), stored with it
        /// and given to its lead.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        terms: Option<GoalTerms>,
        /// In a goal's thread: the read-back this reply says Looks right to.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agrees: Option<String>,
        /// With `thread` a task held on a hard line: the answer to its
        /// question. `Deny` carries its words in `text`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        hardline: Option<HardLineAnswer>,
        /// At the top level: the notes this goal was gathered from, which are
        /// handed to it. Its lead has their words in `text`.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        notes: Vec<String>,
    },
    /// Do something to a goal. Answered by `CanvasActed` or `CanvasActFailed`.
    GoalAct { request: u32, channel: ChannelId, goal: TaskId, act: GoalAct },
    /// Link or unlink two goals in `channel`. Answered by `CanvasActed` or
    /// `CanvasActFailed`.
    LinkGoals {
        request: u32,
        channel: ChannelId,
        a: TaskId,
        b: TaskId,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        unlink: bool,
    },
    /// Keep a note in the workspace; `media`/`files` as in `Send`. With
    /// `brought` it waits in the tray. Answered by `CanvasActed` with the
    /// note's id, or `CanvasActFailed`.
    AddNote {
        request: u32,
        channel: ChannelId,
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        media: Vec<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        files: Vec<SentFile>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        brought: Option<BroughtIn>,
    },
    /// Rewrite the loose note `note`: the new words, its files named in `keep`
    /// (`Media::id`s of its `CanvasNote::media`) and new uploads in
    /// `media`/`files` as in `Send`. The note keeps its id whatever changes.
    /// Answered by `CanvasActed` with that id, or `CanvasActFailed`. Not fields
    /// on `AddNote`: an older host has to refuse it, or the edit would post a
    /// second note.
    EditNote {
        request: u32,
        channel: ChannelId,
        note: String,
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        keep: Vec<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        media: Vec<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        files: Vec<SentFile>,
    },
    /// Answered by `CanvasActed` or `CanvasActFailed`.
    NoteAct { request: u32, channel: ChannelId, notes: Vec<String>, act: NoteAct },
    /// Ask a headless agent to think `notes` through, or to sort them. Answered
    /// by `CanvasActed` with the thought's id, or `CanvasActFailed`.
    Think { request: u32, channel: ChannelId, kind: ThinkKind, notes: Vec<String> },
    /// Tell the lead again about a `LeadNotice` that failed. Nothing is sent
    /// to the worker again. Answered by that notice's next `LeadNotice`.
    TellLead { notice: String },
    /// Lift a task's hold with no words.
    Resume { request: u32, channel: ChannelId, task: TaskId },
    /// Close a goal as the person (decision BO): it reads `canceled`.
    CloseGoal { request: u32, channel: ChannelId, goal: TaskId },
    /// Answered by `ChannelSettings`.
    ReadChannelSettings { channel: ChannelId },
    /// Set what a role of the channel starts on from its next goal; None
    /// goes back to the host default. Answered by `ChannelSettingsSet` after
    /// a `ChannelSettings`, or `SetChannelSettingsFailed`.
    SetChannelSettings {
        request: u32,
        channel: ChannelId,
        role: AgentRole,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        choice: Option<RoleChoice>,
    },
    /// The models a harness offers: answered by `Models`.
    ReadModels { harness: String },
    /// Store or replace this phone's notification setup. An older host answers
    /// `Refused`: it has no notifications yet.
    RegisterPush { request: u32, push: PushRegistration },
    /// Stop notifying the phone whose `PushRegistration::key` this is.
    UnregisterPush { request: u32, key: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "type")]
pub enum ServerMsg {
    /// `mirror_argv` is the osewa session argv for a pane's raw view, with
    /// the literal `{pane}` replaced by the pane id.
    Welcome {
        proto: u16,
        host: String,
        session: String,
        mirror_argv: Vec<String>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        phone_sizing: bool,
        /// The host knows `NotifyKind::Done`; one that does not refuses a
        /// whole `RegisterPush` naming it, so the phone leaves it out.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        goal_done_notes: bool,
        #[serde(default)]
        launchers: Vec<Launcher>,
    },
    Fleet(Fleet),
    Changed { revision: Revision, workspace: WorkspaceId, pane: Pane },
    Gone { revision: Revision, pane: PaneId },
    Asked(Question),
    Resolved { pane: PaneId, episode: u64 },
    /// Zen turns for a watched pane. `from` is the index of the first turn in
    /// this batch; a batch starting at 0 replaces everything the client had.
    Turns { pane: PaneId, from: u32, turns: Vec<Turn> },
    /// A watched pane's status bar while it works; `busy` None once the bar shows no running turn.
    Working { pane: PaneId, busy: Option<Busy> },
    /// A watched pane's subagents and background processes, sent when either
    /// changes; `live` 0 once the last one reported. An app older than
    /// `processes` ignores the field.
    Subagents {
        pane: PaneId,
        subagents: Subagents,
        #[serde(default, skip_serializing_if = "Processes::is_empty")]
        processes: Processes,
    },
    Refused { reason: String },
    /// The agent of `Start` runs in this pane. A `Fleet` that already holds the pane comes first.
    Started { request: u32, pane: PaneId },
    StartFailed { request: u32, reason: String },
    /// The pane of `Terminate` is closed. Its `Gone` (or a `Fleet` without it) comes first.
    Terminated { request: u32, pane: PaneId },
    TerminateFailed { request: u32, reason: String },
    /// The workspace is closed. A `Fleet` without it comes first.
    WorkspaceClosed { request: u32, workspace: WorkspaceId },
    CloseWorkspaceFailed { request: u32, reason: String },
    /// The workspace of `CreateWorkspace` exists. A `Fleet` that already holds it comes first.
    WorkspaceCreated { request: u32, workspace: WorkspaceId },
    CreateWorkspaceFailed { request: u32, reason: String },
    /// The worktree of `CreateWorktree` exists as `workspace`. With a `start`, the
    /// agent runs in `pane`, or `start_failed` says why it does not and the
    /// worktree keeps its shell. A `Fleet` that already holds them comes first.
    WorktreeCreated {
        request: u32,
        workspace: WorkspaceId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pane: Option<PaneId>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        start_failed: Option<String>,
    },
    /// No worktree was made.
    CreateWorktreeFailed { request: u32, reason: String },
    /// `bytes` of upload `name` are on the host: the phone keeps a few chunks in flight, no more.
    Received { name: String, bytes: u64 },
    /// Upload `name` was dropped; a `Send` naming it would be refused.
    UploadFailed { name: String, reason: String },
    /// One chunk of media `id`'s preview, a JPEG whose long edge is at most
    /// 1600 px, of at most `UPLOAD_CHUNK` raw bytes, in order. `width` and
    /// `height` are the full frame's size (a video's frame); `seconds` is a
    /// video's length rounded up, at least 1.
    Preview {
        id: String,
        width: u32,
        height: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        seconds: Option<u32>,
        offset: u64,
        data: String,
        last: bool,
    },
    /// No preview for `id`: the host does not know it or cannot read it.
    PreviewFailed { id: String, reason: String },
    /// The `Send` with this `request` did not reach the agent in `pane`.
    SendFailed { pane: PaneId, request: u32, reason: String },
    /// Everything the harness accepts after a `/`, in the harness's own order:
    /// built-in commands first, then skills. Sent after `Fleet` and again when it changes;
    /// a harness with no list is never named.
    Commands { harness: Harness, commands: Vec<SlashCommand> },
    /// The host's running herdr sessions, by name, each with what it holds now.
    Sessions { sessions: Vec<SessionSummary> },
    /// A watched channel's log. `from` is the index of the first entry in this
    /// batch; a batch starting at 0 replaces everything the client had, and a
    /// later one replaces from `from` on (a task line changes in place).
    /// With `start`, a batch from 0 begins at the channel's first message.
    Channel {
        channel: ChannelId,
        from: u32,
        entries: Vec<ChannelEntry>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        start: bool,
    },
    /// The page of a channel's log before message `before`, oldest first; with
    /// `start` it begins at the channel's first message (decision BN).
    ChannelOlder {
        channel: ChannelId,
        before: String,
        entries: Vec<ChannelEntry>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        start: bool,
    },
    /// The page before `before` could not be read.
    ChannelOlderFailed { channel: ChannelId, before: String, reason: String },
    /// The channel could not be watched (no board, or the board is not answering).
    ChannelFailed { channel: ChannelId, reason: String },
    /// The `Post` with this `request` is on the board as message `id`.
    Posted { request: u32, id: String },
    PostFailed { request: u32, reason: String },
    /// The hold of `Resume` is lifted.
    Resumed { request: u32 },
    ResumeFailed { request: u32, reason: String },
    /// The goal of `CloseGoal` is canceled; its line in the log follows.
    GoalClosed { request: u32 },
    CloseGoalFailed { request: u32, reason: String },
    /// What each role of a channel starts on from its next goal.
    ChannelSettings { channel: ChannelId, lead: RoleSetting, workers: RoleSetting },
    ChannelSettingsSet { request: u32 },
    SetChannelSettingsFailed { request: u32, reason: String },
    /// The models `harness` offers. With `failed`, the harness's own list
    /// could not be read (the reason), and `models` is the host file's.
    /// `efforts` is None when this harness takes no effort beside its model.
    Models {
        harness: String,
        models: Vec<Model>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        efforts: Option<Efforts>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        failed: Option<String>,
    },
    /// A message to a worker and whether its goal's lead has heard of it
    /// (decision CN): sent when the message went through and on each change,
    /// and the recent ones after `Fleet` on connect. A later one with the
    /// same `id` replaces it.
    LeadNotice(LeadNotice),
    /// A watched channel's canvas, whole.
    Canvas { channel: ChannelId, canvas: Canvas },
    /// The `GoalAct`, `AddNote`, `EditNote`, `NoteAct` or `Think` with this
    /// `request` is on the board; `id` is the note or thought it made. The next `Canvas` shows it.
    CanvasActed {
        request: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        id: Option<String>,
    },
    CanvasActFailed { request: u32, reason: String },
    /// The `RegisterPush` or `UnregisterPush` with this `request` is stored.
    PushRegistered { request: u32 },
    PushFailed { request: u32, reason: String },
    /// A sealed note for a `Desktop` registration, sent to the connections of
    /// its device in place of a push service. Sealed as for FCM.
    Push { envelope: PushEnvelope },
}

/// One running herdr session, counted the way Home counts its own.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionSummary {
    pub name: String,
    pub workspaces: u32,
    pub agents: u32,
    /// Agents waiting on a question.
    pub blocked: u32,
}

/// Transport carried by a pairing code (`osewa` when omitted).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PairTransport {
    Osewa,
    Ssh,
}

/// What the QR code carries, JSON inside base64url in `redil://pair?d=`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairCode {
    pub v: u16,
    /// Display name of the host ("devbox").
    pub host: String,
    /// osewa server address (`ip:port`) or SSH server address (`host:port`).
    pub addr: String,
    /// osewa server key (base64) or pinned SSH host-key SHA-256 fingerprint.
    pub server_key: String,
    /// herdr session name.
    pub session: String,
    pub token: String,
    /// Unix seconds after which the token is refused.
    pub expires: i64,
    /// HTTPS URL the phone posts `PairRequest` to.
    pub pair_url: String,
    pub gateway_port: u16,
    /// Absent for legacy osewa codes; `ssh` for post-quantum SSH pairing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transport: Option<PairTransport>,
    /// SSH login username when `transport` is `ssh`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh_user: Option<String>,
    /// Pinned SSH host-key algorithm (e.g. `ssh-ed25519`) when `transport` is `ssh`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh_host_key_type: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairRequest {
    pub token: String,
    pub device_name: String,
    /// The phone's Ed25519 public key, base64 of the raw 32 bytes (osewa_public_key).
    pub key: String,
    /// Single-line OpenSSH public key (`ssh-ed25519 ...`) enrolled into
    /// `~/.ssh/authorized_keys` when redeeming an SSH pairing token.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh_public_key: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "result")]
pub enum PairResponse {
    Paired { server_key: String, port: u16 },
    Expired,
    Refused { reason: String },
}

pub fn encode_line<T: Serialize>(msg: &T) -> serde_json::Result<String> {
    let mut s = serde_json::to_string(msg)?;
    s.push('\n');
    Ok(s)
}

pub fn decode_line<T: for<'de> Deserialize<'de>>(line: &str) -> serde_json::Result<T> {
    serde_json::from_str(line.trim_end())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canvas_messages_have_their_own_shapes_and_a_post_without_notes_reads() {
        let act: ClientMsg = decode_line(r#"{"type":"note_act","request":3,"channel":"nails","notes":["41"],"act":{"do":"file","goal":"23"}}"#).expect("decode");
        assert_eq!(
            act,
            ClientMsg::NoteAct { request: 3, channel: ChannelId("nails".into()), notes: vec!["41".into()], act: NoteAct::File { goal: TaskId("23".into()) } }
        );
        let post: ClientMsg = decode_line(r#"{"type":"post","request":4,"channel":"nails","text":"hi"}"#).expect("decode");
        assert!(matches!(post, ClientMsg::Post { notes, .. } if notes.is_empty()));
        let brought = Brought { what: BroughtIn { kind: BroughtKind::Link, from: None }, waiting: true, suggested: Some(TaskId("44".into())) };
        let line = serde_json::to_string(&brought).expect("encode");
        assert_eq!(line, r#"{"kind":"link","waiting":true,"suggested":"44"}"#);
        assert_eq!(serde_json::from_str::<Brought>(&line).expect("decode"), brought);
        let empty = ServerMsg::Canvas { channel: ChannelId("nails".into()), canvas: Canvas::default() };
        assert_eq!(encode_line(&empty).expect("encode"), "{\"type\":\"canvas\",\"channel\":\"nails\",\"canvas\":{}}\n");
    }

    #[test]
    fn a_message_is_one_line_even_when_its_text_has_newlines() {
        let turns = ServerMsg::Turns { pane: PaneId("w1:p1".into()), from: 0, turns: vec![Turn::Agent { text: "# Plan\n\n- uno\n- dos".into(), complete: true, media: Vec::new() }] };
        let line = encode_line(&turns).expect("encode");
        assert!(line.ends_with('\n') && !line[..line.len() - 1].contains('\n'), "the transport reads one message per line: {line:?}");
        assert_eq!(decode_line::<ServerMsg>(&line).expect("decode"), turns);
    }

    #[test]
    fn an_agent_turn_carries_media_and_an_old_one_reads_without() {
        let id = "ab".repeat(32);
        let turn = Turn::Agent { text: "see".into(), complete: true, media: vec![Media { id: id.clone(), kind: MediaKind::Photo, file: None }] };
        let json = serde_json::to_string(&turn).expect("encode");
        assert_eq!(json, format!(r#"{{"kind":"agent","text":"see","complete":true,"media":[{{"id":"{id}","kind":"photo"}}]}}"#));
        assert_eq!(serde_json::from_str::<Turn>(&json).expect("decode"), turn);
        let bare = Turn::Agent { text: "see".into(), complete: true, media: Vec::new() };
        let json = serde_json::to_string(&bare).expect("encode");
        assert_eq!(json, r#"{"kind":"agent","text":"see","complete":true}"#);
        assert_eq!(serde_json::from_str::<Turn>(&json).expect("decode"), bare);
    }

    #[test]
    fn a_lead_notice_and_its_goal_line_round_trip() {
        let notice = ServerMsg::LeadNotice(LeadNotice {
            id: "1-1".into(),
            pane: PaneId("t4".into()),
            at: 10,
            text: "use sqlite".into(),
            goal: TaskId("23".into()),
            task: TaskId("25".into()),
            lead: Some(PaneId("t2".into())),
            lead_name: Some("hermes 01".into()),
            state: NoticeState::Failed { reason: "no lead".into() },
        });
        let json = serde_json::to_string(&notice).expect("encode");
        assert!(json.starts_with(r#"{"type":"lead_notice","id":"1-1","pane":"t4""#), "{json}");
        assert!(json.ends_with(r#""state":{"kind":"failed","reason":"no lead"}}"#), "{json}");
        assert_eq!(serde_json::from_str::<ServerMsg>(&json).expect("decode"), notice);
        let again = ClientMsg::TellLead { notice: "1-1".into() };
        let json = serde_json::to_string(&again).expect("encode");
        assert_eq!(json, r#"{"type":"tell_lead","notice":"1-1"}"#);
        assert_eq!(serde_json::from_str::<ClientMsg>(&json).expect("decode"), again);
        let line = ChannelEntry::Host {
            at: 10,
            did: HostDid::Wrote { goal: TaskId("23".into()), task: TaskId("25".into()), worker: PaneId("t4".into()), name: "codex 01".into(), words: "use sqlite".into() },
        };
        let json = serde_json::to_string(&line).expect("encode");
        assert_eq!(json, r#"{"kind":"host","at":10,"did":{"kind":"wrote","goal":"23","task":"25","worker":"t4","name":"codex 01","words":"use sqlite"}}"#);
        assert_eq!(serde_json::from_str::<ChannelEntry>(&json).expect("decode"), line);
    }

    #[test]
    fn previews_round_trip() {
        let id = "cd".repeat(32);
        let fetch = ClientMsg::FetchPreview { id: id.clone() };
        assert_eq!(encode_line(&fetch).expect("encode"), format!("{{\"type\":\"fetch_preview\",\"id\":\"{id}\"}}\n"));
        assert_eq!(decode_line::<ClientMsg>(&encode_line(&fetch).expect("encode")).expect("decode"), fetch);
        let photo = ServerMsg::Preview { id: id.clone(), width: 4000, height: 3000, seconds: None, offset: 0, data: "AAAA".into(), last: true };
        let line = encode_line(&photo).expect("encode");
        assert!(!line.contains("seconds"), "{line}");
        assert_eq!(decode_line::<ServerMsg>(&line).expect("decode"), photo);
        let video = ServerMsg::Preview { id: id.clone(), width: 1920, height: 1080, seconds: Some(12), offset: 4, data: "BBBB".into(), last: false };
        let line = encode_line(&video).expect("encode");
        assert!(line.contains(r#""type":"preview""#) && line.contains(r#""seconds":12"#), "{line}");
        assert_eq!(decode_line::<ServerMsg>(&line).expect("decode"), video);
        let failed = ServerMsg::PreviewFailed { id, reason: "unknown media".into() };
        assert_eq!(decode_line::<ServerMsg>(&encode_line(&failed).expect("encode")).expect("decode"), failed);
    }

    #[test]
    fn push_registrations_and_notes_round_trip() {
        let registrations = [
            ClientMsg::RegisterPush {
                request: 12,
                push: PushRegistration {
                    platform: PushPlatform::Android,
                    token: "fcm-token".into(),
                    key: "AAAA".into(),
                    device: "BBBB".into(),
                    kinds: vec![NotifyKind::Approvals, NotifyKind::Secrets],
                },
            },
            ClientMsg::UnregisterPush { request: 13, key: "AAAA".into() },
            ClientMsg::RegisterPush {
                request: 14,
                push: PushRegistration {
                    platform: PushPlatform::Desktop,
                    token: "link".into(),
                    key: "AAAA".into(),
                    device: "BBBB".into(),
                    kinds: vec![NotifyKind::Approvals],
                },
            },
        ];
        let line = encode_line(&registrations[2]).expect("encode");
        assert!(line.contains(r#""platform":"desktop""#), "{line}");
        let pushed = ServerMsg::Push { envelope: PushEnvelope { v: PUSH_VERSION, epk: "AAAA".into(), nonce: "BBBB".into(), ct: "CCCC".into() } };
        let line = encode_line(&pushed).expect("encode");
        assert!(line.contains(r#""type":"push""#), "{line}");
        assert_eq!(decode_line::<ServerMsg>(&line).expect("decode"), pushed);
        for push in registrations {
            assert_eq!(decode_line::<ClientMsg>(&encode_line(&push).expect("encode")).expect("decode"), push);
        }
        let replies = [ServerMsg::PushRegistered { request: 12 }, ServerMsg::PushFailed { request: 13, reason: "not a 32-byte X25519 key".into() }];
        for reply in replies {
            assert_eq!(decode_line::<ServerMsg>(&encode_line(&reply).expect("encode")).expect("decode"), reply);
        }
        let notes = [
            PushNote::Asked {
                host: "devbox".into(),
                session: "pi".into(),
                at: 1_795_340_000,
                harness: Harness::Claude,
                agent: "claude 01".into(),
                place: "screens › tab 1".into(),
                question: Question { pane: PaneId("w1:p1".into()), episode: 7, text: "Allow?".into(), kind: QuestionKind::Approve { command: Some("git push".into()), more: Vec::new() } },
            },
            PushNote::Resolved { host: "devbox".into(), session: "pi".into(), at: 1_795_340_001, pane: PaneId("w1:p1".into()), episode: 7 },
            PushNote::Failed { host: "devbox".into(), session: "pi".into(), at: 1_795_340_002, harness: Harness::Hermes, agent: "hermes 03".into(), place: "nails › tab 2".into(), pane: PaneId("w2:p2".into()), text: None },
            PushNote::Held {
                host: "devbox".into(),
                session: "pi".into(),
                at: 1_795_340_003,
                channel: ChannelId("nails".into()),
                task: TaskId("6".into()),
                goal: false,
                harness: Harness::Hermes,
                agent: "hermes-8".into(),
                place: "nails › #6".into(),
                text: "commit it?".into(),
            },
            PushNote::HoldLifted { host: "devbox".into(), session: "pi".into(), at: 1_795_340_004, channel: ChannelId("nails".into()), task: TaskId("6".into()) },
            PushNote::GoalFailed { host: "devbox".into(), session: "pi".into(), at: 1_795_340_005, channel: ChannelId("nails".into()), goal: TaskId("30".into()), agent: Some("hermes-3".into()), place: "nails › #30".into(), reason: Some("tests failed".into()) },
            PushNote::GoalDone { host: "devbox".into(), session: "pi".into(), at: 1_795_340_006, channel: ChannelId("nails".into()), goal: TaskId("31".into()), agent: None, place: "nails › #31".into(), result: Some("shipped".into()) },
        ];
        for n in notes {
            assert_eq!(serde_json::from_str::<PushNote>(&serde_json::to_string(&n).expect("encode")).expect("decode"), n);
        }
    }

    #[test]
    fn a_hello_without_a_session_keeps_its_old_shape() {
        let hello = ClientMsg::Hello { proto: 1, client: "phone".into(), session: None };
        assert_eq!(encode_line(&hello).expect("encode"), "{\"type\":\"hello\",\"proto\":1,\"client\":\"phone\"}\n");
        let old: ClientMsg = decode_line(r#"{"type":"hello","proto":1,"client":"phone"}"#).expect("decode");
        assert_eq!(old, hello);
    }

    #[test]
    fn a_send_and_a_you_turn_without_media_keep_their_old_shape() {
        let send = ClientMsg::Send { pane: PaneId("w1:p1".into()), text: "hi".into(), media: vec![], files: vec![], request: None };
        assert_eq!(encode_line(&send).expect("encode"), "{\"type\":\"send\",\"pane\":\"w1:p1\",\"text\":\"hi\"}\n");
        let old: ClientMsg = decode_line(r#"{"type":"send","pane":"w1:p1","text":"hi"}"#).expect("decode");
        assert_eq!(old, send);
        let you: Turn = serde_json::from_str(r#"{"kind":"you","text":"hi","at":1,"answered":false}"#).expect("decode");
        assert_eq!(you, Turn::You { text: "hi".into(), at: Some(1), answered: false, queued: false, media: vec![] });
    }

    #[test]
    fn a_part_is_never_an_upload_name() {
        let id = "a".repeat(64);
        assert!(is_upload_name(&format!("{id}.log")));
        assert!(!is_upload_name(&format!("{id}.part")));
    }

    #[test]
    fn only_hex_ids_with_known_extensions_are_upload_names() {
        let id = "0123456789abcdef".repeat(4);
        assert_eq!(upload_kind(&format!("{id}.jpg")), Some(MediaKind::Photo));
        assert_eq!(upload_kind(&format!("{id}.mp4")), Some(MediaKind::Video));
        let upper = id.to_uppercase();
        let short = &id[..63];
        for bad in ["../etc/passwd.jpg".to_owned(), format!("{upper}.jpg"), format!("{short}.jpg"), format!("{id}.sh"), id.clone(), format!("{id}.jpg.sh"), format!("{short}/.jpg")] {
            assert_eq!(upload_kind(&bad), None, "{bad}");
        }
    }

    #[test]
    fn every_notify_kind_reads_as_its_wire_word() {
        for kind in [NotifyKind::Approvals, NotifyKind::Questions, NotifyKind::Secrets, NotifyKind::Failed, NotifyKind::Holds, NotifyKind::Done] {
            assert_eq!(serde_json::to_value(kind).expect("encode"), serde_json::json!(kind.as_str()), "{kind:?}");
        }
    }

    #[test]
    fn an_older_welcome_and_workspace_still_decode() {
        let welcome = r#"{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":[]}"#;
        let ServerMsg::Welcome { launchers, .. } = decode_line(welcome).expect("decode") else { panic!("not a welcome") };
        assert!(launchers.is_empty());
        let ws = r#"{"id":"w1","label":"at","repo":null,"linked_worktree":false,"panes":[]}"#;
        let ws: Workspace = serde_json::from_str(ws).expect("decode");
        assert_eq!(ws.path, None);
    }

    #[test]
    fn a_pane_without_subagents_keeps_its_old_shape() {
        let pane = Pane { id: PaneId("w1:p1".into()), tab: 1, kind: PaneKind::Shell, title: String::new(), size: None, seen: false, subagents: 0, member: None };
        let json = serde_json::to_string(&pane).expect("encode");
        assert_eq!(json, r#"{"id":"w1:p1","tab":1,"kind":{"kind":"shell"},"title":"","size":null,"seen":false}"#);
        assert_eq!(serde_json::from_str::<Pane>(&json).expect("decode"), pane);
    }

    #[test]
    fn subagents_without_processes_keep_their_old_shape() {
        let msg = ServerMsg::Subagents { pane: PaneId("w1:p1".into()), subagents: Subagents::default(), processes: Processes::default() };
        let json = serde_json::to_string(&msg).expect("encode");
        assert_eq!(json, r#"{"type":"subagents","pane":"w1:p1","subagents":{"live":0,"shown":[]}}"#);
        assert_eq!(serde_json::from_str::<ServerMsg>(&json).expect("decode"), msg);
    }

    #[test]
    fn a_member_and_a_channel_are_optional_and_old_shapes_still_decode() {
        let ws = r#"{"id":"w1","label":"at","repo":null,"linked_worktree":false,"panes":[]}"#;
        let ws: Workspace = serde_json::from_str(ws).expect("decode");
        assert_eq!(ws.channel, None);
        let worker = Member { lead: false, worker_of: Some(PaneId("t2".into())), hold: Some(TaskId("6".into())), goal: None, tells: None };
        let json = serde_json::to_string(&worker).expect("encode");
        assert_eq!(json, r#"{"worker_of":"t2","hold":"6"}"#);
        assert_eq!(serde_json::from_str::<Member>(&json).expect("decode"), worker);
    }

    #[test]
    fn a_summary_without_goals_and_a_hold_without_a_time_keep_the_old_shape() {
        let old = r#"{"id":"nails","on_hold":1,"in_play":4}"#;
        let summary: ChannelSummary = serde_json::from_str(old).expect("decode");
        assert!(summary.goals.is_empty());
        assert_eq!(serde_json::to_string(&summary).expect("encode"), old);
        let old = r#"{"by":{"kind":"you"},"text":"ok?"}"#;
        let hold: Hold = serde_json::from_str(old).expect("decode");
        assert_eq!(hold.at, None);
        assert_eq!(serde_json::to_string(&hold).expect("encode"), old);
    }

    #[test]
    fn older_pages_are_additive_and_a_log_without_start_still_decodes() {
        let old: ServerMsg = decode_line(r#"{"type":"channel","channel":"nails","from":0,"entries":[]}"#).expect("decode");
        assert!(matches!(old, ServerMsg::Channel { start: false, .. }));
        let line = encode_line(&ServerMsg::Channel { channel: ChannelId("nails".into()), from: 0, entries: vec![], start: false })
            .expect("encode");
        assert!(!line.contains("start"), "an older app sees the shape it knows: {line}");

        let ask = ClientMsg::ReadOlder { channel: ChannelId("nails".into()), before: "41".into() };
        let line = encode_line(&ask).expect("encode");
        assert_eq!(line.trim_end(), r#"{"type":"read_older","channel":"nails","before":"41"}"#);
        assert_eq!(decode_line::<ClientMsg>(line.trim_end()).expect("decode"), ask);

        let page = ServerMsg::ChannelOlder {
            channel: ChannelId("nails".into()),
            before: "41".into(),
            entries: vec![ChannelEntry::Message { id: "2".into(), by: Author::You, at: 1, text: "first".into(), thread: None, media: vec![] }],
            start: true,
        };
        let line = encode_line(&page).expect("encode");
        assert!(line.contains(r#""start":true"#), "{line}");
        assert_eq!(decode_line::<ServerMsg>(line.trim_end()).expect("decode"), page);
        let failed = ServerMsg::ChannelOlderFailed { channel: ChannelId("nails".into()), before: "41".into(), reason: "the board did not answer".into() };
        let line = encode_line(&failed).expect("encode");
        assert_eq!(decode_line::<ServerMsg>(line.trim_end()).expect("decode"), failed);
    }

    #[test]
    fn a_channel_log_round_trips() {
        let msg = ServerMsg::Channel {
            channel: ChannelId("nails".into()),
            from: 0,
            entries: vec![
                ChannelEntry::Message { id: "2".into(), by: Author::You, at: 1, text: "@[t2] plan it".into(), thread: None, media: vec![] },
                ChannelEntry::Task {
                    id: TaskId("6".into()),
                    by: Author::Agent { pane: Some(PaneId("t2".into())), profile: "hermes".into() },
                    at: 2,
                    title: "Add reminder_at to bookings".into(),
                    detail: String::new(),
                    state: TaskState::Blocked,
                    holder: Some(Author::Agent { pane: Some(PaneId("t4".into())), profile: "codex-2".into() }),
                    needs: vec![],
                    hold: Some(Hold { by: Author::Agent { pane: Some(PaneId("t4".into())), profile: "codex-2".into() }, text: "commit it?".into(), answered: false, at: Some(1_795_340_050) }),
                    result: None,
                    finished_at: None,
                    goal: None,
                },
                ChannelEntry::Host { at: 3, did: HostDid::Started { lead: PaneId("t2".into()), workers: vec![PaneId("t4".into())] } },
                ChannelEntry::Host {
                    at: 4,
                    did: HostDid::Ended { lead: PaneId("t2".into()), worker: PaneId("t4".into()), name: "codex 01".into() },
                },
            ],
            start: false,
        };
        let line = encode_line(&msg).expect("encode");
        assert!(line.starts_with(r#"{"type":"channel","channel":"nails","from":0,"entries":[{"kind":"message""#), "{line}");
        assert!(
            line.contains(r#"{"kind":"host","at":4,"did":{"kind":"ended","lead":"t2","worker":"t4","name":"codex 01"}}"#),
            "{line}"
        );
        assert_eq!(decode_line::<ServerMsg>(line.trim_end()).expect("decode"), msg);
        let post: ClientMsg = decode_line(r#"{"type":"post","request":4,"channel":"nails","text":"Committed as a1c9e3.","thread":"6","resume":true}"#).expect("decode");
        let ClientMsg::Post { resume, thread, mentions, .. } = post else { panic!("not a post") };
        assert!(resume);
        assert_eq!(thread.as_deref(), Some("6"));
        assert!(mentions.is_empty());
    }

    #[test]
    fn effort_shapes_are_additive_and_every_fixture_line_round_trips() {
        let old_choice: RoleChoice = serde_json::from_str(r#"{"harness":"codex","model":{"id":"gpt-6.2-sol"}}"#).expect("decode");
        assert_eq!(old_choice, RoleChoice { harness: "codex".into(), model: Some(Model { provider: None, id: "gpt-6.2-sol".into() }), effort: None });
        assert_eq!(serde_json::to_string(&old_choice).expect("encode"), r#"{"harness":"codex","model":{"id":"gpt-6.2-sol"}}"#);

        let with_effort = RoleChoice { harness: "claude".into(), model: None, effort: Some("high".into()) };
        let encoded = serde_json::to_string(&with_effort).expect("encode");
        assert_eq!(encoded, r#"{"harness":"claude","effort":"high"}"#);
        assert_eq!(serde_json::from_str::<RoleChoice>(&encoded).expect("decode"), with_effort);

        let old_models: ServerMsg = decode_line(r#"{"type":"models","harness":"agy","models":[{"id":"claude-opus-5-5-high"}]}"#).expect("decode");
        assert_eq!(
            old_models,
            ServerMsg::Models { harness: "agy".into(), models: vec![Model { provider: None, id: "claude-opus-5-5-high".into() }], efforts: None, failed: None }
        );
        assert_eq!(encode_line(&old_models).expect("encode"), "{\"type\":\"models\",\"harness\":\"agy\",\"models\":[{\"id\":\"claude-opus-5-5-high\"}]}\n");

        let fixed = Efforts { levels: vec!["low".into(), "high".into()], by_model: Vec::new() };
        assert_eq!(serde_json::to_string(&fixed).expect("encode"), r#"{"levels":["low","high"]}"#);
        assert_eq!(serde_json::from_str::<Efforts>(r#"{"levels":["low","high"]}"#).expect("decode"), fixed);

        let fixtures = include_str!("../../../fixtures/proto/messages.jsonl");
        for line in fixtures.lines().filter(|line| !line.trim().is_empty()) {
            let value: serde_json::Value = serde_json::from_str(line).expect("fixture json");
            let reencoded = if value.get("type").is_some() {
                decode_line::<ServerMsg>(line)
                    .map(|msg| encode_line(&msg).expect("encode"))
                    .or_else(|_| decode_line::<ClientMsg>(line).map(|msg| encode_line(&msg).expect("encode")))
                    .expect("server or client msg")
            } else if value.get("note").is_some() {
                encode_line(&decode_line::<PushNote>(line).expect("push note")).expect("encode")
            } else if value.get("epk").is_some() {
                encode_line(&decode_line::<PushEnvelope>(line).expect("envelope")).expect("encode")
            } else if value.get("gateway_port").is_some() {
                encode_line(&decode_line::<PairCode>(line).expect("pair code")).expect("encode")
            } else if value.get("device_name").is_some() {
                encode_line(&decode_line::<PairRequest>(line).expect("pair request")).expect("encode")
            } else {
                encode_line(&decode_line::<PairResponse>(line).expect("pair response")).expect("encode")
            };
            assert_eq!(reencoded.trim_end(), line, "fixture round-trip");
        }
    }
}
