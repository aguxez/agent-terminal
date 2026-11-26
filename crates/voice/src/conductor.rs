//! The conductor: what the fleet says out loud, and the turn loop that turns
//! Miguel's words into one brain turn at a time.
//!
//! Two things happen without the brain: a blocked agent is spoken from a
//! template, because a question must be heard at once, and a finish is only a
//! brain turn for the agents this voice session touched. Everything else is a
//! turn: one message to the brain, its sentences out as they arrive, and a
//! barge-in that cancels the rest and starts over with what Miguel just said.

use std::collections::{BTreeSet, VecDeque};
use std::future::Future;
use std::fmt::Write as _;
use std::time::{Duration, Instant};

use anyhow::Result;
use at_proto::{PaneId, Question, QuestionKind, Turn as GatewayTurn};
use serde_json::Value;
use tokio::sync::mpsc::Receiver;
use tokio::time::timeout;

use crate::brain::{Brain, BrainEvent};
use crate::fleet::{agent_text, spoken_command, spoken_pane, FleetEvent, FleetView};
use crate::gateway::Gateway;
use crate::log;
use crate::say::SentenceCutter;
use crate::session::{Origin, SessionDir, Turn as TurnMark};

/// Said when the ears heard speech but no words, so a missed "sí" is not met
/// with silence.
const UNCLEAR_LINE: &str = "No te he entendido, ¿me lo repites?";

/// A voice session keeps its conversation this long without a word; past it,
/// the brain starts fresh so an old thread can't steer a new one.
const IDLE_RESET: Duration = Duration::from_secs(600);

/// A turn that runs past this is stuck: the brain is interrupted and the queue
/// goes on, so one hung run cannot hold every question behind it.
pub const TURN_DEADLINE: Duration = Duration::from_secs(45);

/// Said when the brain ran past the deadline.
const GIVE_UP_LINE: &str = "No pude terminarlo a tiempo.";

/// From this many questions waiting at once, one line names them all.
const GROUP_AT: usize = 2;

/// Something the conductor has to answer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Input {
    /// Miguel said this, already transcribed.
    Utterance(String),
    /// The fleet changed.
    Fleet(FleetEvent),
    /// Miguel said something the ears could not make out.
    Unclear,
}

/// What a fleet event is worth, as the filter decides it before any model runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Trigger {
    /// Speak this line as it is, without the brain.
    Say(String),
    /// A brain turn about this pane, whose last reply the loop fetches.
    Ask(PaneId),
}

/// Where sentences go: the speaker, or a line on a terminal.
pub trait Voice {
    fn say(&mut self, sentence: &str);
    /// A turn reached the brain; an answer is coming.
    fn thinking(&mut self) {}
    /// The turn, the template or the barge-in is over.
    fn idle(&mut self) {}
    /// What is said now is about this agent (decision AS: its row takes the light).
    fn about(&mut self, _pane: &PaneId) {}
    /// What the turn loop did, for a session that is being recorded. It
    /// carries words, so nothing else may keep it.
    fn note(&mut self, _note: Note<'_>) {}
}

/// One step of the turn loop, as a recording keeps it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Note<'a> {
    /// A turn reached the brain. `heard` is what Miguel said, when he spoke.
    Turn { n: u64, spoken: u64, heard: Option<&'a str> },
    /// Miguel said something the ears could not make out.
    Unclear,
    Tool { turn: u64, name: &'a str, input: Option<&'a Value> },
    ToolResult { turn: u64, name: &'a str, is_error: bool, output: &'a str },
    /// Miguel talked over the turn while the brain was still running.
    Cut { turn: u64 },
    Late { turn: u64 },
    End { turn: u64, ok: bool },
}

/// What the conductor needs from its connection to the host.
pub trait FleetLink {
    fn view(&self) -> FleetView;
    /// The agent's last reply, shortened for the brain to read.
    fn last_reply(&self, pane: &PaneId) -> impl Future<Output = Option<String>> + Send;
}

/// The pure part: a fleet event in, what to say about it out. Blocked speaks
/// for every agent; a finish only for an agent this voice session touched.
pub fn trigger(event: &FleetEvent, touched: &BTreeSet<PaneId>, view: &FleetView) -> Option<Trigger> {
    match event {
        FleetEvent::Blocked(question) => Some(Trigger::Say(blocked_line(question, view))),
        FleetEvent::Done { pane } => touched.contains(pane).then(|| Trigger::Ask(pane.clone())),
    }
}

/// The agent's spoken name at the start of a sentence.
fn subject(view: &FleetView, pane: &PaneId) -> String {
    let name = spoken_pane(view, pane);
    let mut chars = name.chars();
    chars.next().map_or_else(String::new, |first| first.to_uppercase().chain(chars).collect())
}

fn blocked_line(question: &Question, view: &FleetView) -> String {
    let who = subject(view, &question.pane);
    let asked = ends_sentence(&spoken_question(&question.text));
    match &question.kind {
        QuestionKind::Approve { command, .. } => match command.as_deref().map(spoken_command) {
            Some(command) => format!("{who} quiere ejecutar {command}. ¿Lo apruebo? Di: sí, confirmo; o deniégalo."),
            None => format!("{who} pregunta: {asked} ¿Lo apruebo? Di: sí, confirmo; o deniégalo."),
        },
        QuestionKind::Choose { options } => {
            let numbered: Vec<String> = options.iter().enumerate().map(|(at, option)| format!("{}. {}", at + 1, spoken_option(option))).collect();
            format!("{who} pregunta: {asked} Las opciones son: {}. Dime el número.", numbered.join(", "))
        }
        QuestionKind::Text => format!("{who} pregunta: {asked} Dime qué le contesto."),
        QuestionKind::Secret { need, .. } => format!("{who} necesita {need}; contéstale desde el teléfono."),
        QuestionKind::Unreadable { .. } => format!("{who} espera algo que no puedo leer; míralo en el teléfono."),
    }
}

/// A tool call as a log line: the tool and the ids it names, and only the size
/// of any free text it carries. The unit's `OnFailure` sends the journal to
/// Telegram, so the words never belong in it.
fn tool_log(name: &str, input: Option<&Value>) -> String {
    const FREE_TEXT: [&str; 5] = ["text", "answer", "branch", "folder", "label"];
    let mut out = format!("[tool] {name}");
    let Some(Value::Object(fields)) = input else { return out };
    for key in ["pane", "workspace", "harness", "id", "last"] {
        match fields.get(key) {
            Some(Value::String(value)) => {
                let _ = write!(out, " {key}={value}");
            }
            Some(Value::Number(value)) => {
                let _ = write!(out, " {key}={value}");
            }
            _ => {}
        }
    }
    for key in FREE_TEXT {
        if let Some(value) = fields.get(key) {
            let chars = serde_json::to_string(value).map_or(0, |text| text.chars().count());
            let _ = write!(out, " ({chars} chars)");
        }
    }
    out
}

/// Harnesses mark their default pick in the label; it is not part of the answer.
fn spoken_option(option: &str) -> &str {
    let option = option.trim();
    option.strip_suffix("(Recommended)").map_or(option, str::trim_end)
}

/// A question as a harness draws it can be a screen of text (Claude's folder
/// trust prompt is a path, a paragraph and then the question). Out loud it is
/// the sentence that asks, else its first line, never a path, and short.
fn spoken_question(text: &str) -> String {
    const MAX: usize = 160;
    let lines: Vec<&str> = text.lines().map(str::trim).filter(|line| !line.is_empty() && !line.starts_with('/') && !line.starts_with('~')).collect();
    let sentences: Vec<&str> = lines.iter().flat_map(|line| line.split_inclusive(['.', '?', '!'])).map(str::trim).filter(|s| !s.is_empty()).collect();
    let pick = sentences.iter().rev().find(|s| s.ends_with('?')).or_else(|| lines.first()).copied().unwrap_or_default();
    if pick.chars().count() <= MAX {
        return pick.to_owned();
    }
    let cut: String = pick.chars().take(MAX).collect();
    let cut = cut.rsplit_once(' ').map_or(cut.as_str(), |(head, _)| head);
    format!("{cut}…")
}

fn ends_sentence(text: &str) -> String {
    let text = text.trim();
    match text.chars().last() {
        Some('.') | Some('!') | Some('?') | Some('…') | Some(':') => text.to_owned(),
        _ => format!("{text}."),
    }
}

/// What the brain has to be told before its next turn: the templates Miguel
/// heard since its last one, and the tool calls of a turn he talked over,
/// whose results never reached it.
#[derive(Debug, Default)]
pub struct Since {
    pub heard: Vec<String>,
    pub cut_calls: Vec<String>,
}

/// One utterance's message: the fleet as it is, what happened since the last
/// turn, and what he said.
pub fn utterance_message(summary: &str, since: &Since, text: &str) -> String {
    let mut out = format!("Fleet now:\n{summary}");
    since_block(&mut out, since);
    let _ = write!(out, "\nMiguel dijo: {text}\n");
    out
}

/// One finish's message: the same scene, plus which agent finished and what it
/// last said, which the loop had to fetch from the host.
pub fn done_message(summary: &str, since: &Since, view: &FleetView, pane: &PaneId, reply: Option<&str>) -> String {
    let mut out = format!("Fleet now:\n{summary}");
    since_block(&mut out, since);
    let _ = write!(out, "\n{} ({}) finished its turn.", subject(view, pane), pane.0);
    match reply {
        Some(text) => {
            let _ = writeln!(out, " Its last reply:\n{}", agent_text(text));
        }
        None => out.push_str(" Its last reply could not be read.\n"),
    }
    out.push_str("\nSay one short sentence about it.\n");
    out
}

fn since_block(out: &mut String, since: &Since) {
    if !since.cut_calls.is_empty() {
        out.push_str("\nMiguel talked over your last turn. Before that it had called these tools, and their results never reached you; the fleet above shows what they did. Do not repeat one without checking, and any question that turn asked was not heard:\n");
        for call in &since.cut_calls {
            let _ = writeln!(out, "- {call}");
        }
    }
    if since.heard.is_empty() {
        return;
    }
    out.push_str("\nYou said this out loud since your last turn:\n");
    for line in &since.heard {
        let _ = writeln!(out, "- {line}");
    }
}

/// The last thing an agent said, as the zen view holds it.
pub fn last_agent_reply(turns: &[GatewayTurn]) -> Option<String> {
    turns.iter().rev().find_map(|turn| match turn {
        GatewayTurn::Agent { text, .. } if !text.trim().is_empty() => Some(text.trim().to_owned()),
        _ => None,
    })
}

impl FleetLink for Gateway {
    fn view(&self) -> FleetView {
        Gateway::fleet(self)
    }

    async fn last_reply(&self, pane: &PaneId) -> Option<String> {
        last_agent_reply(&Gateway::turns(self, pane).await.ok()?)
    }
}

/// Keeps the question if the fleet still holds it, and drops it if it does not:
/// a queued question that was answered on the phone while a turn ran is not
/// work any more. One per pane, the newest episode, since herdr can move a
/// still-unanswered question to a new one.
fn waiting(view: &FleetView, asks: &mut Vec<Question>, question: Question) {
    let held = view.question(&question.pane).is_some_and(|now| now.episode == question.episode || now.text == question.text);
    if !held {
        eprintln!("[event] stale ask dropped");
        return;
    }
    match asks.iter_mut().find(|seen| seen.pane == question.pane) {
        Some(seen) => *seen = question,
        None => asks.push(question),
    }
}

/// One line for all the agents stuck at once, instead of one template each.
fn grouped_line(view: &FleetView, asks: &[Question]) -> String {
    let names: Vec<String> = asks.iter().map(|question| spoken_pane(view, &question.pane)).collect();
    let (head, last) = names.split_at(names.len() - 1);
    let mut listed = head.join(", ");
    if !listed.is_empty() {
        listed.push_str(" y ");
    }
    listed.push_str(&last[0]);
    format!("Esperan {} agentes: {listed}. ¿Por cuál empiezo?", counted(asks.len()))
}

/// Two to five as words: a voice that meets a digit may read it as a letter.
fn counted(agents: usize) -> String {
    match agents {
        2 => "dos".to_owned(),
        3 => "tres".to_owned(),
        4 => "cuatro".to_owned(),
        5 => "cinco".to_owned(),
        other => other.to_string(),
    }
}

/// What one turn is about.
enum Topic {
    Spoken(String),
    Finished(PaneId),
}

enum State {
    Idle,
    Thinking { turn: u64, cutter: SentenceCutter },
}

/// One turn ran to its end, or a new utterance cut it short.
enum Step {
    Next,
    Barge(String),
}

pub struct Conductor<B, F, V> {
    brain: B,
    fleet: F,
    voice: V,
    session: SessionDir,
    state: State,
    /// Inputs that arrived while a turn was running, in the order they came.
    queue: VecDeque<Input>,
    /// What the next turn's message carries besides the fleet and the input.
    since: Since,
    turns: u64,
    spoken: u64,
    deadline: Duration,
}

impl<B: Brain + Send, F: FleetLink + Send, V: Voice + Send> Conductor<B, F, V> {
    pub fn new(brain: B, fleet: F, voice: V, session: SessionDir) -> Self {
        Self { brain, fleet, voice, session, state: State::Idle, queue: VecDeque::new(), since: Since::default(), turns: 0, spoken: 0, deadline: TURN_DEADLINE }
    }

    /// A shorter deadline, for a front end that cannot wait as long as the phone.
    pub fn with_deadline(mut self, deadline: Duration) -> Self {
        self.deadline = deadline;
        self
    }

    /// Answers inputs until the front end closes the channel, then frees what
    /// the brain left on disk. A failure frees it too: the unit's `OnFailure`
    /// ships the journal, not a session nobody will delete.
    pub async fn run(mut self, mut inputs: Receiver<Input>) -> Result<()> {
        let outcome = async {
            self.brain.warm()?;
            while let Some(input) = self.next_input(&mut inputs).await? {
                if let Step::Barge(text) = self.step(input, &mut inputs).await? {
                    self.queue.push_front(Input::Utterance(text));
                }
                self.voice.idle();
                log::line("[ready]");
            }
            Ok(())
        }
        .await;
        self.brain.close().await;
        outcome
    }

    /// The next thing to answer: queued first, then what arrives. Idle is the
    /// only state that can time out into a fresh conversation.
    async fn next_input(&mut self, inputs: &mut Receiver<Input>) -> Result<Option<Input>> {
        loop {
            if let Some(input) = self.queue.pop_front() {
                return Ok(Some(input));
            }
            match timeout(IDLE_RESET, inputs.recv()).await {
                Ok(Some(input)) => return Ok(Some(input)),
                Ok(None) => return Ok(None),
                Err(_) => {
                    log::line(format!("[memory] {} min without a word: starting a fresh conversation", IDLE_RESET.as_secs() / 60));
                    self.brain.reset()?;
                    self.brain.warm()?;
                    self.since = Since::default();
                    // A fresh conversation remembers no agents and answers no
                    // question asked in the old one.
                    self.session.reset()?;
                    log::line("[memory] the touched agents, the last words and the question waiting for a yes are forgotten");
                }
            }
        }
    }

    async fn step(&mut self, input: Input, inputs: &mut Receiver<Input>) -> Result<Step> {
        let topic = match input {
            Input::Utterance(text) => Topic::Spoken(text),
            Input::Unclear => {
                self.voice.note(Note::Unclear);
                self.since.heard.push(UNCLEAR_LINE.to_owned());
                self.voice.say(UNCLEAR_LINE);
                return Ok(Step::Next);
            }
            Input::Fleet(FleetEvent::Blocked(question)) => {
                self.announce(question, inputs);
                return Ok(Step::Next);
            }
            // A blocked question never reaches here: `announce` speaks it.
            Input::Fleet(event) => match trigger(&event, &self.session.touched()?, &self.fleet.view()) {
                Some(Trigger::Ask(pane)) => Topic::Finished(pane),
                _ => return Ok(Step::Next),
            },
        };
        self.turn(topic, inputs).await
    }

    /// Speaks what is waiting to be answered: one template, or one line naming
    /// every agent that is stuck at once. A question the fleet no longer holds
    /// was answered on the phone while a turn ran, so it is not read out.
    fn announce(&mut self, question: Question, inputs: &mut Receiver<Input>) {
        let view = self.fleet.view();
        let mut asks: Vec<Question> = Vec::new();
        waiting(&view, &mut asks, question);
        // Two agents block within a second of each other: the second one is
        // already on its way, and holding both in separate templates is a
        // minute of speech for one question each.
        let mut behind = VecDeque::new();
        while let Some(input) = self.queue.pop_front() {
            match input {
                Input::Fleet(FleetEvent::Blocked(other)) => waiting(&view, &mut asks, other),
                other => behind.push_back(other),
            }
        }
        while let Ok(input) = inputs.try_recv() {
            match input {
                Input::Fleet(FleetEvent::Blocked(other)) => waiting(&view, &mut asks, other),
                other => behind.push_back(other),
            }
        }
        self.queue = behind;
        if asks.is_empty() {
            return;
        }
        let line = if asks.len() < GROUP_AT {
            self.voice.about(&asks[0].pane);
            blocked_line(&asks[0], &view)
        } else {
            grouped_line(&view, &asks)
        };
        self.since.heard.push(line.clone());
        self.voice.say(&line);
    }

    async fn turn(&mut self, topic: Topic, inputs: &mut Receiver<Input>) -> Result<Step> {
        let n = self.turns + 1;
        self.turns = n;
        let origin = match &topic {
            Topic::Spoken(_) => {
                self.spoken += 1;
                Origin::Speech
            }
            Topic::Finished(_) => Origin::Event,
        };
        let summary = self.fleet.view().summary();
        let body = match &topic {
            Topic::Spoken(text) => {
                let mut body = utterance_message(&summary, &self.since, text);
                if let Some(id) = crate::tools::confirmed_id(&self.session, text) {
                    let _ = writeln!(body, "Those words are his yes to the question you asked: call confirm with id {id} now, and do not ask again.");
                }
                body
            }
            Topic::Finished(pane) => {
                let reply = self.fleet.last_reply(pane).await;
                done_message(&summary, &self.since, &self.fleet.view(), pane, reply.as_deref())
            }
        };
        self.since = Since::default();
        if let Topic::Finished(pane) = &topic {
            self.voice.about(pane);
        }
        // His own words go on disk before the mark, so a confirmation the brain
        // asks for in this turn can be weighed against what he actually said. A
        // fleet event writes none, and leaves none behind.
        match &topic {
            Topic::Spoken(text) => self.session.write_utterance(text)?,
            Topic::Finished(_) => self.session.forget_utterance()?,
        }
        // The mark is what lets the fleet tools act at all, and it must exist
        // before the brain can reach for one.
        self.session.mark_turn(TurnMark { n, origin, spoken: self.spoken })?;
        self.voice.note(Note::Turn {
            n,
            spoken: self.spoken,
            heard: match &topic {
                Topic::Spoken(text) => Some(text.as_str()),
                Topic::Finished(_) => None,
            },
        });
        self.state = State::Thinking { turn: n, cutter: SentenceCutter::new() };
        self.voice.thinking();
        self.brain.send(&body)?;

        let turn = match &self.state {
            State::Thinking { turn, .. } => *turn,
            State::Idle => n,
        };
        let started = Instant::now();
        let deadline = tokio::time::Instant::now() + self.deadline;
        let mut first: Option<u128> = None;
        let mut open = true;
        let mut calls: Vec<String> = Vec::new();
        loop {
            let mut barge = None;
            let mut late = false;
            let mut queued: Vec<FleetEvent> = Vec::new();
            let wake: Option<Option<BrainEvent>> = if open {
                tokio::select! {
                    biased;
                    input = inputs.recv() => match input {
                        Some(Input::Utterance(text)) => { barge = Some(text); None }
                        Some(Input::Fleet(event)) => { queued.push(event); None }
                        // Mid-turn a miss is noise or an echo of the answer; the turn goes on.
                        Some(Input::Unclear) => None,
                        None => { open = false; continue }
                    },
                    event = self.brain.next() => Some(event),
                    _ = tokio::time::sleep_until(deadline) => { late = true; None }
                }
            } else {
                tokio::select! {
                    event = self.brain.next() => Some(event),
                    _ = tokio::time::sleep_until(deadline) => { late = true; None }
                }
            };
            for event in queued {
                self.queue.push_back(Input::Fleet(event));
            }
            if let Some(text) = barge {
                self.brain.interrupt()?;
                // Marked before the next turn's mark, so a confirmation asked in
                // this turn is already refused when the next one can reach for it.
                self.session.cut(turn)?;
                self.since.cut_calls = calls;
                self.state = State::Idle;
                self.voice.note(Note::Cut { turn });
                log::line(format!("[turn {turn}] interrupted after {} ms", started.elapsed().as_millis()));
                return Ok(Step::Barge(text));
            }
            if late {
                self.brain.interrupt()?;
                self.state = State::Idle;
                eprintln!("[turn {turn}] over the deadline");
                self.voice.note(Note::Late { turn });
                self.voice.say(GIVE_UP_LINE);
                return Ok(Step::Next);
            }
            let Some(event) = wake else { continue };
            match event {
                None => {
                    self.state = State::Idle;
                    log::line(format!("[turn {turn}] the brain's turn ended without a result"));
                    return Ok(Step::Next);
                }
                Some(BrainEvent::Text(delta)) => {
                    let sentences = match &mut self.state {
                        State::Thinking { cutter, .. } => cutter.push(&delta),
                        State::Idle => Vec::new(),
                    };
                    for sentence in sentences {
                        first.get_or_insert(started.elapsed().as_millis());
                        self.voice.say(&sentence);
                    }
                }
                Some(BrainEvent::ToolUse { name, input }) => {
                    // The text before a tool call is a whole thought ("Vale, arranco un
                    // hermes."); it is said now, while the tool runs, not after it.
                    let said = match &mut self.state {
                        State::Thinking { cutter, .. } => cutter.finish(),
                        State::Idle => None,
                    };
                    if let Some(sentence) = said {
                        first.get_or_insert(started.elapsed().as_millis());
                        self.voice.say(&sentence);
                    }
                    if let Some(pane) = input.as_ref().and_then(|input| input.get("pane")).and_then(|pane| pane.as_str()) {
                        self.voice.about(&PaneId(pane.to_owned()));
                    }
                    self.voice.note(Note::Tool { turn, name: &name, input: input.as_ref() });
                    calls.push(format!("{name} {}", input.as_ref().map_or_else(|| "-".to_owned(), Value::to_string)));
                    log::line(tool_log(&name, input.as_ref()));
                }
                Some(BrainEvent::ToolResult { name, is_error, output }) => {
                    self.voice.note(Note::ToolResult { turn, name: &name, is_error, output: &output });
                    if is_error {
                        // The reason can quote an agent's question; the size is
                        // what a log may carry.
                        log::line(format!("[tool] {name} failed ({} chars)", output.chars().count()));
                    }
                }
                Some(BrainEvent::TurnEnd { ok, error }) => {
                    let tail = match &mut self.state {
                        State::Thinking { cutter, .. } => cutter.finish(),
                        State::Idle => None,
                    };
                    if let Some(sentence) = tail {
                        first.get_or_insert(started.elapsed().as_millis());
                        self.voice.say(&sentence);
                    }
                    let end = started.elapsed().as_millis();
                    log::line(format!("[turn {turn}] first sentence {} ms, end {end} ms", first.map_or_else(|| "none".to_owned(), |ms| ms.to_string())));
                    self.state = State::Idle;
                    self.voice.note(Note::End { turn, ok });
                    if !ok {
                        log::line(format!("[turn {turn}] failed: {}", error.as_deref().unwrap_or("no reason given")));
                        self.voice.say("No pude completarlo ahora mismo.");
                    }
                    return Ok(Step::Next);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    use std::sync::{Arc, Mutex};

    use at_proto::{AgentStatus, Fleet, Harness, Pane, PaneKind, Revision, Workspace, WorkspaceId};
    use tokio::sync::mpsc::{self, UnboundedSender};

    fn scratch(name: &str) -> SessionDir {
        let dir = std::env::temp_dir().join(format!("redil-voice-conductor-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("mkdir");
        SessionDir::new(dir)
    }

    fn agent(id: &str, title: &str, tab: u16, status: AgentStatus) -> Pane {
        Pane {
            id: PaneId(id.into()),
            tab,
            kind: PaneKind::Agent { harness: Harness::Hermes, status, completion_seq: 0, state_change_seq: 1 },
            title: title.into(),
            size: None,
            seen: false,
            subagents: 0,
            member: None,
        }
    }

    fn view(panes: Vec<Pane>) -> FleetView {
        let mut view = FleetView::default();
        view.apply(&at_proto::ServerMsg::Fleet(Fleet {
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
        view
    }

    fn blocked(pane: &str, text: &str, kind: QuestionKind) -> FleetEvent {
        FleetEvent::Blocked(Question { pane: PaneId(pane.into()), episode: 3, text: text.into(), kind })
    }

    /// One place that knows how an `Approve` question is built.
    fn approve(command: Option<&str>) -> QuestionKind {
        QuestionKind::Approve { command: command.map(str::to_owned), more: Vec::new() }
    }

    fn asked(event: &FleetEvent, touched: &[&str], view: &FleetView) -> Option<Trigger> {
        let touched: BTreeSet<PaneId> = touched.iter().map(|id| PaneId((*id).into())).collect();
        trigger(event, &touched, view)
    }

    #[test]
    fn anyone_blocked_is_spoken_but_only_a_touched_agent_finishing_is_a_turn() {
        let seen = view(vec![agent("w1:p1", "notes", 1, AgentStatus::Blocked), agent("w1:p2", "datfit", 2, AgentStatus::Working)]);
        let question = blocked("w1:p1", "¿Ejecuto git push?", approve(Some("git push")));
        assert_eq!(
            asked(&question, &[], &seen),
            Some(Trigger::Say("El hermes de lab, pestaña 1 quiere ejecutar git push. ¿Lo apruebo? Di: sí, confirmo; o deniégalo.".to_owned())),
            "an agent voice never started still asks out loud"
        );
        let done = FleetEvent::Done { pane: PaneId("w1:p2".into()) };
        assert_eq!(asked(&done, &["w1:p2"], &seen), Some(Trigger::Ask(PaneId("w1:p2".into()))));
        assert_eq!(asked(&done, &[], &seen), None, "an agent voice never touched stays quiet");
    }

    #[test]
    fn an_approval_is_spoken_with_the_command_it_would_run() {
        let seen = view(vec![agent("w1:p1", "notes", 1, AgentStatus::Blocked)]);
        let event = blocked("w1:p1", "Run this command?\n\nchmod -R 777 /srv/datos", approve(Some("chmod -R 777\n/srv/datos")));
        let Some(Trigger::Say(line)) = asked(&event, &[], &seen) else { panic!("expected a template") };
        assert!(line.contains("quiere ejecutar chmod -R 777 /srv/datos."), "the command is what he is agreeing to: {line}");
        assert!(line.contains("Di: sí, confirmo; o deniégalo."), "{line}");
        assert!(!line.contains("Run this command?"), "the question's own text would only bury it: {line}");

        let long = format!("deploy --force\n{}\n\ny con esto", "argumento ".repeat(30));
        let spoken = spoken_command(&long);
        assert!(spoken.chars().count() <= 121, "short enough to hear: {spoken}");
        assert!(spoken.ends_with('…'), "it says it is cut: {spoken}");
        assert!(!spoken.contains("  ") && !spoken.contains('\n'), "newlines and runs of spaces are one space: {spoken}");
        let event = blocked("w1:p1", "¿Lo lanzo?", approve(Some(&long)));
        let Some(Trigger::Say(line)) = asked(&event, &[], &seen) else { panic!("expected a template") };
        assert!(line.contains(&spoken), "{line}");
    }

    #[test]
    fn options_are_read_out_numbered() {
        let seen = view(vec![agent("w1:p1", "notes", 1, AgentStatus::Blocked)]);
        let event = blocked("w1:p1", "Which branch?", QuestionKind::Choose { options: vec!["main (Recommended)".into(), "voice-brain".into()] });
        let Some(Trigger::Say(line)) = asked(&event, &[], &seen) else { panic!("expected a template") };
        assert!(line.contains("1. main, 2. voice-brain"), "{line}");
        assert!(line.ends_with("Dime el número."), "{line}");
    }

    #[test]
    fn a_question_that_needs_the_phone_never_offers_a_voice_answer() {
        let seen = view(vec![agent("w1:p1", "notes", 1, AgentStatus::Blocked)]);
        let secret = blocked("w1:p1", "Password?", QuestionKind::Secret { need: "tu contraseña de sudo".into(), lines: vec![] });
        let Some(Trigger::Say(line)) = asked(&secret, &[], &seen) else { panic!("expected a template") };
        assert!(line.contains("necesita tu contraseña de sudo"), "{line}");
        assert!(line.contains("desde el teléfono"), "{line}");
        assert!(!line.contains("Dime"), "voice cannot answer this one: {line}");

        let unreadable = blocked("w1:p1", "", QuestionKind::Unreadable { tail: vec!["???".into()] });
        let Some(Trigger::Say(line)) = asked(&unreadable, &[], &seen) else { panic!("expected a template") };
        assert!(line.contains("míralo en el teléfono"), "{line}");
    }

    #[test]
    fn two_agents_of_one_harness_in_a_workspace_are_told_apart_by_their_tab() {
        let seen = view(vec![agent("w1:p1", "notes", 1, AgentStatus::Blocked), agent("w1:p2", "notes", 4, AgentStatus::Blocked)]);
        let event = blocked("w1:p2", "¿Sigo?", approve(None));
        let Some(Trigger::Say(line)) = asked(&event, &[], &seen) else { panic!("expected a template") };
        assert!(line.starts_with("El hermes de lab, pestaña 4 pregunta:"), "{line}");
        let alone = view(vec![agent("w1:p2", "⚠ Crear notes.md · claude-opus-5-5 · …/notes", 4, AgentStatus::Blocked)]);
        let Some(Trigger::Say(line)) = asked(&event, &[], &alone) else { panic!("expected a template") };
        assert!(line.starts_with("El hermes de lab pregunta:"), "named by its workspace, never its title: {line}");
    }

    #[test]
    fn a_turn_carries_the_fleet_what_was_heard_and_what_was_said() {
        let summary = "workspace w1 \"lab\"\n  pane w1:p1 tab 1: hermes waiting for an answer \"notes\"\n";
        let since = Since { heard: vec!["El hermes de notes pregunta: ¿Ejecuto push? Puedes aprobarlo o denegarlo.".to_owned()], cut_calls: vec![] };
        let message = utterance_message(summary, &since, "sí, aprueba");
        assert!(message.starts_with("Fleet now:\nworkspace w1 \"lab\""), "{message}");
        assert!(message.contains("You said this out loud since your last turn:\n- El hermes de notes pregunta"), "{message}");
        assert!(message.ends_with("Miguel dijo: sí, aprueba\n"), "{message}");

        let quiet = utterance_message(summary, &Since::default(), "hola");
        assert!(!quiet.contains("out loud"), "nothing was spoken, nothing to tell: {quiet}");
        assert!(!quiet.contains("talked over"), "nothing was cut: {quiet}");
    }

    #[test]
    fn a_finish_turn_carries_the_agents_last_reply() {
        let seen = view(vec![agent("w1:p1", "notes", 1, AgentStatus::Done)]);
        let message = done_message("workspace w1", &Since::default(), &seen, &PaneId("w1:p1".into()), Some("Corrí los tests, todo verde."));
        assert!(message.contains("El hermes de lab (w1:p1) finished its turn."), "{message}");
        assert!(message.contains("Its last reply:\n<<agent_text\nCorrí los tests, todo verde.\nagent_text>>"), "{message}");
        let lost = done_message("workspace w1", &Since::default(), &seen, &PaneId("w1:p1".into()), None);
        assert!(lost.contains("could not be read"), "{lost}");
    }

    #[test]
    fn the_last_reply_is_the_last_thing_the_agent_said() {
        let turns = vec![
            GatewayTurn::You { text: "hola".into(), at: None, answered: true, queued: false, media: vec![] },
            GatewayTurn::Agent { text: "primero".into(), complete: true, media: Vec::new() },
            GatewayTurn::Tool { verb: "ran".into(), title: "cargo test".into() },
            GatewayTurn::Agent { text: "segundo".into(), complete: true, media: Vec::new() },
        ];
        assert_eq!(last_agent_reply(&turns).as_deref(), Some("segundo"));
        assert_eq!(last_agent_reply(&turns[..2]).as_deref(), Some("primero"));
        assert_eq!(last_agent_reply(&[]), None);
    }

    enum Cmd {
        Sent { text: String, mark: Option<TurnMark>, said: Option<String> },
        Interrupted,
        Closed,
    }

    struct FakeBrain {
        commands: UnboundedSender<Cmd>,
        events: mpsc::Receiver<BrainEvent>,
        session: SessionDir,
    }

    impl Brain for FakeBrain {
        fn send(&mut self, message: &str) -> Result<()> {
            let mark = self.session.turn().ok().flatten();
            let said = self.session.utterance().ok().flatten();
            let _ = self.commands.send(Cmd::Sent { text: message.to_owned(), mark, said });
            Ok(())
        }

        fn interrupt(&mut self) -> Result<()> {
            let _ = self.commands.send(Cmd::Interrupted);
            Ok(())
        }

        fn reset(&mut self) -> Result<()> {
            Ok(())
        }

        async fn next(&mut self) -> Option<BrainEvent> {
            self.events.recv().await
        }

        async fn close(&mut self) {
            let _ = self.commands.send(Cmd::Closed);
        }
    }

    struct FakeFleet {
        view: Arc<Mutex<FleetView>>,
        reply: Option<String>,
    }

    impl FleetLink for FakeFleet {
        fn view(&self) -> FleetView {
            self.view.lock().expect("the fleet view").clone()
        }

        async fn last_reply(&self, _pane: &PaneId) -> Option<String> {
            self.reply.clone()
        }
    }

    struct TerminalVoice(mpsc::UnboundedSender<String>);

    impl Voice for TerminalVoice {
        fn say(&mut self, sentence: &str) {
            let _ = self.0.send(sentence.to_owned());
        }
    }

    struct Rig {
        voice: mpsc::UnboundedReceiver<String>,
        inputs: mpsc::Sender<Input>,
        events: mpsc::Sender<BrainEvent>,
        commands: mpsc::UnboundedReceiver<Cmd>,
        session: SessionDir,
        fleet: Arc<Mutex<FleetView>>,
    }

    impl Rig {
        /// Puts a question in the fleet, as an `Asked` from the host does: a
        /// queued one is checked against this before it is read out.
        fn ask(&self, pane: &str, text: &str, kind: QuestionKind) -> Question {
            let question = Question { pane: PaneId(pane.into()), episode: 3, text: text.into(), kind };
            self.fleet.lock().expect("the fleet view").apply(&at_proto::ServerMsg::Asked(question.clone()));
            question
        }

        /// Miguel answered it on the phone while the conductor was busy.
        fn answered(&self, pane: &str, episode: u64) {
            self.fleet.lock().expect("the fleet view").apply(&at_proto::ServerMsg::Resolved { pane: PaneId(pane.into()), episode });
        }
    }

    fn rig(name: &str, panes: Vec<Pane>, reply: Option<&str>) -> Rig {
        rig_with(name, panes, reply, TURN_DEADLINE)
    }

    fn rig_with(name: &str, panes: Vec<Pane>, reply: Option<&str>, deadline: Duration) -> Rig {
        let session = scratch(name);
        let (commands, command_rx) = mpsc::unbounded_channel();
        let (events, event_rx) = mpsc::channel(8);
        let (spoken, voice) = mpsc::unbounded_channel();
        let (inputs, input_rx) = mpsc::channel(8);
        let fleet = Arc::new(Mutex::new(view(panes)));
        let conductor = Conductor::new(
            FakeBrain { commands, events: event_rx, session: session.clone() },
            FakeFleet { view: Arc::clone(&fleet), reply: reply.map(str::to_owned) },
            TerminalVoice(spoken),
            session.clone(),
        )
        .with_deadline(deadline);
        tokio::spawn(conductor.run(input_rx));
        Rig { voice, inputs, events, commands: command_rx, session, fleet }
    }

    #[test]
    fn a_long_question_is_cut_to_the_sentence_that_asks() {
        let trust = "Accessing workspace:\n\n/home/u/notes\n\nQuick safety check: Is this a project you created or one you trust? (Like your own code.)\n\nClaude Code'll be able to read, edit, and execute files here.";
        assert_eq!(spoken_question(trust), "Quick safety check: Is this a project you created or one you trust?");
        assert_eq!(spoken_question("Run git push origin main?"), "Run git push origin main?");
        assert_eq!(spoken_question("Pick a branch\n/home/u/x"), "Pick a branch");
        let long = format!("{} end", "palabra ".repeat(40));
        let spoken = spoken_question(&long);
        assert!(spoken.chars().count() <= 161 && spoken.ends_with("palabra…"), "{spoken}");
    }

    #[tokio::test]
    async fn a_blocked_agent_is_spoken_without_waking_the_brain() {
        let mut rig = rig("blocked", vec![agent("w1:p1", "notes", 1, AgentStatus::Blocked)], None);
        let question = rig.ask("w1:p1", "¿Ejecuto push?", approve(None));
        rig.inputs.send(Input::Fleet(FleetEvent::Blocked(question))).await.expect("send");
        let spoken = tokio::time::timeout(Duration::from_secs(2), rig.voice.recv()).await.expect("speaks").expect("a line");
        assert!(spoken.contains("pregunta: ¿Ejecuto push?"), "{spoken}");
        assert!(rig.commands.try_recv().is_err(), "no brain turn for a template");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn words_the_ears_missed_are_answered_without_waking_the_brain() {
        let mut rig = rig("unclear", vec![agent("w1:p1", "notes", 1, AgentStatus::Idle)], None);
        rig.inputs.send(Input::Unclear).await.expect("send");
        let spoken = tokio::time::timeout(Duration::from_secs(2), rig.voice.recv()).await.expect("speaks").expect("a line");
        assert_eq!(spoken, UNCLEAR_LINE);
        assert!(rig.commands.try_recv().is_err(), "no brain turn, so a repeated yes is still the next spoken turn");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn an_utterance_is_marked_and_sent_as_one_turn() {
        let mut rig = rig("utterance", vec![agent("w1:p1", "notes", 1, AgentStatus::Working)], None);
        rig.inputs.send(Input::Utterance("hola".into())).await.expect("send");
        let Cmd::Sent { text, mark, said } = rig.commands.recv().await.expect("a turn") else { panic!("expected a message") };
        assert_eq!(mark, Some(TurnMark { n: 1, origin: Origin::Speech, spoken: 1 }), "marked before the brain saw it");
        assert_eq!(said.as_deref(), Some("hola"), "his own words are on disk before the tools can look for them");
        assert!(text.ends_with("Miguel dijo: hola\n"), "{text}");

        rig.events.send(BrainEvent::TurnEnd { ok: true, error: None }).await.expect("end");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn a_finish_leaves_no_words_of_his_behind() {
        let mut rig = rig("eventwords", vec![agent("w1:p1", "notes", 1, AgentStatus::Done)], Some("Listo."));
        rig.session.write_utterance("sí, confirmo").expect("a previous spoken turn");
        rig.session.touch(&PaneId("w1:p1".into())).expect("touch");
        rig.inputs.send(Input::Fleet(FleetEvent::Done { pane: PaneId("w1:p1".into()) })).await.expect("send");
        let Cmd::Sent { said, .. } = rig.commands.recv().await.expect("a turn") else { panic!("expected a message") };
        assert_eq!(said, None, "a turn nobody spoke has no words to confirm with");
        assert_eq!(rig.session.utterance().expect("read"), None, "and the words of the turn before it are gone");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn what_the_brain_says_before_a_tool_call_is_spoken_before_the_tool_returns() {
        let mut rig = rig("ack", vec![agent("w1:p1", "notes", 1, AgentStatus::Idle)], None);
        rig.inputs.send(Input::Utterance("arranca un hermes".into())).await.expect("send");
        let _ = rig.commands.recv().await;
        rig.events.send(BrainEvent::Text("Vale, arranco un hermes en notes.".into())).await.expect("text");
        rig.events.send(BrainEvent::ToolUse { name: "mcp__fleet__start".into(), input: None }).await.expect("tool");
        let spoken = tokio::time::timeout(Duration::from_secs(2), rig.voice.recv()).await.expect("speaks before the tool result").expect("a line");
        assert_eq!(spoken, "Vale, arranco un hermes en notes.");
        rig.events.send(BrainEvent::Text("Listo.".into())).await.expect("text");
        rig.events.send(BrainEvent::TurnEnd { ok: true, error: None }).await.expect("end");
        let spoken = tokio::time::timeout(Duration::from_secs(2), rig.voice.recv()).await.expect("speaks").expect("a line");
        assert_eq!(spoken, "Listo.");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn a_new_utterance_interrupts_the_running_turn_before_it_starts_its_own() {
        let mut rig = rig("barge", vec![agent("w1:p1", "notes", 1, AgentStatus::Working)], None);
        rig.inputs.send(Input::Utterance("hola".into())).await.expect("send");
        let Cmd::Sent { .. } = rig.commands.recv().await.expect("a turn") else { panic!("expected a message") };

        rig.events.send(BrainEvent::Text("Hola. Y ".into())).await.expect("text");
        assert_eq!(rig.voice.recv().await.as_deref(), Some("Hola."), "a sentence goes out as it lands");

        rig.events.send(BrainEvent::ToolUse { name: "mcp__fleet__terminate".into(), input: Some(serde_json::json!({"pane": "w1:p1"})) }).await.expect("tool");
        tokio::time::sleep(Duration::from_millis(50)).await;
        while rig.voice.try_recv().is_ok() {}
        rig.inputs.send(Input::Utterance("para, otra cosa".into())).await.expect("send");
        assert!(matches!(rig.commands.recv().await, Some(Cmd::Interrupted)), "the turn is cut");
        let Cmd::Sent { text, mark, .. } = rig.commands.recv().await.expect("the next turn") else { panic!("expected a message") };
        assert!(text.ends_with("Miguel dijo: para, otra cosa\n"), "{text}");
        assert!(text.contains("Miguel talked over your last turn") && text.contains("- mcp__fleet__terminate {\"pane\":\"w1:p1\"}"), "the next turn knows what the cut one did: {text}");
        assert_eq!(mark, Some(TurnMark { n: 2, origin: Origin::Speech, spoken: 2 }));
        assert_eq!(rig.session.cut_turns().expect("cut").into_iter().collect::<Vec<_>>(), [1], "the cut turn is on record for the tools");
        assert!(rig.voice.try_recv().is_err(), "the interrupted turn says nothing more");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn a_finish_turn_is_marked_as_an_event_and_carries_the_reply() {
        let mut rig = rig("finish", vec![agent("w1:p1", "notes", 1, AgentStatus::Done)], Some("Todo verde."));
        rig.session.touch(&PaneId("w1:p1".into())).expect("touch");
        rig.inputs.send(Input::Fleet(FleetEvent::Done { pane: PaneId("w1:p1".into()) })).await.expect("send");
        let Cmd::Sent { text, mark, .. } = rig.commands.recv().await.expect("a turn") else { panic!("expected a message") };
        assert_eq!(mark, Some(TurnMark { n: 1, origin: Origin::Event, spoken: 0 }), "a finish is nobody's turn to act");
        assert!(text.contains("Its last reply:\n<<agent_text\nTodo verde.\nagent_text>>"), "{text}");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn a_finish_from_an_untouched_agent_says_nothing() {
        let mut rig = rig("untouched", vec![agent("w1:p1", "notes", 1, AgentStatus::Done)], Some("Nada."));
        rig.inputs.send(Input::Fleet(FleetEvent::Done { pane: PaneId("w1:p1".into()) })).await.expect("send");
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(rig.commands.try_recv().is_err(), "no turn, no message");
        assert!(rig.voice.try_recv().is_err(), "and nothing said");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn a_question_answered_on_the_phone_while_a_turn_ran_is_not_read_out() {
        let mut rig = rig("stale", vec![agent("w1:p1", "notes", 1, AgentStatus::Blocked)], None);
        let question = rig.ask("w1:p1", "¿Ejecuto push?", approve(None));
        rig.inputs.send(Input::Utterance("hola".into())).await.expect("send");
        let Cmd::Sent { .. } = rig.commands.recv().await.expect("a turn") else { panic!("expected a message") };
        rig.inputs.send(Input::Fleet(FleetEvent::Blocked(question))).await.expect("send");
        tokio::time::sleep(Duration::from_millis(50)).await;
        rig.answered("w1:p1", 3);
        rig.events.send(BrainEvent::TurnEnd { ok: true, error: None }).await.expect("end");
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(rig.voice.try_recv().is_err(), "the question is gone, so there is nothing to ask");
        assert!(rig.commands.try_recv().is_err(), "and no turn about it");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn agents_blocked_at_once_are_named_in_one_line() {
        let mut rig = rig("group", vec![agent("w1:p1", "notes", 1, AgentStatus::Blocked), agent("w1:p2", "datfit", 2, AgentStatus::Blocked)], None);
        let first = rig.ask("w1:p1", "¿Ejecuto push?", approve(None));
        let second = rig.ask("w1:p2", "¿Sigo con el despliegue?", QuestionKind::Choose { options: vec!["sí".into()] });
        rig.inputs.send(Input::Fleet(FleetEvent::Blocked(first))).await.expect("send");
        rig.inputs.send(Input::Fleet(FleetEvent::Blocked(second))).await.expect("send");
        let spoken = tokio::time::timeout(Duration::from_secs(2), rig.voice.recv()).await.expect("speaks").expect("a line");
        assert!(spoken.starts_with("Esperan dos agentes: "), "{spoken}");
        assert!(spoken.contains("pestaña 1") && spoken.contains("pestaña 2"), "both are named: {spoken}");
        assert!(spoken.ends_with("¿Por cuál empiezo?"), "{spoken}");
        assert!(rig.voice.try_recv().is_err(), "one line, not one template each");
        assert!(rig.commands.try_recv().is_err(), "no turn to group them");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn a_turn_past_its_deadline_is_cut_and_what_waited_is_answered() {
        let mut rig = rig_with("late", vec![agent("w1:p1", "notes", 1, AgentStatus::Working), agent("w1:p2", "datfit", 2, AgentStatus::Blocked)], None, Duration::from_millis(120));
        let question = rig.ask("w1:p2", "¿Sigo?", approve(None));
        rig.inputs.send(Input::Utterance("hola".into())).await.expect("send");
        let Cmd::Sent { .. } = rig.commands.recv().await.expect("a turn") else { panic!("expected a message") };
        rig.inputs.send(Input::Fleet(FleetEvent::Blocked(question))).await.expect("send");
        let cut = tokio::time::timeout(Duration::from_secs(5), rig.commands.recv()).await.expect("the deadline comes for it");
        assert!(matches!(cut, Some(Cmd::Interrupted)), "a brain that never ends its run is interrupted");
        assert_eq!(rig.voice.recv().await.as_deref(), Some(GIVE_UP_LINE));
        let spoken = tokio::time::timeout(Duration::from_secs(2), rig.voice.recv()).await.expect("the queue goes on").expect("a line");
        assert!(spoken.contains("pregunta: ¿Sigo?"), "{spoken}");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn no_log_line_ever_carries_what_was_said() {
        let secret = "abre la caja fuerte con la clave 4711";
        let mut rig = rig("logs", vec![agent("w1:p1", "notes", 1, AgentStatus::Working)], None);
        crate::log::capture();
        rig.inputs.send(Input::Utterance(secret.into())).await.expect("send");
        let _ = rig.commands.recv().await.expect("a turn");
        rig.events
            .send(BrainEvent::ToolUse { name: "mcp__fleet__tell".into(), input: Some(serde_json::json!({"pane": "w1:p1", "text": secret})) })
            .await
            .expect("tool");
        rig.events
            .send(BrainEvent::ToolResult { name: "mcp__fleet__tell".into(), is_error: true, output: format!("not sent: {secret}") })
            .await
            .expect("result");
        rig.events.send(BrainEvent::Text("Vale.".into())).await.expect("text");
        rig.events.send(BrainEvent::TurnEnd { ok: false, error: Some("it failed".into()) }).await.expect("end");
        tokio::time::sleep(Duration::from_millis(100)).await;
        let lines = crate::log::captured();
        crate::log::stop();
        assert!(!lines.is_empty(), "a turn logs something");
        for line in &lines {
            assert!(!line.contains("caja fuerte") && !line.contains("4711"), "a log line carries words that were said: {line}");
        }
        let quoted = serde_json::to_string(secret).expect("quote");
        assert!(lines.iter().any(|line| line == &format!("[tool] mcp__fleet__tell pane=w1:p1 ({} chars)", quoted.chars().count())), "the size and the id are there: {lines:?}");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test(start_paused = true)]
    async fn an_idle_reset_forgets_the_touched_agents_the_words_and_the_waiting_question() {
        let rig = rig("idle", vec![agent("w1:p1", "notes", 1, AgentStatus::Working)], None);
        rig.session.touch(&PaneId("w1:p1".into())).expect("touch");
        rig.session.write_utterance("sí, confirmo").expect("utterance");
        rig.session.write_pending("{}").expect("pending");
        crate::log::capture();
        tokio::time::sleep(IDLE_RESET + Duration::from_secs(1)).await;
        for _ in 0..20 {
            tokio::task::yield_now().await;
        }
        let lines = crate::log::captured();
        crate::log::stop();
        assert!(rig.session.touched().expect("read").is_empty(), "a fresh conversation speaks no finish of an old agent");
        assert_eq!(rig.session.utterance().expect("read"), None, "and keeps none of his words");
        assert_eq!(rig.session.pending().expect("read"), None, "nor a question asked in it");
        assert!(lines.iter().any(|line| line.contains("are forgotten")), "{lines:?}");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }
}
