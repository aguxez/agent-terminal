//! Who to ring, and what to type into them.
//!
//! A worker idle at its prompt never runs `vb wait` by itself, so the host says
//! something when work arrives: a task that is ready for a bound profile, a task
//! nobody is assigned when somebody in its channel is idle, or a message that
//! mentions a bound profile's actor. This module is the rule and nothing else,
//! so every case below is a unit test; `glue` is the I/O that feeds it.
//!
//! A ring is one line typed into the agent's composer, which submits it as its
//! next prompt. Three rules shape when:
//!
//! - only a terminal that is neither working nor blocked is rung, so nothing is
//!   typed onto an agent in the middle of a turn or onto an open question;
//! - a profile is told about one thread once per idle stretch, so a worker that
//!   ignores its ring is not nagged every tick, and a worker that worked and
//!   came back idle can be told again, even when its turn was too short to be
//!   seen working;
//! - a ring that could not be sent waited for the profile, so it is typed when
//!   that profile is next idle.

use std::collections::{BTreeMap, BTreeSet};

use crate::board::direct;
use crate::runtime::Status;

/// A terminal bound to a board profile, as the fleet reports it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Terminal {
    pub pane: String,
    pub profile: String,
    /// `<principal>+<profile>`, which is what a mention names.
    pub actor: String,
    pub channel: String,
    /// The harness the terminal runs, when the runtime knows it.
    pub kind: Option<String>,
    /// The terminal that started it, when the runtime records one: a worker
    /// names its lead here, and a terminal without one is a channel's lead.
    pub parent: Option<String>,
    /// The join's own lead mark: `Some(false)` for an agent that joined after
    /// the channel already had a lead, so it never displaces it.
    pub lead: Option<bool>,
    /// The folder the agent works in, which a worker's repo is found from.
    pub cwd: Option<String>,
    pub status: Status,
    /// Whether the agent's own program is up. A terminal is labelled before its
    /// launcher runs, so until then it is a bare shell: a line typed there runs
    /// as a command, or answers the harness's first-run question.
    pub ready: bool,
    /// The agent's program came up once and is gone: the terminal carries the
    /// `started` mark a booted worker gets, yet it is a bare shell again.
    pub exited: bool,
    /// When this status began, in milliseconds: the longest idle is the
    /// smallest.
    pub since: u64,
    /// The goal this terminal works for, from its `goal` label: a goal's lead
    /// and its workers carry it, a channel's older lead and its workers do not.
    pub goal: Option<String>,
    /// A `redil agent` driver, from its `driver` label: no harness TUI.
    pub driver: bool,
}

impl Terminal {
    /// Mid-turn, on a question, or not up yet: no line is typed in.
    fn busy(&self) -> bool {
        !self.ready || busy(self.status)
    }

    /// An idle, ready terminal in `redil`, for tests to adjust with
    /// struct update.
    #[cfg(test)]
    pub(crate) fn test(pane: &str, profile: &str) -> Self {
        Self {
            pane: pane.into(),
            profile: profile.into(),
            actor: format!("local:user:ada+{profile}"),
            channel: "redil".into(),
            kind: None,
            parent: None,
            lead: None,
            cwd: None,
            status: Status::Idle,
            ready: true,
            exited: false,
            since: 1,
            goal: None,
            driver: false,
        }
    }
}

/// Something on the board that wants one profile's attention.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Note {
    /// A ready task, assigned to one actor or to whoever is idle. `wanted` is
    /// the harness its `agent=` label asks for, when it names one; `goal` is
    /// the goal it belongs to, whose terminals alone take it.
    Ready { id: String, channel: String, assigned: Option<String>, wanted: Option<String>, goal: Option<String> },
    /// A message that mentions a bound actor; `root` is its thread.
    Mention { id: String, root: String, channel: String, actor: String },
    /// The person's message that names nobody: it is for that goal's lead, or
    /// with no goal for the channel's. `root` is the thread it is in, and
    /// `task` that thread's task when it is one; `thread` is `<id>/said`, so
    /// each reply rings on its own even when the lead's turn began and ended
    /// between two passes.
    Said { id: String, root: String, thread: String, channel: String, goal: Option<String>, task: Option<String> },
    /// A worker completed task `id` on its own branch: its lead reviews it and
    /// brings it into its branch. `thread` is `<id>/done`, so the lead hears
    /// it even when it was told about the task itself before.
    Done { id: String, thread: String, channel: String, worker: String, branch: String, goal: Option<String> },
    /// A goal's lead was started for it: its first line says which goal it
    /// leads and how to work it.
    /// `terms` is what its terms mean in words, for a goal sent with them.
    Opened { goal: String, channel: String, terms: Option<String> },
    /// The claimant of task `id` sat idle for [`crate::board::stuck::STUCK`]:
    /// it is asked to finish, or to ask on the board.
    Nudge { id: String, channel: String, actor: String, goal: Option<String> },
    /// `worker` (as the app names it) stayed idle on task `id` after its
    /// nudge, holding it as `holder`: `lead` hears with the end of its screen.
    /// `thread` is `<id>/stuck`, so a lead told about the task before hears
    /// this too.
    Stuck { id: String, thread: String, channel: String, lead: String, worker: String, holder: String, tail: Vec<String>, goal: Option<String> },
    /// The person typed `words` to `worker` while it held task `id` of `goal`
    /// (decision CN): the goal's lead is told, as a notice. `notice` is the
    /// host's record of it, and `thread` names it, so each message is told.
    Direct { id: String, notice: String, thread: String, channel: String, goal: String, worker: String, at: i64, words: String },
}

impl Note {
    /// The person's message `id` in the thread `root`, for a lead.
    pub fn said(id: &str, root: &str, channel: &str, goal: Option<&str>, task: Option<&str>) -> Self {
        Note::Said {
            id: id.to_owned(),
            root: root.to_owned(),
            thread: format!("{id}/said"),
            channel: channel.to_owned(),
            goal: goal.map(str::to_owned),
            task: task.map(str::to_owned),
        }
    }

    /// `worker` completed task `id`: the lead hears which branch holds it.
    pub fn done(id: &str, channel: &str, worker: &str, goal: Option<&str>) -> Self {
        Note::Done {
            id: id.to_owned(),
            thread: format!("{id}/done"),
            channel: channel.to_owned(),
            worker: worker.to_owned(),
            branch: crate::board::worktree::branch_of(worker),
            goal: goal.map(str::to_owned),
        }
    }

    pub fn direct(notice: &direct::Notice) -> Self {
        Note::Direct {
            id: notice.task.clone(),
            notice: notice.id.clone(),
            thread: direct::thread(&notice.id),
            channel: notice.channel.clone(),
            goal: notice.goal.clone(),
            worker: notice.profile.clone(),
            at: notice.at,
            words: notice.words().to_owned(),
        }
    }

    /// The goal the note belongs to; `None` for a thread from before goals,
    /// and for a mention, which names its actor.
    pub fn goal(&self) -> Option<&str> {
        match self {
            Note::Ready { goal, .. } | Note::Said { goal, .. } | Note::Done { goal, .. } | Note::Nudge { goal, .. } | Note::Stuck { goal, .. } => {
                goal.as_deref()
            }
            Note::Opened { goal, .. } | Note::Direct { goal, .. } => Some(goal),
            Note::Mention { .. } => None,
        }
    }

    /// The thread a profile is told about, which is what one ring remembers.
    pub fn thread(&self) -> &str {
        match self {
            Note::Ready { id, .. } => id,
            Note::Mention { root, .. } => root,
            Note::Said { thread, .. } | Note::Done { thread, .. } | Note::Stuck { thread, .. } | Note::Direct { thread, .. } => thread,
            Note::Opened { goal, .. } => goal,
            Note::Nudge { id, .. } => id,
        }
    }

    pub fn channel(&self) -> &str {
        match self {
            Note::Ready { channel, .. }
            | Note::Mention { channel, .. }
            | Note::Said { channel, .. }
            | Note::Done { channel, .. }
            | Note::Opened { channel, .. }
            | Note::Nudge { channel, .. }
            | Note::Stuck { channel, .. }
            | Note::Direct { channel, .. } => channel,
        }
    }

    /// The one line the agent gets: short, and naming the command that acts on
    /// it, because the agent has no other way to know what happened.
    pub fn line(&self) -> String {
        self.line_with_skills(None, None)
    }

    /// Like [`Note::line`], using compact wording when the target harness has
    /// `redil-lead` (`lead_skill`) or `redil-worker` (`worker_skill`) installed.
    pub fn line_with_skills(&self, lead_skill: Option<&str>, worker_skill: Option<&str>) -> String {
        match self {
            Note::Ready { id, channel, .. } => {
                if let Some(skill) = worker_skill {
                    format!("board: task #{id} is ready in channel {channel} (follow {skill}).")
                } else {
                    format!(
                        "board: task #{id} is ready in channel {channel}; read it with vb read {id}, \
                         claim it with vb tasks claim {id}, then do it and complete it with vb tasks complete {id}. \
                         {}",
                        ask(id)
                    )
                }
            }
            Note::Mention { id, channel, .. } => {
                format!("board: you were mentioned in #{id} in channel {channel}; read it with vb read {id}")
            }
            Note::Said { id, channel, goal, task, .. } => {
                let who = match goal {
                    Some(goal) => format!("the lead of goal #{goal}"),
                    None => "the lead".to_owned(),
                };
                let on = task.as_ref().map(|task| format!(" on task #{task}")).unwrap_or_default();
                format!("board: a message for you, {who}, in #{id}{on} in channel {channel}; read it with vb read {id}")
            }
            Note::Opened { goal, channel, terms } => {
                if lead_skill.is_some() {
                    format!(
                        "board: you lead goal #{goal} in channel {channel}.{}",
                        terms.as_deref().unwrap_or_default()
                    )
                } else {
                    format!(
                        "board: you lead goal #{goal} in channel {channel}, a task the person owns that is assigned to you. \
                         Read it with vb read {goal} and claim it with vb tasks claim {goal}. Orchestrate by breaking it into \
                         tasks and delegating implementation to workers rather than doing it yourself: every task \
                         you create belongs to this goal, and the host starts workers for them. Replies in its thread are \
                         for you. Complete it with vb tasks complete {goal} once its work is done. {}{}",
                        ask(goal),
                        terms.as_deref().map(|terms| format!(".{terms}")).unwrap_or_default()
                    )
                }
            }
            Note::Nudge { id, .. } => format!(
                "board: you hold task #{id} and have been idle for {} min; finish and complete it, or ask with vb tasks block {id} \"<question>\"",
                crate::board::stuck::STUCK / 60
            ),
            Note::Stuck { id, channel, worker, tail, .. } => {
                let screen = if tail.is_empty() { String::from("(nothing)") } else { tail.join(" | ") };
                format!(
                    "board: {worker} holds task #{id} in channel {channel} and has been idle for {} min since it was asked to \
                     finish or ask, without completing it or asking. Its screen ends: {screen}. Answer it in the thread with \
                     vb reply {id}, or take the task over",
                    crate::board::stuck::STUCK / 60
                )
            }
            Note::Direct { id, channel, goal, worker, at, words, .. } => format!(
                "board: a notice for you, the lead of goal #{goal} in channel {channel}: at {} the person wrote to {worker} \
                 directly, while it holds task #{id}. {worker} already has the message. Their words in full: \"{words}\". \
                 Treat them as a new instruction from the person for task #{id}, and replan if they conflict with your plan. \
                 This is not a task or a question: there is nothing to claim or answer",
                direct::when(*at)
            ),
            Note::Done { id, channel, worker, branch, .. } => format!(
                "board: {worker} completed task #{id} in channel {channel} on branch {branch}; \
                 review it and bring it into your branch"
            ),
        }
    }
}

/// What every ring that hands an agent work says about questions: a question
/// typed on its own screen reaches nobody, a hold reaches the person.
fn ask(id: &str) -> String {
    format!("If you need an answer, put the task on hold with vb tasks block {id} \"<question>\", not on your screen")
}

/// One line to type into one terminal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ring {
    pub pane: String,
    pub profile: String,
    pub note: Note,
    pub line: String,
    /// The sentence that introduces a just-joined profile, when this ring is
    /// the first it gets: it is already at the front of `line`, and kept here
    /// so a refused ring can be introduced again.
    pub introduction: Option<String>,
}

/// The one terminal writing as `profile`. Two that share it cannot be told
/// apart on the board, so a note for that profile rings neither rather than
/// the wrong one.
fn only<'a>(profile: &str, terminals: &'a [Terminal]) -> Option<&'a Terminal> {
    let mut carrying = terminals.iter().filter(|terminal| terminal.profile == profile);
    let first = carrying.next()?;
    if let Some(second) = carrying.next() {
        eprintln!("board: {} and {} both write as {profile}; ringing neither", first.pane, second.pane);
        return None;
    }
    Some(first)
}

/// Where a note waits when no terminal could take it.
#[derive(Debug, Clone, PartialEq, Eq)]
enum To {
    Profile(String),
    Channel(String),
    /// A worker's done line whose lead is not up: it goes to the lead of that
    /// goal (or with none, of the channel) once one is.
    Lead { channel: String, goal: Option<String> },
}

#[derive(Debug, Default)]
pub struct Doorbell {
    /// Threads each profile has been told about, with the idle episode
    /// ([`Terminal::since`]) it was told in: the ring counts for that one only.
    rung: BTreeMap<(String, String), u64>,
    /// Notes no terminal could take yet.
    waiting: Vec<(Note, To)>,
    /// Profiles a join bound but has not yet told their board profile, with
    /// the sentence that does it. The first ring carries it.
    introductions: BTreeMap<String, String>,
    /// Whether driver workers are on: the host hands a driver its tasks over
    /// its socket, so its terminal is never typed into.
    drivers: bool,
    /// Where harness skills live on disk, so rings can reference installed
    /// Redil skills instead of repeating inline instructions.
    skills: Option<crate::skills::SkillRoots>,
}

impl Doorbell {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_drivers(mut self, on: bool) -> Self {
        self.drivers = on;
        self
    }

    pub fn with_skills(mut self, skills: Option<crate::skills::SkillRoots>) -> Self {
        self.skills = skills;
        self
    }

    fn skill_for(&self, terminal: &Terminal, skill: &str) -> Option<String> {
        let roots = self.skills.as_ref()?;
        let kind = terminal.kind.as_deref()?;
        roots.skill_ref(kind, skill)
    }

    fn rings(&self, terminal: &Terminal) -> bool {
        !(self.drivers && terminal.driver)
    }

    /// One note, against the terminals as they are now: a ring, or nothing when
    /// the note is for someone else, was already told, or waits.
    pub fn note(&mut self, note: Note, terminals: &[Terminal]) -> Option<Ring> {
        let actor = match &note {
            Note::Ready { assigned: Some(actor), .. } => Some(actor.as_str()),
            Note::Mention { actor, .. } => Some(actor.as_str()),
            Note::Ready { assigned: None, .. } => None,
            // A reply, like a worker's done line, is held for its lead: the
            // goal's lead starts again while its goal is open, and the person
            // is waiting to be heard.
            Note::Said { channel, .. } | Note::Done { channel, .. } | Note::Direct { channel, .. } => {
                match crate::board::workers::lead_for(channel, note.goal(), terminals) {
                    Some(lead) => Some(lead.actor.as_str()),
                    None => {
                        let to = To::Lead { channel: channel.clone(), goal: note.goal().map(str::to_owned) };
                        self.wait(note, to);
                        return None;
                    }
                }
            }
            Note::Opened { channel, goal, .. } => Some(crate::board::workers::lead_for(channel, Some(goal), terminals)?.actor.as_str()),
            Note::Nudge { actor, .. } | Note::Stuck { lead: actor, .. } => Some(actor.as_str()),
        };
        let profile = match actor {
            // A note for an actor no terminal carries is for somebody this host
            // does not serve, so nothing is waiting on it here.
            Some(actor) => {
                let terminal = self.bound(actor, terminals)?;
                if !self.rings(terminal) {
                    // A driver's ready task is the glue's to hand it; a mention
                    // has no line to go in.
                    if let Note::Ready { channel, .. } = &note {
                        let to = To::Channel(channel.clone());
                        self.wait(note, to);
                    }
                    return None;
                }
                terminal.profile.clone()
            }
            None => match idle_in(note.channel(), wanted(&note), note.goal(), terminals, self.drivers) {
                Some(terminal) => terminal.profile.clone(),
                None => {
                    // An unassigned task in a channel where nobody is idle right
                    // now is kept for whoever goes idle there next.
                    let channel = match &note {
                        Note::Ready { channel, .. } => channel.clone(),
                        Note::Mention { .. }
                        | Note::Said { .. }
                        | Note::Done { .. }
                        | Note::Opened { .. }
                        | Note::Nudge { .. }
                        | Note::Stuck { .. }
                        | Note::Direct { .. } => return None,
                    };
                    self.wait(note, To::Channel(channel));
                    return None;
                }
            },
        };
        let terminal = only(&profile, terminals)?;
        if terminal.busy() {
            let to = waits_for(&note, profile);
            self.wait(note, to);
            return None;
        }
        self.ring(note, terminal)
    }

    /// Bring the terminals up to date: a profile that went idle takes what
    /// waited for it. One ring per terminal per pass, so a second note goes out
    /// on the next pass rather than on top of the first line.
    pub fn observe(&mut self, terminals: &[Terminal]) -> Vec<Ring> {
        // A turn shorter than the tick is never seen working, only as a new
        // episode.
        self.rung.retain(|(profile, _), since| {
            terminals.iter().any(|terminal| &terminal.profile == profile && terminal.since == *since && !busy(terminal.status))
        });
        let mut picks: Vec<(usize, Note, Terminal)> = Vec::new();
        let mut taken: BTreeSet<&str> = BTreeSet::new();
        for (index, (note, to)) in self.waiting.iter().enumerate() {
            let found = match to {
                To::Profile(profile) => only(profile, terminals),
                // Assigned and waiting for the channel: it is a driver's.
                To::Channel(_) if matches!(note, Note::Ready { assigned: Some(_), .. }) => continue,
                To::Channel(channel) => idle_in(channel, wanted(note), note.goal(), terminals, self.drivers),
                To::Lead { channel, goal } => crate::board::workers::lead_for(channel, goal.as_deref(), terminals),
            };
            let Some(found) = found.filter(|found| self.rings(found)) else { continue };
            if found.busy() || !taken.insert(found.pane.as_str()) {
                continue;
            }
            picks.push((index, note.clone(), found.clone()));
        }
        let mut rings = Vec::new();
        let mut delivered = Vec::new();
        for (index, note, terminal) in picks {
            if let Some(ring) = self.ring(note, &terminal) {
                rings.push(ring);
                delivered.push(index);
            }
        }
        for index in delivered.into_iter().rev() {
            self.waiting.remove(index);
        }
        rings
    }

    /// A reply held for the lead of a goal that is over, whose lead is gone,
    /// goes to the channel's lead instead of waiting for one that will not
    /// start again.
    pub fn release_finished(&mut self, terminals: &[Terminal], finished: impl Fn(&str, &str) -> bool) {
        for (note, to) in &mut self.waiting {
            let Note::Said { goal: goal @ Some(_), channel, .. } = note else { continue };
            let Some(owner) = goal.as_deref() else { continue };
            if finished(channel, owner) && crate::board::workers::lead_for(channel, Some(owner), terminals).is_none() {
                *goal = None;
                *to = To::Lead { channel: channel.clone(), goal: None };
            }
        }
    }

    /// The first ring a profile gets after a join carries what the join should
    /// have told it: its board profile and URL. Every harness needs it, since
    /// its terminal started without that in the environment.
    pub fn introduce(&mut self, profile: &str, sentence: &str) {
        self.introductions.insert(profile.to_owned(), sentence.to_owned());
    }

    /// Put a note back for a profile that could not take it, to be typed when
    /// that profile is next idle.
    pub fn hold(&mut self, note: Note, profile: &str) {
        self.rung.remove(&(profile.to_owned(), note.thread().to_owned()));
        let to = waits_for(&note, profile.to_owned());
        self.wait(note, to);
    }

    /// Drop what waits about `thread`: it is no longer to be told.
    pub fn withdraw(&mut self, thread: &str) {
        self.waiting.retain(|(note, _)| note.thread() != thread);
    }

    /// Drop any waiting `Note::Ready` for task `id`: once claimed, completed,
    /// failed or canceled it must never ring a worker or start another one.
    pub fn withdraw_ready(&mut self, id: &str) {
        self.waiting.retain(|(note, _)| !matches!(note, Note::Ready { id: ready, .. } if ready == id));
    }

    /// Forget a ring that no longer matters (the task was claimed meanwhile, the
    /// mention answered), so a later note about that thread rings again.
    pub fn forget(&mut self, profile: &str, thread: &str) {
        self.rung.remove(&(profile.to_owned(), thread.to_owned()));
    }

    /// A task's hold was lifted: the profile that asked for the person may be
    /// told about the task again in the same idle stretch, since it was blocked
    /// rather than working when it last heard.
    pub fn readmit(&mut self, thread: &str) {
        self.rung.retain(|(_, rung), _| rung != thread);
    }

    /// The tasks waiting for anyone in their channel, in the order they came:
    /// no terminal of their kind could take them, which is where a worker the
    /// host starts comes in. A note held for one profile (its ring was
    /// refused) is that profile's, so it is not here.
    pub fn unserved(&self) -> Vec<Note> {
        self.waiting
            .iter()
            .filter(|(_, to)| matches!(to, To::Channel(_)))
            .map(|(note, _)| note.clone())
            .collect()
    }

    /// The tasks the glue handed to a driver, or found gone when it tried:
    /// they wait for nobody in their channel now.
    pub fn served(&mut self, ids: &BTreeSet<String>) {
        self.waiting.retain(|(note, to)| !(matches!(to, To::Channel(_)) && ids.contains(note.thread())));
    }

    /// The profiles rung in the idle episode they were last observed in, or with
    /// a note held for them: a line is on its way to them, so they are not
    /// done.
    pub fn owed(&self) -> BTreeSet<String> {
        let rung = self.rung.keys().map(|(profile, _)| profile.clone());
        let held = self.waiting.iter().filter_map(|(_, to)| match to {
            To::Profile(profile) => Some(profile.clone()),
            To::Channel(_) | To::Lead { .. } => None,
        });
        rung.chain(held).collect()
    }

    fn bound<'a>(&self, actor: &str, terminals: &'a [Terminal]) -> Option<&'a Terminal> {
        terminals.iter().find(|terminal| terminal.actor == actor)
    }

    fn ring(&mut self, note: Note, terminal: &Terminal) -> Option<Ring> {
        let key = (terminal.profile.clone(), note.thread().to_owned());
        if self.rung.get(&key) == Some(&terminal.since) {
            return None;
        }
        self.rung.insert(key, terminal.since);
        let introduction = self.introductions.remove(&terminal.profile);
        let lead_skill = self.skill_for(terminal, crate::skills::LEAD);
        let worker_skill = self.skill_for(terminal, crate::skills::WORKER);
        let body = note.line_with_skills(lead_skill.as_deref(), worker_skill.as_deref());
        let line = match &introduction {
            Some(sentence) => format!("{sentence} {body}"),
            None => body,
        };
        Some(Ring {
            pane: terminal.pane.clone(),
            profile: terminal.profile.clone(),
            line,
            note,
            introduction,
        })
    }

    fn wait(&mut self, note: Note, to: To) {
        let key = (note.thread().to_owned(), to.clone());
        self.waiting.retain(|(waiting, where_to)| (waiting.thread().to_owned(), where_to.clone()) != key);
        self.waiting.push((note, to));
    }
}

/// Where a note a busy `profile` cannot take waits. A notice of a direct
/// message is for whoever leads its goal by then.
fn waits_for(note: &Note, profile: String) -> To {
    match note {
        Note::Direct { channel, goal, .. } => To::Lead { channel: channel.clone(), goal: Some(goal.clone()) },
        _ => To::Profile(profile),
    }
}

/// A terminal that is mid-turn or on a question takes no line.
fn busy(status: Status) -> bool {
    matches!(status, Status::Working | Status::Blocked)
}

/// The kind a task asks for, when its label named one.
fn wanted(note: &Note) -> Option<&str> {
    match note {
        Note::Ready { wanted, .. } => wanted.as_deref(),
        Note::Mention { .. } | Note::Said { .. } | Note::Done { .. } | Note::Opened { .. } | Note::Nudge { .. } | Note::Stuck { .. } | Note::Direct { .. } => None,
    }
}

/// The terminal idle longest in `channel` among `goal`'s (with no goal, among
/// the terminals of none), ties broken by pane so two hosts reading one board
/// pick the same one. A task that names a kind is only for a terminal that
/// runs that kind: a worker of another harness would claim work it cannot do.
/// With `drivers` on, a driver is nobody to ring, and nor is a lead: a ready
/// task nobody is named for is one a lead hands off, not one it takes back.
fn idle_in<'a>(channel: &str, wanted: Option<&str>, goal: Option<&str>, terminals: &'a [Terminal], drivers: bool) -> Option<&'a Terminal> {
    terminals
        .iter()
        .filter(|terminal| terminal.channel == channel && !terminal.busy() && terminal.goal.as_deref() == goal)
        .filter(|terminal| !(drivers && (terminal.driver || crate::board::workers::is_lead(terminal))))
        .filter(|terminal| wanted.is_none_or(|wanted| terminal.kind.as_deref() == Some(wanted)))
        .min_by(|left, right| (left.since, &left.pane).cmp(&(right.since, &right.pane)))
}

/// The actor ids a message's text mentions: `@[<principal>+<profile>]`, which is
/// what the board stores once it settles a handle.
pub fn mentions(text: &str) -> Vec<String> {
    let mut found = Vec::new();
    let mut rest = text;
    while let Some(start) = rest.find("@[") {
        let after = &rest[start + 2..];
        let Some(end) = after.find(']') else { break };
        let actor = &after[..end];
        if !actor.is_empty() {
            found.push(actor.to_owned());
        }
        rest = &after[end + 1..];
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    fn terminal(pane: &str, profile: &str, status: Status, since: u64) -> Terminal {
        Terminal { status, since, ..Terminal::test(pane, profile) }
    }

    fn ready(id: &str, assigned: Option<&str>) -> Note {
        Note::Ready { id: id.into(), channel: "redil".into(), assigned: assigned.map(str::to_owned), wanted: None, goal: None }
    }

    fn ready_for(id: &str, kind: &str) -> Note {
        Note::Ready { id: id.into(), channel: "redil".into(), assigned: None, wanted: Some(kind.into()), goal: None }
    }

    fn mention(id: &str, profile: &str) -> Note {
        Note::Mention {
            id: id.into(),
            root: "40".into(),
            channel: "redil".into(),
            actor: format!("local:user:ada+{profile}"),
        }
    }

    #[test]
    fn a_ring_is_owed_only_in_the_idle_episode_it_was_made_in() {
        let lead = terminal("t1", "claude", Status::Idle, 1);
        let mut bell = Doorbell::new();
        assert!(bell.note(ready("2", None), std::slice::from_ref(&lead)).is_some());
        bell.observe(std::slice::from_ref(&lead));
        assert_eq!(bell.owed(), ["claude".to_owned()].into_iter().collect(), "the same stretch");
        assert_eq!(bell.note(ready("2", None), std::slice::from_ref(&lead)), None, "told once");

        let later = terminal("t1", "claude", Status::Idle, 2);
        bell.observe(std::slice::from_ref(&later));
        assert!(bell.owed().is_empty(), "it took a turn that was never seen working");
        assert!(bell.note(ready("2", None), std::slice::from_ref(&later)).is_some(), "and can be told again");

        bell.observe(&[]);
        assert!(bell.owed().is_empty(), "a terminal that is gone is owed nothing");
    }

    #[test]
    fn a_terminal_whose_agent_is_not_up_yet_is_not_rung() {
        let mut booting = terminal("t3", "claude", Status::Idle, 5);
        booting.ready = false;
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(ready("2", None), &[booting.clone()]), None);
        assert_eq!(bell.note(ready("4", Some("local:user:ada+claude")), &[booting.clone()]), None);
        assert_eq!(bell.observe(&[booting.clone()]), Vec::new());
        booting.ready = true;
        assert_eq!(bell.observe(&[booting]).len(), 1, "once it is up, the first waiting note goes in");
    }

    #[test]
    fn with_drivers_on_a_driver_is_never_rung_and_its_tasks_wait_for_the_channel() {
        let driver = Terminal { driver: true, ..terminal("t4", "hermes-2", Status::Idle, 1) };
        let lead = terminal("t1", "hermes", Status::Working, 5);
        let terminals = vec![lead, driver];
        let mut bell = Doorbell::new().with_drivers(true);
        assert_eq!(bell.note(ready("12", None), &terminals), None, "the idle driver is not a place to type");
        assert_eq!(bell.note(ready("14", Some("local:user:ada+hermes-2")), &terminals), None);
        assert_eq!(bell.note(mention("15", "hermes-2"), &terminals), None);
        assert_eq!(bell.unserved(), vec![ready("12", None), ready("14", Some("local:user:ada+hermes-2"))], "the mention is dropped");
        assert!(bell.owed().is_empty(), "nothing is held for the driver itself");
        assert_eq!(bell.observe(&terminals), Vec::new());
        let idle_lead = vec![terminal("t1", "hermes", Status::Idle, 5), terminals[1].clone()];
        assert_eq!(bell.observe(&idle_lead), Vec::new(), "the lead handed it off, and a task assigned to the driver rings nobody else");

        let mut off = Doorbell::new();
        assert_eq!(off.note(ready("12", None), &terminals).map(|ring| ring.pane), Some("t4".to_owned()), "with drivers off it rings as before");
    }

    #[test]
    fn with_drivers_on_a_lead_is_never_rung_with_a_ready_task_but_a_tui_worker_is() {
        let lead = terminal("t1", "lead-1", Status::Idle, 1);
        let mut worker = terminal("t2", "claude-2", Status::Working, 5);
        worker.parent = Some("t1".into());
        let mut bell = Doorbell::new().with_drivers(true);
        assert_eq!(bell.note(ready("12", None), &[lead.clone(), worker.clone()]), None, "its own handed-off task is not typed back into the lead");
        assert_eq!(bell.observe(&[lead.clone(), worker.clone()]), Vec::new());
        assert_eq!(bell.unserved(), vec![ready("12", None)], "it waits for a driver or a worker the host starts");
        worker.status = Status::Idle;
        let rings = bell.observe(&[lead.clone(), worker]);
        assert_eq!(rings.iter().map(|ring| ring.pane.as_str()).collect::<Vec<_>>(), ["t2"], "a TUI worker still takes it");
        let ring = bell.note(ready("14", Some("local:user:ada+lead-1")), std::slice::from_ref(&lead)).expect("a task assigned to the lead is the lead's");
        assert_eq!(ring.pane, "t1");
        assert_eq!(Doorbell::new().note(ready("16", None), &[lead]).map(|ring| ring.pane), Some("t1".to_owned()), "with drivers off the lead takes it as before");
    }

    #[test]
    fn a_task_handed_to_a_driver_waits_no_more() {
        let terminals = vec![terminal("t1", "codex-2", Status::Working, 10)];
        let mut bell = Doorbell::new().with_drivers(true);
        assert_eq!(bell.note(ready("12", None), &terminals), None);
        assert_eq!(bell.note(ready("13", None), &terminals), None);
        bell.hold(ready("12", None), "codex-2");
        bell.served(&["12".to_owned()].into());
        assert_eq!(bell.unserved(), vec![ready("13", None)]);
        assert!(bell.owed().contains("codex-2"), "a note held for one profile is that profile's");
    }

    #[test]
    fn only_a_task_waiting_for_anyone_in_its_channel_is_unserved() {
        let terminals = vec![terminal("t1", "codex-2", Status::Working, 10)];
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(ready("12", None), &terminals), None);
        bell.hold(ready("14", None), "codex-2");
        assert_eq!(bell.unserved(), vec![ready("12", None)]);
    }

    #[test]
    fn a_ready_task_assigned_to_a_profile_rings_it() {
        let terminals = vec![terminal("t1", "codex-2", Status::Idle, 10)];
        let mut bell = Doorbell::new();
        let ring = bell.note(ready("12", Some("local:user:ada+codex-2")), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t1");
        assert_eq!(
            ring.line,
            "board: task #12 is ready in channel redil; read it with vb read 12, \
             claim it with vb tasks claim 12, then do it and complete it with vb tasks complete 12. \
             If you need an answer, put the task on hold with vb tasks block 12 \"<question>\", not on your screen"
        );
    }

    #[test]
    fn a_goals_opening_ring_says_to_ask_with_a_hold_too() {
        let mut lead = terminal("t5", "hermes-2", Status::Idle, 1);
        lead.goal = Some("40".into());
        let opened = |terms: Option<&str>| Note::Opened { goal: "40".into(), channel: "redil".into(), terms: terms.map(str::to_owned) };
        let ask = "If you need an answer, put the task on hold with vb tasks block 40 \"<question>\", not on your screen";
        let ring = Doorbell::new().note(opened(None), std::slice::from_ref(&lead)).expect("a ring");
        assert!(ring.line.contains("Orchestrate by breaking it into tasks and delegating implementation to workers rather than doing it yourself"), "{}", ring.line);
        assert!(ring.line.ends_with(ask), "{}", ring.line);
        let ring = Doorbell::new().note(opened(Some(" Its terms: report.")), &[lead]).expect("a ring");
        assert!(ring.line.ends_with(&format!("{ask}. Its terms: report.")), "{}", ring.line);
    }

    #[test]
    fn a_stuck_workers_lead_hears_once_and_a_busy_lead_hears_when_it_is_idle() {
        let stuck = Note::Stuck {
            id: "289".into(),
            thread: "289/stuck".into(),
            channel: "redil".into(),
            lead: "local:user:ada+hermes".into(),
            worker: "hermes 02".into(),
            holder: "local:user:ada+hermes-3".into(),
            tail: vec!["Should I push?".into()],
            goal: None,
        };
        let mut worker = terminal("t7", "hermes-3", Status::Done, 5);
        worker.parent = Some("t2".into());
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(stuck.clone(), &[terminal("t2", "hermes", Status::Working, 3), worker.clone()]), None, "mid-turn");
        let rings = bell.observe(&[terminal("t2", "hermes", Status::Idle, 4), worker.clone()]);
        assert_eq!(rings.iter().map(|ring| ring.pane.as_str()).collect::<Vec<_>>(), ["t2"]);
        assert!(rings[0].line.contains("Its screen ends: Should I push?."), "{}", rings[0].line);
        assert_eq!(bell.note(stuck, &[terminal("t2", "hermes", Status::Idle, 4), worker]), None, "once");
    }

    #[test]
    fn the_persons_message_that_names_nobody_rings_the_channels_lead() {
        let mut worker = terminal("t3", "codex-2", Status::Idle, 5);
        worker.parent = Some("t2".into());
        let terminals = vec![worker, terminal("t2", "hermes", Status::Idle, 20)];
        let said = Note::said("25", "25", "redil", None, None);
        let mut bell = Doorbell::new();
        let ring = bell.note(said.clone(), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t2", "the lead, not the worker idle longest");
        assert_eq!(ring.line, "board: a message for you, the lead, in #25 in channel redil; read it with vb read 25");
        assert_eq!(Doorbell::new().note(said, &terminals[..1]), None, "a channel with no lead bound here rings nobody");
    }

    #[test]
    fn a_reply_in_a_task_thread_names_the_task_in_its_line() {
        let terminals = vec![terminal("t2", "hermes", Status::Idle, 20)];
        let with_goal = Note::said("61", "60", "redil", Some("40"), Some("60"));
        assert_eq!(
            with_goal.line(),
            "board: a message for you, the lead of goal #40, in #61 on task #60 in channel redil; read it with vb read 61"
        );
        let without = Note::said("61", "60", "redil", None, Some("60"));
        let ring = Doorbell::new().note(without, &terminals).expect("a ring");
        assert_eq!(ring.line, "board: a message for you, the lead, in #61 on task #60 in channel redil; read it with vb read 61");
    }

    #[test]
    fn a_reply_while_no_lead_is_up_is_held_and_rung_when_one_comes() {
        let mut bell = Doorbell::new();
        let said = Note::said("44", "40", "redil", Some("40"), None);
        let mut other = terminal("t6", "hermes-3", Status::Idle, 1);
        other.goal = Some("41".into());
        assert_eq!(bell.note(said, std::slice::from_ref(&other)), None, "goal 40's lead is not up");
        assert_eq!(bell.observe(std::slice::from_ref(&other)), Vec::new(), "another goal's lead does not take it");
        let mut lead = terminal("t5", "hermes-2", Status::Working, 1);
        lead.goal = Some("40".into());
        assert_eq!(bell.observe(&[lead.clone(), other.clone()]), Vec::new(), "a lead mid-turn waits");
        lead.status = Status::Idle;
        let rings = bell.observe(&[lead, other]);
        assert_eq!(rings.iter().map(|ring| ring.pane.as_str()).collect::<Vec<_>>(), ["t5"]);
    }

    #[test]
    fn a_reply_held_for_a_finished_goals_lead_goes_to_the_channels_lead() {
        let mut bell = Doorbell::new();
        let said = Note::said("44", "40", "redil", Some("40"), None);
        let channel_lead = terminal("t2", "hermes", Status::Idle, 20);
        assert_eq!(bell.note(said, std::slice::from_ref(&channel_lead)), None);
        bell.release_finished(std::slice::from_ref(&channel_lead), |_, goal| goal == "41");
        assert_eq!(bell.observe(std::slice::from_ref(&channel_lead)), Vec::new(), "goal 40 is not finished, so its lead is awaited");
        bell.release_finished(std::slice::from_ref(&channel_lead), |_, goal| goal == "40");
        let rings = bell.observe(&[channel_lead]);
        assert_eq!(rings.len(), 1);
        assert_eq!(rings[0].pane, "t2");
        assert_eq!(rings[0].line, "board: a message for you, the lead, in #44 in channel redil; read it with vb read 44");
    }

    #[test]
    fn a_finished_goals_reply_stays_with_its_lead_while_that_lead_is_up() {
        let mut bell = Doorbell::new();
        let mut goal_lead = terminal("t5", "hermes-2", Status::Working, 1);
        goal_lead.goal = Some("40".into());
        let channel_lead = terminal("t2", "hermes", Status::Idle, 20);
        let terminals = vec![goal_lead, channel_lead];
        assert_eq!(bell.note(Note::said("44", "40", "redil", Some("40"), None), &terminals), None);
        bell.release_finished(&terminals, |_, _| true);
        assert_eq!(bell.observe(&terminals), Vec::new(), "its lead is still there, mid-turn");
    }

    #[test]
    fn two_replies_in_one_thread_both_ring_across_a_turn_no_pass_saw() {
        let mut bell = Doorbell::new();
        let mut lead = terminal("t5", "hermes-2", Status::Idle, 1);
        lead.goal = Some("40".into());
        let terminals = vec![lead];
        assert!(bell.note(Note::said("44", "40", "redil", Some("40"), None), &terminals).is_some());
        assert!(
            bell.note(Note::said("45", "40", "redil", Some("40"), None), &terminals).is_some(),
            "the lead's turn came and went between passes: no pass saw it busy"
        );
        assert_eq!(bell.note(Note::said("45", "40", "redil", Some("40"), None), &terminals), None, "the same reply is not rung twice");
    }

    #[test]
    fn a_workers_completed_task_rings_the_lead_with_its_branch() {
        let mut worker = terminal("t3", "codex-2", Status::Idle, 5);
        worker.parent = Some("t2".into());
        let working = vec![worker.clone(), terminal("t2", "hermes", Status::Working, 20)];
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(Note::done("12", "redil", "codex-2", None), &working), None, "a working lead waits");
        let idle = vec![worker, terminal("t2", "hermes", Status::Idle, 30)];
        let rings = bell.observe(&idle);
        assert_eq!(rings.len(), 1);
        assert_eq!(rings[0].pane, "t2");
        assert_eq!(
            rings[0].line,
            "board: codex-2 completed task #12 in channel redil on branch board/codex-2; \
             review it and bring it into your branch"
        );
    }

    #[test]
    fn a_done_line_with_no_lead_up_waits_for_one() {
        let mut worker = terminal("t3", "codex-2", Status::Idle, 5);
        worker.parent = Some("t2".into());
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(Note::done("12", "redil", "codex-2", None), &[worker.clone()]), None);
        let rings = bell.observe(&[worker, terminal("t8", "hermes", Status::Idle, 40)]);
        assert_eq!(rings.iter().map(|ring| ring.pane.as_str()).collect::<Vec<_>>(), ["t8"], "the lead that came hears it");
    }

    #[test]
    fn a_lead_told_about_a_task_still_hears_that_it_is_done() {
        let mut worker = terminal("t3", "codex-2", Status::Working, 5);
        worker.parent = Some("t2".into());
        let terminals = vec![worker, terminal("t2", "hermes", Status::Idle, 20)];
        let mut bell = Doorbell::new();
        assert!(bell.note(ready("12", None), &terminals).is_some(), "the idle lead is told the task is ready");
        assert!(bell.note(Note::done("12", "redil", "codex-2", None), &terminals).is_some());
    }

    #[test]
    fn a_rung_or_held_profile_is_owed_until_it_works() {
        let mut bell = Doorbell::new();
        let idle = vec![terminal("t1", "codex-2", Status::Idle, 10), terminal("t3", "codex-3", Status::Working, 10)];
        assert!(bell.note(ready("12", Some("local:user:ada+codex-2")), &idle).is_some());
        assert_eq!(bell.note(ready("14", Some("local:user:ada+codex-3")), &idle), None);
        assert_eq!(bell.owed(), ["codex-2".to_owned(), "codex-3".to_owned()].into_iter().collect());
        let working = vec![terminal("t1", "codex-2", Status::Working, 20), terminal("t3", "codex-3", Status::Working, 10)];
        bell.observe(&working);
        assert_eq!(bell.owed(), ["codex-3".to_owned()].into_iter().collect(), "a ring taken is no longer owed");
    }

    #[test]
    fn a_profile_two_terminals_share_rings_neither() {
        let terminals = vec![terminal("t7", "codex", Status::Idle, 10), terminal("t10", "codex", Status::Idle, 20)];
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(ready("6", Some("local:user:ada+codex")), &terminals), None);
        assert_eq!(bell.observe(&terminals), Vec::new());
    }

    #[test]
    fn a_ready_task_for_an_actor_nobody_carries_is_left_alone() {
        let terminals = vec![terminal("t1", "codex-2", Status::Idle, 10)];
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(ready("12", Some("local:user:ada+claude")), &terminals), None);
        assert_eq!(bell.note(ready("13", Some("someone-else:user:x+codex")), &terminals), None);
    }

    #[test]
    fn an_unassigned_ready_task_rings_the_profile_idle_longest_in_its_channel() {
        let mut terminals = vec![
            terminal("t1", "codex", Status::Idle, 500),
            terminal("t2", "codex-2", Status::Idle, 100),
            terminal("t3", "codex-3", Status::Idle, 300),
        ];
        terminals.push(Terminal { channel: "other".into(), ..terminal("t9", "codex-9", Status::Idle, 1) });
        let mut bell = Doorbell::new();
        let ring = bell.note(ready("12", None), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t2", "the longest idle, not the first in the list");
    }

    #[test]
    fn a_task_that_names_a_kind_only_rings_an_idle_terminal_of_that_kind() {
        let mut terminals = vec![
            Terminal { kind: Some("claude".into()), ..terminal("t1", "claude", Status::Idle, 10) },
            Terminal { kind: Some("codex".into()), ..terminal("t2", "codex", Status::Idle, 500) },
            Terminal { kind: None, ..terminal("t3", "shell", Status::Idle, 1) },
        ];
        let mut bell = Doorbell::new();
        let ring = bell.note(ready_for("12", "codex"), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t2", "the codex, though the claude has been idle longer");
        let ring = bell.note(ready_for("13", "claude"), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t1");
        bell.note(ready_for("14", "hermes"), &terminals);
        terminals.retain(|terminal| terminal.pane != "t3");
        assert_eq!(bell.observe(&terminals).len(), 0, "a kind nobody runs is not handed to another harness");
    }

    #[test]
    fn a_task_for_a_kind_with_nobody_idle_waits_for_that_kind() {
        let idle_other = vec![Terminal { kind: Some("claude".into()), ..terminal("t1", "claude-1", Status::Idle, 1) }];
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(ready_for("12", "codex"), &idle_other), None, "a claude does not take codex work");
        assert!(bell.observe(&idle_other).is_empty());

        let codex_idle = vec![
            idle_other[0].clone(),
            Terminal { kind: Some("codex".into()), ..terminal("t2", "codex", Status::Idle, 900) },
        ];
        let rings = bell.observe(&codex_idle);
        assert_eq!(rings.len(), 1);
        assert_eq!(rings[0].pane, "t2", "the task waited for a terminal of its kind");
    }

    #[test]
    fn an_unassigned_task_without_a_kind_still_rings_any_idle_harness() {
        let terminals = vec![Terminal { kind: Some("claude".into()), ..terminal("t1", "claude-1", Status::Idle, 1) }];
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(ready("12", None), &terminals).map(|ring| ring.pane), Some("t1".to_owned()));
    }

    #[test]
    fn two_idle_the_same_moment_pick_the_same_pane_every_time() {
        let terminals = vec![terminal("t9", "codex-9", Status::Idle, 100), terminal("t4", "codex-4", Status::Idle, 100)];
        let mut bell = Doorbell::new();
        let ring = bell.note(ready("12", None), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t4");
    }

    #[test]
    fn a_working_or_blocked_agent_is_never_rung() {
        let terminals = vec![
            terminal("t1", "codex", Status::Working, 1),
            terminal("t2", "codex-2", Status::Blocked, 2),
            terminal("t3", "codex-3", Status::Done, 3),
        ];
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(ready("12", Some("local:user:ada+codex")), &terminals), None);
        assert_eq!(bell.note(mention("40", "codex-2"), &terminals), None);
        assert_eq!(bell.note(ready("13", None), &terminals).map(|ring| ring.pane), Some("t3".to_owned()), "done is an idle turn");
    }

    #[test]
    fn a_ring_that_waited_is_typed_when_the_agent_goes_idle() {
        let busy = vec![terminal("t1", "codex-2", Status::Working, 1)];
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(ready("12", Some("local:user:ada+codex-2")), &busy), None, "nothing is typed mid-turn");
        assert!(bell.observe(&busy).is_empty());

        let idle = vec![terminal("t1", "codex-2", Status::Idle, 200)];
        let rings = bell.observe(&idle);
        assert_eq!(rings.len(), 1);
        assert_eq!(rings[0].pane, "t1");
        assert!(rings[0].line.starts_with("board: task #12 is ready"));
        assert!(bell.observe(&idle).is_empty(), "delivered once");
    }

    #[test]
    fn an_unassigned_task_waits_for_whoever_goes_idle_in_its_channel() {
        let busy = vec![terminal("t1", "codex", Status::Working, 1)];
        let mut bell = Doorbell::new();
        assert_eq!(bell.note(ready("12", None), &busy), None);

        let going_idle = vec![terminal("t1", "codex", Status::Idle, 900)];
        let rings = bell.observe(&going_idle);
        assert_eq!(rings.len(), 1);
        assert_eq!(rings[0].profile, "codex");

        let mut elsewhere = vec![Terminal { channel: "other".into(), ..terminal("t9", "codex-9", Status::Idle, 1) }];
        elsewhere[0].status = Status::Idle;
        assert!(bell.observe(&elsewhere).is_empty(), "the note stays in its own channel");
    }

    #[test]
    fn a_profile_is_told_about_a_thread_once_per_idle_stretch() {
        let idle = vec![terminal("t1", "codex-2", Status::Idle, 1)];
        let mut bell = Doorbell::new();
        assert!(bell.note(ready("12", None), &idle).is_some());
        assert_eq!(bell.note(ready("12", None), &idle), None, "no second ring for the same thread");
        assert!(bell.note(ready("13", None), &idle).is_some(), "another thread is another ring");

        let working = vec![terminal("t1", "codex-2", Status::Working, 50)];
        assert!(bell.observe(&working).is_empty());
        let idle_again = vec![terminal("t1", "codex-2", Status::Idle, 90)];
        assert!(bell.note(ready("12", None), &idle_again).is_some(), "a new idle stretch may be told again");
    }

    #[test]
    fn a_mention_rings_the_actor_it_names() {
        let terminals = vec![terminal("t1", "codex", Status::Idle, 1), terminal("t2", "codex-2", Status::Idle, 2)];
        let mut bell = Doorbell::new();
        let ring = bell.note(mention("40", "codex-2"), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t2");
        assert_eq!(ring.line, "board: you were mentioned in #40 in channel redil; read it with vb read 40");
        assert_eq!(bell.note(mention("40", "codex-2"), &terminals), None, "one ring per thread and idle stretch");
    }

    #[test]
    fn a_profile_whose_hold_was_lifted_may_be_told_again_in_the_same_idle_stretch() {
        let idle = vec![terminal("t1", "codex-2", Status::Idle, 1)];
        let mut bell = Doorbell::new();
        assert!(bell.note(mention("40", "codex-2"), &idle).is_some(), "the first ring");
        assert_eq!(bell.note(mention("40", "codex-2"), &idle), None, "told once");
        bell.readmit("40");
        assert!(bell.note(mention("40", "codex-2"), &idle).is_some(), "the hold was lifted, so the holder hears again");
        bell.readmit("other");
        assert_eq!(bell.note(mention("40", "codex-2"), &idle), None, "another thread's lift changes nothing here");
    }

    #[test]
    fn a_refused_ring_is_held_for_the_same_profile() {
        let idle = vec![terminal("t1", "codex-2", Status::Idle, 1)];
        let mut bell = Doorbell::new();
        let ring = bell.note(ready("12", None), &idle).expect("a ring");
        bell.hold(ring.note.clone(), &ring.profile);
        assert_eq!(bell.observe(&idle).len(), 1, "the held note comes back on the next pass");
    }

    #[test]
    fn a_joined_agent_is_introduced_once_with_its_first_ring() {
        let idle = vec![terminal("t1", "codex-2", Status::Idle, 1)];
        let sentence = crate::board::introduction("codex-2", "http://127.0.0.1:4100/api/board", None);
        assert_eq!(sentence, "You are board profile codex-2. Pass --url http://127.0.0.1:4100/api/board --as codex-2 to every vb command.");
        let mut bell = Doorbell::new();
        bell.introduce("codex-2", &sentence);
        let note = mention("40", "codex-2");
        let ring = bell.note(note.clone(), &idle).expect("a ring");
        assert_eq!(ring.line, format!("{sentence} {}", note.line()), "one prompt says who it is and what happened");
        assert_eq!(ring.introduction.as_deref(), Some(sentence.as_str()), "kept for a refused ring");
        let later = Note::Mention {
            id: "41".into(),
            root: "41".into(),
            channel: "redil".into(),
            actor: "local:user:ada+codex-2".into(),
        };
        let ring = bell.note(later.clone(), &idle).expect("another ring");
        assert_eq!(ring.line, later.line(), "told once, never again");
        assert_eq!(ring.introduction, None);
    }

    #[test]
    fn a_joined_agent_that_is_working_is_introduced_when_it_goes_idle() {
        let sentence = crate::board::introduction("codex-2", "http://127.0.0.1:4100/api/board", None);
        let mut bell = Doorbell::new();
        bell.introduce("codex-2", &sentence);
        let working = vec![terminal("t1", "codex-2", Status::Working, 1)];
        assert_eq!(bell.note(mention("40", "codex-2"), &working), None, "nothing is typed mid-turn");
        assert!(bell.observe(&working).is_empty());
        let idle = vec![terminal("t1", "codex-2", Status::Idle, 90)];
        let rings = bell.observe(&idle);
        assert_eq!(rings.len(), 1);
        assert!(rings[0].line.starts_with(&sentence), "{}", rings[0].line);
        assert!(bell.observe(&idle).is_empty(), "delivered once");
    }

    #[test]
    fn only_a_joined_agent_is_introduced() {
        let idle = vec![terminal("t1", "codex-2", Status::Idle, 1)];
        let mut bell = Doorbell::new();
        let ring = bell.note(mention("40", "codex-2"), &idle).expect("a ring");
        assert_eq!(ring.introduction, None);
        assert_eq!(ring.line, "board: you were mentioned in #40 in channel redil; read it with vb read 40");
    }

    #[test]
    fn a_mention_is_read_out_of_the_text_the_board_stored() {
        assert_eq!(mentions("over to @[local:user:ada+codex-2], cc @[local:user:ada]"), ["local:user:ada+codex-2", "local:user:ada"]);
        assert_eq!(mentions("@[unterminated"), Vec::<String>::new());
        assert_eq!(mentions("@[]"), Vec::<String>::new());
        assert_eq!(mentions("no one here"), Vec::<String>::new());
        assert_eq!(mentions("@[a] and @[b]"), ["a", "b"]);
    }

    #[test]
    fn withdrawing_a_ready_task_drops_it_without_touching_mentions_in_its_thread() {
        let working = vec![terminal("t1", "codex-2", Status::Working, 1)];
        let mut bell = Doorbell::new().with_drivers(true);
        assert_eq!(bell.note(ready("12", None), &working), None);
        let mentioned = Note::Mention {
            id: "15".into(),
            root: "12".into(),
            channel: "redil".into(),
            actor: "local:user:ada+codex-2".into(),
        };
        assert_eq!(bell.note(mentioned, &working), None);
        assert_eq!(bell.unserved().len(), 1);

        bell.withdraw_ready("12");
        assert!(bell.unserved().is_empty(), "the ready task is gone");
        let idle = vec![terminal("t1", "codex-2", Status::Idle, 2)];
        let rings = bell.observe(&idle);
        assert_eq!(rings.len(), 1, "the mention in the same thread still rings");
        assert!(matches!(rings[0].note, Note::Mention { ref id, .. } if id == "15"));
    }

    #[test]
    fn doorbell_uses_installed_skills_for_ready_and_opened_and_falls_back_when_absent() {
        let dir = std::env::temp_dir().join(format!("redil-bell-skills-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let roots = crate::skills::SkillRoots { user_home: dir.clone(), hermes_home: None };
        crate::skills::install(&roots, &crate::skills::select(&["codex"])).expect("install for codex only");

        let mut codex = Terminal::test("t1", "codex-2");
        codex.kind = Some("codex".into());
        let mut claude = Terminal::test("t2", "claude-2");
        claude.kind = Some("claude".into());

        let mut bell = Doorbell::new().with_skills(Some(roots));
        let codex_ring = bell.note(ready("12", Some("local:user:ada+codex-2")), &[codex.clone(), claude.clone()]).expect("codex ring");
        assert_eq!(codex_ring.line, "board: task #12 is ready in channel redil (follow $redil-worker).");

        let claude_ring = bell.note(ready("13", Some("local:user:ada+claude-2")), &[codex.clone(), claude.clone()]).expect("claude ring");
        assert!(claude_ring.line.contains("claim it with vb tasks claim 13"), "claude falls back: {}", claude_ring.line);

        let mut codex_lead = Terminal::test("t3", "codex-lead");
        codex_lead.kind = Some("codex".into());
        codex_lead.goal = Some("40".into());
        let opened = Note::Opened {
            goal: "40".into(),
            channel: "redil".into(),
            terms: Some(" Terms: done=merge, access=full, ask=right_away, back=no_rush.".into()),
        };
        let lead_ring = bell.note(opened, &[codex_lead]).expect("lead ring");
        assert_eq!(
            lead_ring.line,
            "board: you lead goal #40 in channel redil. Terms: done=merge, access=full, ask=right_away, back=no_rush."
        );

        let _ = std::fs::remove_dir_all(&dir);
    }
}
