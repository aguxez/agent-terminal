//! The gateway contract between the phone app and `agent-terminal-host`.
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
/// Scheme of the pairing link inside the QR code: `agentterminal://pair?d=<base64url(JSON PairCode)>`.
pub const PAIR_SCHEME: &str = "agentterminal";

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
}

fn is_zero(count: &u32) -> bool {
    *count == 0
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
        /// Photos and videos sent with the message, in the order they were sent.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        media: Vec<Media>,
    },
    /// Markdown as the harness wrote it. `complete` is false while it is still arriving.
    Agent { text: String, complete: bool },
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
}

/// A photo or video in a message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Media {
    /// Lowercase hex SHA-256 of the file: the phone keys its previews by it,
    /// and Hermes files its own copy of an image under it.
    pub id: String,
    pub kind: MediaKind,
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

/// `<media id>.<known ext>`: the only upload names a host accepts, so a name
/// can never leave the uploads folder.
pub fn upload_kind(name: &str) -> Option<MediaKind> {
    let (id, ext) = name.split_once('.')?;
    if !is_media_id(id) {
        return None;
    }
    media_kind(ext)
}

/// Raw bytes per `Upload` chunk; base64 makes the line a third longer.
pub const UPLOAD_CHUNK: usize = 192 * 1024;

/// The host refuses an upload past this size.
pub const UPLOAD_MAX: u64 = 64 * 1024 * 1024;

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
        #[serde(default, skip_serializing_if = "Option::is_none")]
        request: Option<u32>,
    },
    /// One chunk of a photo or video, in order: `offset` is where `data`
    /// (base64) starts in the file, and `last` closes it. Same connection as
    /// the `Send` that names it.
    Upload { name: String, offset: u64, data: String, last: bool },
    /// The user opened this agent; clears its done check.
    Opened { pane: PaneId, completion_seq: u64 },
    /// Start a launcher's agent in a new tab of this workspace. `request` comes back in the answer.
    Start { request: u32, workspace: WorkspaceId, kind: String },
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
    /// A watched pane's subagents, sent when they change; `live` 0 once the last one reported.
    Subagents { pane: PaneId, subagents: Subagents },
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
    /// The `Send` with this `request` did not reach the agent in `pane`.
    SendFailed { pane: PaneId, request: u32, reason: String },
    /// Everything the harness accepts after a `/`, in the harness's own order:
    /// built-in commands first, then skills. Sent after `Fleet` and again when it changes;
    /// a harness with no list is never named.
    Commands { harness: Harness, commands: Vec<SlashCommand> },
    /// The host's running herdr sessions, by name, each with what it holds now.
    Sessions { sessions: Vec<SessionSummary> },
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

/// What the QR code carries, JSON inside base64url in `agentterminal://pair?d=`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairCode {
    pub v: u16,
    /// Display name of the host ("devbox").
    pub host: String,
    /// osewa server address, `ip:port`.
    pub addr: String,
    /// osewa server key (base64), pinned from the QR code.
    pub server_key: String,
    /// herdr session name.
    pub session: String,
    pub token: String,
    /// Unix seconds after which the token is refused.
    pub expires: i64,
    /// HTTPS URL the phone posts `PairRequest` to.
    pub pair_url: String,
    pub gateway_port: u16,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairRequest {
    pub token: String,
    pub device_name: String,
    /// The phone's Ed25519 public key, base64 of the raw 32 bytes (osewa_public_key).
    pub key: String,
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
    fn round_trips_every_message_shape() {
        let msgs = vec![
            ServerMsg::Welcome {
                proto: PROTO_VERSION,
                host: "devbox".into(),
                session: "pi".into(),
                mirror_argv: vec!["agent-terminal-host".into(), "mirror".into(), "{pane}".into()],
                launchers: vec![Launcher { kind: "hermes".into(), args: vec!["--tui".into()] }],
            },
            ServerMsg::Started { request: 3, pane: PaneId("w1:p4".into()) },
            ServerMsg::Working {
                pane: PaneId("w1:p1".into()),
                busy: Some(Busy {
                    verb: Some("musing…".into()),
                    elapsed: Some(28),
                    extras: vec!["opus 5.5".into(), "22% context".into()],
                }),
            },
            ServerMsg::Working { pane: PaneId("w1:p1".into()), busy: None },
            ServerMsg::Subagents {
                pane: PaneId("w1:p1".into()),
                subagents: Subagents {
                    live: 2,
                    shown: vec![Subagent { goal: "Lint the repo".into(), elapsed: Some(27), activity: Some("terminal".into()) }],
                },
            },
            ServerMsg::Asked(Question {
                pane: PaneId("w1:p1".into()),
                episode: 8,
                text: "sudo password required".into(),
                kind: QuestionKind::Secret { need: "your sudo password".into(), lines: vec!["🔐 sudo password required".into()] },
            }),
            ServerMsg::Received { name: format!("{}.jpg", "ab".repeat(32)), bytes: 196_608 },
            ServerMsg::UploadFailed { name: format!("{}.jpg", "ab".repeat(32)), reason: "arrived damaged".into() },
            ServerMsg::SendFailed { pane: PaneId("w1:p1".into()), request: 5, reason: "stayed in the composer".into() },
            ServerMsg::StartFailed { request: 4, reason: "workspace w9 not found".into() },
            ServerMsg::Terminated { request: 5, pane: PaneId("w1:p4".into()) },
            ServerMsg::TerminateFailed { request: 6, reason: "w1:p2 is a shell, not an agent".into() },
            ServerMsg::WorkspaceCreated { request: 7, workspace: WorkspaceId("w9".into()) },
            ServerMsg::CreateWorkspaceFailed { request: 8, reason: "no folder ~/workspace/nope on devbox".into() },
            ServerMsg::WorktreeCreated { request: 9, workspace: WorkspaceId("w12".into()), pane: Some(PaneId("w12:p1".into())), start_failed: None },
            ServerMsg::WorktreeCreated { request: 10, workspace: WorkspaceId("w13".into()), pane: None, start_failed: Some("hermes did not start".into()) },
            ServerMsg::CreateWorktreeFailed { request: 11, reason: "fatal: invalid reference: nope".into() },
            ServerMsg::Commands {
                harness: Harness::Hermes,
                commands: vec![
                    SlashCommand { name: "compress".into(), description: "Compress conversation context".into(), kind: SlashKind::Command },
                    SlashCommand { name: "how".into(), description: "Explain how code works".into(), kind: SlashKind::Skill },
                ],
            },
            ServerMsg::Asked(Question {
                pane: PaneId("w1:p1".into()),
                episode: 7,
                text: "Run git push?".into(),
                kind: QuestionKind::Choose { options: vec!["once".into(), "deny".into()] },
            }),
            ServerMsg::Turns {
                pane: PaneId("w1:p1".into()),
                from: 0,
                turns: vec![Turn::Agent { text: "**hi**".into(), complete: true }],
            },
            ServerMsg::Sessions {
                sessions: vec![
                    SessionSummary { name: "pi".into(), workspaces: 6, agents: 7, blocked: 1 },
                    SessionSummary { name: "at-voice-lab".into(), workspaces: 2, agents: 0, blocked: 0 },
                ],
            },
        ];
        for m in msgs {
            let line = encode_line(&m).expect("encode");
            assert!(line.ends_with('\n') && !line[..line.len() - 1].contains('\n'));
            assert_eq!(decode_line::<ServerMsg>(&line).expect("decode"), m);
        }
        let a = ClientMsg::Answer { pane: PaneId("w1:p1".into()), episode: 7, answer: Answer::Pick(1) };
        assert_eq!(decode_line::<ClientMsg>(&encode_line(&a).expect("encode")).expect("decode"), a);
        let start = ClientMsg::Start { request: 3, workspace: WorkspaceId("w1".into()), kind: "hermes".into() };
        assert_eq!(decode_line::<ClientMsg>(&encode_line(&start).expect("encode")).expect("decode"), start);
        let stop = ClientMsg::Stop { pane: PaneId("w1:p1".into()) };
        assert_eq!(decode_line::<ClientMsg>(&encode_line(&stop).expect("encode")).expect("decode"), stop);
        let terminate = ClientMsg::Terminate { request: 5, pane: PaneId("w1:p4".into()) };
        assert_eq!(decode_line::<ClientMsg>(&encode_line(&terminate).expect("encode")).expect("decode"), terminate);
        for create in [
            ClientMsg::CreateWorkspace { request: 6, cwd: "~/workspace/agent-lab".into(), label: Some("lab".into()) },
            ClientMsg::CreateWorkspace { request: 7, cwd: "/srv/x".into(), label: None },
        ] {
            assert_eq!(decode_line::<ClientMsg>(&encode_line(&create).expect("encode")).expect("decode"), create);
        }
        for worktree in [
            ClientMsg::CreateWorktree {
                request: 8,
                workspace: WorkspaceId("w1".into()),
                branch: "feat/sms".into(),
                base: Some("main".into()),
                start: Some("hermes".into()),
            },
            ClientMsg::CreateWorktree { request: 9, workspace: WorkspaceId("w1".into()), branch: "fix".into(), base: None, start: None },
        ] {
            assert_eq!(decode_line::<ClientMsg>(&encode_line(&worktree).expect("encode")).expect("decode"), worktree);
        }
        let bare: ClientMsg = decode_line(r#"{"type":"create_workspace","request":1,"cwd":"~/a"}"#).expect("decode");
        assert_eq!(bare, ClientMsg::CreateWorkspace { request: 1, cwd: "~/a".into(), label: None });
        let name = format!("{}.jpg", "ab".repeat(32));
        let upload = ClientMsg::Upload { name: name.clone(), offset: 0, data: "AAEC".into(), last: true };
        assert_eq!(decode_line::<ClientMsg>(&encode_line(&upload).expect("encode")).expect("decode"), upload);
        let send = ClientMsg::Send { pane: PaneId("w1:p1".into()), text: "look".into(), media: vec![name], request: Some(7) };
        assert_eq!(decode_line::<ClientMsg>(&encode_line(&send).expect("encode")).expect("decode"), send);
        for hello in [
            ClientMsg::Hello { proto: PROTO_VERSION, client: "phone".into(), session: Some("at-voice-lab".into()) },
            ClientMsg::ListSessions,
        ] {
            assert_eq!(decode_line::<ClientMsg>(&encode_line(&hello).expect("encode")).expect("decode"), hello);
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
        let send = ClientMsg::Send { pane: PaneId("w1:p1".into()), text: "hi".into(), media: vec![], request: None };
        assert_eq!(encode_line(&send).expect("encode"), "{\"type\":\"send\",\"pane\":\"w1:p1\",\"text\":\"hi\"}\n");
        let old: ClientMsg = decode_line(r#"{"type":"send","pane":"w1:p1","text":"hi"}"#).expect("decode");
        assert_eq!(old, send);
        let you: Turn = serde_json::from_str(r#"{"kind":"you","text":"hi","at":1,"answered":false}"#).expect("decode");
        assert_eq!(you, Turn::You { text: "hi".into(), at: Some(1), answered: false, queued: false, media: vec![] });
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
    fn an_older_welcome_and_workspace_still_decode() {
        let welcome = r#"{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":[]}"#;
        let ServerMsg::Welcome { launchers, .. } = decode_line(welcome).expect("decode") else { panic!("not a welcome") };
        assert!(launchers.is_empty());
        let ws = r#"{"id":"w1","label":"at","repo":null,"linked_worktree":false,"panes":[]}"#;
        let ws: Workspace = serde_json::from_str(ws).expect("decode");
        assert_eq!(ws.path, None);
    }
}
