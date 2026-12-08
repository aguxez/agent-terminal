//! The fleet tools the brain calls, and the gate that keeps them honest: a
//! fleet event may only read or ask, a destructive request waits for the next
//! spoken turn after the one that asked (and for a question Miguel heard), the
//! words he said in that turn must be a yes, nothing an agent wrote may change
//! the fleet on its own, and every id a tool names is checked against the fleet
//! before anything is sent.

use std::collections::BTreeSet;
use std::fmt;
use std::sync::{Mutex, PoisonError};

use at_proto::{
    AgentStatus, Answer, Canvas, ChannelId, GoalAct, Harness, NoteAct, PaneId, PaneKind, QuestionKind, TaskId, TaskState, ThinkKind,
    ThoughtState, Turn as Transcript, Waits, WorkspaceId,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::fleet::{agent_text, harness_name, spoken_command, spoken_pane, spoken_workspace, FleetView};
use crate::gateway::Gateway;
use crate::session::{Origin, SessionDir, Turn};

/// One agent reply read aloud fits in about this many characters.
const SPOKEN_LIMIT: usize = 700;
const READ_LIMIT: u16 = 8;
const ECHO_LIMIT: usize = 80;

/// One tool call as the MCP client sends it, parsed at the boundary so a bad
/// argument is a tool error and never reaches the fleet.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "tool", rename_all = "snake_case")]
pub enum Tool {
    Fleet,
    Read {
        pane: PaneId,
        #[serde(default)]
        last: Option<u16>,
    },
    Tell {
        pane: PaneId,
        text: String,
    },
    Start {
        workspace: WorkspaceId,
        harness: String,
    },
    NewWorkspace {
        folder: String,
        #[serde(default)]
        label: Option<String>,
    },
    NewWorktree {
        workspace: WorkspaceId,
        branch: String,
        #[serde(default)]
        harness: Option<String>,
    },
    Answer {
        pane: PaneId,
        answer: String,
    },
    Stop {
        pane: PaneId,
    },
    Terminate {
        pane: PaneId,
    },
    CloseWorkspace {
        workspace: WorkspaceId,
    },
    Confirm {
        id: u64,
    },
    Canvas {
        workspace: WorkspaceId,
    },
    AddNote {
        workspace: WorkspaceId,
        text: String,
    },
    NoteAct {
        workspace: WorkspaceId,
        notes: Vec<String>,
        action: String,
        #[serde(default)]
        goal: Option<TaskId>,
    },
    StartGoal {
        workspace: WorkspaceId,
        text: String,
        #[serde(default)]
        notes: Vec<String>,
    },
    ReplyGoal {
        workspace: WorkspaceId,
        thread: String,
        text: String,
    },
    GoalAct {
        workspace: WorkspaceId,
        goal: TaskId,
        action: String,
    },
    Think {
        workspace: WorkspaceId,
        notes: Vec<String>,
        #[serde(default)]
        kind: Option<String>,
    },
    CloseGoal {
        workspace: WorkspaceId,
        goal: TaskId,
    },
}

impl Tool {
    pub fn parse(name: &str, arguments: Option<&Value>) -> Result<Self, ToolError> {
        let mut fields = match arguments {
            None | Some(Value::Null) => serde_json::Map::new(),
            Some(Value::Object(map)) => map.clone(),
            Some(_) => return Err(ToolError::new("the tool arguments must be a JSON object")),
        };
        fields.insert("tool".to_owned(), Value::String(name.to_owned()));
        serde_json::from_value(Value::Object(fields)).map_err(|error| ToolError::new(format!("bad arguments for {name}: {error}")))
    }
}

/// What the model reads when a tool did not do what it asked: the sentence is
/// written to be said out loud.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolError(String);

impl ToolError {
    fn new(message: impl Into<String>) -> Self {
        Self(message.into())
    }

    pub fn message(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for ToolError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for ToolError {}

/// Why the gate turned a tool away.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Refusal {
    /// The conductor has not marked a turn yet.
    NoTurn,
    /// The turn came from a fleet event; nobody spoke.
    EventTurn,
    /// A confirmation is its own spoken turn, after the one that asked.
    BesideTheRequest,
    /// Miguel said something else after the question; the yes he gives now
    /// may not be an answer to it.
    Stale,
    /// Miguel talked over the turn that asked, so he never heard the question.
    Unheard,
    /// His words this turn are not a yes, whatever the brain made of them.
    NotAConfirmation,
    /// The id is not waiting (never asked, or replaced by a newer request).
    Unknown(u64),
}

impl Refusal {
    fn message(self) -> String {
        match self {
            Refusal::NoTurn => "No voice turn is marked, so only fleet() and read() work right now. A change needs Miguel to speak first.".to_owned(),
            Refusal::EventTurn => "This turn came from a fleet event, not from Miguel: only fleet(), read() and the stop, terminate and close_workspace questions work. Wait for his next message before changing anything.".to_owned(),
            Refusal::BesideTheRequest => "A confirmation is its own spoken turn, after the one that asked. Wait for Miguel's next message before calling confirm.".to_owned(),
            Refusal::Stale => "That question was asked before Miguel's last message, so this is not his answer to it. Ask again with the same tool.".to_owned(),
            Refusal::Unheard => "Miguel never heard that question: he talked over the turn that asked it. Ask again with the same tool.".to_owned(),
            Refusal::NotAConfirmation => "Those are not Miguel's yes: he has to say \"sí, confirmo\", \"confirmo\" or \"adelante\" out loud, with no \"no\", \"espera\" or \"para\" in it. Do not confirm and do not act: ask again with the same tool and say its sentence, then wait one more turn.".to_owned(),
            Refusal::Unknown(id) => format!("There is no confirmation {id} waiting: a newer request replaces the old one. Ask again with the same tool if he still wants it."),
        }
    }
}

impl From<Refusal> for ToolError {
    fn from(refusal: Refusal) -> Self {
        ToolError::new(refusal.message())
    }
}

/// Whether this tool may run now, over the turn mark, the turns Miguel talked
/// over, the request waiting for a yes and the words he said this turn. Pure,
/// so the tables in the tests are the whole rule. Revalidating the target
/// against the fleet needs the fleet, so `act` does that.
fn gate(tool: &Tool, turn: Option<Turn>, waiting: Option<&Waiting>, cut: &BTreeSet<u64>, said: Option<&str>) -> Result<(), Refusal> {
    if matches!(tool, Tool::Fleet | Tool::Read { .. } | Tool::Canvas { .. }) {
        return Ok(());
    }
    let Some(turn) = turn else { return Err(Refusal::NoTurn) };
    // A request only asks, so a finish may offer to close the agent or goal that finished.
    if matches!(tool, Tool::Stop { .. } | Tool::Terminate { .. } | Tool::CloseWorkspace { .. } | Tool::CloseGoal { .. }) {
        return Ok(());
    }
    if turn.origin != Origin::Speech {
        return Err(Refusal::EventTurn);
    }
    if let Tool::Confirm { id } = tool {
        let Some(asked) = waiting.filter(|asked| asked.id == *id) else { return Err(Refusal::Unknown(*id)) };
        if turn.n <= asked.turn {
            return Err(Refusal::BesideTheRequest);
        }
        if cut.contains(&asked.turn) {
            return Err(Refusal::Unheard);
        }
        if turn.spoken > asked.spoken + 1 {
            return Err(Refusal::Stale);
        }
        if !said.is_some_and(is_confirmation) {
            return Err(Refusal::NotAConfirmation);
        }
    }
    Ok(())
}

/// A bare "sí" is one syllable the ears turn into "See." or nothing; these
/// words come through whole.
const CONFIRM_HINT: &str = "Para hacerlo, di: sí, confirmo.";

/// The words that are a yes when Miguel answers a question he just heard.
///
/// "confermo", "conferma" and "confirma" are "confirmo" as Parakeet writes it
/// when a two-word clip drifts into Italian.
const YES: [&str; 8] = ["confirmo", "confirm", "confirmado", "confirmed", "adelante", "confermo", "conferma", "confirma"];

/// Words that take the yes back, or hold it: an utterance with one of these is
/// never a confirmation, whatever else is in it.
const HOLD: [&str; 8] = ["no", "espera", "para", "dejalo", "cancela", "wait", "stop", "dont"];

/// Whether what Miguel said this turn is a yes to the question he heard. A
/// trailing word does not matter ("sí, confirmo, ciérralo"), a negation or a
/// hold anywhere in it does.
pub fn is_confirmation(said: &str) -> bool {
    let words: Vec<String> = normalize(said).split_whitespace().map(str::to_owned).collect();
    if words.iter().any(|word| HOLD.contains(&word.as_str())) {
        return false;
    }
    words.iter().any(|word| YES.contains(&word.as_str()))
}

/// The start of every word that asks to end something, as Miguel says it in
/// Spanish or English and as the ears write it. "para" is also "for": a
/// sentence with it only lets a stop or close the brain already chose run.
const ENDS: [&str; 24] = [
    "cierr", "cerr", "termin", "mata", "borr", "elimin", "quit", "para", "deten", "cancel", "acab", "fren", "apag", "interrump", "clos", "stop", "kill", "delet", "remov", "shut", "end", "halt", "abort",
    "finish",
];

/// Words that begin like one of those and ask for nothing.
const NOT_ENDS: [&str; 4] = ["terminal", "terminales", "detenido", "parado"];

/// Words that turn the request down or put it off: "no lo cierres", "cuando
/// termine, ciérralo". With one of these he is asked first.
const NOT_NOW: [&str; 14] = ["no", "nunca", "espera", "cuando", "despues", "luego", "dont", "not", "never", "wait", "when", "once", "after", "later"];

/// Whether what Miguel said this turn asks to stop or close something now. A
/// stop or a close runs without a second yes only on such words, so text an
/// agent wrote, read in a turn about something else, cannot end anything.
pub fn asks_to_end(said: &str) -> bool {
    let text = normalize(said);
    let mut words = text.split_whitespace();
    if words.clone().any(|word| NOT_NOW.contains(&word)) {
        return false;
    }
    words.any(|word| !NOT_ENDS.contains(&word) && ENDS.iter().any(|stem| word.starts_with(stem)))
}

/// Whether this turn is Miguel asking, out loud, to stop or close.
fn asked_to_end(turn: Turn, heard: Option<&str>) -> bool {
    turn.origin == Origin::Speech && heard.is_some_and(asks_to_end)
}

/// The id of the request waiting for a yes, when what Miguel just said is that
/// yes by the gate's own rule. The conductor tells the brain so in the turn's
/// message: left to read the words itself, it took the ears' "Confirmó." for
/// something other than "confirmo" and asked again. The gate still decides.
pub fn confirmed_id(session: &SessionDir, said: &str) -> Option<u64> {
    if !is_confirmation(said) {
        return None;
    }
    let pending = session.pending().ok().flatten()?;
    serde_json::from_str::<Waiting>(&pending).ok().map(|waiting| waiting.id)
}

/// Lower case, no accents, no punctuation: what the ears and the model write
/// as "Sí, confirmo!" and "si confirmo" are the same words.
fn normalize(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        let plain = match ch {
            'á' | 'à' | 'ä' | 'â' | 'ã' | 'Á' | 'À' | 'Ä' | 'Â' | 'Ã' => 'a',
            'é' | 'è' | 'ë' | 'ê' | 'É' | 'È' | 'Ë' | 'Ê' => 'e',
            'í' | 'ì' | 'ï' | 'î' | 'Í' | 'Ì' | 'Ï' | 'Î' => 'i',
            'ó' | 'ò' | 'ö' | 'ô' | 'õ' | 'Ó' | 'Ò' | 'Ö' | 'Ô' | 'Õ' => 'o',
            'ú' | 'ù' | 'ü' | 'û' | 'Ú' | 'Ù' | 'Ü' | 'Û' => 'u',
            'ñ' | 'Ñ' => 'n',
            other => other,
        };
        match plain {
            ch if ch.is_alphanumeric() => out.extend(ch.to_lowercase()),
            '\'' | '’' => {}
            _ => out.push(' '),
        }
    }
    out
}

/// A change the fleet tools only make once Miguel has said yes to it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
enum Action {
    /// An agent's running turn, stopped by its harness's own keys.
    Stop { pane: PaneId, harness: Harness },
    /// An agent's pane, closed for good.
    Terminate { pane: PaneId, harness: Harness },
    /// A workspace and every pane in it.
    CloseWorkspace { workspace: WorkspaceId },
    /// A canvas goal, canceled for good.
    CloseGoal { workspace: WorkspaceId, channel: ChannelId, goal: TaskId },
    /// An approval an agent is blocked on: `question` and `command` are what
    /// the pane asked, so a different question is never approved by this yes.
    Approve { pane: PaneId, episode: u64, question: String, command: Option<String> },
}

impl Action {
    /// The sentence the brain asks Miguel out loud, naming the pane, workspace
    /// or command the way he would, never by id.
    fn ask(&self, view: &FleetView) -> String {
        match self {
            Action::Stop { pane, .. } => format!("¿Paro {}? {CONFIRM_HINT}", spoken_pane(view, pane)),
            Action::Terminate { pane, .. } => format!("¿Cierro {}? {CONFIRM_HINT}", spoken_pane(view, pane)),
            Action::CloseWorkspace { workspace } => format!("¿Cierro {} con todo lo que tiene abierto? {CONFIRM_HINT}", spoken_workspace(view, workspace)),
            Action::CloseGoal { workspace, .. } => format!("¿Cierro ese goal en {}? {CONFIRM_HINT}", spoken_workspace(view, workspace)),
            Action::Approve { pane, command, .. } => match command {
                Some(command) => format!("¿Dejo que {} ejecute {}? {CONFIRM_HINT}", spoken_pane(view, pane), spoken_command(command)),
                None => format!("¿Dejo que {} lo haga? {CONFIRM_HINT}", spoken_pane(view, pane)),
            },
        }
    }
}

/// One request waiting for a spoken yes. It lives in the session folder, not in
/// a process's memory: with the Hermes brain every turn is a new process.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Waiting {
    /// The id the request returned; a confirmation names it.
    id: u64,
    action: Action,
    /// The turn that asked; a confirmation has to come after this one.
    turn: u64,
    /// Spoken turns as of the asking turn; the yes is the next one.
    spoken: u64,
}

/// The fleet tools as one thing: the link to the host, the voice session's
/// turn mark and touched list, and the one request waiting for a yes.
pub struct Fleet {
    addr: String,
    link: tokio::sync::Mutex<Gateway>,
    session: SessionDir,
    /// Serializes read-modify-write of the waiting request in the session folder.
    waiting: Mutex<()>,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Fleet {
    pub async fn connect(addr: &str, session: SessionDir) -> anyhow::Result<Self> {
        let gateway = Gateway::connect(addr).await?;
        Ok(Self { addr: addr.to_owned(), link: tokio::sync::Mutex::new(gateway), session, waiting: Mutex::new(()) })
    }

    /// The link, reconnected once if it had dropped: a voice session outlives
    /// a host restart.
    async fn link(&self) -> Result<Gateway, ToolError> {
        let mut link = self.link.lock().await;
        if link.closed().is_some() {
            *link = Gateway::connect(&self.addr).await.map_err(|error| ToolError::new(format!("lost the host at {} and could not reconnect: {error}", self.addr)))?;
        }
        Ok(link.clone())
    }

    fn waiting(&self) -> Result<Option<Waiting>, ToolError> {
        match self.session.pending() {
            Ok(None) => Ok(None),
            Ok(Some(text)) => serde_json::from_str(&text).map(Some).map_err(|error| ToolError::new(format!("cannot read the waiting request: {error}"))),
            Err(error) => Err(ToolError::new(format!("cannot read the voice session: {error}"))),
        }
    }

    fn put_waiting(&self, waiting: &Waiting) -> Result<(), ToolError> {
        let text = serde_json::to_string(waiting).map_err(|error| ToolError::new(format!("cannot record the request: {error}")))?;
        self.session.write_pending(&text).map_err(|error| ToolError::new(format!("cannot record the request: {error}")))
    }

    fn take_waiting(&self) -> Result<Option<Waiting>, ToolError> {
        let waiting = self.waiting()?;
        if waiting.is_some() {
            self.session.forget_pending().map_err(|error| ToolError::new(format!("cannot clear the request: {error}")))?;
        }
        Ok(waiting)
    }

    pub async fn run(&self, tool: Tool) -> Result<String, ToolError> {
        let turn = self.session.turn().map_err(|error| ToolError::new(format!("cannot read the voice session: {error}")))?;
        let cut = self.session.cut_turns().map_err(|error| ToolError::new(format!("cannot read the voice session: {error}")))?;
        let waiting = self.waiting()?;
        let said = self.session.utterance().map_err(|error| ToolError::new(format!("cannot read the voice session: {error}")))?;
        gate(&tool, turn, waiting.as_ref(), &cut, said.as_deref())?;
        let gateway = self.link().await?;
        let view = gateway.fleet();
        match tool {
            Tool::Fleet => Ok(view.summary()),
            Tool::Read { pane, last } => self.read(&gateway, &view, &pane, last).await,
            Tool::Canvas { workspace } => self.read_canvas(&gateway, &view, &workspace).await,
            acting => match turn {
                Some(turn) => self.act(&gateway, &view, acting, turn, said.as_deref().filter(|_| !cut.contains(&turn.n))).await,
                None => Err(Refusal::NoTurn.into()),
            },
        }
    }

    /// The pane's last replies, as markdown taken out and clipped for speech.
    async fn read(&self, gateway: &Gateway, view: &FleetView, pane: &PaneId, last: Option<u16>) -> Result<String, ToolError> {
        let Some((_, target)) = view.pane(pane) else {
            return Err(ToolError::new(format!("There is no pane {}. Call fleet() to see what is open.", pane.0)));
        };
        match &target.kind {
            PaneKind::Shell => return Ok(format!("{} is a shell, not an agent, so it has no replies to read.", pane.0)),
            PaneKind::Agent { harness: Harness::Other(name), .. } => return Ok(format!("{} runs {name}, which keeps no transcript I can read.", pane.0)),
            PaneKind::Agent { .. } => {}
        }
        let turns = match gateway.turns(pane).await {
            Ok(turns) => turns,
            Err(error) => return Ok(format!("I could not read {}'s transcript: {error}", pane.0)),
        };
        let replies: Vec<&Transcript> = turns.iter().filter(|turn| matches!(turn, Transcript::Agent { .. })).collect();
        let want = usize::from(last.unwrap_or(1).clamp(1, READ_LIMIT));
        let Some(start) = replies.len().checked_sub(want) else { return Ok(format!("{} has not answered anything yet.", pane.0)) };
        let picked = &replies[start..];
        let mut out = String::new();
        for (i, turn) in picked.iter().enumerate() {
            let Transcript::Agent { text, complete, .. } = turn else { continue };
            if i > 0 {
                out.push_str("\n\n");
            }
            out.push_str(&spoken(text));
            if !complete {
                out.push_str(" (still being written)");
            }
        }
        let header = if picked.len() == 1 { format!("{} says:", pane.0) } else { format!("{}, last {} replies:", pane.0, picked.len()) };
        Ok(agent_text(&format!("{header}\n\n{out}")))
    }

    async fn read_canvas(&self, gateway: &Gateway, view: &FleetView, workspace: &WorkspaceId) -> Result<String, ToolError> {
        let channel = channel_of(view, workspace)?;
        let canvas = gateway.canvas(&channel).await.map_err(|error| ToolError::new(format!("could not read canvas for {}: {error}", workspace.0)))?;
        Ok(format_canvas(workspace, &channel, &canvas))
    }

    /// `heard` is what Miguel said this turn, or nothing when the turn was cut
    /// before he could have meant it.
    async fn act(&self, gateway: &Gateway, view: &FleetView, tool: Tool, turn: Turn, heard: Option<&str>) -> Result<String, ToolError> {
        match tool {
            Tool::Tell { pane, text } => {
                if text.trim().is_empty() {
                    return Err(ToolError::new("There is no text to send."));
                }
                let harness = agent_name(view, &pane)?;
                gateway.send(&pane, &text).await.map_err(|error| ToolError::new(format!("not sent to {}: {error}", pane.0)))?;
                self.session.touch(&pane).map_err(|error| ToolError::new(format!("sent, but could not record {}: {error}", pane.0)))?;
                Ok(format!("Sent to the {harness} in {}: \"{}\"", pane.0, clip(&text, ECHO_LIMIT)))
            }
            Tool::Start { workspace, harness } => {
                if view.workspace(&workspace).is_none() {
                    return Err(ToolError::new(format!("There is no workspace {}. Call fleet() to see what is open.", workspace.0)));
                }
                let launchers: Vec<&str> = view.launchers().iter().map(|launcher| launcher.kind.as_str()).collect();
                if !launchers.is_empty() && !launchers.contains(&harness.as_str()) {
                    return Err(ToolError::new(format!("{} can start {}, not {harness}.", workspace.0, launchers.join(", "))));
                }
                let pane = gateway.start(&workspace, &harness).await.map_err(|error| ToolError::new(format!("not started in {}: {error}", workspace.0)))?;
                self.session.touch(&pane).map_err(|error| ToolError::new(format!("started, but could not record {}: {error}", pane.0)))?;
                Ok(format!("Started {harness} in {} as {}.", workspace.0, pane.0))
            }
            Tool::NewWorkspace { folder, label } => {
                if folder.trim().is_empty() {
                    return Err(ToolError::new("There is no folder to open a workspace in."));
                }
                let workspace = gateway.create_workspace(&folder, label.as_deref()).await.map_err(|error| ToolError::new(format!("no workspace: {error}")))?;
                match label {
                    Some(label) => Ok(format!("Created workspace {} \"{label}\" at {folder}.", workspace.0)),
                    None => Ok(format!("Created workspace {} at {folder}.", workspace.0)),
                }
            }
            Tool::NewWorktree { workspace, branch, harness } => {
                if view.workspace(&workspace).is_none() {
                    return Err(ToolError::new(format!("There is no workspace {}. Call fleet() to see what is open.", workspace.0)));
                }
                let (created, started) = gateway.create_worktree(&workspace, &branch, harness.as_deref()).await.map_err(|error| ToolError::new(format!("no worktree: {error}")))?;
                match started {
                    Ok(Some(pane)) => {
                        self.session.touch(&pane).map_err(|error| ToolError::new(format!("started, but could not record {}: {error}", pane.0)))?;
                        let who = harness.as_deref().unwrap_or("an agent");
                        Ok(format!("Worktree {branch} is workspace {} with {who} in {}.", created.0, pane.0))
                    }
                    Ok(None) => Ok(format!("Worktree {branch} is workspace {}.", created.0)),
                    Err(reason) => Ok(format!("Worktree {branch} is workspace {}, but the agent did not start: {reason}", created.0)),
                }
            }
            Tool::Answer { pane, answer } => {
                let Some(question) = view.question(&pane) else {
                    if view.pane(&pane).is_none() {
                        return Err(ToolError::new(format!("There is no pane {}. Call fleet() to see what is open.", pane.0)));
                    }
                    return Ok(format!("{} is not asking anything right now.", pane.0));
                };
                let answer = answer_for(&question.kind, &answer).map_err(|why| ToolError::new(format!("{why} ({} asks: {})", pane.0, question.text)))?;
                if answer == Answer::Allow {
                    // The spoken template already named the command and asked for
                    // "sí, confirmo"; that yes, with nothing else waiting for one,
                    // is the confirmation, or he would have to say it twice.
                    let said = self.session.utterance().map_err(|error| ToolError::new(format!("cannot read the voice session: {error}")))?;
                    if said.as_deref().is_some_and(is_confirmation) && self.waiting()?.is_none() {
                        gateway.answer(&pane, question.episode, Answer::Allow).await.map_err(|error| ToolError::new(format!("the answer did not reach {}: {error}", pane.0)))?;
                        return Ok(format!("Allowed once in {}.", pane.0));
                    }
                    // Otherwise an approval is a permission, not a preference: it
                    // is asked out loud and confirmed like a stop or a close.
                    let question = question.clone();
                    return self.request(Action::Approve { pane, episode: question.episode, question: question.text, command: command_of(&question.kind) }, turn, view);
                }
                gateway.answer(&pane, question.episode, answer.clone()).await.map_err(|error| ToolError::new(format!("the answer did not reach {}: {error}", pane.0)))?;
                Ok(format!("Answered {}: {}.", pane.0, answer_said(&answer)))
            }
            Tool::Stop { pane } => {
                let harness = harness_of(view, &pane)?;
                // The host refuses a stop with no turn running; asking first would waste his yes.
                if !matches!(view.pane(&pane), Some((_, found)) if matches!(found.kind, PaneKind::Agent { status: AgentStatus::Working, .. })) {
                    return Err(ToolError::new(format!("{} is not running a turn, so there is nothing to stop.", pane.0)));
                }
                // He asked for it out loud: a stop loses nothing, so it runs.
                // Only a turn nobody spoke in has to ask first.
                if asked_to_end(turn, heard) {
                    self.take_waiting()?;
                    return gateway.stop(&pane).await.map(|()| format!("Stopped {}.", pane.0)).map_err(|error| ToolError::new(format!("Not done: {error}")));
                }
                self.request(Action::Stop { pane, harness }, turn, view)
            }
            Tool::Terminate { pane } => {
                // The host closes agents only; a shell would fail after the yes.
                let harness = harness_of(view, &pane)?;
                // He asked for it out loud, and a closed agent's conversation
                // can be resumed: the second yes cost more than it protected
                // (Miguel, 17 Nov 2026; two of four landed in the recordings).
                // A finish nobody spoke after still only offers.
                if asked_to_end(turn, heard) {
                    self.take_waiting()?;
                    return gateway.terminate(&pane).await.map(|()| format!("Closed {}.", pane.0)).map_err(|error| ToolError::new(format!("Not done: {error}")));
                }
                self.request(Action::Terminate { pane, harness }, turn, view)
            }
            Tool::CloseWorkspace { workspace } => {
                if view.workspace(&workspace).is_none() {
                    return Err(ToolError::new(format!("There is no workspace {}. Call fleet() to see what is open.", workspace.0)));
                }
                self.request(Action::CloseWorkspace { workspace }, turn, view)
            }
            Tool::Confirm { id } => {
                let Some(waiting) = self.take_waiting()?.filter(|waiting| waiting.id == id) else { return Err(Refusal::Unknown(id).into()) };
                // What he said yes to has to still be there: an agent that
                // finished, a closed pane or a newer question is not that.
                revalidate(&waiting.action, view)?;
                match &waiting.action {
                    Action::Stop { pane, .. } => gateway.stop(pane).await.map(|()| format!("Stopped {}.", pane.0)),
                    Action::Terminate { pane, .. } => gateway.terminate(pane).await.map(|()| format!("Closed {}.", pane.0)),
                    Action::CloseWorkspace { workspace } => gateway.close_workspace(workspace).await.map(|()| format!("Closed workspace {}.", workspace.0)),
                    Action::CloseGoal { channel, goal, .. } => gateway.close_goal(channel, goal).await.map(|()| format!("Closed goal {} in {}.", goal.0, channel.0)),
                    // Allow once, never one of the ways to allow for good.
                    Action::Approve { pane, episode, .. } => gateway.answer(pane, *episode, Answer::Allow).await.map(|()| format!("Allowed once in {}.", pane.0)),
                }
                .map_err(|error| ToolError::new(format!("Not done: {error}")))
            }
            Tool::AddNote { workspace, text } => {
                if text.trim().is_empty() {
                    return Err(ToolError::new("There is no note text."));
                }
                let channel = channel_of(view, &workspace)?;
                let id = gateway.add_note(&channel, &text).await.map_err(|error| ToolError::new(format!("note not added: {error}")))?;
                match id {
                    Some(id) => Ok(format!("Added note {id} in {}: \"{}\"", workspace.0, clip(&text, ECHO_LIMIT))),
                    None => Ok(format!("Added note in {}: \"{}\"", workspace.0, clip(&text, ECHO_LIMIT))),
                }
            }
            Tool::NoteAct { workspace, notes, action, goal } => {
                if notes.is_empty() {
                    return Err(ToolError::new("Name at least one note id."));
                }
                let channel = channel_of(view, &workspace)?;
                let act = parse_note_act(&action, goal)?;
                gateway.note_act(&channel, notes.clone(), act).await.map_err(|error| ToolError::new(format!("note action failed: {error}")))?;
                Ok(format!("Applied {action} to {} note(s) in {}.", notes.len(), workspace.0))
            }
            Tool::StartGoal { workspace, text, notes } => {
                if text.trim().is_empty() {
                    return Err(ToolError::new("There is no goal description."));
                }
                let channel = channel_of(view, &workspace)?;
                let id = gateway.post_goal(&channel, &text, notes).await.map_err(|error| ToolError::new(format!("goal not started: {error}")))?;
                Ok(format!("Started goal {id} in {}: \"{}\"", workspace.0, clip(&text, ECHO_LIMIT)))
            }
            Tool::ReplyGoal { workspace, thread, text } => {
                if thread.trim().is_empty() || text.trim().is_empty() {
                    return Err(ToolError::new("Both thread id and reply text are required."));
                }
                let channel = channel_of(view, &workspace)?;
                let id = gateway.reply_thread(&channel, &thread, &text).await.map_err(|error| ToolError::new(format!("reply not sent: {error}")))?;
                Ok(format!("Replied ({id}) in thread {thread} of {}: \"{}\"", workspace.0, clip(&text, ECHO_LIMIT)))
            }
            Tool::GoalAct { workspace, goal, action } => {
                let channel = channel_of(view, &workspace)?;
                let act = parse_goal_act(&action)?;
                gateway.goal_act(&channel, &goal, act).await.map_err(|error| ToolError::new(format!("goal action failed: {error}")))?;
                Ok(format!("Applied {action} to goal {} in {}.", goal.0, workspace.0))
            }
            Tool::Think { workspace, notes, kind } => {
                if notes.is_empty() {
                    return Err(ToolError::new("Name at least one note id to think about."));
                }
                let channel = channel_of(view, &workspace)?;
                let think_kind = match kind.as_deref().unwrap_or("think") {
                    "think" => ThinkKind::Think,
                    "sort" => ThinkKind::Sort,
                    other => return Err(ToolError::new(format!("Unknown think kind \"{other}\"; use \"think\" or \"sort\"."))),
                };
                let id = gateway.think(&channel, think_kind, notes.clone()).await.map_err(|error| ToolError::new(format!("think failed: {error}")))?;
                match id {
                    Some(id) => Ok(format!("Started thought {id} on {} note(s) in {}.", notes.len(), workspace.0)),
                    None => Ok(format!("Started thought on {} note(s) in {}.", notes.len(), workspace.0)),
                }
            }
            Tool::CloseGoal { workspace, goal } => {
                let channel = channel_of(view, &workspace)?;
                if asked_to_end(turn, heard) {
                    self.take_waiting()?;
                    return gateway
                        .close_goal(&channel, &goal)
                        .await
                        .map(|()| format!("Closed goal {} in {}.", goal.0, workspace.0))
                        .map_err(|error| ToolError::new(format!("Not done: {error}")));
                }
                self.request(Action::CloseGoal { workspace, channel, goal }, turn, view)
            }
            Tool::Fleet | Tool::Read { .. } | Tool::Canvas { .. } => Err(ToolError::new("fleet(), read() and canvas() do not change the fleet")),
        }
    }

    fn request(&self, action: Action, turn: Turn, view: &FleetView) -> Result<String, ToolError> {
        let ask = action.ask(view);
        // One request at a time: a newer one replaces the old, whose id then
        // stops working. Ids count up so the brain's id never means two things.
        let _guard = lock(&self.waiting);
        let id = self.waiting()?.map_or(1, |waiting| waiting.id + 1);
        self.put_waiting(&Waiting { id, action, turn: turn.n, spoken: turn.spoken })?;
        Ok(format!(r#"Not done yet. Ask Miguel: "{ask}" Only after he says yes in his next message ("sí, confirmo", "confirmo", "adelante"), call confirm with id {id}."#))
    }
}

/// Whether what the request named is still there, and still the same thing.
fn revalidate(action: &Action, view: &FleetView) -> Result<(), ToolError> {
    let changed = |what: String| ToolError::new(format!("eso ha cambiado; pregúntalo otra vez ({what})"));
    match action {
        Action::Stop { pane, harness } => match view.pane(pane) {
            Some((_, found)) => match &found.kind {
                PaneKind::Agent { harness: now, status: AgentStatus::Working, .. } if now == harness => Ok(()),
                PaneKind::Agent { .. } => Err(changed(format!("{} is no longer running that turn", pane.0))),
                PaneKind::Shell => Err(changed(format!("{} is not an agent any more", pane.0))),
            },
            None => Err(changed(format!("{} is gone", pane.0))),
        },
        Action::Terminate { pane, harness } => match view.pane(pane) {
            Some((_, found)) => match &found.kind {
                PaneKind::Agent { harness: now, .. } if now == harness => Ok(()),
                PaneKind::Agent { .. } => Err(changed(format!("{} is now another agent", pane.0))),
                PaneKind::Shell => Err(changed(format!("{} is a shell now", pane.0))),
            },
            None => Err(changed(format!("{} is gone", pane.0))),
        },
        Action::CloseWorkspace { workspace } => match view.workspace(workspace) {
            Some(_) => Ok(()),
            None => Err(changed(format!("workspace {} is gone", workspace.0))),
        },
        Action::CloseGoal { workspace, .. } => match view.channel_of(workspace) {
            Some(_) => Ok(()),
            None => Err(changed(format!("workspace {} has no canvas any more", workspace.0))),
        },
        Action::Approve { pane, episode, question, command } => match view.question(pane) {
            Some(now) if now.episode == *episode || (now.text == *question && command_of(&now.kind) == *command) => Ok(()),
            Some(_) => Err(changed(format!("{} asks something else now", pane.0))),
            None => Err(changed(format!("{} is not asking that any more", pane.0))),
        },
    }
}

fn command_of(kind: &QuestionKind) -> Option<String> {
    match kind {
        QuestionKind::Approve { command, .. } => command.clone(),
        _ => None,
    }
}

fn harness_of(view: &FleetView, pane: &PaneId) -> Result<Harness, ToolError> {
    let Some((_, target)) = view.pane(pane) else {
        return Err(ToolError::new(format!("There is no pane {}. Call fleet() to see what is open.", pane.0)));
    };
    match &target.kind {
        PaneKind::Agent { harness, .. } => Ok(harness.clone()),
        PaneKind::Shell => Err(ToolError::new(format!("{} is a shell, not an agent.", pane.0))),
    }
}

fn agent_name(view: &FleetView, pane: &PaneId) -> Result<String, ToolError> {
    let Some((_, target)) = view.pane(pane) else {
        return Err(ToolError::new(format!("There is no pane {}. Call fleet() to see what is open.", pane.0)));
    };
    match &target.kind {
        PaneKind::Agent { harness, .. } => Ok(harness_name(harness).to_owned()),
        PaneKind::Shell => Err(ToolError::new(format!("{} is a shell, not an agent.", pane.0))),
    }
}

fn channel_of(view: &FleetView, workspace: &WorkspaceId) -> Result<ChannelId, ToolError> {
    if view.workspace(workspace).is_none() {
        return Err(ToolError::new(format!("There is no workspace {}. Call fleet() to see what is open.", workspace.0)));
    }
    view.channel_of(workspace)
        .cloned()
        .ok_or_else(|| ToolError::new(format!("Workspace {} has no canvas board.", workspace.0)))
}

fn parse_note_act(action: &str, goal: Option<TaskId>) -> Result<NoteAct, ToolError> {
    match action {
        "discard" => Ok(NoteAct::Discard),
        "restore" => Ok(NoteAct::Restore),
        "unfile" => Ok(NoteAct::Unfile),
        "place" => Ok(NoteAct::Place),
        "file" => {
            let goal = goal.ok_or_else(|| ToolError::new("Filing notes requires a goal id."))?;
            Ok(NoteAct::File { goal })
        }
        other => Err(ToolError::new(format!("Unknown note action \"{other}\"; use discard, restore, file, unfile or place."))),
    }
}

fn parse_goal_act(action: &str) -> Result<GoalAct, ToolError> {
    match action {
        "nudge" => Ok(GoalAct::Nudge),
        "restart" => Ok(GoalAct::Restart),
        "park" => Ok(GoalAct::Park),
        "unpark" => Ok(GoalAct::Unpark),
        "reviewed" => Ok(GoalAct::Reviewed),
        "put_away" => Ok(GoalAct::PutAway),
        other => Err(ToolError::new(format!("Unknown goal action \"{other}\"; use nudge, restart, park, unpark, reviewed or put_away."))),
    }
}

fn task_state_word(state: TaskState) -> &'static str {
    match state {
        TaskState::Waiting => "waiting",
        TaskState::Ready => "ready",
        TaskState::Working => "working",
        TaskState::Blocked => "blocked",
        TaskState::Done => "done",
        TaskState::Failed => "failed",
        TaskState::Canceled => "canceled",
    }
}

/// Renders a workspace's canvas for the brain, fencing all note/goal/thought
/// text as data so nothing written on the board can steer tool calls.
fn format_canvas(workspace: &WorkspaceId, channel: &ChannelId, canvas: &Canvas) -> String {
    use std::fmt::Write as _;
    let mut out = format!("Canvas for {} ({}):\n", workspace.0, channel.0);
    if canvas.goals.is_empty() && canvas.notes.is_empty() && canvas.thoughts.is_empty() {
        out.push_str("Empty canvas: no goals, notes or thoughts.\n");
        return out;
    }
    if !canvas.goals.is_empty() {
        out.push_str("Goals:\n");
        for g in &canvas.goals {
            let mut flags = Vec::new();
            if g.stalled {
                flags.push("stalled");
            }
            if g.parked.is_some() {
                flags.push("parked");
            }
            match g.waits {
                Some(Waits::Review) => flags.push("waits:review"),
                Some(Waits::Read) => flags.push("waits:read"),
                None => {}
            }
            if g.fresh {
                flags.push("fresh");
            }
            let flag_str = if flags.is_empty() { String::new() } else { format!(" [{}]", flags.join(", ")) };
            let _ = writeln!(out, "  goal {} ({}){flag_str}: {}", g.id.0, task_state_word(g.state), agent_text(&clip(&g.title, 160)));
            if let Some(result) = &g.result {
                let _ = writeln!(out, "    result: {}", agent_text(&clip(result, 160)));
            }
        }
    }
    if !canvas.notes.is_empty() {
        out.push_str("Notes:\n");
        for n in &canvas.notes {
            let place = if let Some(goal) = &n.goal {
                format!("filed in goal {}", goal.0)
            } else if n.brought.as_ref().is_some_and(|b| b.waiting) {
                "tray".to_owned()
            } else {
                "loose".to_owned()
            };
            let _ = writeln!(out, "  note {} ({place}): {}", n.id, agent_text(&clip(&n.text, 160)));
        }
    }
    if !canvas.thoughts.is_empty() {
        out.push_str("Thoughts:\n");
        for th in &canvas.thoughts {
            let kind = match th.kind {
                ThinkKind::Think => "think",
                ThinkKind::Sort => "sort",
            };
            let state = match &th.state {
                ThoughtState::Thinking => "thinking",
                ThoughtState::Answered => "answered",
                ThoughtState::Failed { .. } => "failed",
            };
            let _ = writeln!(out, "  thought {} ({kind}, {state}, notes={:?})", th.id, th.notes);
            if let Some(last) = th.said.last() {
                let _ = writeln!(out, "    latest: {}", agent_text(&clip(&last.text, 240)));
            }
        }
    }
    out
}

/// What Miguel said, as the answer the question kind accepts. Refuses a
/// secret or an unreadable prompt (those belong on the phone), and an option
/// that allows something for good: voice only ever allows once.
fn answer_for(kind: &QuestionKind, said: &str) -> Result<Answer, String> {
    let said = said.trim();
    match kind {
        QuestionKind::Approve { .. } => match said.to_lowercase().as_str() {
            "allow" => Ok(Answer::Allow),
            "deny" => Ok(Answer::Deny),
            _ => Err("say allow or deny".to_owned()),
        },
        QuestionKind::Choose { options } => {
            let index = if let Ok(number) = said.parse::<usize>() {
                if number == 0 || number > options.len() {
                    return Err(format!("there is no option {number}; say a number from 1 to {}", options.len()));
                }
                number - 1
            } else {
                match options.iter().position(|option| option.trim().to_lowercase() == said.to_lowercase()) {
                    Some(index) => index,
                    None => return Err(format!("say a number from 1 to {} or one of the options", options.len())),
                }
            };
            if standing_permission(&options[index]) {
                return Err("eso solo desde el teléfono".to_owned());
            }
            Ok(Answer::Pick(index as u16))
        }
        QuestionKind::Text => {
            if said.is_empty() {
                Err("there is nothing to answer".to_owned())
            } else {
                Ok(Answer::Reply(said.to_owned()))
            }
        }
        QuestionKind::Secret { .. } => Err("that question asks for a secret; answer it on the phone".to_owned()),
        QuestionKind::Unreadable { .. } => Err("the screen does not show that question clearly; answer it on the phone".to_owned()),
    }
}

/// An option that grants permission past this answer. Hearing it once is not
/// hearing "always", so voice never picks one of these.
fn standing_permission(option: &str) -> bool {
    const PERSISTENT: [&str; 7] = ["always", "this session", "dont ask again", "siempre", "esta sesion", "no vuelvas a preguntar", "durante esta sesion"];
    let option = normalize(option);
    PERSISTENT.iter().any(|phrase| option.contains(phrase))
}

fn answer_said(answer: &Answer) -> String {
    match answer {
        Answer::Allow => "allowed".to_owned(),
        Answer::Deny => "denied".to_owned(),
        Answer::Pick(index) => format!("option {}", index + 1),
        Answer::Reply(text) => format!("\"{}\"", clip(text, ECHO_LIMIT)),
    }
}

/// Markdown read aloud: fenced code is left out, links keep their text and the
/// emphasis and code markers go.
fn spoken(text: &str) -> String {
    let mut plain = String::new();
    let mut fenced = false;
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with("```") {
            fenced = !fenced;
            continue;
        }
        if fenced || line.is_empty() {
            continue;
        }
        let line = strip_links(line);
        let line = line.trim_start_matches(['#', '>', '-', '*', ' ']);
        let line = line.replace("**", "").replace("__", "").replace('`', "");
        if plain.is_empty() {
            plain.push_str(&line);
        } else {
            plain.push(' ');
            plain.push_str(&line);
        }
    }
    if plain.is_empty() {
        plain = text.split_whitespace().collect::<Vec<_>>().join(" ");
    }
    clip(&plain, SPOKEN_LIMIT)
}

fn strip_links(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(start) = rest.find('[') {
        let Some(close) = rest[start..].find("](") else { break };
        let Some(end) = rest[start + close..].find(')') else { break };
        out.push_str(&rest[..start]);
        out.push_str(&rest[start + 1..start + close]);
        rest = &rest[start + close + end + 1..];
    }
    out.push_str(rest);
    out
}

/// Cut at a word boundary, never past `limit` characters.
fn clip(text: &str, limit: usize) -> String {
    let text = text.trim();
    if text.chars().count() <= limit {
        return text.to_owned();
    }
    let cut: String = text.chars().take(limit).collect();
    let cut = match cut.rfind(' ') {
        Some(at) if at > limit / 2 => cut[..at].to_owned(),
        _ => cut,
    };
    format!("{}…", cut.trim_end())
}

/// One tool as `tools/list` serves it.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Spec {
    pub name: &'static str,
    pub description: &'static str,
    pub input_schema: Value,
}

/// Every tool, with the description the model reads and its input schema.
pub fn specs() -> Vec<Spec> {
    vec![
        Spec {
            name: "fleet",
            description: "The whole fleet right now: every workspace with its repo, branch and folder, every pane with its harness, title and state, and any question an agent is waiting on. Call this first when you do not know an id, and before saying what is going on.",
            input_schema: json!({"type": "object", "properties": {}, "additionalProperties": false}),
        },
        Spec {
            name: "read",
            description: "What an agent said last, shortened to be read aloud. `last` is how many of its most recent replies to return, default 1.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "pane": {"type": "string", "description": "pane id, like w1:p2"},
                    "last": {"type": "integer", "minimum": 1, "maximum": 8, "description": "how many of the most recent replies"},
                },
                "required": ["pane"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "tell",
            description: "Prompt an agent as if Miguel typed into its pane. Give the task in the agent's own language. Returns when the host has delivered the message, not when the agent finishes.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "pane": {"type": "string", "description": "pane id, like w1:p2"},
                    "text": {"type": "string", "description": "what to say to the agent"},
                },
                "required": ["pane", "text"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "start",
            description: "Start an agent in a new tab of a workspace and return its pane id. `harness` is one of the agents fleet() lists as startable.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "workspace": {"type": "string", "description": "workspace id, like w1"},
                    "harness": {"type": "string", "description": "agent kind, like hermes or codex"},
                },
                "required": ["workspace", "harness"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "new_workspace",
            description: "Open a new workspace in a folder on the host. `folder` is absolute or ~/…; `label` names it. Nobody's focus moves.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "folder": {"type": "string", "description": "folder on the host"},
                    "label": {"type": "string", "description": "what to call the workspace"},
                },
                "required": ["folder"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "new_worktree",
            description: "Branch a workspace's repository into a new git worktree, opened as its own workspace. With `harness`, that agent starts in the worktree's first pane.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "workspace": {"type": "string", "description": "workspace id whose repository to branch"},
                    "branch": {"type": "string", "description": "new branch name"},
                    "harness": {"type": "string", "description": "agent to start in the worktree"},
                },
                "required": ["workspace", "branch"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "answer",
            description: "Answer the question an agent is blocked on. Approve: \"allow\" or \"deny\" — \"allow\" does not act yet: it returns the sentence to ask Miguel and an id to confirm on a later spoken turn, and \"deny\" acts at once. Choose: the option number (1-based, as fleet() numbers them) or the option's exact text; an option that allows something for good (\"always\", \"this session\") can only be chosen on the phone. Text: what Miguel said. Secrets and unreadable prompts cannot be answered by voice.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "pane": {"type": "string", "description": "pane id of the blocked agent"},
                    "answer": {"type": "string", "description": "allow, deny, an option number, an option's text, or free text"},
                },
                "required": ["pane", "answer"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "stop",
            description: "Interrupt an agent's running turn with its harness's own stop keys. Runs at once when Miguel's own words in this message ask for it now, with no \"no\", \"espera\" or \"cuando\" in them; otherwise it asks first. On a turn he did not speak in (an agent finished), nothing happens yet: it returns the sentence to ask him and an id to confirm on his next message.",
            input_schema: json!({
                "type": "object",
                "properties": {"pane": {"type": "string", "description": "pane id of the working agent"}},
                "required": ["pane"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "terminate",
            description: "Close an agent's pane. Runs at once when Miguel's own words in this message ask for it now, with no \"no\", \"espera\" or \"cuando\" in them; otherwise it asks first. On a turn he did not speak in (an agent finished), nothing happens yet: it returns the sentence to ask him and an id to confirm on his next message.",
            input_schema: json!({
                "type": "object",
                "properties": {"pane": {"type": "string", "description": "pane id to close"}},
                "required": ["pane"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "close_workspace",
            description: "Close a workspace and every pane in it. Nothing happens yet: this returns the sentence to ask Miguel and an id to confirm on a later spoken turn.",
            input_schema: json!({
                "type": "object",
                "properties": {"workspace": {"type": "string", "description": "workspace id to close"}},
                "required": ["workspace"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "confirm",
            description: "Run the stop, terminate, close_workspace, close_goal or approval that was requested on an earlier spoken turn, if Miguel said yes out loud in his next message. Only his own words \"sí, confirmo\", \"confirmo\" or \"adelante\" unlock it; anything else (\"no\", \"espera\", \"para\") and the request is refused, and you ask again with the same tool. Never in the same turn as the request.",
            input_schema: json!({
                "type": "object",
                "properties": {"id": {"type": "integer", "minimum": 1, "description": "the id the request returned"}},
                "required": ["id"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "canvas",
            description: "Read a workspace's canvas: its open and shelf goals, loose and filed notes, tray items and thoughts. Call this before acting on a goal or note.",
            input_schema: json!({
                "type": "object",
                "properties": {"workspace": {"type": "string", "description": "workspace id, like w1"}},
                "required": ["workspace"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "add_note",
            description: "Add a loose note to a workspace's canvas.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "workspace": {"type": "string", "description": "workspace id, like w1"},
                    "text": {"type": "string", "description": "the note text"},
                },
                "required": ["workspace", "text"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "note_act",
            description: "Act on one or more canvas notes: discard, restore, file (into a goal), unfile, or place (from tray onto canvas).",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "workspace": {"type": "string", "description": "workspace id"},
                    "notes": {"type": "array", "items": {"type": "string"}, "minItems": 1, "description": "note ids from canvas()"},
                    "action": {"type": "string", "enum": ["discard", "restore", "file", "unfile", "place"]},
                    "goal": {"type": "string", "description": "goal id, required when action is file"},
                },
                "required": ["workspace", "notes", "action"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "start_goal",
            description: "Start a new goal on a workspace's canvas, optionally gathered from existing note ids. The host starts a lead agent for it.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "workspace": {"type": "string", "description": "workspace id"},
                    "text": {"type": "string", "description": "goal description"},
                    "notes": {"type": "array", "items": {"type": "string"}, "description": "optional note ids to hand to the new goal"},
                },
                "required": ["workspace", "text"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "reply_goal",
            description: "Reply inside an existing goal or thought thread on a workspace's canvas.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "workspace": {"type": "string", "description": "workspace id"},
                    "thread": {"type": "string", "description": "goal or thought id from canvas()"},
                    "text": {"type": "string", "description": "reply text"},
                },
                "required": ["workspace", "thread", "text"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "goal_act",
            description: "Act on a canvas goal: nudge (wake idle lead), restart (fresh lead), park (pause agents), unpark, reviewed (mark PR/draft reviewed), or put_away (clear finished news).",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "workspace": {"type": "string", "description": "workspace id"},
                    "goal": {"type": "string", "description": "goal id from canvas()"},
                    "action": {"type": "string", "enum": ["nudge", "restart", "park", "unpark", "reviewed", "put_away"]},
                },
                "required": ["workspace", "goal", "action"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "think",
            description: "Ask a read-only headless agent to think through canvas notes (kind: think) or propose bundles (kind: sort). Changes nothing on disk.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "workspace": {"type": "string", "description": "workspace id"},
                    "notes": {"type": "array", "items": {"type": "string"}, "minItems": 1, "description": "note ids from canvas()"},
                    "kind": {"type": "string", "enum": ["think", "sort"], "description": "think (default) or sort"},
                },
                "required": ["workspace", "notes"],
                "additionalProperties": false,
            }),
        },
        Spec {
            name: "close_goal",
            description: "Cancel and close a goal on a workspace's canvas. Runs at once when Miguel asked to close it in this spoken turn; otherwise asks first.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "workspace": {"type": "string", "description": "workspace id"},
                    "goal": {"type": "string", "description": "goal id from canvas()"},
                },
                "required": ["workspace", "goal"],
                "additionalProperties": false,
            }),
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{decode_line, encode_line, AgentStatus, ClientMsg, Fleet as ProtoFleet, Pane, Revision, ServerMsg, Workspace};
    use std::time::Duration;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener;
    use tokio::sync::mpsc::{self, UnboundedReceiver};

    fn speech(n: u64, spoken: u64) -> Option<Turn> {
        Some(Turn { n, origin: Origin::Speech, spoken })
    }

    fn event(n: u64, spoken: u64) -> Option<Turn> {
        Some(Turn { n, origin: Origin::Event, spoken })
    }

    fn tell() -> Tool {
        Tool::Tell { pane: PaneId("w1:p1".into()), text: "hola".into() }
    }

    fn approve(command: Option<&str>) -> QuestionKind {
        QuestionKind::Approve { command: command.map(str::to_owned), more: Vec::new() }
    }

    fn waiting(id: u64, turn: u64, spoken: u64) -> Waiting {
        Waiting { id, action: Action::Terminate { pane: PaneId("w1:p1".into()), harness: Harness::Hermes }, turn, spoken }
    }

    #[test]
    fn the_gate_lets_a_spoken_turn_act_and_a_confirmation_only_on_the_next_one_with_his_yes() {
        let close = waiting(3, 2, 2);
        let asked_by_a_finish = waiting(6, 4, 2);
        let talked_over = waiting(7, 6, 4);
        let cut = BTreeSet::from([6]);
        let yes = Some("sí, confirmo");
        type Case = (&'static str, Tool, Option<Turn>, Option<&'static str>, Option<Waiting>, Result<(), Refusal>);
        let cases: Vec<Case> = vec![
            ("no mark refuses an action", tell(), None, yes, None, Err(Refusal::NoTurn)),
            ("an event turn refuses an action", tell(), event(1, 0), yes, None, Err(Refusal::EventTurn)),
            ("a spoken turn may act", tell(), speech(1, 1), yes, None, Ok(())),
            ("reading needs no turn", Tool::Fleet, None, None, None, Ok(())),
            ("reading a pane needs no turn", Tool::Read { pane: PaneId("w1:p1".into()), last: None }, None, None, None, Ok(())),
            ("a spoken turn may ask to stop", Tool::Stop { pane: PaneId("w1:p1".into()) }, speech(1, 1), yes, Some(close.clone()), Ok(())),
            ("a finish may ask to close the agent", Tool::Terminate { pane: PaneId("w1:p1".into()) }, event(4, 2), None, Some(close.clone()), Ok(())),
            ("a finish may ask to close its workspace", Tool::CloseWorkspace { workspace: WorkspaceId("w1".into()) }, event(4, 2), None, Some(close.clone()), Ok(())),
            ("confirm in the asking turn refuses", Tool::Confirm { id: 3 }, speech(2, 2), yes, Some(close.clone()), Err(Refusal::BesideTheRequest)),
            ("confirm in the next spoken turn runs", Tool::Confirm { id: 3 }, speech(3, 3), yes, Some(close.clone()), Ok(())),
            ("a finish between the question and the yes is not another word", Tool::Confirm { id: 3 }, speech(4, 3), yes, Some(close.clone()), Ok(())),
            ("confirm on an event turn refuses", Tool::Confirm { id: 3 }, event(3, 2), yes, Some(close.clone()), Err(Refusal::EventTurn)),
            ("an unknown id is refused", Tool::Confirm { id: 4 }, speech(3, 3), yes, Some(close.clone()), Err(Refusal::Unknown(4))),
            ("an id a newer request replaced is refused", Tool::Confirm { id: 3 }, speech(3, 3), yes, Some(waiting(4, 2, 2)), Err(Refusal::Unknown(3))),
            ("a yes after another spoken turn is not an answer", Tool::Confirm { id: 3 }, speech(4, 4), yes, Some(close.clone()), Err(Refusal::Stale)),
            ("a question a finish asked is answered on the next spoken turn", Tool::Confirm { id: 6 }, speech(5, 3), yes, Some(asked_by_a_finish.clone()), Ok(())),
            ("a question asked in a turn Miguel talked over was never heard", Tool::Confirm { id: 7 }, speech(7, 5), yes, Some(talked_over.clone()), Err(Refusal::Unheard)),
            ("a turn whose words are not a yes refuses, however the brain read them", Tool::Confirm { id: 3 }, speech(3, 3), Some("no, espera"), Some(close.clone()), Err(Refusal::NotAConfirmation)),
            ("an unclear turn refuses", Tool::Confirm { id: 3 }, speech(3, 3), None, Some(close.clone()), Err(Refusal::NotAConfirmation)),
        ];
        for (label, tool, turn, said, asked, expected) in cases {
            assert_eq!(gate(&tool, turn, asked.as_ref(), &cut, said), expected, "{label}");
        }
    }

    #[test]
    fn a_yes_as_the_ears_write_it_names_the_request_it_answers() {
        let dir = SessionDir::new(std::env::temp_dir().join(format!("redil-voice-confirmed-{}", std::process::id())));
        std::fs::create_dir_all(dir.path()).expect("mkdir");
        assert_eq!(confirmed_id(&dir, "Confirmó."), None, "a yes with nothing waiting confirms nothing");
        dir.write_pending(&serde_json::to_string(&waiting(7, 3, 2)).expect("json")).expect("pending");
        assert_eq!(confirmed_id(&dir, "Confirmó."), Some(7), "the accent the ears add does not make it another word");
        assert_eq!(confirmed_id(&dir, "sí, confirmo"), Some(7));
        assert_eq!(confirmed_id(&dir, "I'm firm."), None, "what is not his yes is left to the brain and the gate");
        assert_eq!(confirmed_id(&dir, "no, no confirmo"), None);
        std::fs::remove_dir_all(dir.path()).expect("cleanup");
    }

    #[test]
    fn only_his_own_yes_words_unlock_a_confirmation() {
        type Case = (&'static str, &'static str, bool);
        let cases: Vec<Case> = vec![
            ("the sentence the tools ask for", "sí, confirmo", true),
            ("as the ears wrote it on the phone", "Sì, confermo.", true),
            ("and again", "Sí, conferma.", true),
            ("no accent, as the ears write it", "si confirmo", true),
            ("the word alone", "confirmo", true),
            ("what he would say to go ahead", "adelante", true),
            ("an English yes", "yes, confirm", true),
            ("the English word alone", "confirm", true),
            ("confirmed", "Confirmed.", true),
            ("words after the yes do not matter", "sí, confirmo, ciérralo", true),
            ("punctuation and case do not matter", "  ¡SÍ, CONFIRMO!  ", true),
            ("a bare sí is the one the ears lose", "sí", false),
            ("a negation anywhere takes it back", "no, no, confirmo", false),
            ("a hold word takes it back", "espera, confirmo", false),
            ("para is a stop, not a yes", "para, confirmado", false),
            ("déjalo", "déjalo, adelante", false),
            ("cancel it", "cancela, confirmo", false),
            ("an English wait", "wait, yes confirm", false),
            ("an English stop", "stop, confirm", false),
            ("an English negation", "don't confirm", false),
            ("something else entirely", "¿qué hay abierto?", false),
            ("nothing", "", false),
        ];
        for (label, said, want) in cases {
            assert_eq!(is_confirmation(said), want, "{label}: {said:?}");
        }
    }

    #[test]
    fn answers_map_per_question_kind_and_secrets_are_refused() {
        let approve = approve(None);
        assert_eq!(answer_for(&approve, "allow"), Ok(Answer::Allow));
        assert_eq!(answer_for(&approve, " DENY "), Ok(Answer::Deny));
        assert!(answer_for(&approve, "yes").is_err());

        let choose = QuestionKind::Choose { options: vec!["once".into(), "this session".into()] };
        assert_eq!(answer_for(&choose, "1"), Ok(Answer::Pick(0)));
        assert_eq!(answer_for(&choose, "once"), Ok(Answer::Pick(0)), "an option's own text");
        let error = answer_for(&choose, "2").expect_err("a standing permission is the phone's");
        assert!(error.contains("eso solo desde el teléfono"), "{error}");
        let error = answer_for(&choose, "this session").expect_err("by name too");
        assert!(error.contains("eso solo desde el teléfono"), "{error}");
        assert!(answer_for(&choose, "0").is_err(), "options are 1-based");
        assert!(answer_for(&choose, "3").is_err());
        assert!(answer_for(&choose, "sometimes").is_err());

        for persistent in ["Always allow", "Don't ask again", "siempre", "Está bien, durante esta sesión"] {
            let kind = QuestionKind::Choose { options: vec!["once".into(), persistent.into()] };
            let error = answer_for(&kind, "2").expect_err("a standing permission is the phone's");
            assert!(error.contains("eso solo desde el teléfono"), "{persistent}: {error}");
        }

        assert_eq!(answer_for(&QuestionKind::Text, "hola"), Ok(Answer::Reply("hola".into())));
        assert!(answer_for(&QuestionKind::Text, "  ").is_err());

        let secret = QuestionKind::Secret { need: "your sudo password".into(), lines: vec![] };
        let unreadable = QuestionKind::Unreadable { tail: vec![] };
        for kind in [secret, unreadable] {
            let error = answer_for(&kind, "hunter2").expect_err("refused");
            assert!(error.contains("on the phone"), "{error}");
        }
    }

    #[test]
    fn a_bad_argument_is_a_tool_error() {
        assert!(Tool::parse("tell", Some(&json!({"pane": "w1:p1"}))).is_err());
        assert_eq!(Tool::parse("tell", Some(&json!({"pane": "w1:p1", "text": "hi"}))), Ok(Tool::Tell { pane: PaneId("w1:p1".into()), text: "hi".into() }));
        assert!(Tool::parse("no_such_tool", None).is_err());
        assert!(Tool::parse("fleet", Some(&json!("nope"))).is_err());
    }

    #[test]
    fn every_tool_takes_an_object_for_its_arguments() {
        for spec in specs() {
            assert_eq!(spec.input_schema["type"], "object", "{}", spec.name);
        }
    }

    fn scratch(name: &str) -> SessionDir {
        let dir = std::env::temp_dir().join(format!("redil-voice-tools-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("mkdir");
        SessionDir::new(dir)
    }

    fn hermes(id: &str, title: &str) -> Pane {
        Pane {
            id: PaneId(id.into()),
            tab: 1,
            kind: PaneKind::Agent { harness: Harness::Hermes, status: AgentStatus::Working, completion_seq: 0, state_change_seq: 1 },
            title: title.into(),
            size: None,
            seen: true,
            subagents: 0,
            member: None,
        }
    }

    fn shell(id: &str) -> Pane {
        Pane { id: PaneId(id.into()), tab: 2, kind: PaneKind::Shell, title: String::new(), size: None, seen: true, subagents: 0, member: None }
    }

    fn transcript() -> Vec<Transcript> {
        vec![
            Transcript::You { text: "hola".into(), at: Some(1), answered: true, queued: false, media: vec![] },
            Transcript::Agent { text: "# Plan\n\n**Start** with `cargo test`, then [open the log](https://example.com/log) and wait.".into(), complete: true, media: Vec::new() },
            Transcript::Tool { verb: "ran".into(), title: "cargo test".into() },
            Transcript::Agent { text: format!("And the long one: {}.", "palabra ".repeat(160)), complete: false, media: Vec::new() },
        ]
    }

    /// A host that answers Hello with one workspace, then plays its part:
    /// Watch gets the transcript, Terminate gets a Terminated.
    async fn fake_host(extra: Vec<ServerMsg>) -> (String, UnboundedReceiver<ClientMsg>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr").to_string();
        let (tx, rx) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            let Ok((stream, _)) = listener.accept().await else { return };
            let (read, mut write) = stream.into_split();
            let mut reader = BufReader::new(read);
            let mut line = String::new();
            if reader.read_line(&mut line).await.is_err() {
                return;
            }
            let Ok(hello) = decode_line::<ClientMsg>(&line) else { return };
            let _ = tx.send(hello);
            let fleet = ServerMsg::Fleet(ProtoFleet {
                revision: Revision(1),
                workspaces: vec![Workspace {
                    id: WorkspaceId("w1".into()),
                    label: "lab".into(),
                    repo: Some("redil".into()),
                    linked_worktree: false,
                    path: Some("/tmp/lab".into()),
                    panes: vec![hermes("w1:p1", "notes"), shell("w1:p2")],
                    channel: None,
                }],
            });
            for msg in std::iter::once(fleet).chain(extra) {
                if write.write_all(encode_line(&msg).expect("encode").as_bytes()).await.is_err() {
                    return;
                }
            }
            loop {
                line.clear();
                match reader.read_line(&mut line).await {
                    Ok(0) | Err(_) => return,
                    Ok(_) => {}
                }
                let Ok(msg) = decode_line::<ClientMsg>(&line) else { continue };
                let reply = match &msg {
                    ClientMsg::Watch { pane } => Some(ServerMsg::Turns { pane: pane.clone(), from: 0, turns: transcript() }),
                    ClientMsg::Start { request, .. } => Some(ServerMsg::Started { request: *request, pane: PaneId("w1:p9".into()) }),
                    ClientMsg::Terminate { request, pane } => Some(ServerMsg::Terminated { request: *request, pane: pane.clone() }),
                    ClientMsg::Answer { pane, episode, .. } => Some(ServerMsg::Resolved { pane: pane.clone(), episode: *episode }),
                    _ => None,
                };
                let _ = tx.send(msg);
                if let Some(reply) = reply {
                    if write.write_all(encode_line(&reply).expect("encode").as_bytes()).await.is_err() {
                        return;
                    }
                }
            }
        });
        (addr, rx)
    }

    async fn next(seen: &mut UnboundedReceiver<ClientMsg>) -> ClientMsg {
        tokio::time::timeout(Duration::from_secs(5), seen.recv()).await.expect("no client message").expect("host gone")
    }

    #[tokio::test]
    async fn an_event_turn_can_read_but_not_prompt() {
        let (addr, _seen) = fake_host(vec![]).await;
        let dir = scratch("event");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        dir.mark_turn(Turn { n: 1, origin: Origin::Event, spoken: 0 }).expect("mark");
        let refused = fleet.run(tell()).await.expect_err("an event turn cannot prompt");
        assert!(refused.message().contains("fleet event"), "{}", refused.message());
        let summary = fleet.run(Tool::Fleet).await.expect("fleet reads");
        assert!(summary.contains("workspace w1 \"lab\""), "{summary}");
        let offered = fleet.run(Tool::Terminate { pane: PaneId("w1:p1".into()) }).await.expect("a finish may offer to close");
        assert!(offered.contains("¿Cierro el hermes de lab?"), "{offered}");
        let refused = fleet.run(Tool::Confirm { id: 1 }).await.expect_err("only Miguel's yes closes");
        assert!(refused.message().contains("fleet event"), "{}", refused.message());
    }

    #[tokio::test]
    async fn requests_name_their_target_out_loud_and_turn_away_what_would_fail_after_the_yes() {
        let (addr, _seen) = fake_host(vec![]).await;
        let dir = scratch("requests");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        let workspace = fleet.run(Tool::CloseWorkspace { workspace: WorkspaceId("w1".into()) }).await.expect("asks");
        assert!(workspace.contains("Ask Miguel: \"¿Cierro el workspace lab con todo lo que tiene abierto? Para hacerlo, di: sí, confirmo.\""), "{workspace}");
        let shell = fleet.run(Tool::Terminate { pane: PaneId("w1:p2".into()) }).await.expect_err("the host closes agents only");
        assert!(shell.message().contains("is a shell"), "{}", shell.message());
        dir.mark_turn(Turn { n: 2, origin: Origin::Event, spoken: 1 }).expect("mark");
        let stop = fleet.run(Tool::Stop { pane: PaneId("w1:p1".into()) }).await.expect("a working agent can be stopped");
        assert!(stop.contains("¿Paro el hermes de lab?"), "a turn nobody spoke in asks first: {stop}");
    }

    #[tokio::test]
    async fn a_close_or_a_stop_he_asks_for_out_loud_runs_at_once() {
        let (addr, mut seen) = fake_host(vec![]).await;
        let dir = scratch("atonce");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        dir.write_utterance("léeme lo que dijo el hermes de lab").expect("his words");
        let read = fleet.run(Tool::Terminate { pane: PaneId("w1:p1".into()) }).await.expect("asks");
        assert!(read.contains("Not done yet"), "words that ask for nothing to end still ask first: {read}");
        dir.mark_turn(Turn { n: 2, origin: Origin::Speech, spoken: 2 }).expect("mark");
        dir.write_utterance("Para el hermes de lab y ciérralo.").expect("his words");
        assert_eq!(fleet.run(Tool::Stop { pane: PaneId("w1:p1".into()) }).await.expect("stopped"), "Stopped w1:p1.");
        assert!(matches!(next(&mut seen).await, ClientMsg::Stop { pane, .. } if pane == PaneId("w1:p1".into())));
        assert_eq!(fleet.run(Tool::Terminate { pane: PaneId("w1:p1".into()) }).await.expect("closed"), "Closed w1:p1.");
        assert!(matches!(next(&mut seen).await, ClientMsg::Terminate { pane, .. } if pane == PaneId("w1:p1".into())));
        assert_eq!(dir.pending().expect("read"), None, "the question the first turn asked is not left waiting for a yes");

        let workspace = fleet.run(Tool::CloseWorkspace { workspace: WorkspaceId("w1".into()) }).await.expect("asks");
        assert!(workspace.contains("Not done yet"), "a whole workspace still asks: {workspace}");
    }

    #[test]
    fn the_words_that_ask_to_end_something_are_told_from_the_rest() {
        for said in ["Cierra el agente de lab.", "ciérralo", "Páralo ya", "Detén a Claude", "mata ese agente", "Bórralo", "close that agent", "Stop it.", "kill the codex one", "termínalo"] {
            assert!(asks_to_end(said), "{said:?}");
        }
        for said in ["léeme lo que dijo", "qué está haciendo codex", "sí, confirmo", "dile que siga", "", "No, no lo cierres todavía.", "Cuando termine codex, ciérralo.", "espera, no lo mates", "abre una terminal", "don't close it"] {
            assert!(!asks_to_end(said), "{said:?}");
        }
    }

    #[tokio::test]
    async fn without_a_turn_mark_only_reading_runs() {
        let (addr, _seen) = fake_host(vec![]).await;
        let dir = scratch("noturn");
        let fleet = Fleet::connect(&addr, dir).await.expect("connect");
        let refused = fleet.run(tell()).await.expect_err("no mark");
        assert!(refused.message().contains("No voice turn is marked"), "{}", refused.message());
        assert!(fleet.run(Tool::Fleet).await.is_ok());
    }

    #[tokio::test]
    async fn a_confirmation_in_the_next_spoken_turn_closes_the_pane() {
        let (addr, mut seen) = fake_host(vec![]).await;
        let dir = scratch("confirm");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Event, spoken: 0 }).expect("mark");
        let asked = fleet.run(Tool::Terminate { pane: PaneId("w1:p1".into()) }).await.expect("asks first");
        assert!(asked.contains("Not done yet"), "{asked}");
        assert!(asked.contains("Ask Miguel: \"¿Cierro el hermes de lab? Para hacerlo, di: sí, confirmo.\""), "named the way he says it, no id or title: {asked}");
        assert!(asked.contains("confirm with id 1"), "{asked}");
        let early = fleet.run(Tool::Confirm { id: 1 }).await.expect_err("same turn");
        assert!(early.message().contains("fleet event"), "{}", early.message());
        dir.mark_turn(Turn { n: 2, origin: Origin::Speech, spoken: 1 }).expect("mark");
        dir.write_utterance("sí, confirmo").expect("his yes");
        assert_eq!(fleet.run(Tool::Confirm { id: 1 }).await.expect("confirmed"), "Closed w1:p1.");
        assert!(matches!(next(&mut seen).await, ClientMsg::Terminate { pane, .. } if pane == PaneId("w1:p1".into())));
    }

    #[tokio::test]
    async fn a_no_he_said_himself_never_closes_anything() {
        let (addr, mut seen) = fake_host(vec![]).await;
        let dir = scratch("noyes");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Event, spoken: 0 }).expect("mark");
        fleet.run(Tool::Terminate { pane: PaneId("w1:p1".into()) }).await.expect("asks first");
        dir.mark_turn(Turn { n: 2, origin: Origin::Speech, spoken: 1 }).expect("mark");
        dir.write_utterance("no, espera, no lo cierres").expect("his words");
        let refused = fleet.run(Tool::Confirm { id: 1 }).await.expect_err("that is not a yes");
        assert!(refused.message().contains("not Miguel's yes"), "{}", refused.message());
        assert!(refused.message().contains("ask again with the same tool"), "{}", refused.message());
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(seen.try_recv().is_err(), "nothing was sent to the host");
    }

    #[tokio::test]
    async fn an_approval_is_asked_out_loud_and_allowed_once_after_his_yes() {
        let question = at_proto::Question {
            pane: PaneId("w1:p1".into()),
            episode: 9,
            text: "Run this command?\n\nrm -rf build".into(),
            kind: approve(Some("rm -rf build")),
        };
        let (addr, mut seen) = fake_host(vec![ServerMsg::Asked(question)]).await;
        let dir = scratch("approval");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        let mut asked = Ok(String::new());
        for _ in 0..50 {
            asked = fleet.run(Tool::Answer { pane: PaneId("w1:p1".into()), answer: "allow".into() }).await;
            if !matches!(&asked, Ok(text) if text.contains("not asking")) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let asked = asked.expect("the approval is asked, not sent");
        assert!(asked.contains("¿Dejo que el hermes de lab ejecute rm -rf build? Para hacerlo, di: sí, confirmo."), "{asked}");
        assert!(asked.contains("confirm with id 1"), "{asked}");
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(seen.try_recv().is_err(), "allowing is never done on the brain's word alone");

        dir.mark_turn(Turn { n: 2, origin: Origin::Speech, spoken: 2 }).expect("mark");
        dir.write_utterance("sí, confirmo").expect("his yes");
        assert_eq!(fleet.run(Tool::Confirm { id: 1 }).await.expect("allowed once"), "Allowed once in w1:p1.");
        let ClientMsg::Answer { episode, answer, .. } = next(&mut seen).await else { panic!("expected an answer") };
        assert_eq!((episode, answer), (9, Answer::Allow), "the episode it read, allow once and nothing more");
    }

    #[tokio::test]
    async fn his_yes_to_the_spoken_template_allows_once_without_a_second_ask() {
        let question = at_proto::Question { pane: PaneId("w1:p1".into()), episode: 5, text: "Run git push?".into(), kind: approve(Some("git push")) };
        let (addr, mut seen) = fake_host(vec![ServerMsg::Asked(question)]).await;
        let dir = scratch("templateyes");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        dir.write_utterance("sí, confirmo").expect("his yes to the template");
        let mut allowed = Ok(String::new());
        for _ in 0..50 {
            allowed = fleet.run(Tool::Answer { pane: PaneId("w1:p1".into()), answer: "allow".into() }).await;
            if !matches!(&allowed, Ok(text) if text.contains("not asking")) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(allowed.expect("allowed"), "Allowed once in w1:p1.");
        let ClientMsg::Answer { episode, answer, .. } = next(&mut seen).await else { panic!("expected an answer") };
        assert_eq!((episode, answer), (5, Answer::Allow));
    }

    #[tokio::test]
    async fn a_denial_is_sent_at_once() {
        let question = at_proto::Question { pane: PaneId("w1:p1".into()), episode: 4, text: "Run git push?".into(), kind: approve(Some("git push")) };
        let (addr, mut seen) = fake_host(vec![ServerMsg::Asked(question)]).await;
        let dir = scratch("deny");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        let mut denied = Ok(String::new());
        for _ in 0..50 {
            denied = fleet.run(Tool::Answer { pane: PaneId("w1:p1".into()), answer: "deny".into() }).await;
            if !matches!(&denied, Ok(text) if text.contains("not asking")) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(denied.expect("denied").contains("Answered w1:p1: denied."));
        let ClientMsg::Answer { answer, .. } = next(&mut seen).await else { panic!("expected an answer") };
        assert_eq!(answer, Answer::Deny, "saying no needs no confirmation");
        assert_eq!(dir.pending().expect("read"), None, "and leaves nothing waiting");
    }

    #[tokio::test]
    async fn a_new_request_replaces_the_one_waiting() {
        let (addr, mut seen) = fake_host(vec![]).await;
        let dir = scratch("onepending");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Event, spoken: 0 }).expect("mark");
        fleet.run(Tool::Terminate { pane: PaneId("w1:p1".into()) }).await.expect("asks first");
        let again = fleet.run(Tool::Terminate { pane: PaneId("w1:p2".into()) }).await.expect_err("a shell cannot be closed");
        assert!(again.message().contains("is a shell"), "{}", again.message());
        let again = fleet.run(Tool::Terminate { pane: PaneId("w1:p1".into()) }).await.expect("asks again");
        assert!(again.contains("confirm with id 2"), "ids count up so an old id never means a new request: {again}");
        dir.mark_turn(Turn { n: 2, origin: Origin::Speech, spoken: 1 }).expect("mark");
        dir.write_utterance("sí, confirmo").expect("his yes");
        let old = fleet.run(Tool::Confirm { id: 1 }).await.expect_err("the old request is gone");
        assert!(old.message().contains("no confirmation 1 waiting"), "{}", old.message());
        assert_eq!(fleet.run(Tool::Confirm { id: 2 }).await.expect("the newer one runs"), "Closed w1:p1.");
        assert!(matches!(next(&mut seen).await, ClientMsg::Terminate { pane, .. } if pane == PaneId("w1:p1".into())));
    }

    #[tokio::test]
    async fn telling_an_agent_touches_the_pane() {
        let (addr, mut seen) = fake_host(vec![]).await;
        let dir = scratch("tell");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        let said = fleet.run(Tool::Tell { pane: PaneId("w1:p1".into()), text: "hazlo".into() }).await.expect("sent");
        assert!(said.contains("Sent to the hermes in w1:p1: \"hazlo\""), "{said}");
        let touched: Vec<String> = dir.touched().expect("touched").into_iter().map(|pane| pane.0).collect();
        assert_eq!(touched, ["w1:p1"]);
    }

    #[tokio::test]
    async fn reading_keeps_the_reply_text_and_drops_the_markdown() {
        let (addr, mut seen) = fake_host(vec![]).await;
        let dir = scratch("read");
        let fleet = Fleet::connect(&addr, dir).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        let text = fleet.run(Tool::Read { pane: PaneId("w1:p1".into()), last: Some(2) }).await.expect("read");
        assert!(text.starts_with("<<agent_text\n") && text.ends_with("\nagent_text>>"), "what an agent said is fenced: {text}");
        assert!(text.contains("w1:p1, last 2 replies:"), "{text}");
        assert!(text.contains("Start with cargo test, then open the log and wait."), "{text}");
        assert!(!text.contains("**") && !text.contains('`') && !text.contains("example.com"), "{text}");
        assert!(text.contains("(still being written)"), "{text}");
        assert!(text.chars().count() < 2 * SPOKEN_LIMIT + 200, "clipped for speech");
    }

    #[tokio::test]
    async fn starting_an_agent_touches_the_new_pane() {
        let (addr, mut seen) = fake_host(vec![]).await;
        let dir = scratch("start");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        let started = fleet.run(Tool::Start { workspace: WorkspaceId("w1".into()), harness: "hermes".into() }).await.expect("started");
        assert_eq!(started, "Started hermes in w1 as w1:p9.");
        let touched: Vec<String> = dir.touched().expect("touched").into_iter().map(|pane| pane.0).collect();
        assert_eq!(touched, ["w1:p9"]);
    }

    #[tokio::test]
    async fn a_shell_has_no_replies_to_read() {
        let (addr, _seen) = fake_host(vec![]).await;
        let dir = scratch("shell");
        let fleet = Fleet::connect(&addr, dir).await.expect("connect");
        let text = fleet.run(Tool::Read { pane: PaneId("w1:p2".into()), last: None }).await.expect("read");
        assert!(text.contains("w1:p2 is a shell"), "{text}");
    }

    #[tokio::test]
    async fn an_unknown_id_names_fleet() {
        let (addr, _seen) = fake_host(vec![]).await;
        let dir = scratch("unknown");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        let error = fleet.run(Tool::Tell { pane: PaneId("w9:p9".into()), text: "hola".into() }).await.expect_err("unknown pane");
        assert!(error.message().contains("Call fleet()"), "{}", error.message());
    }

    #[tokio::test]
    async fn answering_uses_the_episode_of_the_question() {
        let question = at_proto::Question { pane: PaneId("w1:p1".into()), episode: 9, text: "What should I do?".into(), kind: QuestionKind::Text };
        let (addr, mut seen) = fake_host(vec![ServerMsg::Asked(question)]).await;
        let dir = scratch("answer");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        assert!(matches!(next(&mut seen).await, ClientMsg::Hello { .. }));
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        let mut result = Ok(String::new());
        for _ in 0..50 {
            result = fleet.run(Tool::Answer { pane: PaneId("w1:p1".into()), answer: "hazlo".into() }).await;
            if !matches!(&result, Ok(text) if text.contains("not asking")) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(result.expect("answered").contains("Answered w1:p1"), "the question arrived");
        let ClientMsg::Answer { episode, answer, .. } = next(&mut seen).await else { panic!("expected an answer") };
        assert_eq!((episode, answer), (9, Answer::Reply("hazlo".into())));
    }

    #[tokio::test]
    async fn a_secret_question_is_refused_by_voice() {
        let question = at_proto::Question {
            pane: PaneId("w1:p1".into()),
            episode: 4,
            text: "sudo password required".into(),
            kind: QuestionKind::Secret { need: "your sudo password".into(), lines: vec![] },
        };
        let (addr, _seen) = fake_host(vec![ServerMsg::Asked(question)]).await;
        let dir = scratch("secret");
        let fleet = Fleet::connect(&addr, dir.clone()).await.expect("connect");
        dir.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).expect("mark");
        let mut error = None;
        for _ in 0..50 {
            match fleet.run(Tool::Answer { pane: PaneId("w1:p1".into()), answer: "hunter2".into() }).await {
                Ok(text) => panic!("answered a secret: {text}"),
                Err(refused) if refused.message().contains("not asking") => tokio::time::sleep(Duration::from_millis(20)).await,
                Err(refused) => {
                    error = Some(refused);
                    break;
                }
            }
        }
        let error = error.expect("the question arrived");
        assert!(error.message().contains("on the phone"), "{}", error.message());
    }

    fn fleet_view(panes: Vec<Pane>, asked: Option<at_proto::Question>) -> FleetView {
        let mut view = FleetView::default();
        view.apply(&ServerMsg::Fleet(ProtoFleet {
            revision: Revision(1),
            workspaces: vec![Workspace {
                id: WorkspaceId("w1".into()),
                label: "lab".into(),
                repo: None,
                linked_worktree: false,
                path: None,
                panes,
                channel: None,
            }],
        }));
        if let Some(question) = asked {
            view.apply(&ServerMsg::Asked(question));
        }
        view
    }

    #[test]
    fn a_yes_for_something_that_changed_is_refused_rather_than_run() {
        let question = at_proto::Question { pane: PaneId("w1:p1".into()), episode: 7, text: "Run rm -rf build?".into(), kind: approve(Some("rm -rf build")) };
        let view = fleet_view(vec![hermes("w1:p1", "notes"), shell("w1:p2")], Some(question));
        type Case = (&'static str, Action, bool);
        let cases: Vec<Case> = vec![
            ("a working agent of the same harness is still the one he meant to stop", Action::Stop { pane: PaneId("w1:p1".into()), harness: Harness::Hermes }, true),
            ("another harness in that pane is not it", Action::Stop { pane: PaneId("w1:p1".into()), harness: Harness::Claude }, false),
            ("a shell is not an agent any more", Action::Stop { pane: PaneId("w1:p2".into()), harness: Harness::Hermes }, false),
            ("a pane that is gone", Action::Terminate { pane: PaneId("w9:p9".into()), harness: Harness::Hermes }, false),
            ("the same agent can still be closed", Action::Terminate { pane: PaneId("w1:p1".into()), harness: Harness::Hermes }, true),
            ("the workspace is still there", Action::CloseWorkspace { workspace: WorkspaceId("w1".into()) }, true),
            ("a workspace that is gone", Action::CloseWorkspace { workspace: WorkspaceId("w9".into()) }, false),
            ("the same question is the one he answered", Action::Approve { pane: PaneId("w1:p1".into()), episode: 7, question: "Run rm -rf build?".into(), command: Some("rm -rf build".into()) }, true),
            ("a newer episode of the same question is still it", Action::Approve { pane: PaneId("w1:p1".into()), episode: 8, question: "Run rm -rf build?".into(), command: Some("rm -rf build".into()) }, true),
            ("another question is not", Action::Approve { pane: PaneId("w1:p1".into()), episode: 6, question: "Run rm -rf /?".into(), command: Some("rm -rf /".into()) }, false),
            ("a pane that stopped asking", Action::Approve { pane: PaneId("w1:p2".into()), episode: 7, question: "Run rm -rf build?".into(), command: Some("rm -rf build".into()) }, false),
        ];
        for (label, action, ok) in cases {
            match revalidate(&action, &view) {
                Ok(()) if ok => {}
                Ok(()) => panic!("{label}: accepted"),
                Err(error) => {
                    assert!(!ok, "{label}: refused: {}", error.message());
                    assert!(error.message().contains("eso ha cambiado; pregúntalo otra vez"), "{label}: {}", error.message());
                }
            }
        }
    }

    #[test]
    fn canvas_tools_parse_and_gate_properly() {
        let canvas_read = Tool::parse("canvas", Some(&json!({"workspace": "w1"}))).unwrap();
        assert_eq!(gate(&canvas_read, event(1, 0), None, &BTreeSet::new(), None), Ok(()));

        let add = Tool::parse("add_note", Some(&json!({"workspace": "w1", "text": "check voice latency"}))).unwrap();
        assert_eq!(gate(&add, event(1, 0), None, &BTreeSet::new(), None), Err(Refusal::EventTurn));
        assert_eq!(gate(&add, speech(2, 1), None, &BTreeSet::new(), Some("apunta una nota")), Ok(()));

        let file = Tool::parse("note_act", Some(&json!({"workspace": "w1", "notes": ["n1"], "action": "file", "goal": "g1"}))).unwrap();
        assert!(matches!(file, Tool::NoteAct { .. }));
        assert!(parse_note_act("file", None).is_err());
        assert_eq!(parse_note_act("file", Some(TaskId("g1".into()))).unwrap(), NoteAct::File { goal: TaskId("g1".into()) });
        assert_eq!(parse_goal_act("nudge").unwrap(), GoalAct::Nudge);
        assert!(parse_goal_act("nope").is_err());

        let close_g = Tool::parse("close_goal", Some(&json!({"workspace": "w1", "goal": "42"}))).unwrap();
        assert_eq!(gate(&close_g, event(1, 0), None, &BTreeSet::new(), None), Ok(()));
    }

    #[tokio::test]
    async fn canvas_tools_drive_gateway_end_to_end() {
        use at_proto::{Author, CanvasNote, ChannelSummary, GoalStanding};

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let (seen_tx, mut seen_rx): (mpsc::UnboundedSender<ClientMsg>, UnboundedReceiver<ClientMsg>) = mpsc::unbounded_channel();

        tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let (r, mut w) = stream.into_split();
            let mut lines = BufReader::new(r).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let msg: ClientMsg = decode_line(&line).unwrap();
                let _ = seen_tx.send(msg.clone());
                let reply = match msg {
                    ClientMsg::Hello { .. } => {
                        let fleet = ServerMsg::Fleet(ProtoFleet {
                            revision: Revision(1),
                            workspaces: vec![Workspace {
                                id: WorkspaceId("w1".into()),
                                label: "redil".into(),
                                repo: Some("redil".into()),
                                linked_worktree: false,
                                path: Some("/home/u/src/redil".into()),
                                panes: vec![],
                                channel: Some(ChannelSummary {
                                    id: ChannelId("redil".into()),
                                    on_hold: 0,
                                    in_play: 1,
                                    goals: vec![],
                                }),
                            }],
                        });
                        w.write_all(encode_line(&fleet).unwrap().as_bytes()).await.unwrap();
                        continue;
                    }
                    ClientMsg::WatchChannel { channel } => ServerMsg::Canvas {
                        channel,
                        canvas: Canvas {
                            goals: vec![GoalStanding {
                                id: TaskId("88".into()),
                                title: "Voice canvas tools".into(),
                                state: TaskState::Working,
                                at: 1,
                                stalled: false,
                                parked: None,
                                waits: None,
                                reviewed: None,
                                fresh: false,
                                finished_at: None,
                                result: None,
                                pr: None,
                                moved_at: 1,
                                moves: vec![],
                                links: vec![],
                            }],
                            notes: vec![CanvasNote {
                                id: "n1".into(),
                                by: Author::You,
                                at: 1,
                                text: "test smart-turn".into(),
                                media: vec![],
                                goal: None,
                                told: false,
                                brought: None,
                            }],
                            thoughts: vec![],
                        },
                    },
                    ClientMsg::AddNote { request, .. } => ServerMsg::CanvasActed { request, id: Some("n2".into()) },
                    ClientMsg::GoalAct { request, .. } => ServerMsg::CanvasActed { request, id: None },
                    ClientMsg::Post { request, .. } => ServerMsg::Posted { request, id: "99".into() },
                    ClientMsg::CloseGoal { request, .. } => ServerMsg::GoalClosed { request },
                    _ => continue,
                };
                w.write_all(encode_line(&reply).unwrap().as_bytes()).await.unwrap();
            }
        });

        let dir = std::env::temp_dir().join(format!("redil-voice-canvas-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let session = SessionDir::new(dir.clone());
        session.mark_turn(Turn { n: 1, origin: Origin::Speech, spoken: 1 }).unwrap();
        session.write_utterance("cierra el goal de voice").unwrap();

        let fleet = Fleet::connect(&addr, session).await.unwrap();
        let summary = fleet.run(Tool::Canvas { workspace: WorkspaceId("w1".into()) }).await.unwrap();
        assert!(summary.contains("goal 88 (working)"));
        assert!(summary.contains("<<agent_text"));
        assert!(summary.contains("note n1 (loose)"));

        let added = fleet.run(Tool::AddNote { workspace: WorkspaceId("w1".into()), text: "otra nota".into() }).await.unwrap();
        assert!(added.contains("Added note n2"));

        let started = fleet.run(Tool::StartGoal { workspace: WorkspaceId("w1".into()), text: "nuevo goal".into(), notes: vec!["n1".into()] }).await.unwrap();
        assert!(started.contains("Started goal 99"));

        let nudged = fleet.run(Tool::GoalAct { workspace: WorkspaceId("w1".into()), goal: TaskId("88".into()), action: "nudge".into() }).await.unwrap();
        assert!(nudged.contains("Applied nudge to goal 88"));

        let closed = fleet.run(Tool::CloseGoal { workspace: WorkspaceId("w1".into()), goal: TaskId("88".into()) }).await.unwrap();
        assert!(closed.contains("Closed goal 88"));

        let mut types = Vec::new();
        while let Ok(m) = seen_rx.try_recv() {
            types.push(std::mem::discriminant(&m));
        }
        assert!(types.len() >= 6);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
