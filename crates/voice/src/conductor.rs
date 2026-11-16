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
use at_proto::{PaneId, PaneKind, Question, QuestionKind, Turn as GatewayTurn};
use tokio::sync::mpsc::Receiver;
use tokio::time::timeout;

use crate::brain::{Brain, BrainEvent};
use crate::fleet::{harness_name, FleetEvent, FleetView};
use crate::gateway::Gateway;
use crate::say::SentenceCutter;
use crate::session::{Origin, SessionDir, Turn as TurnMark};

/// A voice session keeps its conversation this long without a word; past it,
/// the brain starts fresh so an old thread can't steer a new one.
const IDLE_RESET: Duration = Duration::from_secs(600);

/// Something the conductor has to answer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Input {
    /// Miguel said this, already transcribed.
    Utterance(String),
    /// The fleet changed.
    Fleet(FleetEvent),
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

/// How an agent is named out loud: its harness and its workspace, never its
/// pane id or its title (a title is the harness's status line, not a name).
fn subject(view: &FleetView, pane: &PaneId) -> String {
    let Some((workspace, found)) = view.pane(pane) else { return "Un agente".to_owned() };
    let PaneKind::Agent { harness, .. } = &found.kind else { return "Un terminal".to_owned() };
    let twins = workspace.panes.iter().filter(|other| matches!(&other.kind, PaneKind::Agent { harness: h, .. } if h == harness)).count();
    let harness = harness_name(harness).to_lowercase();
    if twins > 1 {
        format!("El {harness} de {}, pestaña {}", workspace.label, found.tab)
    } else {
        format!("El {harness} de {}", workspace.label)
    }
}

fn blocked_line(question: &Question, view: &FleetView) -> String {
    let who = subject(view, &question.pane);
    let asked = ends_sentence(&spoken_question(&question.text));
    match &question.kind {
        QuestionKind::Approve { .. } => format!("{who} pregunta: {asked} Puedes aprobarlo o denegarlo."),
        QuestionKind::Choose { options } => {
            let numbered: Vec<String> = options.iter().enumerate().map(|(at, option)| format!("{}. {}", at + 1, spoken_option(option))).collect();
            format!("{who} pregunta: {asked} Las opciones son: {}. Dime el número.", numbered.join(", "))
        }
        QuestionKind::Text => format!("{who} pregunta: {asked} Dime qué le contesto."),
        QuestionKind::Secret { need, .. } => format!("{who} necesita {need}; contéstale desde el teléfono."),
        QuestionKind::Unreadable { .. } => format!("{who} espera algo que no puedo leer; míralo en el teléfono."),
    }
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

/// One utterance's message: the fleet as it is, what Miguel heard since the
/// last turn, and what he said.
pub fn utterance_message(summary: &str, heard: &[String], text: &str) -> String {
    let mut out = format!("Fleet now:\n{summary}");
    heard_block(&mut out, heard);
    let _ = write!(out, "\nMiguel dijo: {text}\n");
    out
}

/// One finish's message: the same scene, plus which agent finished and what it
/// last said, which the loop had to fetch from the host.
pub fn done_message(summary: &str, heard: &[String], view: &FleetView, pane: &PaneId, reply: Option<&str>) -> String {
    let mut out = format!("Fleet now:\n{summary}");
    heard_block(&mut out, heard);
    let _ = write!(out, "\n{} ({}) finished its turn.", subject(view, pane), pane.0);
    match reply {
        Some(text) => {
            let _ = write!(out, " Its last reply:\n{text}\n");
        }
        None => out.push_str(" Its last reply could not be read.\n"),
    }
    out.push_str("\nSay one short sentence about it.\n");
    out
}

fn heard_block(out: &mut String, heard: &[String]) {
    if heard.is_empty() {
        return;
    }
    out.push_str("\nYou said this out loud since your last turn:\n");
    for line in heard {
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
    /// Templates spoken since the last turn, so the brain knows what was heard.
    heard: Vec<String>,
    turns: u64,
}

impl<B: Brain + Send, F: FleetLink + Send, V: Voice + Send> Conductor<B, F, V> {
    pub fn new(brain: B, fleet: F, voice: V, session: SessionDir) -> Self {
        Self { brain, fleet, voice, session, state: State::Idle, queue: VecDeque::new(), heard: Vec::new(), turns: 0 }
    }

    /// Answers inputs until the front end closes the channel, then frees what
    /// the brain left on disk.
    pub async fn run(mut self, mut inputs: Receiver<Input>) -> Result<()> {
        self.brain.warm()?;
        while let Some(input) = self.next_input(&mut inputs).await? {
            if let Step::Barge(text) = self.step(input, &mut inputs).await? {
                self.queue.push_front(Input::Utterance(text));
            }
            self.voice.idle();
            eprintln!("[ready]");
        }
        self.brain.close().await;
        Ok(())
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
                    eprintln!("[memory] {} min without a word: starting a fresh conversation", IDLE_RESET.as_secs() / 60);
                    self.brain.reset()?;
                    self.brain.warm()?;
                    self.heard.clear();
                }
            }
        }
    }

    async fn step(&mut self, input: Input, inputs: &mut Receiver<Input>) -> Result<Step> {
        let topic = match input {
            Input::Utterance(text) => Topic::Spoken(text),
            Input::Fleet(event) => {
                let touched = self.session.touched()?;
                match trigger(&event, &touched, &self.fleet.view()) {
                    None => return Ok(Step::Next),
                    Some(Trigger::Say(line)) => {
                        if let FleetEvent::Blocked(question) = &event {
                            self.voice.about(&question.pane);
                        }
                        self.heard.push(line.clone());
                        self.voice.say(&line);
                        return Ok(Step::Next);
                    }
                    Some(Trigger::Ask(pane)) => Topic::Finished(pane),
                }
            }
        };
        self.turn(topic, inputs).await
    }

    async fn turn(&mut self, topic: Topic, inputs: &mut Receiver<Input>) -> Result<Step> {
        let n = self.turns + 1;
        self.turns = n;
        let origin = match &topic {
            Topic::Spoken(_) => Origin::Speech,
            Topic::Finished(_) => Origin::Event,
        };
        let summary = self.fleet.view().summary();
        let body = match &topic {
            Topic::Spoken(text) => utterance_message(&summary, &self.heard, text),
            Topic::Finished(pane) => {
                let reply = self.fleet.last_reply(pane).await;
                done_message(&summary, &self.heard, &self.fleet.view(), pane, reply.as_deref())
            }
        };
        self.heard.clear();
        if let Topic::Finished(pane) = &topic {
            self.voice.about(pane);
        }
        // The mark is what lets the fleet tools act at all, and it must exist
        // before the brain can reach for one.
        self.session.mark_turn(TurnMark { n, origin })?;
        self.state = State::Thinking { turn: n, cutter: SentenceCutter::new() };
        self.voice.thinking();
        self.brain.send(&body)?;

        let turn = match &self.state {
            State::Thinking { turn, .. } => *turn,
            State::Idle => n,
        };
        let started = Instant::now();
        let mut first: Option<u128> = None;
        let mut open = true;
        loop {
            let mut barge = None;
            let mut queued: Vec<FleetEvent> = Vec::new();
            let wake: Option<Option<BrainEvent>> = if open {
                tokio::select! {
                    biased;
                    input = inputs.recv() => match input {
                        Some(Input::Utterance(text)) => { barge = Some(text); None }
                        Some(Input::Fleet(event)) => { queued.push(event); None }
                        None => { open = false; continue }
                    },
                    event = self.brain.next() => Some(event),
                }
            } else {
                Some(self.brain.next().await)
            };
            for event in queued {
                self.queue.push_back(Input::Fleet(event));
            }
            if let Some(text) = barge {
                self.brain.interrupt()?;
                self.state = State::Idle;
                eprintln!("[turn {turn}] interrupted after {} ms", started.elapsed().as_millis());
                return Ok(Step::Barge(text));
            }
            let Some(event) = wake else { continue };
            match event {
                None => {
                    self.state = State::Idle;
                    eprintln!("[turn {turn}] the brain's turn ended without a result");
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
                    let input = input.map_or_else(|| "-".to_owned(), |input| input.to_string());
                    eprintln!("[tool] {name} {input}");
                }
                Some(BrainEvent::ToolResult { name, is_error, output }) => {
                    if is_error {
                        let why = output.lines().next().unwrap_or_default();
                        eprintln!("[tool] {name} failed: {why}");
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
                    eprintln!("[turn {turn}] first sentence {} ms, end {end} ms", first.map_or_else(|| "none".to_owned(), |ms| ms.to_string()));
                    self.state = State::Idle;
                    if !ok {
                        eprintln!("[turn {turn}] failed: {}", error.as_deref().unwrap_or("no reason given"));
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

    use at_proto::{AgentStatus, Fleet, Harness, Pane, Revision, Workspace, WorkspaceId};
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
            }],
        }));
        view
    }

    fn blocked(pane: &str, text: &str, kind: QuestionKind) -> FleetEvent {
        FleetEvent::Blocked(Question { pane: PaneId(pane.into()), episode: 3, text: text.into(), kind })
    }

    fn asked(event: &FleetEvent, touched: &[&str], view: &FleetView) -> Option<Trigger> {
        let touched: BTreeSet<PaneId> = touched.iter().map(|id| PaneId((*id).into())).collect();
        trigger(event, &touched, view)
    }

    #[test]
    fn anyone_blocked_is_spoken_but_only_a_touched_agent_finishing_is_a_turn() {
        let seen = view(vec![agent("w1:p1", "notes", 1, AgentStatus::Blocked), agent("w1:p2", "datfit", 2, AgentStatus::Working)]);
        let question = blocked("w1:p1", "¿Ejecuto git push?", QuestionKind::Approve { command: Some("git push".into()) });
        assert_eq!(
            asked(&question, &[], &seen),
            Some(Trigger::Say("El hermes de lab, pestaña 1 pregunta: ¿Ejecuto git push? Puedes aprobarlo o denegarlo.".to_owned())),
            "an agent voice never started still asks out loud"
        );
        let done = FleetEvent::Done { pane: PaneId("w1:p2".into()) };
        assert_eq!(asked(&done, &["w1:p2"], &seen), Some(Trigger::Ask(PaneId("w1:p2".into()))));
        assert_eq!(asked(&done, &[], &seen), None, "an agent voice never touched stays quiet");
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
        let event = blocked("w1:p2", "¿Sigo?", QuestionKind::Approve { command: None });
        let Some(Trigger::Say(line)) = asked(&event, &[], &seen) else { panic!("expected a template") };
        assert!(line.starts_with("El hermes de lab, pestaña 4 pregunta:"), "{line}");
        let alone = view(vec![agent("w1:p2", "⚠ Crear notes.md · claude-opus-5-5 · …/notes", 4, AgentStatus::Blocked)]);
        let Some(Trigger::Say(line)) = asked(&event, &[], &alone) else { panic!("expected a template") };
        assert!(line.starts_with("El hermes de lab pregunta:"), "named by its workspace, never its title: {line}");
    }

    #[test]
    fn a_turn_carries_the_fleet_what_was_heard_and_what_was_said() {
        let summary = "workspace w1 \"lab\"\n  pane w1:p1 tab 1: hermes waiting for an answer \"notes\"\n";
        let heard = vec!["El hermes de notes pregunta: ¿Ejecuto push? Puedes aprobarlo o denegarlo.".to_owned()];
        let message = utterance_message(summary, &heard, "sí, aprueba");
        assert!(message.starts_with("Fleet now:\nworkspace w1 \"lab\""), "{message}");
        assert!(message.contains("You said this out loud since your last turn:\n- El hermes de notes pregunta"), "{message}");
        assert!(message.ends_with("Miguel dijo: sí, aprueba\n"), "{message}");

        let quiet = utterance_message(summary, &[], "hola");
        assert!(!quiet.contains("out loud"), "nothing was spoken, nothing to tell: {quiet}");
    }

    #[test]
    fn a_finish_turn_carries_the_agents_last_reply() {
        let seen = view(vec![agent("w1:p1", "notes", 1, AgentStatus::Done)]);
        let message = done_message("workspace w1", &[], &seen, &PaneId("w1:p1".into()), Some("Corrí los tests, todo verde."));
        assert!(message.contains("El hermes de lab (w1:p1) finished its turn."), "{message}");
        assert!(message.contains("Its last reply:\nCorrí los tests, todo verde."), "{message}");
        let lost = done_message("workspace w1", &[], &seen, &PaneId("w1:p1".into()), None);
        assert!(lost.contains("could not be read"), "{lost}");
    }

    #[test]
    fn the_last_reply_is_the_last_thing_the_agent_said() {
        let turns = vec![
            GatewayTurn::You { text: "hola".into(), at: None, answered: true, queued: false, media: vec![] },
            GatewayTurn::Agent { text: "primero".into(), complete: true },
            GatewayTurn::Tool { verb: "ran".into(), title: "cargo test".into() },
            GatewayTurn::Agent { text: "segundo".into(), complete: true },
        ];
        assert_eq!(last_agent_reply(&turns).as_deref(), Some("segundo"));
        assert_eq!(last_agent_reply(&turns[..2]).as_deref(), Some("primero"));
        assert_eq!(last_agent_reply(&[]), None);
    }

    enum Cmd {
        Sent { text: String, mark: Option<TurnMark> },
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
            let _ = self.commands.send(Cmd::Sent { text: message.to_owned(), mark });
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
        view: FleetView,
        reply: Option<String>,
    }

    impl FleetLink for FakeFleet {
        fn view(&self) -> FleetView {
            self.view.clone()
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
    }

    fn rig(name: &str, panes: Vec<Pane>, reply: Option<&str>) -> Rig {
        let session = scratch(name);
        let (commands, command_rx) = mpsc::unbounded_channel();
        let (events, event_rx) = mpsc::channel(8);
        let (spoken, voice) = mpsc::unbounded_channel();
        let (inputs, input_rx) = mpsc::channel(8);
        let conductor = Conductor::new(
            FakeBrain { commands, events: event_rx, session: session.clone() },
            FakeFleet { view: view(panes), reply: reply.map(str::to_owned) },
            TerminalVoice(spoken),
            session.clone(),
        );
        tokio::spawn(conductor.run(input_rx));
        Rig { voice, inputs, events, commands: command_rx, session }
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
        rig.inputs.send(Input::Fleet(blocked("w1:p1", "¿Ejecuto push?", QuestionKind::Approve { command: None }))).await.expect("send");
        let spoken = tokio::time::timeout(Duration::from_secs(2), rig.voice.recv()).await.expect("speaks").expect("a line");
        assert!(spoken.contains("pregunta: ¿Ejecuto push?"), "{spoken}");
        assert!(rig.commands.try_recv().is_err(), "no brain turn for a template");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn an_utterance_is_marked_and_sent_as_one_turn() {
        let mut rig = rig("utterance", vec![agent("w1:p1", "notes", 1, AgentStatus::Working)], None);
        rig.inputs.send(Input::Utterance("hola".into())).await.expect("send");
        let Cmd::Sent { text, mark } = rig.commands.recv().await.expect("a turn") else { panic!("expected a message") };
        assert_eq!(mark, Some(TurnMark { n: 1, origin: Origin::Speech }), "marked before the brain saw it");
        assert!(text.ends_with("Miguel dijo: hola\n"), "{text}");

        rig.events.send(BrainEvent::TurnEnd { ok: true, error: None }).await.expect("end");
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

        rig.inputs.send(Input::Utterance("para, otra cosa".into())).await.expect("send");
        assert!(matches!(rig.commands.recv().await, Some(Cmd::Interrupted)), "the turn is cut");
        let Cmd::Sent { text, mark } = rig.commands.recv().await.expect("the next turn") else { panic!("expected a message") };
        assert!(text.ends_with("Miguel dijo: para, otra cosa\n"), "{text}");
        assert_eq!(mark, Some(TurnMark { n: 2, origin: Origin::Speech }));
        assert!(rig.voice.try_recv().is_err(), "the interrupted turn says nothing more");
        fs::remove_dir_all(rig.session.path()).expect("cleanup");
    }

    #[tokio::test]
    async fn a_finish_turn_is_marked_as_an_event_and_carries_the_reply() {
        let mut rig = rig("finish", vec![agent("w1:p1", "notes", 1, AgentStatus::Done)], Some("Todo verde."));
        rig.session.touch(&PaneId("w1:p1".into())).expect("touch");
        rig.inputs.send(Input::Fleet(FleetEvent::Done { pane: PaneId("w1:p1".into()) })).await.expect("send");
        let Cmd::Sent { text, mark } = rig.commands.recv().await.expect("a turn") else { panic!("expected a message") };
        assert_eq!(mark, Some(TurnMark { n: 1, origin: Origin::Event }), "a finish is nobody's turn to act");
        assert!(text.contains("Its last reply:\nTodo verde."), "{text}");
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
}
