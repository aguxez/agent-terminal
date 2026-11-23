//! The glue's I/O: tail the board, and type a line into the terminal each note
//! is for.
//!
//! The rules live in `doorbell` and `leases`; this module is what feeds them
//! (the fleet's bound terminals and the board's events) and what does what they
//! say (one prompt through the runtime's guarded send, which refuses a blocked
//! program; one `vb tasks renew` per claim at the end of its lease).
//! A long-poll holds the feed for 25 seconds, so a five-second tick reads the
//! fleet too: nothing on the board says an agent's turn ended, and a ring that
//! waited for an idle terminal is only typed when one is seen.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{bail, Context, Result};
use tokio::sync::{mpsc, watch};

use crate::board::client::{Client, Event, Message};
use crate::board::doorbell::{Doorbell, Note, Ring, Terminal};
use crate::board::leases::{at_seconds, Claimed, Leases, Renew};
use crate::board::workers::{self, Ledger};
use crate::runtime::{RuntimeFleet, Status};
use crate::serve::Host;

/// Nothing on the board says a turn ended, so the fleet is read on this tick as
/// well as when an event arrives.
const IDLE_TICK: Duration = Duration::from_secs(5);
/// A lease is minutes long, so a claim's `until` is read once a minute: nothing
/// else moves it, and a renewal is followed by the read after it.
const LEASE_TICK: Duration = Duration::from_secs(60);
/// A board that stopped answering is retried, not fatal: the host keeps serving
/// the phone while it is down.
const RETRY: Duration = Duration::from_secs(5);
/// Messages read for a fresh lead's brief: replies in task threads count
/// against the page, so it is wide enough that the newest top-level ones are
/// among them.
const RECENT_READ: u32 = 200;

/// One board, and the CLI that renews a claim.
pub struct Glue {
    client: Client,
    cli: PathBuf,
    /// What each channel holds, shared with the host the fleet is built for.
    directory: crate::board::channels::Shared,
    /// The agents config's worker: what every worker starts on, when set.
    worker: Option<crate::agents::Role>,
    /// Tasks whose overruled labels were already said on stderr.
    overruled: Mutex<BTreeSet<String>>,
}

impl Glue {
    pub fn new(client: Client, cli: PathBuf, directory: crate::board::channels::Shared) -> Self {
        Self { client, cli, directory, worker: None, overruled: Mutex::new(BTreeSet::new()) }
    }

    /// Start every worker on the agents config's `worker` role.
    pub fn with_worker(mut self, worker: Option<crate::agents::Role>) -> Self {
        self.worker = worker;
        self
    }

    /// The kind a ready task asks for. Under a configured worker an `agent=`
    /// or `model=` label that disagrees is ignored, and said once on stderr
    /// (Decided 4).
    fn wanted(&self, id: &str, labels: &BTreeMap<String, String>) -> Option<String> {
        let (kind, overruled) = crate::agents::wanted(labels, self.worker.as_ref());
        let Some(worker) = &self.worker else { return kind };
        if !overruled.is_empty() && self.overruled.lock().is_ok_and(|mut said| said.insert(id.to_owned())) {
            let model = worker.model.as_ref().map_or_else(|| "its default model".to_owned(), ToString::to_string);
            eprintln!(
                "board: task #{id} asks for {}; the agents config starts workers on {} ({model}), so it is ignored",
                overruled.join(" "),
                worker.harness
            );
        }
        kind
    }

    pub fn client(&self) -> &Client {
        &self.client
    }

    /// The CLI a claim is renewed with (`vb` unless the host was told another).
    pub fn cli(&self) -> &std::path::Path {
        &self.cli
    }

    /// Read what is already ready, then tail the feed for as long as the host
    /// serves.
    pub async fn run(self: Arc<Self>, host: Arc<Host>, mut stopping: watch::Receiver<bool>) {
        let principal = self.client.principal().to_owned();
        let mut bell = Doorbell::new();
        let mut leases = Leases::new();
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let head = match self.client.head().await {
            Ok(cursor) => cursor,
            Err(error) => {
                eprintln!("board: reading where the feed is failed: {error:#}");
                None
            }
        };
        self.catch_up(&host, &principal, &mut bell).await;
        self.refresh_channels(&host).await;
        let (events, mut feed) = mpsc::channel(64);
        let tail = tokio::spawn(tail(self.client.clone(), head, events));
        let mut tick = tokio::time::interval(IDLE_TICK);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut lease_tick = tokio::time::interval(LEASE_TICK);
        lease_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                _ = stopping.changed() => break,
                _ = tick.tick() => {}
                _ = lease_tick.tick() => {
                    let terminals = self.terminals(&host, &principal, &mut bell).await;
                    self.renew(&terminals, &mut leases).await;
                    self.retire(&host, &terminals, &bell.owed()).await;
                }
                Some(event) = feed.recv() => {
                    let asked = self.who_asked(&event).await;
                    self.note_task_event(&mut bell, &event);
                    let terminals = self.terminals(&host, &principal, &mut bell).await;
                    let mut notes = answered_to(self.notes_of(&event).await, asked);
                    notes.extend(done_by_worker(&event, &terminals));
                    let from_person = posted_by(&event) == Some(principal.as_str());
                    for note in notes {
                        if let Some(mut ring) = bell.note(note, &terminals) {
                            if from_person {
                                self.freshen(&host, &terminals, &mut ring).await;
                            }
                            self.deliver(&host, &mut bell, ring).await;
                        }
                    }
                    if let Some(channel) = channel_of(&event) {
                        self.read_channel(&channel).await;
                    }
                    host.publish_board().await;
                }
            }
            let terminals = self.settle(&host, &principal, &mut bell).await;
            self.refresh_channels(&host).await;
            self.work(&host, &terminals, bell.unserved(), &ledger).await;
        }
        tail.abort();
    }

    /// What became ready while the host was down, for the channels its bound
    /// terminals serve.
    async fn catch_up(&self, host: &Host, principal: &str, bell: &mut Doorbell) {
        let terminals = self.terminals(host, principal, bell).await;
        let channels: BTreeSet<String> = terminals.iter().map(|terminal| terminal.channel.clone()).collect();
        for channel in channels {
            let tasks = match self.client.tasks("ready", Some(&channel)).await {
                Ok(tasks) => tasks,
                Err(error) => {
                    eprintln!("board: reading the ready tasks in {channel} failed: {error:#}");
                    continue;
                }
            };
            for task in tasks {
                let note = Note::Ready {
                    id: task.id.clone(),
                    channel: channel.clone(),
                    assigned: task.task.as_ref().and_then(|task| task.assigned.clone()),
                    wanted: self.wanted(&task.id, &task.labels),
                };
                if let Some(ring) = bell.note(note, &terminals) {
                    self.deliver(host, bell, ring).await;
                }
            }
        }
    }

    /// Read the tasks of every channel the workspaces serve that the cache
    /// does not trust yet, then let the fleet say what moved. One workspace is
    /// a channel whether anybody is bound in it or not.
    async fn refresh_channels(&self, host: &Host) {
        let snapshot = match host.runtime_fleet().await {
            Ok(snapshot) => snapshot,
            Err(error) => {
                eprintln!("board: reading the fleet for its channels failed: {error:#}");
                return;
            }
        };
        for channel in crate::board::channels::channels(&snapshot) {
            if !self.directory.stale(&channel) {
                continue;
            }
            self.read_channel(&channel).await;
        }
        host.publish_board().await;
    }

    /// Read one channel's tasks now, whatever the floor says: the feed named it.
    async fn read_channel(&self, channel: &str) {
        match self.client.task_threads("all", Some(channel)).await {
            Ok(tasks) => self.directory.put(channel, tasks),
            Err(error) => eprintln!("board: reading the tasks in {channel} failed: {error:#}"),
        }
    }

    /// For a lifted hold, the actor that asked: the person's answer is for it,
    /// though the board puts the task back to ready for anyone. Read from the
    /// cache, else from the thread (a host started after the hold has no cache).
    async fn who_asked(&self, event: &Event) -> Option<String> {
        if event.kind != "task.unblocked" {
            return None;
        }
        let id = event.payload.id.as_deref()?;
        if let Some(actor) = self.directory.blocked_by(id) {
            return Some(actor);
        }
        match self.client.thread_events(id).await {
            Ok(events) => last_asker(&events, id),
            Err(error) => {
                eprintln!("board: reading who put task #{id} on hold failed: {error:#}");
                None
            }
        }
    }

    /// What a task event says for the fleet and the bell: who holds a task on
    /// hold, and that a hold the person lifted rings its holder again.
    fn note_task_event(&self, bell: &mut Doorbell, event: &Event) {
        let Some(id) = event.payload.id.clone() else { return };
        let actor = event.payload.by.as_ref().map(|by| by.actor.clone());
        match event.kind.as_str() {
            "task.blocked" => {
                if let Some(actor) = actor {
                    self.directory.remember_blocked(&id, &actor);
                }
            }
            "task.unblocked" => {
                self.directory.forget_blocked(&id);
                bell.readmit(&id);
            }
            "task.claimed" | "task.completed" | "task.failed" | "task.canceled" | "task.released" | "task.expired" => {
                self.directory.forget_blocked(&id);
            }
            _ => {}
        }
    }

    /// Type whatever waited for a terminal that is idle now, and hand back the
    /// fleet it was decided against.
    async fn settle(&self, host: &Host, principal: &str, bell: &mut Doorbell) -> Vec<Terminal> {
        let terminals = self.terminals(host, principal, bell).await;
        for ring in bell.observe(&terminals) {
            self.deliver(host, bell, ring).await;
        }
        terminals
    }

    /// Start a worker for each ready task no terminal of its kind can take,
    /// up to the channel's limit.
    ///
    /// A start runs on a task of its own: a harness takes 10-60 s to reach its
    /// prompt, and the doorbell has to keep ringing and renewing meanwhile. The
    /// ledger is what stops the tick from starting a second worker for the same
    /// note while the first is booting, or ever again if it failed.
    async fn work(&self, host: &Arc<Host>, terminals: &[Terminal], waiting: Vec<Note>, ledger: &Arc<Mutex<Ledger>>) {
        let configured = self.worker.as_ref().map(|worker| worker.harness.as_str());
        let planned = workers::plan_with(&waiting, terminals, &lock(ledger), configured);
        for start in planned {
            let Some(lead) = terminals.iter().find(|terminal| terminal.pane == start.lead) else { continue };
            let Some(folder) = lead.cwd.clone() else {
                eprintln!("board: no worker for task #{}: {} has no folder to branch from", start.task, start.lead);
                lock(ledger).gave_up(&start);
                continue;
            };
            let taken = host.taken_names().await;
            lock(ledger).began(&start);
            let host = host.clone();
            let ledger = ledger.clone();
            let model = self.worker.as_ref().and_then(|worker| worker.model.clone());
            tokio::spawn(async move {
                match crate::board::worktree::make(&folder, &start.kind, &taken).await {
                    Ok(tree) => match host.start_worker(&start.lead, &start.kind, &start.channel, &tree, model.as_ref()).await {
                        Ok(_) => {}
                        Err(error) => eprintln!(
                            "board: worker for task #{} in {} failed: {error}",
                            start.task, start.channel
                        ),
                    },
                    Err(error) => eprintln!(
                        "board: worker for task #{} in {} has no worktree: {error:#}",
                        start.task, start.channel
                    ),
                }
                lock(&ledger).finished(&start);
            });
        }
    }

    /// When the person's message to a lead starts a new goal, start the lead's
    /// new conversation first and put the brief ahead of the ring. The brief
    /// is kept as the ring's introduction, so a ring the lead refuses carries
    /// it again. A command that did not take leaves the ring as it was.
    async fn freshen(&self, host: &Host, terminals: &[Terminal], ring: &mut Ring) {
        if !matches!(ring.note, Note::Said { .. } | Note::Mention { .. }) {
            return;
        }
        let channel = ring.note.channel().to_owned();
        let Some(lead) = workers::lead_of(&channel, terminals).filter(|lead| lead.pane == ring.pane) else { return };
        if !crate::board::fresh::quiet(lead, unix_now_ms()) {
            return;
        }
        // Read from the board, not the cache: a channel the cache never read
        // would look like one with no tasks, and this wipes a conversation.
        let tasks = match self.client.task_threads("all", Some(&channel)).await {
            Ok(tasks) => tasks,
            Err(error) => {
                eprintln!("board: reading {channel}'s tasks for a fresh lead failed: {error:#}");
                return;
            }
        };
        if !crate::board::fresh::at_rest(&tasks) {
            return;
        }
        let Some(kind) = lead.kind.as_deref() else { return };
        let messages = match self.client.messages(&channel, RECENT_READ).await {
            Ok(messages) => messages,
            Err(error) => {
                eprintln!("board: reading {channel} for a fresh lead failed: {error:#}");
                return;
            }
        };
        match host.fresh_conversation(&lead.pane, kind).await {
            Ok(true) => eprintln!("board: {} starts a new goal in {channel} in a fresh conversation", lead.profile),
            // The command was typed, so the old context may be gone: the brief
            // goes out either way.
            Ok(false) => eprintln!(
                "board: {} was told to start fresh for a new goal in {channel}, but its new conversation was not seen",
                lead.profile
            ),
            Err(error) => {
                eprintln!("board: starting a fresh conversation for {} failed: {error}", lead.profile);
                return;
            }
        }
        let introduction = crate::board::introduction(&lead.profile, self.client.url(), lead.cwd.as_deref());
        let current = match &ring.note {
            Note::Said { id, .. } | Note::Mention { id, .. } => id.as_str(),
            Note::Ready { .. } | Note::Done { .. } => "",
        };
        let brief = crate::board::fresh::brief(&introduction, &channel, &messages, current, self.client.principal());
        // The brief carries the introduction, so a join's own is not repeated.
        ring.line = format!("{brief} {}", ring.note.line());
        ring.introduction = Some(brief);
    }

    /// End the idle workers whose work the lead's checkout already has: close
    /// the terminal, then remove its tree and branch. A worker git cannot vouch
    /// for stays, and so does one whose terminal would not close.
    async fn retire(&self, host: &Host, terminals: &[Terminal], owed: &BTreeSet<String>) {
        let holding = self.holding(terminals);
        for retire in workers::retirable(terminals, &holding, owed) {
            match crate::board::worktree::absorbed(&retire.lead_cwd, &retire.tree, &retire.profile).await {
                Ok(true) => {}
                Ok(false) => continue,
                Err(error) => {
                    eprintln!("board: checking whether {}'s work is in failed: {error:#}", retire.profile);
                    continue;
                }
            }
            if let Err(error) = host.retire_worker(&retire.pane, &retire.lead).await {
                eprintln!("board: closing worker {} in {} failed: {error}", retire.profile, retire.channel);
                continue;
            }
            match crate::board::worktree::remove(&retire.lead_cwd, &retire.tree, &retire.profile).await {
                Ok(()) => eprintln!("board: {} ended; its work is in {}", retire.profile, retire.lead_cwd),
                Err(error) => eprintln!("board: removing {}'s tree {} failed: {error:#}", retire.profile, retire.tree),
            }
        }
    }

    /// The actors that hold a claimed task, or put one on hold, in the
    /// channels the terminals serve, as the directory last read them.
    fn holding(&self, terminals: &[Terminal]) -> BTreeSet<String> {
        let channels: BTreeSet<&str> = terminals.iter().map(|terminal| terminal.channel.as_str()).collect();
        let mut holding = BTreeSet::new();
        for channel in channels {
            for thread in self.directory.tasks(channel) {
                let Some(task) = thread.message.task.as_ref() else { continue };
                match task.state.as_str() {
                    "claimed" => holding.extend(task.claim.as_ref().map(|claim| claim.actor.clone())),
                    "blocked" => holding.extend(self.directory.blocked_by(&thread.message.id)),
                    _ => {}
                }
            }
        }
        holding
    }

    /// Type one ring, unless the thread it names has moved on: the task was
    /// claimed meanwhile, or the mention was answered.
    async fn deliver(&self, host: &Host, bell: &mut Doorbell, ring: Ring) {
        if !self.still_wanted(&ring).await {
            bell.forget(&ring.profile, ring.note.thread());
            return;
        }
        if let Err(error) = host.ring(&ring.pane, &ring.line).await {
            // The agent started a turn or asked something between the read and
            // the send: hold the note for when it is idle again, and say what
            // the join owed it again with that ring.
            eprintln!("board: ringing {} failed: {error:#}", ring.pane);
            if let Some(sentence) = &ring.introduction {
                bell.introduce(&ring.profile, sentence);
            }
            bell.hold(ring.note, &ring.profile);
        }
    }

    async fn still_wanted(&self, ring: &Ring) -> bool {
        match &ring.note {
            Note::Ready { id, channel, .. } => match self.client.tasks("ready", Some(channel)).await {
                Ok(tasks) => tasks.iter().any(|task| &task.id == id),
                // A board that did not answer is not a reason to drop a ring.
                Err(error) => {
                    eprintln!("board: checking whether task #{id} is still ready failed: {error:#}");
                    true
                }
            },
            // The board keeps no read state, so a mention counts as answered
            // once the mentioned profile has replied in that thread.
            Note::Mention { root, actor, .. } => match self.client.thread(root).await {
                Ok(detail) => !detail.replies.iter().any(|reply| reply.actor() == Some(actor)),
                Err(error) => {
                    eprintln!("board: reading thread #{root} failed: {error:#}");
                    true
                }
            },
            Note::Done { .. } => true,
            Note::Said { root, .. } => {
                let lead = format!("{}+{}", self.client.principal(), ring.profile);
                match self.client.thread(root).await {
                    Ok(detail) => !detail.replies.iter().any(|reply| reply.actor() == Some(lead.as_str())),
                    Err(error) => {
                        eprintln!("board: reading thread #{root} failed: {error:#}");
                        true
                    }
                }
            }
        }
    }

    /// Renew the claims of the profiles whose terminals are working, so a turn
    /// longer than a lease does not lose its task.
    ///
    /// Through the documented CLI and not over HTTP: a claim's token goes only
    /// to the profile that took it, so the host cannot renew with its own.
    pub(crate) async fn renew(&self, terminals: &[Terminal], leases: &mut Leases) {
        let working: BTreeMap<String, String> = terminals
            .iter()
            .filter(|terminal| terminal.status == Status::Working)
            .map(|terminal| (terminal.actor.clone(), terminal.profile.clone()))
            .collect();
        if working.is_empty() {
            return;
        }
        let claimed = match self.client.tasks("claimed", None).await {
            Ok(tasks) => tasks,
            Err(error) => {
                eprintln!("board: reading the claimed tasks failed: {error:#}");
                return;
            }
        };
        let claims: Vec<Claimed> = claimed.iter().filter_map(claimed_of).collect();
        for renew in leases.due(&claims, &working, unix_now()) {
            if let Err(error) = renew_claim(&self.cli, self.client.url(), &renew).await {
                eprintln!("board: renewing task #{} as {} failed: {error:#}", renew.task, renew.profile);
            }
        }
    }

    /// The notes one event carries.
    async fn notes_of(&self, event: &Event) -> Vec<Note> {
        match event.kind.as_str() {
            kind if leaves_a_task_ready(kind) => {
                let Some(id) = event.payload.id.clone() else { return Vec::new() };
                let detail = match self.client.thread(&id).await {
                    Ok(detail) => detail,
                    Err(error) => {
                        eprintln!("board: reading task #{id} failed: {error:#}");
                        return Vec::new();
                    }
                };
                let task = detail.message.task.as_ref().filter(|task| task.state == "ready");
                match task {
                    Some(task) => vec![Note::Ready {
                        wanted: self.wanted(&id, &detail.message.labels),
                        id,
                        channel: detail.message.channel.clone(),
                        assigned: task.assigned.clone(),
                    }],
                    None => Vec::new(),
                }
            }
            "message.posted" => {
                // The posted message's id is only on the event's `message`: the
                // payload carries what was sent, which has no id yet.
                let Some(message) = event.message.as_ref() else { return Vec::new() };
                let id = message.id.clone();
                let channel = message.channel.clone();
                let text = message.text.clone();
                let root = message.re.clone().unwrap_or_else(|| id.clone());
                let mentioned: Vec<Note> = crate::board::doorbell::mentions(&text)
                    .into_iter()
                    .map(|actor| Note::Mention { id: id.clone(), root: root.clone(), channel: channel.clone(), actor })
                    .collect();
                let by = message.actor().or_else(|| event.payload.by.as_ref().map(|by| by.actor.as_str()));
                if !mentioned.is_empty() || by != Some(self.client.principal()) {
                    return mentioned;
                }
                // A reply in a task's thread is for that task's people: a hold's
                // answer goes back to who asked, through the lift.
                if let Some(re) = &message.re {
                    match self.client.thread(re).await {
                        Ok(detail) if detail.message.task.is_some() => return Vec::new(),
                        Ok(_) => {}
                        Err(error) => {
                            eprintln!("board: reading thread #{re} failed: {error:#}");
                            return Vec::new();
                        }
                    }
                }
                vec![Note::Said { id, root, channel }]
            }
            _ => Vec::new(),
        }
    }

    /// The terminals the fleet says are bound, with the status the runtime gives
    /// their agent. A labelled terminal with no agent in it is not one the host
    /// can wake. A profile a join bound is told its identity before its first
    /// ring, so the sentence is handed to the bell here.
    async fn terminals(&self, host: &Host, principal: &str, bell: &mut Doorbell) -> Vec<Terminal> {
        for profile in host.take_introductions() {
            bell.introduce(&profile, &crate::board::introduction(&profile, self.client.url(), None));
        }
        match host.runtime_fleet().await {
            Ok(fleet) => bound(&fleet, self.client.url(), principal),
            Err(error) => {
                eprintln!("board: reading the fleet failed: {error:#}");
                Vec::new()
            }
        }
    }
}

/// The channel an event concerns, when it says: every task event carries its
/// message, and a post carries its channel.
fn channel_of(event: &Event) -> Option<String> {
    event
        .message
        .as_ref()
        .map(|message| message.channel.clone())
        .filter(|channel| !channel.is_empty())
        .or_else(|| event.payload.channel.clone())
}

/// The note a lead gets when one of its workers completed a task: the
/// completing actor is a terminal with a parent. A lead completing its own
/// task tells nobody.
fn done_by_worker(event: &Event, terminals: &[Terminal]) -> Option<Note> {
    if event.kind != "task.completed" {
        return None;
    }
    let id = event.payload.id.as_deref()?;
    let actor = &event.payload.by.as_ref()?.actor;
    terminals
        .iter()
        .find(|terminal| &terminal.actor == actor && terminal.parent.as_deref().is_some_and(|parent| !parent.is_empty()))
        .map(|worker| Note::done(id, &worker.channel, &worker.profile))
}

/// The actor of the newest `task.blocked` on `task` in a thread's events.
fn last_asker(events: &[Event], task: &str) -> Option<String> {
    crate::board::log::last_ask(events, task).map(|(actor, _)| actor)
}

/// A lifted hold's ready task goes to the actor that asked, not to whoever in
/// the channel is idle: the answer in its thread is for that agent.
fn answered_to(notes: Vec<Note>, asked: Option<String>) -> Vec<Note> {
    let Some(asked) = asked else { return notes };
    notes
        .into_iter()
        .map(|note| match note {
            Note::Ready { id, channel, assigned: None, wanted } => Note::Ready { id, channel, assigned: Some(asked.clone()), wanted },
            other => other,
        })
        .collect()
}

/// Whether an event of this type can leave its task ready. A task made with
/// nothing to wait for is ready from `task.created` on, and the board writes no
/// `task.ready` for it: that event is only for a task whose `needs` completed.
/// The task is read back before anything rings, so naming a type that leaves
/// it in some other state costs one read.
fn leaves_a_task_ready(kind: &str) -> bool {
    matches!(
        kind,
        "task.created"
            | "task.ready"
            | "task.assigned"
            | "task.needs_changed"
            | "task.released"
            | "task.expired"
            | "task.reopened"
            | "task.unblocked"
    )
}

/// A claim the board shows, as the lease planner reads it. A task without a
/// claim, or with an `until` this code cannot read, is not one to renew.
fn claimed_of(message: &Message) -> Option<Claimed> {
    let task = message.task.as_ref()?;
    let claim = task.claim.as_ref()?;
    Some(Claimed {
        task: message.id.clone(),
        epoch: task.epoch,
        actor: claim.actor.clone(),
        until: at_seconds(&claim.until)?,
    })
}

/// One renewal, through the documented CLI: `tasks renew <id> --as <profile>`
/// pointed at the host's board. Its own claim files are what it renews from.
async fn renew_claim(cli: &Path, url: &str, renew: &Renew) -> Result<()> {
    let output = tokio::process::Command::new(cli)
        .arg("tasks")
        .arg("renew")
        .arg(&renew.task)
        .arg("--as")
        .arg(&renew.profile)
        .env("BOARD_URL", url)
        .output()
        .await
        .with_context(|| format!("running {}", cli.display()))?;
    if !output.status.success() {
        let said = String::from_utf8_lossy(&output.stderr);
        let first = said.lines().map(str::trim).find(|line| !line.is_empty());
        match first {
            Some(line) => bail!("{line}"),
            None => bail!("it exited {}", output.status),
        }
    }
    Ok(())
}

fn unix_now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|since| since.as_millis() as u64).unwrap_or_default()
}

/// The actor that posted the message an event carries, when it is a post.
fn posted_by(event: &Event) -> Option<&str> {
    if event.kind != "message.posted" {
        return None;
    }
    event.message.as_ref().and_then(Message::actor).or_else(|| event.payload.by.as_ref().map(|by| by.actor.as_str()))
}

pub(crate) fn unix_now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|since| since.as_secs() as i64).unwrap_or_default()
}

/// The starts this run made, shared with the tasks that make them.
fn lock(ledger: &Mutex<Ledger>) -> std::sync::MutexGuard<'_, Ledger> {
    ledger.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The fleet's bound terminals: a binding is read back from the labels, so a
/// terminal started some other way with the same labels is bound too.
fn bound(fleet: &RuntimeFleet, url: &str, principal: &str) -> Vec<Terminal> {
    fleet
        .panes
        .iter()
        .filter_map(|pane| {
            let binding = crate::board::binding_of(&pane.labels, url)?;
            let agent = fleet.agents.iter().find(|agent| agent.pane_id == pane.id)?;
            Some(Terminal {
                pane: pane.id.clone(),
                actor: format!("{principal}+{}", binding.profile),
                profile: binding.profile,
                channel: binding.channel,
                kind: agent.kind.clone(),
                parent: pane.parent.clone(),
                lead: crate::board::lead_of_labels(&pane.labels),
                cwd: pane.foreground_cwd.clone().or_else(|| pane.cwd.clone()),
                status: agent.status,
                ready: agent.interactive_ready,
                since: agent.episode.0,
            })
        })
        .collect()
}

/// The feed, one long-poll after another, handed over one event at a time.
async fn tail(client: Client, mut after: Option<String>, events: mpsc::Sender<Event>) {
    loop {
        match client.events(after.as_deref()).await {
            Ok(page) => {
                if page.cursor.is_some() {
                    after = page.cursor;
                }
                for event in page.events {
                    if events.send(event).await.is_err() {
                        return;
                    }
                }
            }
            Err(error) => {
                eprintln!("board: tailing the feed failed: {error:#}");
                tokio::time::sleep(RETRY).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::fake::{fleet_with, pane as fake_pane, workspace as fake_workspace};
    use crate::runtime::{Episode, RuntimeAgent, Status};

    #[test]
    fn a_fleet_binding_comes_from_the_labels_not_from_what_the_host_remembers() {
        let mut labelled = fake_pane("t2", "w1", Some("/home/u/src/agent-terminal"));
        labelled.labels.insert(crate::board::PROFILE_LABEL.into(), "codex-2".into());
        labelled.labels.insert(crate::board::CHANNEL_LABEL.into(), "agent-terminal".into());
        let plain = fake_pane("t1", "w1", Some("/home/u/src/agent-terminal"));
        let agent = |pane: &str, status: Status, since: u64| RuntimeAgent {
            pane_id: pane.into(),
            kind: Some("codex".into()),
            name: None,
            status,
            completion_seq: None,
            episode: Episode(since),
            interactive_ready: true,
            session: None,
        };
        let fleet = fleet_with(
            vec![fake_workspace("w1", "agent-terminal", None)],
            vec![plain, labelled],
            vec![agent("t1", Status::Idle, 1), agent("t2", Status::Working, 7)],
        );
        let bound = bound(&fleet, "http://127.0.0.1:4100/api/board", "local:user:ada");
        assert_eq!(
            bound,
            vec![Terminal {
                pane: "t2".into(),
                profile: "codex-2".into(),
                actor: "local:user:ada+codex-2".into(),
                channel: "agent-terminal".into(),
                kind: Some("codex".into()),
                parent: None,
                lead: None,
                cwd: Some("/home/u/src/agent-terminal".into()),
                status: Status::Working,
                ready: true,
                since: 7,
            }],
            "the unlabelled terminal is not bound, and a labelled one is"
        );
    }

    #[test]
    fn a_labelled_terminal_with_no_agent_in_it_is_not_a_place_to_type() {
        let mut shell = fake_pane("t2", "w1", None);
        shell.labels.insert(crate::board::PROFILE_LABEL.into(), "codex".into());
        shell.labels.insert(crate::board::CHANNEL_LABEL.into(), "agent-terminal".into());
        let fleet = fleet_with(vec![fake_workspace("w1", "agent-terminal", None)], vec![shell], Vec::new());
        assert!(bound(&fleet, "http://127.0.0.1:4100/api/board", "local:user:ada").is_empty());
    }

    /// A board that answers every request with `body`, one request per
    /// connection, on the port it took.
    async fn fake_board(body: &'static str) -> String {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let port = listener.local_addr().expect("the port it took").port();
        tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                tokio::spawn(async move {
                    let mut buffer = vec![0_u8; 8192];
                    let _ = socket.read(&mut buffer).await;
                    let answer = format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = socket.write_all(answer.as_bytes()).await;
                });
            }
        });
        format!("http://127.0.0.1:{port}/api/board")
    }

    /// A `vb` that records its arguments and `BOARD_URL` in `record`, then exits
    /// with `exit`. No board is behind it: the test reads what it was told.
    fn recording_vb(dir: &Path, record: &Path, exit: u8) -> PathBuf {
        let script = dir.join("vb");
        crate::testing::write_script(
            &script,
            &format!(
                "#!/bin/sh\nprintf '%s\\n' \"$@\" > {record}\nprintf 'BOARD_URL=%s\\n' \"$BOARD_URL\" >> {record}\nexit {exit}\n",
                record = record.display()
            ),
        );
        script
    }

    /// One claimed task, held by `codex-2` until `until`.
    fn claimed(until: &str) -> String {
        format!(
            r#"{{"tasks":[{{"message":{{"id":"12","channel":"agent-terminal","text":"fix it","task":{{"state":"claimed","epoch":2,"claim":{{"actor":"local:user:ada+codex-2","until":"{until}"}}}}}},"replies":0}}],"cursor":"9"}}"#
        )
    }

    /// The ISO time the board writes an `until` as, for a unix second, so a test
    /// can hand the planner a lease whose end it knows.
    fn iso(seconds: i64) -> String {
        let days = seconds.div_euclid(86_400);
        let rest = seconds.rem_euclid(86_400);
        let shifted = days + 719_468;
        let era = shifted.div_euclid(146_097);
        let day_of_era = shifted.rem_euclid(146_097);
        let year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
        let year = year_of_era + era * 400;
        let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
        let month_shift = (5 * day_of_year + 2) / 153;
        let day = day_of_year - (153 * month_shift + 2) / 5 + 1;
        let month = if month_shift < 10 { month_shift + 3 } else { month_shift - 9 };
        let year = if month <= 2 { year + 1 } else { year };
        format!("{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.000Z", rest / 3600, rest % 3600 / 60, rest % 60)
    }

    /// One pass of the renewal over a board holding one claim, as a terminal of
    /// `status` serves it: the board's URL and what the CLI recorded, if it ran.
    async fn renewed_once(until: i64, status: Status, name: &str, exit: u8) -> (String, Option<String>) {
        let dir = std::env::temp_dir().join(format!("at-board-renew-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        let record = dir.join("renewed");
        let body = claimed(&iso(until));
        let url = fake_board(Box::leak(body.into_boxed_str())).await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), recording_vb(&dir, &record, exit), crate::board::channels::Shared::new());
        let terminal = Terminal {
            pane: "t1".into(),
            profile: "codex-2".into(),
            actor: "local:user:ada+codex-2".into(),
            channel: "agent-terminal".into(),
            kind: Some("codex".into()),
            parent: None,
            lead: None,
            cwd: Some("/home/u/src/agent-terminal".into()),
            status,
            ready: true,
            since: 1,
        };
        glue.renew(&[terminal], &mut Leases::new()).await;
        let said = std::fs::read_to_string(&record).ok();
        let _ = std::fs::remove_dir_all(&dir);
        (url, said)
    }

    fn event(kind: &str, id: &str) -> Event {
        serde_json::from_str(&format!(r#"{{"cursor":"3","type":"{kind}","payload":{{"id":"{id}"}}}}"#)).expect("an event")
    }

    #[test]
    fn an_unblocked_task_forgets_its_holder_and_may_ring_them_again() {
        let directory = crate::board::channels::Shared::new();
        directory.remember_blocked("12", "local:user:ada+codex-2");
        let glue = Glue::new(
            Client::for_test("http://127.0.0.1:4100/api/board", "local:user:ada"),
            PathBuf::from("vb"),
            directory.clone(),
        );
        let idle = vec![Terminal {
            pane: "t1".into(),
            profile: "codex-2".into(),
            actor: "local:user:ada+codex-2".into(),
            channel: "agent-terminal".into(),
            kind: Some("codex".into()),
            parent: None,
            lead: None,
            cwd: None,
            status: Status::Idle,
            ready: true,
            since: 1,
        }];
        let note = Note::Mention {
            id: "12".into(),
            root: "12".into(),
            channel: "agent-terminal".into(),
            actor: "local:user:ada+codex-2".into(),
        };
        let mut bell = Doorbell::new();
        assert!(bell.note(note.clone(), &idle).is_some(), "the holder heard when the task was blocked");
        assert_eq!(bell.note(note.clone(), &idle), None, "and is not nagged");
        glue.note_task_event(&mut bell, &event("task.unblocked", "12"));
        assert_eq!(directory.blocked_by("12"), None, "the hold is gone from the cache");
        assert!(bell.note(note, &idle).is_some(), "a lifted hold rings its holder in the same idle stretch");
    }

    #[tokio::test]
    async fn a_task_made_with_nothing_to_wait_for_rings_from_its_creation() {
        let url = fake_board(
            r#"{"message":{"id":"2","channel":"wordcount","text":"add --lines","task":{"state":"ready","for":null,"epoch":0}},"replies":[],"cursor":"3"}"#,
        )
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), crate::board::channels::Shared::new());
        let notes = glue.notes_of(&event("task.created", "2")).await;
        assert_eq!(notes, vec![Note::Ready { id: "2".into(), channel: "wordcount".into(), assigned: None, wanted: None }]);
    }

    #[tokio::test]
    async fn a_task_label_asking_for_a_kind_travels_with_the_note() {
        let url = fake_board(
            r#"{"message":{"id":"3","channel":"wordcount","text":"add --lines","labels":{"agent":"claude"},"task":{"state":"ready","for":null,"epoch":0}},"replies":[],"cursor":"4"}"#,
        )
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), crate::board::channels::Shared::new());
        let notes = glue.notes_of(&event("task.created", "3")).await;
        assert_eq!(
            notes,
            vec![Note::Ready { id: "3".into(), channel: "wordcount".into(), assigned: None, wanted: Some("claude".into()) }]
        );
    }

    #[tokio::test]
    async fn a_task_that_waits_on_others_rings_nobody_when_it_is_made() {
        let url = fake_board(
            r#"{"message":{"id":"4","channel":"wordcount","text":"review","task":{"state":"waiting","for":null,"epoch":0}},"replies":[],"cursor":"5"}"#,
        )
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), crate::board::channels::Shared::new());
        assert_eq!(glue.notes_of(&event("task.created", "4")).await, Vec::new());
    }

    #[test]
    fn every_way_back_to_ready_is_read_and_nothing_else() {
        for kind in [
            "task.created",
            "task.ready",
            "task.assigned",
            "task.needs_changed",
            "task.released",
            "task.expired",
            "task.reopened",
            "task.unblocked",
        ] {
            assert!(leaves_a_task_ready(kind), "{kind}");
        }
        for kind in ["task.claimed", "task.completed", "task.failed", "task.blocked", "task.canceled", "message.posted"] {
            assert!(!leaves_a_task_ready(kind), "{kind}");
        }
    }

    #[test]
    fn a_lifted_hold_goes_back_to_the_agent_that_asked() {
        let events: Vec<Event> = serde_json::from_str(
            r#"[{"cursor":"1","type":"task.blocked","payload":{"id":"11","by":{"actor":"local:user:a+claude","principal":"local:user:a","profile":"claude"}}},
                {"cursor":"2","type":"task.blocked","payload":{"id":"11","by":{"actor":"local:user:a+claude-2","principal":"local:user:a","profile":"claude-2"}}},
                {"cursor":"3","type":"task.unblocked","payload":{"id":"11","by":{"actor":"local:user:a","principal":"local:user:a","profile":null}}}]"#,
        )
        .expect("events");
        let asked = last_asker(&events, "11");
        assert_eq!(asked.as_deref(), Some("local:user:a+claude-2"));
        let ready = |assigned: Option<&str>| Note::Ready { id: "11".into(), channel: "greet".into(), assigned: assigned.map(str::to_owned), wanted: None };
        assert_eq!(answered_to(vec![ready(None)], asked.clone()), vec![ready(Some("local:user:a+claude-2"))]);
        assert_eq!(answered_to(vec![ready(Some("local:user:a+codex"))], asked), vec![ready(Some("local:user:a+codex"))], "an assignment stands");
        assert_eq!(answered_to(vec![ready(None)], None), vec![ready(None)]);
    }

    #[tokio::test]
    async fn a_posted_mention_rings_from_the_message_the_event_carries() {
        // As `vb serve` 0.54.0 sends it: no id in the payload.
        let event: Event = serde_json::from_str(
            r#"{"cursor":"2","type":"message.posted","createdAt":"2026-11-22T12:28:30.506Z",
                "payload":{"channel":"greet","text":"@[local:user:aguxez+codex] plan it","re":null,"thread":"1fc2"},
                "message":{"id":"2","channel":"greet","text":"@[local:user:aguxez+codex] plan it","re":null,"thread":"1fc2"}}"#,
        )
        .expect("an event");
        let glue = Glue::new(Client::for_test("http://127.0.0.1:9/api/board", "local:user:aguxez"), PathBuf::from("vb"), crate::board::channels::Shared::new());
        assert_eq!(
            glue.notes_of(&event).await,
            vec![Note::Mention { id: "2".into(), root: "2".into(), channel: "greet".into(), actor: "local:user:aguxez+codex".into() }]
        );
    }

    #[tokio::test]
    async fn the_persons_post_that_names_nobody_is_for_the_lead_and_an_agents_is_for_nobody() {
        // As `vb serve` 0.54.0 sent the device test's post.
        let posted = |actor: &str, profile: &str| -> Event {
            serde_json::from_str(&format!(
                r#"{{"cursor":"25","type":"message.posted","createdAt":"2026-11-22T15:46:23.609Z",
                    "payload":{{"channel":"channel-trial","text":"read me the files contents","re":null,"replyTo":null,"thread":"87c4","labels":{{}},"noSync":false,
                        "by":{{"actor":"{actor}","principal":"local:user:aguxez","profile":{profile}}},"origin":null,"from":null}},
                    "message":{{"id":"25","channel":"channel-trial","text":"read me the files contents","re":null,"replyTo":null,"thread":"87c4","labels":{{}},
                        "by":{{"actor":"{actor}","principal":"local:user:aguxez","profile":{profile}}},"createdAt":"2026-11-22T15:46:23.609Z"}}}}"#
            ))
            .expect("an event")
        };
        let glue = Glue::new(Client::for_test("http://127.0.0.1:9/api/board", "local:user:aguxez"), PathBuf::from("vb"), crate::board::channels::Shared::new());
        assert_eq!(
            glue.notes_of(&posted("local:user:aguxez", "null")).await,
            vec![Note::Said { id: "25".into(), root: "25".into(), channel: "channel-trial".into() }]
        );
        assert_eq!(glue.notes_of(&posted("local:user:aguxez+hermes", "\"hermes\"")).await, Vec::new(), "the lead's own reply rings nobody");
    }

    #[tokio::test]
    async fn a_renewal_runs_the_documented_cli_with_the_board_url() {
        let (url, said) = renewed_once(unix_now() + 60, Status::Working, "due", 0).await;
        assert_eq!(
            said.expect("the CLI ran"),
            format!("tasks\nrenew\n12\n--as\ncodex-2\nBOARD_URL={url}\n"),
            "the documented renewal, pointed at the host's own board"
        );
    }

    #[tokio::test]
    async fn an_idle_agent_and_a_claim_with_time_left_are_left_alone() {
        assert_eq!(renewed_once(unix_now() + 60, Status::Idle, "idle", 0).await.1, None);
        assert_eq!(renewed_once(unix_now() + 60, Status::Blocked, "blocked", 0).await.1, None);
        assert_eq!(renewed_once(unix_now() + 900, Status::Working, "plenty", 0).await.1, None, "a lease with time left");
    }

    #[tokio::test]
    async fn a_renewal_the_cli_refuses_is_a_note_and_not_a_crash() {
        let (_, said) = renewed_once(unix_now() + 60, Status::Working, "refused", 1).await;
        assert!(said.is_some(), "the pass ran and came back");
    }

    #[test]
    fn a_workers_completion_is_told_to_its_lead() {
        // As `vb serve` 0.54.0 sends it.
        let completed = |profile: &str| -> Event {
            serde_json::from_str(&format!(
                r#"{{"cursor":"24","type":"task.completed","createdAt":"2026-11-22T15:39:30.000Z",
                    "payload":{{"id":"6","thread":"6966a1b5","by":{{"actor":"local:user:aguxez+{profile}","principal":"local:user:aguxez","profile":"{profile}"}}}}}}"#
            ))
            .expect("an event")
        };
        let terminal = |pane: &str, profile: &str, parent: Option<&str>| Terminal {
            pane: pane.into(),
            profile: profile.into(),
            actor: format!("local:user:aguxez+{profile}"),
            channel: "channel-trial".into(),
            kind: Some("codex".into()),
            parent: parent.map(str::to_owned),
            lead: None,
            cwd: None,
            status: Status::Idle,
            ready: true,
            since: 1,
        };
        let terminals = vec![terminal("t9", "hermes", None), terminal("t11", "codex-2", Some("t9"))];
        assert_eq!(done_by_worker(&completed("codex-2"), &terminals), Some(Note::done("6", "channel-trial", "codex-2")));
        assert_eq!(done_by_worker(&completed("hermes"), &terminals), None, "a lead completing its own task tells nobody");
        assert_eq!(done_by_worker(&event("task.claimed", "6"), &terminals), None);
    }
}
