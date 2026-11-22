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
//!   came back idle can be told again;
//! - a ring that could not be sent waited for the profile, so it is typed when
//!   that profile is next idle.

use std::collections::BTreeSet;

use crate::runtime::Status;

/// A terminal bound to a board profile, as the fleet reports it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Terminal {
    pub pane: String,
    pub profile: String,
    /// `<principal>+<profile>`, which is what a mention names.
    pub actor: String,
    pub channel: String,
    pub status: Status,
    /// When this status began, in milliseconds: the longest idle is the
    /// smallest.
    pub since: u64,
}

/// Something on the board that wants one profile's attention.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Note {
    /// A ready task, assigned to one actor or to whoever is idle.
    Ready { id: String, channel: String, assigned: Option<String> },
    /// A message that mentions a bound actor; `root` is its thread.
    Mention { id: String, root: String, channel: String, actor: String },
}

impl Note {
    /// The thread a profile is told about, which is what one ring remembers.
    pub fn thread(&self) -> &str {
        match self {
            Note::Ready { id, .. } => id,
            Note::Mention { root, .. } => root,
        }
    }

    pub fn channel(&self) -> &str {
        match self {
            Note::Ready { channel, .. } | Note::Mention { channel, .. } => channel,
        }
    }

    /// The one line the agent gets: short, and naming the command that acts on
    /// it, because the agent has no other way to know what happened.
    pub fn line(&self) -> String {
        match self {
            Note::Ready { id, channel, .. } => {
                format!("board: task #{id} is ready in channel {channel}; claim it with vb tasks claim {id}")
            }
            Note::Mention { id, channel, .. } => {
                format!("board: you were mentioned in #{id} in channel {channel}; read it with vb read {id}")
            }
        }
    }
}

/// One line to type into one terminal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ring {
    pub pane: String,
    pub profile: String,
    pub note: Note,
    pub line: String,
}

/// Where a note waits when no terminal could take it.
#[derive(Debug, Clone, PartialEq, Eq)]
enum To {
    Profile(String),
    Channel(String),
}

#[derive(Debug, Default)]
pub struct Doorbell {
    /// Threads each profile has been told about since it was last busy.
    rung: BTreeSet<(String, String)>,
    /// Notes no terminal could take yet.
    waiting: Vec<(Note, To)>,
}

impl Doorbell {
    pub fn new() -> Self {
        Self::default()
    }

    /// One note, against the terminals as they are now: a ring, or nothing when
    /// the note is for someone else, was already told, or waits.
    pub fn note(&mut self, note: Note, terminals: &[Terminal]) -> Option<Ring> {
        let actor = match &note {
            Note::Ready { assigned: Some(actor), .. } => Some(actor.as_str()),
            Note::Mention { actor, .. } => Some(actor.as_str()),
            Note::Ready { assigned: None, .. } => None,
        };
        let profile = match actor {
            // A note for an actor no terminal carries is for somebody this host
            // does not serve, so nothing is waiting on it here.
            Some(actor) => self.bound(actor, terminals).map(|terminal| terminal.profile.clone())?,
            None => match idle_in(note.channel(), terminals) {
                Some(terminal) => terminal.profile.clone(),
                None => {
                    // An unassigned task in a channel where nobody is idle right
                    // now is kept for whoever goes idle there next.
                    let channel = match &note {
                        Note::Ready { channel, .. } => channel.clone(),
                        Note::Mention { .. } => return None,
                    };
                    self.wait(note, To::Channel(channel));
                    return None;
                }
            },
        };
        let terminal = terminals.iter().find(|terminal| terminal.profile == profile)?;
        if busy(terminal.status) {
            self.wait(note, To::Profile(profile));
            return None;
        }
        self.ring(note, terminal)
    }

    /// Bring the terminals up to date: a profile that went idle takes what
    /// waited for it. One ring per terminal per pass, so a second note goes out
    /// on the next pass rather than on top of the first line.
    pub fn observe(&mut self, terminals: &[Terminal]) -> Vec<Ring> {
        for terminal in terminals.iter().filter(|terminal| busy(terminal.status)) {
            self.rung.retain(|(profile, _)| profile != &terminal.profile);
        }
        let mut picks: Vec<(usize, Note, Terminal)> = Vec::new();
        let mut taken: BTreeSet<&str> = BTreeSet::new();
        for (index, (note, to)) in self.waiting.iter().enumerate() {
            let found = match to {
                To::Profile(profile) => terminals.iter().find(|terminal| &terminal.profile == profile),
                To::Channel(channel) => idle_in(channel, terminals),
            };
            let Some(found) = found else { continue };
            if busy(found.status) || !taken.insert(found.pane.as_str()) {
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

    /// Put a note back for a profile that could not take it, to be typed when
    /// that profile is next idle.
    pub fn hold(&mut self, note: Note, profile: &str) {
        self.rung.remove(&(profile.to_owned(), note.thread().to_owned()));
        self.wait(note, To::Profile(profile.to_owned()));
    }

    /// Forget a ring that no longer matters (the task was claimed meanwhile, the
    /// mention answered), so a later note about that thread rings again.
    pub fn forget(&mut self, profile: &str, thread: &str) {
        self.rung.remove(&(profile.to_owned(), thread.to_owned()));
    }

    fn bound<'a>(&self, actor: &str, terminals: &'a [Terminal]) -> Option<&'a Terminal> {
        terminals.iter().find(|terminal| terminal.actor == actor)
    }

    fn ring(&mut self, note: Note, terminal: &Terminal) -> Option<Ring> {
        if !self.rung.insert((terminal.profile.clone(), note.thread().to_owned())) {
            return None;
        }
        Some(Ring {
            pane: terminal.pane.clone(),
            profile: terminal.profile.clone(),
            line: note.line(),
            note,
        })
    }

    fn wait(&mut self, note: Note, to: To) {
        let key = (note.thread().to_owned(), to.clone());
        self.waiting.retain(|(waiting, where_to)| (waiting.thread().to_owned(), where_to.clone()) != key);
        self.waiting.push((note, to));
    }
}

/// A terminal that is mid-turn or on a question takes no line.
fn busy(status: Status) -> bool {
    matches!(status, Status::Working | Status::Blocked)
}

/// The terminal idle longest in `channel`, ties broken by pane so two hosts
/// reading one board pick the same one.
fn idle_in<'a>(channel: &str, terminals: &'a [Terminal]) -> Option<&'a Terminal> {
    terminals
        .iter()
        .filter(|terminal| terminal.channel == channel && !busy(terminal.status))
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
        Terminal {
            pane: pane.into(),
            profile: profile.into(),
            actor: format!("local:user:ada+{profile}"),
            channel: "agent-terminal".into(),
            status,
            since,
        }
    }

    fn ready(id: &str, assigned: Option<&str>) -> Note {
        Note::Ready { id: id.into(), channel: "agent-terminal".into(), assigned: assigned.map(str::to_owned) }
    }

    fn mention(id: &str, profile: &str) -> Note {
        Note::Mention {
            id: id.into(),
            root: "40".into(),
            channel: "agent-terminal".into(),
            actor: format!("local:user:ada+{profile}"),
        }
    }

    #[test]
    fn a_ready_task_assigned_to_a_profile_rings_it() {
        let terminals = vec![terminal("t1", "codex-2", Status::Idle, 10)];
        let mut bell = Doorbell::new();
        let ring = bell.note(ready("12", Some("local:user:ada+codex-2")), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t1");
        assert_eq!(ring.line, "board: task #12 is ready in channel agent-terminal; claim it with vb tasks claim 12");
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
        assert_eq!(ring.line, "board: you were mentioned in #40 in channel agent-terminal; read it with vb read 40");
        assert_eq!(bell.note(mention("40", "codex-2"), &terminals), None, "one ring per thread and idle stretch");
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
    fn a_mention_is_read_out_of_the_text_the_board_stored() {
        assert_eq!(mentions("over to @[local:user:ada+codex-2], cc @[local:user:ada]"), ["local:user:ada+codex-2", "local:user:ada"]);
        assert_eq!(mentions("@[unterminated"), Vec::<String>::new());
        assert_eq!(mentions("@[]"), Vec::<String>::new());
        assert_eq!(mentions("no one here"), Vec::<String>::new());
        assert_eq!(mentions("@[a] and @[b]"), ["a", "b"]);
    }
}
