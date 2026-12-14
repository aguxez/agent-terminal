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

mod canvas;

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{bail, Context, Result};
use tokio::sync::{mpsc, watch};

use crate::board::{notes, standing};
use crate::board::client::{Client, Event, Message, TaskThread};
use crate::board::drivers::{DriverKinds, Drivers};
use crate::board::{channels, direct, goals, worktree};
use crate::board::took::{Owed, Step, Subject};
use crate::board::doorbell::{Doorbell, Note, Ring, Terminal};
use crate::board::leases::{at_seconds, Claimed, Leases, Renew};
use crate::board::workers::{self, Ledger};
use crate::runtime::{RuntimeFleet, Status};
use crate::serve::{Host, StartWorkerError, WorkerOf};

/// Nothing on the board says a turn ended, so the fleet is read on this tick as
/// well as when an event arrives.
const IDLE_TICK: Duration = Duration::from_secs(5);
/// A lease is minutes long, so a claim's `until` is read once a minute: nothing
/// else moves it, and a renewal is followed by the read after it.
const LEASE_TICK: Duration = Duration::from_secs(60);
/// How many lines of a stuck worker's screen its lead is shown.
const STUCK_TAIL: usize = 10;
/// A board that stopped answering is retried, not fatal: the host keeps serving
/// the phone while it is down.
const RETRY: Duration = Duration::from_secs(5);
/// The least a poll that found nothing takes: a board that answers a long-poll
/// at once, with nothing, would otherwise be asked again in a hot loop.
const MIN_EMPTY_POLL: Duration = Duration::from_secs(1);

/// What a goal settled by itself is completed with, as the person.
const SETTLED: &str = "every task of this goal is completed and in main";

/// This run's goal leads in flight, shared with the tasks that start them.
/// Everything a restart needs is on the board and in labels; this is only
/// what stops a second start while the first boots, and the first ring each
/// new lead is owed.
#[derive(Debug, Default)]
struct GoalRuns {
    booting: BTreeSet<String>,
    gave_up: BTreeSet<String>,
    /// Goals that settled by themselves: their lead's claim is let run out.
    settling: BTreeSet<String>,
    /// Per new lead, its profile, the sentence that introduces it, and its
    /// first note.
    opened: Vec<(String, String, Note)>,
}

/// One board, and the CLI that renews a claim.
pub struct Glue {
    client: Client,
    cli: PathBuf,
    /// What each channel holds, shared with the host the fleet is built for.
    directory: channels::Shared,
    /// The agents config: what leads and workers start on with no channel
    /// setting.
    agents: Option<Arc<crate::agents::AgentsConfig>>,
    /// Each channel's own lead and workers choice (decision BO).
    settings: Arc<crate::channel_settings::Store>,
    /// Per goal lead's pane, the workers choice it recorded at its start, as
    /// the last fleet read showed.
    recorded: Mutex<BTreeMap<String, crate::agents::Role>>,
    /// The last failure to read the channel settings, said once.
    unreadable: Mutex<Option<String>>,
    /// Where the feed was left, kept across restarts.
    cursor: Option<crate::board::cursor::Cursor>,
    /// Tasks whose overruled labels were already said on stderr.
    overruled: Mutex<BTreeSet<String>>,
    /// Tasks of a finished goal already said on stderr.
    orphaned: Mutex<BTreeSet<String>>,
    /// Open tasks of a finished goal already canceled, so a pass that reads
    /// the cache before the feed's cancel lands does not cancel again.
    canceled: Mutex<BTreeSet<String>>,
    /// Finished workers whose unsaved tree was already said on stderr, until
    /// it is clean again.
    unsaved: Mutex<BTreeSet<String>>,
    /// The rests and turns the host saw, for stalled (decision BY) and for the
    /// nudge of a quiet claimant.
    watch: Mutex<crate::board::stuck::Watch>,
    /// When leftover worker trees were last looked for.
    swept: Mutex<Option<Instant>>,
    /// Why each leftover tree stays, said once per reason.
    kept: Mutex<BTreeMap<String, String>>,
    goals: Arc<Mutex<GoalRuns>>,
    canvas: Mutex<canvas::Runs>,
    /// The notes and notices typed and not yet seen taken.
    owed: Mutex<Owed>,
    /// The channel's headless worker drivers, when on.
    drivers: Option<Arc<Drivers>>,
    /// Which worker kinds run as headless drivers.
    driver_kinds: DriverKinds,
    /// How long a task whose driver did not start waits before a pass
    /// starts one for it again.
    driver_retry: Duration,
    /// Where harness skills live on disk, so leads and workers receive skill
    /// references instead of repeated inline instructions when installed.
    skills: Option<crate::skills::SkillRoots>,
}

/// How long a task whose driver start failed waits for another.
const DRIVER_RETRY: Duration = Duration::from_secs(60);

/// How often to look for worker trees left behind.
const SWEEP_EVERY: Duration = Duration::from_secs(300);

impl Glue {
    pub fn new(client: Client, cli: PathBuf, directory: channels::Shared) -> Self {
        Self {
            client,
            cli,
            directory,
            agents: None,
            settings: Arc::new(crate::channel_settings::Store::in_memory()),
            recorded: Mutex::new(BTreeMap::new()),
            unreadable: Mutex::new(None),
            cursor: None,
            overruled: Mutex::new(BTreeSet::new()),
            orphaned: Mutex::new(BTreeSet::new()),
            canceled: Mutex::new(BTreeSet::new()),
            unsaved: Mutex::new(BTreeSet::new()),
            watch: Mutex::new(crate::board::stuck::Watch::new()),
            swept: Mutex::new(None),
            kept: Mutex::new(BTreeMap::new()),
            goals: Arc::default(),
            canvas: Mutex::default(),
            owed: Mutex::default(),
            drivers: None,
            driver_kinds: DriverKinds::default(),
            driver_retry: DRIVER_RETRY,
            skills: None,
        }
    }

    #[cfg(test)]
    fn with_driver_retry(mut self, after: Duration) -> Self {
        self.driver_retry = after;
        self
    }

    /// Start configured worker kinds as `drivers` and hand them their tasks,
    /// rather than ringing TUIs.
    pub fn with_drivers(mut self, drivers: Option<Arc<Drivers>>) -> Self {
        self.drivers = drivers;
        self
    }

    pub fn with_driver_kinds(mut self, kinds: DriverKinds) -> Self {
        self.driver_kinds = kinds;
        self
    }

    /// Start leads and workers on the agents config's roles where a channel
    /// chose nothing.
    pub fn with_agents(mut self, agents: Option<Arc<crate::agents::AgentsConfig>>) -> Self {
        self.agents = agents;
        self
    }

    /// Read each channel's own choices from `settings`, the store the
    /// gateway writes.
    pub fn with_channel_settings(mut self, settings: Arc<crate::channel_settings::Store>) -> Self {
        self.settings = settings;
        self
    }

    /// Look up installed Redil skills under `skills` so leads and workers
    /// receive compact skill references when available.
    pub fn with_skills(mut self, skills: Option<crate::skills::SkillRoots>) -> Self {
        self.skills = skills;
        self
    }

    fn skill_ref(&self, kind: Option<&str>, skill: &str) -> Option<String> {
        let roots = self.skills.as_ref()?;
        roots.skill_ref(kind?, skill)
    }

    /// `channel`'s own settings; a store that does not read counts as none,
    /// said once per failure.
    fn own(&self, channel: &str) -> crate::channel_settings::Own {
        match self.settings.own(channel) {
            Ok(own) => own,
            Err(error) => {
                let why = format!("{error:#}");
                if let Ok(mut said) = self.unreadable.lock() {
                    if said.as_deref() != Some(why.as_str()) {
                        eprintln!("board: starting on the host defaults: {why}");
                        *said = Some(why);
                    }
                }
                crate::channel_settings::Own::default()
            }
        }
    }

    /// What a worker for a task of `goal` in `channel` starts on, when
    /// something chose it (`channel_settings::worker_for`).
    fn worker_for(&self, channel: &str, goal: Option<&str>, terminals: &[Terminal]) -> Option<crate::agents::Role> {
        let recorded = goal
            .and_then(|goal| workers::lead_for(channel, Some(goal), terminals))
            .and_then(|lead| self.recorded.lock().ok()?.get(&lead.pane).cloned());
        let own = if goal.is_some() { crate::channel_settings::Own::default() } else { self.own(channel) };
        crate::channel_settings::worker_for(goal, recorded.as_ref(), &own, self.agents.as_deref())
    }

    /// The kind a ready task asks for. Under a chosen worker an `agent=` or
    /// `model=` label that disagrees is ignored, and said once on stderr
    /// (Decided 4).
    fn wanted(&self, id: &str, labels: &BTreeMap<String, String>, worker: Option<&crate::agents::Role>) -> Option<String> {
        let (kind, overruled) = crate::agents::wanted(labels, worker);
        let Some(worker) = worker else { return kind };
        if !overruled.is_empty() && self.overruled.lock().is_ok_and(|mut said| said.insert(id.to_owned())) {
            let model = worker.model.as_ref().map_or_else(|| "its default model".to_owned(), ToString::to_string);
            eprintln!(
                "board: task #{id} asks for {}; its workers start on {} ({model}), so it is ignored",
                overruled.join(" "),
                worker.harness
            );
        }
        kind
    }

    /// Whether task `id` belongs to a goal the cache reads as parked or
    /// finished: a
    /// lead can still make tasks of it after a close, and none may ring or
    /// start a worker. Said once per task.
    fn of_finished_goal(&self, id: &str, channel: &str, goal: Option<&str>) -> bool {
        let Some(goal) = goal else { return false };
        if self.directory.parked_goal(channel, goal) {
            return true;
        }
        let Some(state) = self.directory.finished_goal(channel, goal) else { return false };
        if self.orphaned.lock().is_ok_and(|mut said| said.insert(id.to_owned())) {
            eprintln!("board: task #{id} is of goal #{goal}, which is {state}, so it rings nobody and starts no worker");
        }
        true
    }

    /// Keep where the feed was left after each page the host handled.
    pub fn with_cursor(mut self, cursor: Option<crate::board::cursor::Cursor>) -> Self {
        self.cursor = cursor;
        self
    }

    /// Where the tail starts, and the events it hands over first. With a kept
    /// cursor, the feed is read on from it for one page (the board scans 200
    /// events per read), so what was posted while the host was down is
    /// handled; past that page the tail jumps to the head and the rest of the
    /// gap is not read: a post in it opens no goal, though its ready tasks are
    /// still caught up. Without one it starts at the head.
    async fn start_point(&self) -> (Option<String>, Vec<Event>) {
        let head = match self.client.head().await {
            Ok(cursor) => cursor,
            Err(error) => {
                eprintln!("board: reading where the feed is failed: {error:#}");
                None
            }
        };
        let Some(kept) = self.cursor.as_ref().and_then(crate::board::cursor::Cursor::load) else { return (head, Vec::new()) };
        match self.client.events_now(&kept).await {
            Ok(page) => {
                let reached = page.cursor.clone().unwrap_or(kept);
                match head {
                    Some(head) if head != reached => {
                        eprintln!(
                            "board: more than a page of the feed passed while the host was down; read from {reached}'s page, events after it up to {head} are skipped"
                        );
                        (Some(head), page.events)
                    }
                    _ => (Some(reached), page.events),
                }
            }
            Err(error) => {
                eprintln!("board: reading the feed from {kept} failed, so it starts at the head: {error:#}");
                (head, Vec::new())
            }
        }
    }

    fn keep_cursor(&self, cursor: &str) {
        let Some(kept) = &self.cursor else { return };
        if let Err(error) = kept.save(cursor) {
            eprintln!("board: keeping the feed's cursor failed: {error:#}");
        }
    }

    /// Read what is already ready, then tail the feed for as long as the host
    /// serves.
    pub async fn run(self: Arc<Self>, host: Arc<Host>, mut stopping: watch::Receiver<bool>) {
        let principal = self.client.principal().to_owned();
        let mut bell = Doorbell::new().with_drivers(self.drivers.is_some()).with_skills(self.skills.clone());
        let mut leases = Leases::new();
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let (after, missed) = self.start_point().await;
        if let Some(drivers) = &self.drivers {
            if let Some(terminals) = self.terminals(&host, &principal, &mut bell).await {
                drivers.adopt(&terminals).await;
            }
        }
        self.catch_up(&host, &principal, &mut bell).await;
        self.refresh_channels(&host).await;
        let (events, mut feed) = mpsc::channel(64);
        let tail = tokio::spawn(tail(self.client.clone(), after, missed, events));
        let mut tick = tokio::time::interval(IDLE_TICK);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let notices = host.notices();
        let mut lease_tick = tokio::time::interval(LEASE_TICK);
        lease_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        // Whether notes and thoughts wait to be looked at.
        let mut due = true;
        loop {
            tokio::select! {
                _ = stopping.changed() => break,
                _ = tick.tick() => {}
                _ = notices.queued() => {}
                _ = self.directory.woken() => due = true,
                _ = lease_tick.tick() => {
                    due = true;
                    let terminals = self.terminals(&host, &principal, &mut bell).await.unwrap_or_default();
                    self.settle_goals(&terminals).await;
                    self.cancel_orphans(&terminals).await;
                    self.mark_stalled(&terminals);
                    self.write_receipts(&host).await;
                    self.renew(&terminals, &mut leases).await;
                    self.retire(&host, &terminals, &bell.owed()).await;
                    self.sweep(&terminals).await;
                    self.end_goals(&host, &terminals, &bell.owed()).await;
                    self.watch_claimants(&host, &principal, &mut bell).await;
                }
                Some(fed) = feed.recv() => match fed {
                    Fed::Page(cursor) => self.keep_cursor(&cursor),
                    Fed::Event(event) => {
                        let asked = self.who_asked(&event).await;
                        self.note_task_event(&mut bell, &event);
                        // A goal is made before anything else reads the event, so
                        // the task it becomes is read as a goal when its own event
                        // comes next.
                        if let Some((id, channel)) = goal_post(&event, &principal) {
                            self.open_goal(&id, &channel).await;
                        }
                        let terminals = self.terminals(&host, &principal, &mut bell).await.unwrap_or_default();
                        let mut notes = answered_to(self.notes_of(&event, &terminals).await, asked);
                        notes.extend(self.done_of(&event, &terminals).await);
                        for note in notes {
                            if let Some(ring) = bell.note(note, &terminals) {
                                self.deliver(&host, &mut bell, ring).await;
                            }
                        }
                        if let Some(channel) = channel_of(&event) {
                            self.read_channel(&channel).await;
                        }
                        host.publish_board().await;
                    }
                },
            }
            let Some(terminals) = self.settle(&host, &principal, &mut bell).await else { continue };
            self.ring_opened(&host, &mut bell, &terminals).await;
            self.tell_leads(&host, &mut bell, &terminals).await;
            self.refresh_channels(&host).await;
            self.tend_goals(&host, &mut bell, &terminals).await;
            due |= self.settle_told(&host, &mut bell, &terminals, unix_now()).await;
            if self.mark_parked(&terminals) {
                host.publish_board().await;
            }
            if std::mem::take(&mut due) {
                self.tell_notes(&host, &terminals).await;
                self.tell_links(&host, &terminals).await;
                self.think_pass(&host).await;
            }
            self.lead_goals(&host, &terminals).await;
            if let Some(drivers) = &self.drivers {
                drivers.adopt(&terminals).await;
            }
            let served = self.work(&host, &terminals, bell.unserved(), &ledger).await;
            bell.served(&served);
        }
        tail.abort();
    }

    /// What became ready while the host was down, for the channels its bound
    /// terminals serve.
    async fn catch_up(&self, host: &Host, principal: &str, bell: &mut Doorbell) {
        let terminals = self.terminals(host, principal, bell).await.unwrap_or_default();
        let channels: BTreeSet<String> = terminals.iter().map(|terminal| terminal.channel.clone()).collect();
        for channel in channels {
            let tasks = match self.client.tasks("ready", Some(&channel)).await {
                Ok(tasks) => tasks,
                Err(error) => {
                    eprintln!("board: reading the ready tasks in {channel} failed: {error:#}");
                    continue;
                }
            };
            for goal in tasks.iter().filter(|task| goals::is_goal(task)) {
                self.reopen(host, bell, &terminals, goal, &channel).await;
            }
            for task in tasks.iter().filter(|task| !goals::is_goal(task)) {
                let goal = goals::goal_of(task, &terminals);
                if self.of_finished_goal(&task.id, &channel, goal.as_deref()) {
                    continue;
                }
                let worker = self.worker_for(&channel, goal.as_deref(), &terminals);
                let note = Note::Ready {
                    id: task.id.clone(),
                    channel: channel.clone(),
                    assigned: task.task.as_ref().and_then(|task| task.assigned.clone()),
                    wanted: self.wanted(&task.id, &task.labels, worker.as_ref()),
                    goal,
                };
                if let Some(ring) = bell.note(note, &terminals) {
                    self.deliver(host, bell, ring).await;
                }
            }
        }
    }

    /// A goal still ready with a bound lead was never claimed: its lead's
    /// first ring may have been lost to a restart, before or after the host
    /// kept the goal for it, so it is kept for that lead and rung again.
    async fn reopen(&self, host: &Host, bell: &mut Doorbell, terminals: &[Terminal], goal: &Message, channel: &str) {
        if standing::parked(goal).is_some() {
            return;
        }
        let Some(lead) = workers::lead_for(channel, Some(&goal.id), terminals) else { return };
        if goal.task.as_ref().is_some_and(|task| task.assigned.is_none()) {
            if let Err(error) = self.client.assign(&goal.id, Some(&lead.actor)).await {
                eprintln!("board: keeping goal #{} for {} failed: {error:#}", goal.id, lead.profile);
            }
        }
        let cli = self.drivers.as_ref().map(|drivers| drivers.lead_cli());
        let workers = self.worker_for(channel, Some(&goal.id), terminals);
        let lead_skill = self.skill_ref(lead.kind.as_deref(), crate::skills::LEAD);
        bell.introduce(
            &lead.profile,
            &crate::board::lead_introduction_with_skill(
                &lead.profile,
                self.client.url(),
                lead.cwd.as_deref(),
                cli.as_ref(),
                workers.as_ref(),
                lead_skill.as_deref(),
            ),
        );
        let terms = terms_words(&goal.id, &goal.labels, lead_skill.is_some());
        let note = Note::Opened { goal: goal.id.clone(), channel: channel.to_owned(), terms };
        if let Some(ring) = bell.note(note, terminals) {
            self.deliver(host, bell, ring).await;
        }
    }

    /// Read the tasks of every channel the workspaces serve that the cache
    /// does not trust yet, then let the fleet say what moved. One workspace is
    /// a channel whether anybody is bound in it or not.
    async fn refresh_channels(&self, host: &Host) {
        for channel in host.served_channels().await {
            if self.directory.stale(&channel) {
                self.read_channel(&channel).await;
            }
            self.learn_holds(&channel).await;
        }
        host.publish_board().await;
    }

    /// Who asked each question of `channel`, and when, where the feed never
    /// said: a hold from before this run of the host is only in its task's
    /// history, which is read once per change to the task.
    async fn learn_holds(&self, channel: &str) {
        for thread in self.directory.tasks(channel) {
            let id = &thread.message.id;
            if thread.message.task.as_ref().is_none_or(|task| task.blocked.is_none()) || self.directory.hold_of(id).is_some() {
                continue;
            }
            let Some(seen) = channels::Seen::of(&thread) else { continue };
            let history = match self.directory.history(id, &seen) {
                Some(history) => history,
                None => match self.client.thread_events(id).await {
                    Ok(events) => {
                        let history = channels::History::of(&events, id);
                        self.directory.remember_history(id, seen, history.clone());
                        history
                    }
                    Err(error) => {
                        eprintln!("board: reading who put task #{id} on hold failed: {error:#}");
                        continue;
                    }
                },
            };
            if let Some(ask) = history.ask {
                self.directory.remember_blocked(id, &ask.actor, ask.at);
            }
        }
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
                    let at = event.created_at.as_deref().and_then(at_seconds).unwrap_or_else(unix_now);
                    self.directory.remember_blocked(&id, &actor, at);
                }
            }
            "task.unblocked" => {
                self.directory.forget_blocked(&id);
                bell.readmit(&id);
            }
            "task.claimed" | "task.completed" | "task.failed" | "task.canceled" => {
                self.directory.forget_blocked(&id);
                bell.withdraw_ready(&id);
            }
            "task.released" | "task.expired" => {
                self.directory.forget_blocked(&id);
            }
            _ => {}
        }
    }

    /// Type whatever waited for a terminal that is idle now, and hand back the
    /// fleet it was decided against, or `None` when the fleet could not be read.
    async fn settle(&self, host: &Host, principal: &str, bell: &mut Doorbell) -> Option<Vec<Terminal>> {
        let terminals = self.terminals(host, principal, bell).await?;
        bell.release_finished(&terminals, |channel, goal| self.directory.finished_goal(channel, goal).is_some());
        for ring in bell.observe(&terminals) {
            self.deliver(host, bell, ring).await;
        }
        Some(terminals)
    }

    /// Start a worker for each ready task no terminal of its kind can take.
    ///
    /// A start runs on a task of its own: a harness takes 10-60 s to reach its
    /// prompt, and the doorbell has to keep ringing and renewing meanwhile. The
    /// ledger is what stops the tick from starting a second worker for the same
    /// note while the first is booting, or ever again if it failed. A driver
    /// that failed to start is tried again after [`DRIVER_RETRY`]: its task
    /// has no other way to be served in this run.
    ///
    /// With driver workers on, a task goes to an idle driver of its goal
    /// first, and only what is left starts workers. Returns the tasks handed
    /// to a driver, or found no longer ready, which wait for nobody now.
    async fn work(&self, host: &Arc<Host>, terminals: &[Terminal], waiting: Vec<Note>, ledger: &Arc<Mutex<Ledger>>) -> BTreeSet<String> {
        let waiting: Vec<Note> = waiting
            .into_iter()
            .filter(|note| match note {
                Note::Ready { id, channel, goal, .. } => !self.of_finished_goal(id, channel, goal.as_deref()),
                _ => true,
            })
            .collect();
        let (waiting, served) = match &self.drivers {
            Some(drivers) => self.hand_to_drivers(drivers, terminals, waiting).await,
            None => (waiting, BTreeSet::new()),
        };
        let planned = workers::plan_with(&waiting, terminals, &lock(ledger), &|channel, goal| self.worker_for(channel, goal, terminals));
        for start in planned {
            let Some(lead) = terminals.iter().find(|terminal| terminal.pane == start.lead) else { continue };
            let Some(folder) = lead.cwd.clone() else {
                let reason = format!("no worker for task #{}: {} has no folder to branch from", start.task, start.lead);
                eprintln!("board: {reason}");
                lock(ledger).record(&start);
                let client = self.client.clone();
                let task = start.task.clone();
                tokio::spawn(async move {
                    fail_unstarted(&client, &task, &reason).await;
                });
                continue;
            };
            let taken = host.taken_names().await;
            lock(ledger).record(&start);
            let host = host.clone();
            let ledger = ledger.clone();
            let client = self.client.clone();
            let drivers = self.drivers.clone().filter(|_| self.driver_kinds.has(&start.kind));
            let retry = self.driver_retry;
            tokio::spawn(async move {
                // A worker takes its goal's access; one whose terms cannot be read
                // is not started, since it would run with none.
                let terms = match start.goal.as_deref() {
                    Some(goal) => match goal_terms(&client, goal).await {
                        Ok(terms) => terms,
                        Err(error) => {
                            eprintln!("board: worker for task #{} in {} not started: {error}", start.task, start.channel);
                            lock(&ledger).failed(&start, retry);
                            return;
                        }
                    },
                    None => None,
                };
                // A driver carries its goal's preset and guard as a terminal does.
                // Ask access stays a terminal: it asks before every command, and
                // a driver's question has nowhere to go yet.
                let asks = terms.as_ref().is_some_and(|terms| terms.access == at_proto::Access::Ask);
                if let (Some(drivers), false) = (drivers, asks) {
                    match worktree::make(&folder, &start.kind, &taken).await {
                        Ok(tree) => {
                            let launch = match host
                                .driver_launch(&start.kind, start.goal.as_deref(), &start.task, terms.as_ref(), start.effort.as_deref(), &tree)
                                .await
                            {
                                Ok(launch) => launch,
                                Err(error) => {
                                    eprintln!("board: worker for task #{} in {} not started: {error}", start.task, start.channel);
                                    lock(&ledger).failed(&start, retry);
                                    return;
                                }
                            };
                            match drivers.start_governed(&host, &start, &tree, launch).await {
                                Ok(_) => {
                                    if let Err(error) = hand_over(&drivers, &client, &tree.profile, &start.task).await {
                                        eprintln!("board: handing task #{} to {} failed: {error:#}", start.task, tree.profile);
                                    }
                                }
                                Err(error) => {
                                    eprintln!(
                                        "board: worker for task #{} in {} failed, another starts in {}s: {error:#}",
                                        start.task,
                                        start.channel,
                                        retry.as_secs()
                                    );
                                    lock(&ledger).failed(&start, retry);
                                }
                            }
                        }
                        Err(error) => {
                            let reason = format!("worker for task #{} in {} has no worktree: {error:#}", start.task, start.channel);
                            eprintln!("board: {reason}");
                            fail_unstarted(&client, &start.task, &reason).await;
                        }
                    }
                    return;
                }
                match worktree::make(&folder, &start.kind, &taken).await {
                    Ok(tree) => {
                        let role = crate::agents::Role {
                            harness: start.kind.clone(),
                            model: start.model.clone(),
                            effort: start.effort.clone(),
                        };
                        match host
                            .start_worker(
                                &start.lead,
                                &role,
                                &start.channel,
                                &tree,
                                start.goal.as_deref().map(|goal| WorkerOf { goal, task: &start.task, terms: terms.as_ref() }),
                            )
                            .await
                        {
                            Ok(_) => {}
                            Err(StartWorkerError::NotOpened(error)) => {
                                let reason = format!("worker for task #{} in {} failed: {error}", start.task, start.channel);
                                eprintln!("board: {reason}");
                                fail_unstarted(&client, &start.task, &reason).await;
                            }
                            Err(StartWorkerError::StillBooting(error)) => eprintln!(
                                "board: worker for task #{} in {} failed: {error}",
                                start.task, start.channel
                            ),
                        }
                    }
                    Err(error) => {
                        let reason = format!("worker for task #{} in {} has no worktree: {error:#}", start.task, start.channel);
                        eprintln!("board: {reason}");
                        fail_unstarted(&client, &start.task, &reason).await;
                    }
                }
            });
        }
        served
    }

    /// Each waiting ready task an idle driver can take goes to it: one
    /// assigned to a driver only to that driver, an unassigned one to an
    /// idle driver of its goal and kind. One that ended here, and whose end
    /// the board missed, is told to the board again instead. Returns what no
    /// driver could take, for starts, and the tasks that wait for nobody now.
    /// A task whose handing over failed is in neither: it waits for the next
    /// pass, and starts nobody on this one.
    async fn hand_to_drivers(&self, drivers: &Drivers, terminals: &[Terminal], waiting: Vec<Note>) -> (Vec<Note>, BTreeSet<String>) {
        let mut left = Vec::new();
        let mut served = BTreeSet::new();
        for note in waiting {
            let Note::Ready { id, channel, assigned, wanted, goal } = &note else {
                left.push(note);
                continue;
            };
            let task = at_a2a::TaskId(id.clone());
            let owed = {
                let registry = drivers.registry();
                let in_flight = registry.running(&task);
                if in_flight {
                    served.insert(id.clone());
                    continue;
                }
                registry.owes(&task)
            };
            // It ended here and the board missed it: its claim ran out, so it
            // reads ready again. Telling the board is what it needs, not a worker.
            if owed {
                match drivers.resettle(&task).await {
                    Ok(()) => {
                        served.insert(id.clone());
                    }
                    Err(error) => eprintln!("board: telling the board how task #{id} ended failed: {error:#}"),
                }
                continue;
            }
            let profile = {
                let registry = drivers.registry();
                match assigned {
                    Some(actor) => terminals
                        .iter()
                        .find(|terminal| &terminal.actor == actor && terminal.driver)
                        .and_then(|terminal| registry.worker(&terminal.profile))
                        .filter(|worker| worker.busy.is_none())
                        .map(|worker| worker.profile.clone()),
                    None => registry.idle_in(channel, goal.as_deref(), wanted.as_deref()).map(|worker| worker.profile.clone()),
                }
            };
            let Some(profile) = profile else {
                left.push(note);
                continue;
            };
            match hand_over(drivers, &self.client, &profile, id).await {
                Ok(_) => {
                    served.insert(id.clone());
                }
                Err(error) => eprintln!("board: handing task #{id} to {profile} failed: {error:#}"),
            }
        }
        (left, served)
    }

    /// End one driver worker and close its pane; its tree and branch go once
    /// the lead's checkout has its work, as a retired worker's do. `false`
    /// when its pane would not close.
    async fn end_driver(&self, host: &Host, drivers: &Drivers, profile: &str, pane: &str, terminals: &[Terminal]) -> bool {
        let terminal = terminals.iter().find(|terminal| terminal.pane == pane);
        let tree = terminal.and_then(|terminal| terminal.cwd.clone());
        let lead_cwd = terminal
            .and_then(|terminal| terminal.parent.as_deref())
            .and_then(|parent| terminals.iter().find(|candidate| candidate.pane == parent))
            .and_then(|lead| lead.cwd.clone());
        let closed = if drivers.registry().knows(profile) {
            drivers.end(host, profile).await.map_err(|error| format!("{error:#}"))
        } else {
            host.close_driver(pane).await
        };
        if let Err(error) = closed {
            eprintln!("board: ending driver worker {profile} failed: {error}");
            return false;
        }
        let (Some(tree), Some(lead_cwd)) = (tree, lead_cwd) else {
            eprintln!("board: {profile} ended");
            return true;
        };
        if crate::checkout::plain(&tree).await {
            eprintln!("board: {profile} ended; it worked in {tree}, which stays as it is");
            return true;
        }
        match worktree::absorbed(&lead_cwd, &tree, profile).await {
            Ok(true) => match worktree::remove(&lead_cwd, &tree, profile).await {
                Ok(()) => eprintln!("board: {profile} ended; its work is in {lead_cwd}"),
                Err(error) => eprintln!("board: removing {profile}'s tree {tree} failed: {error:#}"),
            },
            Ok(false) => eprintln!("board: {profile} ended; its branch stays until its work is in {lead_cwd}"),
            Err(error) => eprintln!("board: checking whether {profile}'s work is in failed: {error:#}"),
        }
        true
    }

    /// The note a worker's completion rings its lead with: none when the
    /// worker was a driver and a lead's wait already had its reply.
    async fn done_of(&self, event: &Event, terminals: &[Terminal]) -> Option<Note> {
        let mut note = done_by_worker(event, terminals)?;
        if let (Some(drivers), Note::Done { id, .. }) = (&self.drivers, &note) {
            if drivers.registry().collected(&at_a2a::TaskId(id.clone())) {
                return None;
            }
        }
        if let Note::Done { worker, branch, .. } = &mut note {
            if let Some(cwd) = terminals.iter().find(|t| t.profile == *worker).and_then(|t| t.cwd.as_deref()) {
                if let Ok(resolved) = worktree::branch_for(cwd, worker).await {
                    *branch = resolved;
                }
            }
        }
        Some(note)
    }

    /// The person's top-level post becomes a goal (decision 61): labelled
    /// `goal=<its id>` first, so the task it becomes is never once read as a
    /// plain one, then made a task the person owns. A post that was a task
    /// already (`vb tasks create` as the person) stays a plain task, and one
    /// that is a goal already (the same post delivered again, or a feed
    /// replayed after a restart) is left as it is.
    async fn open_goal(&self, id: &str, channel: &str) {
        match self.client.thread(id).await {
            Ok(detail) if goals::is_goal(&detail.message) || detail.message.task.is_some() || notes::is_aside(&detail.message) => return,
            Ok(_) => {}
            Err(error) => {
                eprintln!("board: #{id} in {channel} opens no goal: reading it failed: {error:#}");
                return;
            }
        }
        let label: BTreeMap<String, String> = [(goals::GOAL_LABEL.to_owned(), id.to_owned())].into();
        if let Err(error) = self.client.label(id, &label).await {
            eprintln!("board: #{id} in {channel} opens no goal: labelling it failed: {error:#}");
            return;
        }
        match self.client.make_task(id).await {
            Ok(true) => eprintln!("board: #{id} in {channel} is a goal"),
            // Made a task by someone else since the read: it was no goal
            // before this call, so the label this call put on comes off.
            Ok(false) => {
                if let Err(error) = self.client.unlabel(id, &[goals::GOAL_LABEL]).await {
                    eprintln!("board: #{id} was a task already, and taking its goal label off failed: {error:#}");
                }
            }
            Err(error) => eprintln!("board: #{id} in {channel} opens no goal: making it a task failed: {error:#}"),
        }
    }

    /// Start a lead for each open goal that has none, oldest first. A start
    /// runs on a task of its own, as a worker's does.
    async fn lead_goals(&self, host: &Arc<Host>, terminals: &[Terminal]) {
        for channel in host.served_channels().await {
            let goals = goals::goals_in(&self.directory.tasks(&channel));
            let starting = {
                let runs = lock(&self.goals);
                goals::plan(&channel, &goals, terminals, &runs.booting, &runs.gave_up)
            };
            for goal in starting {
                self.start_lead(host, terminals, &channel, goal);
            }
        }
    }

    /// One goal's lead, on what `channel_settings::lead` says, carrying the
    /// workers choice of this moment for its goal's workers. Once it is up,
    /// the goal is kept for it and its first ring is queued.
    fn start_lead(&self, host: &Arc<Host>, terminals: &[Terminal], channel: &str, goal: String) {
        let own = self.own(channel);
        let channel_lead = workers::lead_of(channel, terminals).and_then(|lead| lead.kind.as_deref());
        let (role, _) = crate::channel_settings::lead(&own, self.agents.as_deref(), channel_lead);
        let workers = crate::channel_settings::workers(&own, self.agents.as_deref());
        lock(&self.goals).booting.insert(goal.clone());
        let cli = self.drivers.as_ref().map(|drivers| drivers.lead_cli());
        let skills = self.skills.clone();
        let host = host.clone();
        let runs = self.goals.clone();
        let client = self.client.clone();
        let directory = self.directory.clone();
        let channel = channel.to_owned();
        tokio::spawn(async move {
            let started = match goal_terms(&client, &goal).await {
                Ok(terms) => host.start_goal_lead(&channel, &goal, &role, workers.as_ref(), terms.as_ref()).await,
                Err(error) => Err(error),
            };
            match started {
                Ok(lead) => {
                    let actor = format!("{}+{}", client.principal(), lead.profile);
                    if let Err(error) = client.assign(&goal, Some(&actor)).await {
                        eprintln!("board: keeping goal #{goal} for {} failed: {error:#}", lead.profile);
                    }
                    eprintln!("board: {} leads goal #{goal} in {channel}", lead.profile);
                    let lead_skill = skills.as_ref().and_then(|roots| roots.skill_ref(&role.harness, crate::skills::LEAD));
                    let introduction = crate::board::lead_introduction_with_skill(
                        &lead.profile,
                        client.url(),
                        Some(&lead.folder),
                        cli.as_ref(),
                        workers.as_ref(),
                        lead_skill.as_deref(),
                    );
                    // Read now rather than from the cache: the terms are labelled
                    // just after the goal is posted, which may be after the pass
                    // that started this lead read it.
                    let terms = match client.thread(&goal).await {
                        Ok(detail) => terms_words(&goal, &detail.message.labels, lead_skill.is_some()),
                        Err(error) => {
                            eprintln!("board: reading goal #{goal}'s terms failed: {error:#}");
                            None
                        }
                    };
                    lock(&runs).opened.push((lead.profile, introduction, Note::Opened { goal: goal.clone(), channel, terms }));
                }
                Err(error) => {
                    eprintln!("board: no lead for goal #{goal} in {channel}: {error}");
                    lock(&runs).gave_up.insert(goal.clone());
                    directory.set_unstarted(&goal, error.lines().next().unwrap_or_default().trim());
                }
            }
            lock(&runs).booting.remove(&goal);
        });
    }

    /// Ring each new goal lead once with its goal, its introduction first.
    /// A lead this pass's terminals do not show (the fleet read failed, or
    /// the refresh has not caught up) keeps its note for the next pass: it is
    /// the only way the lead learns its goal.
    async fn ring_opened(&self, host: &Host, bell: &mut Doorbell, terminals: &[Terminal]) {
        let opened = std::mem::take(&mut lock(&self.goals).opened);
        let mut kept = Vec::new();
        for (profile, introduction, note) in opened {
            if workers::lead_for(note.channel(), note.goal(), terminals).is_none() {
                kept.push((profile, introduction, note));
                continue;
            }
            bell.introduce(&profile, &introduction);
            if let Some(ring) = bell.note(note, terminals) {
                self.deliver(host, bell, ring).await;
            }
        }
        lock(&self.goals).opened.extend(kept);
    }

    /// Which goals of each channel read stalled now (decision BY).
    fn mark_stalled(&self, terminals: &[Terminal]) {
        let now = unix_now();
        let mut watch = lock(&self.watch);
        watch.observe(terminals, now);
        let channels: BTreeSet<&str> = terminals.iter().map(|terminal| terminal.channel.as_str()).collect();
        for channel in channels {
            let mut goals = goals::goals_in(&self.directory.tasks(channel));
            goals.retain(|goal| !goal.parked);
            self.directory.set_stalled(channel, crate::board::terms::stalled(&goals, terminals, watch.rests(), crate::board::stuck::millis(now)));
        }
    }

    /// Which hard-line questions of each channel are parked now (decision BY).
    /// Read on every pass, so a question parks as soon as it is asked and
    /// unparks within a tick of the check-back time. Answers whether any
    /// channel's changed.
    fn mark_parked(&self, terminals: &[Terminal]) -> bool {
        let makers: BTreeMap<&str, &str> =
            terminals.iter().filter_map(|terminal| Some((terminal.actor.as_str(), terminal.goal.as_deref()?))).collect();
        let now = unix_now();
        let mut changed = false;
        for channel in self.directory.channels() {
            let tasks = self.directory.tasks(&channel);
            let goal_of = |message: &Message| goals::goal_by_maker(message, |actor| makers.get(actor).map(|goal| (*goal).to_owned()));
            let mut quiet = crate::board::hardline::parked(&tasks, goal_of, now);
            quiet.extend(standing::resting(&tasks, goal_of));
            changed |= self.directory.set_parked(&channel, quiet);
        }
        changed
    }

    /// Find each finished goal's receipt once and keep it on its root
    /// (decision BY). Only a goal sent with terms gets one, so the goals
    /// finished before receipts are left as they were.
    async fn write_receipts(&self, host: &Host) {
        for channel in self.directory.channels() {
            let done: Vec<TaskThread> = self
                .directory
                .tasks(&channel)
                .into_iter()
                .filter(|thread| goals::is_goal(&thread.message))
                .filter(|thread| thread.message.task.as_ref().is_some_and(|task| task.state == "completed"))
                .filter(|thread| crate::board::terms::from_labels(&thread.message.labels).is_some())
                .filter(|thread| !thread.message.labels.contains_key(crate::board::receipt::RECEIPT_LABEL))
                .collect();
            if done.is_empty() {
                continue;
            }
            let Some((_, repo)) = host.checkout_of(&channel).await else { continue };
            for thread in done {
                let goal = &thread.message;
                let commit = goal.labels.get(goals::SETTLED_LABEL).map(|commit| commit.trim()).filter(|commit| !commit.is_empty());
                let mut receipt = crate::board::receipt::found(&repo, &goal.id, commit).await;
                receipt.past = host.grants().past(&goal.id);
                let Some(label) = crate::board::receipt::label(&receipt) else { continue };
                match self.client.label(&goal.id, &label).await {
                    Ok(()) => host.grants().forget(&goal.id),
                    Err(error) => eprintln!("board: keeping goal #{}'s receipt failed: {error:#}", goal.id),
                }
            }
        }
    }

    async fn settle_goals(&self, terminals: &[Terminal]) {
        let channels: BTreeSet<&str> = terminals.iter().map(|terminal| terminal.channel.as_str()).collect();
        for channel in channels {
            let tasks = self.directory.tasks(channel);
            for goal in goals::goals_in(&tasks).into_iter().filter(|goal| goal.open() && !goal.parked) {
                let Some(lead) = workers::lead_for(channel, Some(&goal.id), terminals) else { continue };
                let Some(cwd) = lead.cwd.as_deref() else { continue };
                let Some(commits) = goals::settled(&goal.id, &tasks) else { continue };
                // Outside git there is no `main` to find them in, so the goal
                // is its lead's to complete.
                if crate::checkout::plain(cwd).await || !all_in_main(cwd, &commits).await {
                    continue;
                }
                if lock(&self.goals).settling.insert(goal.id.clone()) {
                    eprintln!("board: every task of goal #{} is completed and in main", goal.id);
                }
                if goal.state != "ready" {
                    continue;
                }
                // The mark the log reads back, after a restart too, to say the
                // goal closed itself; without it the goal is not completed yet.
                if let Some(commit) = goals::settled_commit(&goal.id, &tasks) {
                    let label = BTreeMap::from([(goals::SETTLED_LABEL.to_owned(), commit)]);
                    if let Err(error) = self.client.label(&goal.id, &label).await {
                        eprintln!("board: marking goal #{} settled failed: {error:#}", goal.id);
                        continue;
                    }
                }
                if goal.assigned.is_some() {
                    if let Err(error) = self.client.assign(&goal.id, None).await {
                        eprintln!("board: freeing goal #{} to complete it failed: {error:#}", goal.id);
                        continue;
                    }
                }
                match self.client.claim_and_complete(&goal.id, SETTLED).await {
                    Ok(()) => {
                        eprintln!("board: goal #{} in {channel} completed by itself", goal.id);
                        self.read_channel(channel).await;
                    }
                    Err(error) => eprintln!("board: completing goal #{} failed: {error:#}", goal.id),
                }
            }
        }
    }

    /// A goal that is over takes what it left open with it: every task of it
    /// that has not finished is canceled as the person, with a reason that
    /// names the goal. A task left on hold for a finished goal waits, and
    /// notifies, for a lead that has ended (decision 62 cancels them when the
    /// person closes a goal; this is that rule for every way one finishes).
    /// A task is canceled once per run, and a board that says it finished
    /// already is not an error.
    async fn cancel_orphans(&self, terminals: &[Terminal]) {
        for channel in self.directory.channels() {
            let tasks = self.directory.tasks(&channel);
            for goal in goals::goals_in(&tasks).into_iter().filter(|goal| !goal.open()) {
                for id in goals::open_tasks(&goal.id, &tasks, terminals) {
                    if !lock(&self.canceled).insert(id.clone()) {
                        continue;
                    }
                    let reason = format!("goal #{} finished", goal.id);
                    match self.client.cancel(&id, &reason).await {
                        Ok(()) => {
                            self.directory.forget_blocked(&id);
                            eprintln!("board: task #{id} is canceled: goal #{} is {}", goal.id, goal.state);
                        }
                        Err(error) if crate::board::client::refused(&error, "task_finished") => {}
                        Err(error) => {
                            eprintln!("board: canceling task #{id} of finished goal #{} failed: {error:#}", goal.id)
                        }
                    }
                }
            }
        }
    }

    /// Close the leads of finished goals once they are done: idle, holding
    /// nothing, owed nothing, their workers gone. Their checkout is not theirs
    /// (it is the channel's, shared by every lead there), and closing the
    /// terminal leaves its files as they are, so its state keeps no lead open.
    async fn end_goals(&self, host: &Host, terminals: &[Terminal], owed: &BTreeSet<String>) {
        let mut ended = BTreeSet::new();
        if let Some(drivers) = &self.drivers {
            for worker in terminals.iter().filter(|terminal| terminal.driver) {
                let Some(goal) = worker.goal.as_deref() else { continue };
                if self.directory.finished_goal(&worker.channel, goal).is_none() {
                    continue;
                }
                if self.end_driver(host, drivers, &worker.profile, &worker.pane, terminals).await {
                    eprintln!("board: {} ended with goal #{goal} in {}", worker.profile, worker.channel);
                    ended.insert(worker.pane.clone());
                }
            }
        }
        let left: Vec<Terminal> = terminals.iter().filter(|terminal| !ended.contains(&terminal.pane)).cloned().collect();
        let terminals = left.as_slice();
        let channels: BTreeSet<&str> = terminals.iter().map(|terminal| terminal.channel.as_str()).collect();
        let goals = channels
            .into_iter()
            .map(|channel| (channel.to_owned(), goals::goals_in(&self.directory.tasks(channel))))
            .collect();
        let holding = self.holding(terminals);
        for end in goals::ending(&goals, terminals, &holding, owed) {
            match host.end_goal_lead(&end.pane, end.since, &end.channel, &end.goal).await {
                Ok(false) => {}
                Ok(true) => {
                    lock(&self.goals).settling.remove(&end.goal);
                    eprintln!("board: {} ended with goal #{} in {}", end.profile, end.goal, end.channel);
                }
                Err(error) => eprintln!("board: closing {}, lead of goal #{}, failed: {error}", end.profile, end.goal),
            }
        }
    }

    /// End the idle workers that finished a task, or whose goal is over: close
    /// the terminal. Its tree and branch go only once the tree exists, is
    /// clean, and the lead's checkout has its work; until then they stay, the
    /// commits being in the repo the lead works in. While its goal is still
    /// open, a worker with unsaved changes stays; once its goal is over, the
    /// worker closes and the dirty tree stays on disk. A worker in a folder
    /// outside git only closes: the folder is never touched.
    async fn retire(&self, host: &Host, terminals: &[Terminal], owed: &BTreeSet<String>) {
        // A driver worker lives until its goal ends.
        let tuis: Vec<Terminal> = terminals.iter().filter(|terminal| !(self.drivers.is_some() && terminal.driver)).cloned().collect();
        let terminals = tuis.as_slice();
        let holding = self.holding(terminals);
        let over = workers::of_over_goals(terminals, &|channel, goal| self.directory.finished_goal(channel, goal).is_some());
        let mut finished = self.finishers(host, terminals, &holding, owed).await;
        finished.extend(over.iter().cloned());
        for retire in workers::retirable(terminals, &holding, owed, &finished) {
            let goal_over = terminals
                .iter()
                .find(|terminal| terminal.pane == retire.pane)
                .is_some_and(|terminal| over.contains(&terminal.actor));
            let folder = crate::checkout::plain(&retire.tree).await;
            let clean = if folder || !std::path::Path::new(&retire.tree).exists() {
                lock(&self.unsaved).remove(&retire.pane);
                None
            } else {
                match worktree::clean(&retire.tree).await {
                    Ok(true) => {
                        lock(&self.unsaved).remove(&retire.pane);
                        Some(true)
                    }
                    Ok(false) => {
                        if !goal_over {
                            if lock(&self.unsaved).insert(retire.pane.clone()) {
                                eprintln!("board: {} finished its task but {} has unsaved changes, so it stays", retire.profile, retire.tree);
                            }
                            continue;
                        }
                        lock(&self.unsaved).remove(&retire.pane);
                        Some(false)
                    }
                    Err(error) => {
                        if !goal_over {
                            eprintln!("board: checking whether {} is clean failed: {error:#}", retire.tree);
                            continue;
                        }
                        eprintln!("board: checking whether {} is clean failed; retiring anyway (goal finished): {error:#}", retire.tree);
                        Some(false)
                    }
                }
            };
            let absorbed = if clean == Some(true) {
                match worktree::absorbed(&retire.lead_cwd, &retire.tree, &retire.profile).await {
                    Ok(absorbed) => absorbed,
                    Err(error) => {
                        eprintln!("board: checking whether {}'s work is in failed: {error:#}", retire.profile);
                        false
                    }
                }
            } else {
                false
            };
            match host.retire_worker(&retire.pane, &retire.lead, retire.since).await {
                Ok(true) => {}
                Ok(false) => continue,
                Err(error) => {
                    eprintln!("board: closing worker {} in {} failed: {error}", retire.profile, retire.channel);
                    continue;
                }
            }
            if folder {
                eprintln!("board: {} ended; it worked in {}, which stays as it is", retire.profile, retire.tree);
                continue;
            }
            if clean.is_none() {
                eprintln!("board: {} ended; its tree {} is already gone", retire.profile, retire.tree);
                continue;
            }
            if clean == Some(false) {
                eprintln!("board: {} ended with its goal; its tree {} stays (unsaved changes)", retire.profile, retire.tree);
                continue;
            }
            if !absorbed {
                eprintln!("board: {} ended; its branch stays until its work is in {}", retire.profile, retire.lead_cwd);
                continue;
            }
            match worktree::remove(&retire.lead_cwd, &retire.tree, &retire.profile).await {
                Ok(()) => eprintln!("board: {} ended; its work is in {}", retire.profile, retire.lead_cwd),
                Err(error) => eprintln!("board: removing {}'s tree {} failed: {error:#}", retire.profile, retire.tree),
            }
        }
    }

    /// Remove the worker trees no terminal is in any more, once their work is
    /// in `main`: a worker closed by hand, lost to a restart, or ended with
    /// its branch kept. Looked for at most every `SWEEP_EVERY`.
    async fn sweep(&self, terminals: &[Terminal]) {
        {
            let mut swept = lock(&self.swept);
            if swept.is_some_and(|at| at.elapsed() < SWEEP_EVERY) {
                return;
            }
            *swept = Some(Instant::now());
        }
        let live: BTreeSet<String> = terminals
            .iter()
            .filter_map(|terminal| terminal.cwd.as_deref())
            .flat_map(|cwd| [Some(cwd.to_owned()), std::fs::canonicalize(cwd).ok().map(|path| path.to_string_lossy().into_owned())])
            .flatten()
            .collect();
        let checkouts: BTreeSet<&str> =
            terminals.iter().filter(|terminal| workers::is_lead(terminal)).filter_map(|terminal| terminal.cwd.as_deref()).collect();
        let mut mains = BTreeSet::new();
        for checkout in checkouts {
            if crate::checkout::plain(checkout).await {
                continue;
            }
            let (main, trees) = match worktree::listed(checkout).await {
                Ok(listed) => listed,
                Err(error) => {
                    eprintln!("board: listing the worktrees of {checkout} failed: {error:#}");
                    continue;
                }
            };
            if !mains.insert(main.clone()) {
                continue;
            }
            for tree in worktree::leftovers(trees, &live) {
                match worktree::verdict(&main, &tree, worktree::BOOT_GRACE).await {
                    Ok(worktree::Verdict::Remove) => {
                        lock(&self.kept).remove(&tree.path);
                        match worktree::remove(&main, &tree.path, &tree.profile).await {
                            Ok(()) => eprintln!("board: removed {}, left behind by {} with its work in main", tree.path, tree.profile),
                            Err(error) => eprintln!("board: removing leftover {} failed: {error:#}", tree.path),
                        }
                    }
                    Ok(worktree::Verdict::Stays(why)) => {
                        if lock(&self.kept).insert(tree.path.clone(), why.to_owned()).as_deref() != Some(why) {
                            eprintln!("board: leftover {} stays: {why}", tree.path);
                        }
                    }
                    Err(error) => eprintln!("board: checking leftover {} failed: {error:#}", tree.path),
                }
            }
        }
    }

    /// The actors among the idle workers that finished a task since their
    /// terminal started, read from the finished tasks' histories (cached while
    /// a task is unchanged). Worker names come back (`hermes-7` is many
    /// workers over a day), so a task an earlier holder of the name finished
    /// does not count; a worker with no `started` label yet counts as none.
    /// A worker labelled with the task it was started for counts too once that
    /// task finished, whoever closed it.
    async fn finishers(&self, host: &Host, terminals: &[Terminal], holding: &BTreeSet<String>, owed: &BTreeSet<String>) -> BTreeSet<String> {
        let candidates = workers::retirable(terminals, holding, owed, &terminals.iter().map(|terminal| terminal.actor.clone()).collect());
        if candidates.is_empty() {
            return BTreeSet::new();
        }
        let fleet = match host.runtime_fleet().await {
            Ok(fleet) => fleet,
            Err(error) => {
                eprintln!("board: reading when workers started failed: {error:#}");
                return BTreeSet::new();
            }
        };
        let mut wanted: BTreeMap<&str, Vec<workers::Watched>> = BTreeMap::new();
        for retire in candidates {
            let Some(pane) = fleet.panes.iter().find(|pane| pane.id == retire.pane) else { continue };
            let Some(since) = pane.labels.get(crate::board::STARTED_LABEL).and_then(|at| at.parse().ok()) else { continue };
            if let Some(terminal) = terminals.iter().find(|terminal| terminal.pane == retire.pane) {
                let task = pane.labels.get(crate::board::TASK_LABEL).cloned();
                wanted.entry(terminal.channel.as_str()).or_default().push(workers::Watched { actor: terminal.actor.clone(), since, task });
            }
        }
        let mut finished = BTreeSet::new();
        for (channel, watched) in wanted {
            for thread in self.directory.tasks(channel) {
                if watched.iter().all(|watch| finished.contains(&watch.actor)) {
                    break;
                }
                if !thread.message.task.as_ref().is_some_and(|task| channels::finished(&task.state)) {
                    continue;
                }
                let Some(seen) = channels::Seen::of(&thread) else { continue };
                let id = &thread.message.id;
                let history = match self.directory.history(id, &seen) {
                    Some(history) => history,
                    None => match self.client.thread_events(id).await {
                        Ok(events) => {
                            let history = channels::History::of(&events, id);
                            self.directory.remember_history(id, seen, history.clone());
                            history
                        }
                        Err(error) => {
                            eprintln!("board: reading task #{id}'s history failed: {error:#}");
                            continue;
                        }
                    },
                };
                if let Some(at) = history.finished {
                    finished.extend(workers::finished_by(id, history.closer.as_deref(), at, &watched));
                }
            }
        }
        finished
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

    /// Hand the doorbell each notice of a direct message to a worker
    /// (decision CN), and give up on those no lead can come to hear.
    async fn tell_leads(&self, host: &Host, bell: &mut Doorbell, terminals: &[Terminal]) {
        let notices = host.notices();
        for notice in notices.telling() {
            let finished = self.directory.finished_goal(&notice.channel, &notice.goal).is_some();
            let lead = workers::lead_for(&notice.channel, Some(&notice.goal), terminals);
            let gave_up = lock(&self.goals).gave_up.contains(&notice.goal);
            if let Some(reason) = direct::unreachable(&notice.goal, finished, lead, gave_up, self.drivers.is_some()) {
                bell.withdraw(&direct::thread(&notice.id));
                lock(&self.owed).forget(&direct::thread(&notice.id));
                host.notice_failed(&notice.id, &reason);
            }
        }
        for notice in notices.take_queued() {
            if let Some(ring) = bell.note(Note::direct(&notice), terminals) {
                self.deliver(host, bell, ring).await;
            }
        }
    }

    /// Look at each line typed and not yet seen taken: record the taken ones,
    /// and ring again for those whose backoff is over. Whether a note is to be
    /// typed again.
    async fn settle_told(&self, host: &Host, bell: &mut Doorbell, terminals: &[Terminal], now: i64) -> bool {
        let owed = lock(&self.owed).all();
        let mut notes_due = false;
        let mut missed = BTreeSet::new();
        for (key, typed) in owed {
            if let Subject::Direct(ring) = &typed.subject {
                let Note::Direct { notice, .. } = &ring.note else { continue };
                if !host.notices().telling().iter().any(|telling| &telling.id == notice) {
                    lock(&self.owed).forget(&key);
                    continue;
                }
            }
            let there = terminals.iter().any(|terminal| terminal.pane == typed.pane && terminal.profile == typed.profile);
            let step = if there {
                let took = host.took(&typed.pane, &typed.line).await;
                lock(&self.owed).step(&key, &took, now.unsigned_abs())
            } else {
                // Whoever comes next may be typed to at once.
                Step::Again
            };
            match (step, &typed.subject) {
                (Step::Told, Subject::Note { .. }) => self.note_told(&key).await,
                (Step::Told, Subject::Link { goal, other }) => self.link_told(goal, other).await,
                (Step::Told, Subject::Direct(ring)) => {
                    if let Note::Direct { notice, .. } = &ring.note {
                        host.notice_told(notice, &typed.pane).await;
                    }
                }
                (Step::Missed(why), subject) => {
                    let what = match subject {
                        Subject::Note { goal } => format!("the notes for goal #{goal}"),
                        Subject::Link { goal, .. } => format!("the linked goals for goal #{goal}"),
                        Subject::Direct(ring) => {
                            format!("the notice of a direct message for goal #{}", ring.note.goal().unwrap_or_default())
                        }
                    };
                    missed.insert(format!("board: {} did not take {what}: {why}", typed.profile));
                }
                (Step::Again, Subject::Note { .. } | Subject::Link { .. }) => {
                    if !there {
                        lock(&self.owed).forget(&key);
                    }
                    notes_due = true;
                }
                (Step::Again, Subject::Direct(ring)) => {
                    if !there {
                        lock(&self.owed).forget(&key);
                    }
                    bell.forget(&typed.profile, ring.note.thread());
                    if let Some(sentence) = &ring.introduction {
                        bell.introduce(&typed.profile, sentence);
                    }
                    if let Some(ring) = bell.note(ring.note.clone(), terminals) {
                        self.deliver(host, bell, ring).await;
                    }
                }
                (Step::Wait, _) => {}
            }
        }
        for line in missed {
            eprintln!("{line}");
        }
        notes_due
    }

    /// Type one ring, unless the thread it names has moved on: the task was
    /// claimed meanwhile, or the mention was answered.
    async fn deliver(&self, host: &Host, bell: &mut Doorbell, ring: Ring) {
        if !self.still_wanted(&ring).await {
            bell.forget(&ring.profile, ring.note.thread());
            return;
        }
        // A line the lead already has, from a try whose proof came late, is
        // not typed twice.
        if let Note::Direct { notice, .. } = &ring.note {
            if host.holds(&ring.pane, &ring.note.line()).await == Some(true) {
                lock(&self.owed).forget(ring.note.thread());
                host.notice_told(notice, &ring.pane).await;
                return;
            }
        }
        let typed = host.ring(&ring.pane, &ring.line).await;
        if let Note::Direct { notice, .. } = &ring.note {
            match &typed {
                Ok(()) => {
                    let subject = Subject::Direct(Box::new(ring.clone()));
                    lock(&self.owed).typed(ring.note.thread(), &ring.pane, &ring.profile, &ring.note.line(), subject, unix_now().unsigned_abs());
                }
                // A lead that is busy by now hears later, as below. One that
                // is idle and still did not take the line will not by itself,
                // and the person is told so.
                Err(error) if !host.busy(&ring.pane).await => {
                    eprintln!("board: telling {} of a direct message failed: {error:#}", ring.profile);
                    bell.forget(&ring.profile, ring.note.thread());
                    lock(&self.owed).forget(ring.note.thread());
                    if let Some(sentence) = &ring.introduction {
                        bell.introduce(&ring.profile, sentence);
                    }
                    host.notice_failed(notice, &format!("{error:#}"));
                    return;
                }
                Err(_) => {}
            }
        }
        if let Err(error) = typed {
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
            Note::Ready { id, channel, goal, .. } if self.of_finished_goal(id, channel, goal.as_deref()) => false,
            Note::Ready { id, channel, .. } => match self.client.tasks("ready", Some(channel)).await {
                Ok(tasks) => tasks.iter().any(|task| &task.id == id),
                // A board that did not answer is not a reason to drop a ring.
                Err(error) => {
                    eprintln!("board: checking whether task #{id} is still ready failed: {error:#}");
                    true
                }
            },
            // The board keeps no read state, so a mention counts as answered
            // once the mentioned profile has replied in that thread after it.
            Note::Mention { id, root, actor, .. } => match self.client.thread(root).await {
                Ok(detail) => !replied_after(&detail.replies, id, actor),
                Err(error) => {
                    eprintln!("board: reading thread #{root} failed: {error:#}");
                    true
                }
            },
            Note::Done { .. } | Note::Opened { .. } | Note::Nudge { .. } => true,
            Note::Direct { channel, goal, .. } => self.directory.finished_goal(channel, goal).is_none(),
            // The lead hears about a stuck worker only while the worker still
            // holds the task.
            Note::Stuck { id, holder, .. } => {
                match self.client.tasks("claimed", None).await {
                    Ok(tasks) => tasks.iter().filter_map(claimed_of).any(|claim| &claim.task == id && &claim.actor == holder),
                    Err(error) => {
                        eprintln!("board: checking whether task #{id} is still held failed: {error:#}");
                        true
                    }
                }
            }
            Note::Said { id, root, .. } => {
                let lead = format!("{}+{}", self.client.principal(), ring.profile);
                match self.client.thread(root).await {
                    Ok(detail) => !replied_after(&detail.replies, id, &lead),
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
        let mut working: BTreeMap<String, String> = terminals
            .iter()
            .filter(|terminal| terminal.status == Status::Working)
            .map(|terminal| (terminal.actor.clone(), terminal.profile.clone()))
            .collect();
        let settling = lock(&self.goals).settling.clone();
        working.extend(goals::kept_claims(terminals, &settling));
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

    /// Ask a claimant that sat idle on its task to finish or ask, and tell its
    /// lead when it stays quiet after that (`board::stuck`). The mark goes on
    /// the claimant's terminal before the ring, so a restart in between never
    /// says it twice; a nudge that could not be typed takes its mark back.
    async fn watch_claimants(&self, host: &Host, principal: &str, bell: &mut Doorbell) {
        self.watch_claimants_at(host, principal, bell, unix_now()).await;
    }

    async fn watch_claimants_at(&self, host: &Host, principal: &str, bell: &mut Doorbell, now: i64) {
        use crate::board::stuck::{self, Act, Mark, Said};

        let fleet = match host.runtime_fleet().await {
            Ok(fleet) => fleet,
            Err(error) => {
                eprintln!("board: reading the fleet to watch claimants failed: {error:#}");
                return;
            }
        };
        let terminals = bound(&fleet, self.client.url(), principal);
        lock(&self.watch).observe(&terminals, now);
        let claimed = match self.client.tasks("claimed", None).await {
            Ok(tasks) => tasks,
            Err(error) => {
                eprintln!("board: reading the claimed tasks failed: {error:#}");
                return;
            }
        };
        let claims: Vec<Claimed> = claimed.iter().filter_map(claimed_of).collect();
        let marks: BTreeMap<String, BTreeMap<String, Mark>> =
            fleet.panes.iter().map(|pane| (pane.id.clone(), stuck::marks_of(&pane.labels))).filter(|(_, marks)| !marks.is_empty()).collect();
        for (pane, task) in stuck::stale(&terminals, &claims, &marks) {
            if let Err(error) = host.mark(&pane, &stuck::mark_key(&task), "").await {
                eprintln!("board: clearing the stuck mark of task #{task} on {pane} failed: {error:#}");
            }
        }
        let waiting = self.waiting_goals(host, &terminals, &claims).await;
        let acts = stuck::due(&terminals, &claims, &marks, &waiting, &lock(&self.watch), now);
        for act in acts {
            match act {
                Act::Nudge { pane, profile, task, epoch, channel, unled } => {
                    if let Err(reason) = host.quiet(&pane).await {
                        eprintln!("board: not nudging {profile} on task #{task}: {reason}");
                        continue;
                    }
                    if unled {
                        eprintln!("board: {profile} is still idle on task #{task} and no lead is there to hear it; asking it again");
                    }
                    let key = stuck::mark_key(&task);
                    let before = marks.get(&pane).and_then(|marks| marks.get(&task)).map(|mark| mark.value()).unwrap_or_default();
                    if let Err(error) = host.mark(&pane, &key, &Mark { said: Said::Nudged, epoch, at: now }.value()).await {
                        eprintln!("board: marking {profile}'s nudge on task #{task} failed: {error:#}");
                        continue;
                    }
                    let actor = format!("{principal}+{profile}");
                    let goal = terminals.iter().find(|terminal| terminal.pane == pane).and_then(|terminal| terminal.goal.clone());
                    let note = Note::Nudge { id: task.clone(), channel, actor, goal };
                    if let Err(error) = host.ring(&pane, &note.line()).await {
                        eprintln!("board: nudging {profile} on task #{task} failed: {error:#}");
                        if let Err(error) = host.mark(&pane, &key, &before).await {
                            eprintln!("board: taking back {profile}'s nudge on task #{task} failed: {error:#}");
                        }
                    }
                }
                Act::Escalate { pane, profile, task, epoch, channel, lead, goal } => {
                    let tail = host.screen_tail(&pane, STUCK_TAIL).await.unwrap_or_else(|error| {
                        eprintln!("board: reading {profile}'s screen failed: {error:#}");
                        Vec::new()
                    });
                    if let Err(error) = host.mark(&pane, &stuck::mark_key(&task), &Mark { said: Said::Escalated, epoch, at: now }.value()).await {
                        eprintln!("board: marking {profile}'s escalation on task #{task} failed: {error:#}");
                        continue;
                    }
                    let holder = format!("{principal}+{profile}");
                    let worker = crate::fleet::agent_name(&host.fleet().await, &at_proto::PaneId(pane.clone())).unwrap_or(profile);
                    let note = Note::Stuck { thread: format!("{task}/stuck"), id: task, channel, lead, worker, holder, tail, goal };
                    if let Some(ring) = bell.note(note, &terminals) {
                        self.deliver(host, bell, ring).await;
                    }
                }
            }
        }
    }

    /// The goals whose leads are waiting rather than stuck: on their tasks, on
    /// the host to complete a goal that settled, or on the person's Looks right
    /// to a read-back, which only the goal's thread says.
    async fn waiting_goals(&self, host: &Host, terminals: &[Terminal], claims: &[Claimed]) -> BTreeSet<String> {
        let mut waiting = self.unfinished_goals(terminals);
        waiting.extend(lock(&self.goals).settling.iter().cloned());
        for claim in claims {
            let leads = terminals.iter().any(|terminal| {
                terminal.actor == claim.actor && terminal.goal.as_deref() == Some(claim.task.as_str()) && crate::board::terms::resting(terminal.status)
            });
            if !leads || waiting.contains(&claim.task) {
                continue;
            }
            match self.client.thread(&claim.task).await {
                Ok(detail) => {
                    if crate::board::log::waiting_readback(&detail.message, &detail.replies, &host.faces(&self.client)).is_some() {
                        waiting.insert(claim.task.clone());
                    }
                }
                // Nothing says the person is not being waited for.
                Err(error) => {
                    eprintln!("board: reading goal #{}'s thread for its read-back failed: {error:#}", claim.task);
                    waiting.insert(claim.task.clone());
                }
            }
        }
        waiting
    }

    /// The goals whose leads are waiting on work: a goal with a task not yet
    /// finished, and a goal a lead here leads that the channel cache has not
    /// read yet, since nothing says its work is done.
    fn unfinished_goals(&self, terminals: &[Terminal]) -> BTreeSet<String> {
        let mut unfinished = BTreeSet::new();
        let channels: BTreeSet<&str> = terminals.iter().map(|terminal| terminal.channel.as_str()).collect();
        for channel in channels {
            let tasks = self.directory.tasks(channel);
            let goals = crate::board::goals::goals_in(&tasks);
            for goal in &goals {
                if crate::board::goals::unfinished(&goal.id, &tasks) {
                    unfinished.insert(goal.id.clone());
                }
            }
            let led = terminals.iter().filter(|terminal| terminal.channel == channel && terminal.parent.is_none()).filter_map(|terminal| terminal.goal.as_ref());
            for goal in led {
                if !goals.iter().any(|known| &known.id == goal) {
                    unfinished.insert(goal.clone());
                }
            }
        }
        unfinished
    }

    /// The notes one event carries. A goal's own task rings nobody: it is its
    /// lead's, which the host starts and rings itself.
    async fn notes_of(&self, event: &Event, terminals: &[Terminal]) -> Vec<Note> {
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
                if goals::is_goal(&detail.message) {
                    return Vec::new();
                }
                let goal = goals::goal_of(&detail.message, terminals);
                if kind == "task.created" {
                    self.label_goal(&id, goal.as_deref(), &detail.message.labels).await;
                }
                if self.of_finished_goal(&id, &detail.message.channel, goal.as_deref()) {
                    return Vec::new();
                }
                let task = detail.message.task.as_ref().filter(|task| task.state == "ready");
                let worker = self.worker_for(&detail.message.channel, goal.as_deref(), terminals);
                match task {
                    Some(task) => vec![Note::Ready {
                        wanted: self.wanted(&id, &detail.message.labels, worker.as_ref()),
                        id,
                        channel: detail.message.channel.clone(),
                        assigned: task.assigned.clone(),
                        goal,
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
                if let Some(re) = message.re.as_deref().filter(|_| by == Some(self.client.principal())) {
                    self.retry_goal(re);
                }
                if !mentioned.is_empty() || by != Some(self.client.principal()) {
                    return mentioned;
                }
                // A top-level post is a goal, which the loop opens.
                let Some(re) = &message.re else { return Vec::new() };
                // A reply in a goal's thread is for that goal's lead. One in a
                // task's thread is for that task's people: a hold's answer goes
                // back to who asked, through the lift.
                match self.client.thread(re).await {
                    // A word in a note's or a thought's thread is for no lead.
                    Ok(detail) if notes::is_aside(&detail.message) => {
                        self.directory.wake();
                        Vec::new()
                    }
                    Ok(detail) if goals::is_goal(&detail.message) => vec![Note::said(&id, &root, &channel, Some(re), None)],
                    // A hold's answer also goes to who asked, through the lift;
                    // the lead orchestrates the task either way.
                    Ok(detail) if detail.message.task.is_some() => {
                        let goal = goals::goal_of(&detail.message, terminals);
                        vec![Note::said(&id, &root, &channel, goal.as_deref(), Some(re))]
                    }
                    Ok(_) => vec![Note::said(&id, &root, &channel, None, None)],
                    Err(error) => {
                        eprintln!("board: reading thread #{re} failed: {error:#}");
                        Vec::new()
                    }
                }
            }
            _ => Vec::new(),
        }
    }

    /// A reply from the person in a goal's thread asks for its lead again: a
    /// goal the host gave up on starts one on the next pass (decision BR).
    fn retry_goal(&self, goal: &str) {
        if lock(&self.goals).gave_up.remove(goal) {
            self.directory.clear_unstarted(goal);
        }
    }

    /// Label a task a goal's lead made with that goal, so the board says whose
    /// it is once the lead has ended too.
    async fn label_goal(&self, id: &str, goal: Option<&str>, labels: &BTreeMap<String, String>) {
        let Some(goal) = goal else { return };
        if goals::goal_label(labels).is_some() {
            return;
        }
        let label: BTreeMap<String, String> = [(goals::GOAL_LABEL.to_owned(), goal.to_owned())].into();
        if let Err(error) = self.client.label(id, &label).await {
            eprintln!("board: labelling task #{id} with its goal #{goal} failed: {error:#}");
        }
    }

    /// The terminals the fleet says are bound, with the status the runtime gives
    /// their agent. A labelled terminal with no agent in it is not one the host
    /// can wake. A profile a join bound is told its identity before its first
    /// ring, so the sentence is handed to the bell here. `None` when the fleet
    /// could not be read: that is not an empty fleet, and a pass that starts
    /// leads or workers against it would start a second one for every goal
    /// that has one.
    async fn terminals(&self, host: &Host, principal: &str, bell: &mut Doorbell) -> Option<Vec<Terminal>> {
        let joined = host.take_introductions();
        let introduce = |bell: &mut Doorbell, terminals: &[Terminal]| {
            for profile in &joined {
                let terminal = terminals.iter().find(|terminal| &terminal.profile == profile);
                let driver = terminal.is_some_and(|terminal| terminal.driver);
                if !(self.drivers.is_some() && driver) {
                    let skill = self.skill_ref(terminal.and_then(|terminal| terminal.kind.as_deref()), crate::skills::WORKER);
                    bell.introduce(profile, &crate::board::introduction_with_skill(profile, self.client.url(), None, skill.as_deref()));
                }
            }
        };
        match host.runtime_fleet().await {
            Ok(fleet) => {
                if let Ok(mut recorded) = self.recorded.lock() {
                    *recorded = crate::channel_settings::recorded_in(&fleet);
                }
                let terminals = bound(&fleet, self.client.url(), principal);
                introduce(bell, &terminals);
                Some(terminals)
            }
            Err(error) => {
                introduce(bell, &[]);
                eprintln!("board: reading the fleet failed: {error:#}");
                None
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
        .map(|worker| Note::done(id, &worker.channel, &worker.profile, worker.goal.as_deref()))
}

/// Fail a task that never got a worker, so a waiting lead hears at once
/// rather than waiting out its timeout. If someone else already claimed it,
/// `claim_and_fail` is refused harmlessly.
async fn fail_unstarted(client: &Client, task: &str, reason: &str) {
    if let Err(error) = client.claim_and_fail(task, reason).await {
        eprintln!("board: failing unstarted task #{task} failed: {error:#}");
    }
}

/// Send ready task `id` to the driver `profile`, as its thread's text.
/// `false` when the board would not let it claim the task.
async fn hand_over(drivers: &Drivers, client: &Client, profile: &str, id: &str) -> Result<bool> {
    let detail = client.thread(id).await.with_context(|| format!("reading task #{id}"))?;
    let handed = drivers.dispatch(profile, &at_a2a::TaskId(id.to_owned()), &handed_text(&detail)).await?;
    if handed {
        eprintln!("board: task #{id} went to {profile}");
    }
    Ok(handed)
}

/// What a driver is sent for a task: its text, and for one that came back
/// from a hard line, the person's answer after it (the newest reply no
/// profile wrote), which is how the worker learns whether it may run it.
fn handed_text(detail: &crate::board::client::Detail) -> String {
    let text = detail.message.text.clone();
    if !detail.message.labels.contains_key(crate::board::hardline::LABEL) {
        return text;
    }
    let answer = detail.replies.iter().rev().find(|reply| reply.actor().is_some_and(|actor| !actor.contains('+')));
    match answer {
        Some(answer) if !answer.text.trim().is_empty() => format!("{text}\n\n{}", answer.text.trim()),
        _ => text,
    }
}

/// Whether every commit is in `repo`'s `main`; a check git cannot answer is a no.
async fn all_in_main(repo: &str, commits: &[String]) -> bool {
    for commit in commits {
        match worktree::in_main(repo, commit).await {
            Ok(true) => {}
            Ok(false) => return false,
            Err(error) => {
                eprintln!("board: checking whether {commit} is in {repo}'s main failed: {error:#}");
                return false;
            }
        }
    }
    true
}

/// The person's top-level post, which opens a goal: its id and channel.
/// Agents' posts and replies open none.
fn goal_post(event: &Event, principal: &str) -> Option<(String, String)> {
    let message = event.message.as_ref().filter(|message| message.re.is_none())?;
    if posted_by(event) != Some(principal) || message.channel.is_empty() {
        return None;
    }
    Some((message.id.clone(), message.channel.clone()))
}

/// The actor of the newest `task.blocked` on `task` in a thread's events.
fn last_asker(events: &[Event], task: &str) -> Option<String> {
    crate::board::log::last_ask(events, task).map(|ask| ask.actor)
}

/// Whether `actor` replied in a thread after message `id`: a reply from before
/// it answered something else, and a lead posts in its goal's thread as it
/// works.
fn replied_after(replies: &[Message], id: &str, actor: &str) -> bool {
    let after = goals::id_rank(id);
    replies.iter().any(|reply| reply.actor() == Some(actor) && goals::id_rank(&reply.id) > after)
}

/// A lifted hold's ready task goes to the actor that asked, not to whoever in
/// the channel is idle: the answer in its thread is for that agent.
fn answered_to(notes: Vec<Note>, asked: Option<String>) -> Vec<Note> {
    let Some(asked) = asked else { return notes };
    notes
        .into_iter()
        .map(|note| match note {
            Note::Ready { id, channel, assigned: None, wanted, goal } => Note::Ready { id, channel, assigned: Some(asked.clone()), wanted, goal },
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

/// The actor that posted the message an event carries, when it is a post.
fn posted_by(event: &Event) -> Option<&str> {
    if event.kind != "message.posted" {
        return None;
    }
    event.message.as_ref().and_then(Message::actor).or_else(|| event.payload.by.as_ref().map(|by| by.actor.as_str()))
}

/// What a goal's terms mean in words for its lead, when its root has them.
/// The terms on a goal's root, read from the board now: what its agents are
/// launched under. None for a goal sent without terms, which launches as it
/// always did.
async fn goal_terms(client: &Client, goal: &str) -> Result<Option<at_proto::GoalTerms>, String> {
    let detail = client.thread(goal).await.map_err(|error| format!("reading goal #{goal}'s terms failed: {error:#}"))?;
    Ok(crate::board::terms::from_labels(&detail.message.labels))
}

fn terms_words(goal: &str, labels: &BTreeMap<String, String>, compact: bool) -> Option<String> {
    let terms = crate::board::terms::from_labels(labels).map(|terms| {
        if compact {
            crate::board::terms::lead_words_compact(&terms, unix_now())
        } else {
            crate::board::terms::lead_words(goal, &terms, unix_now())
        }
    });
    if !labels.contains_key(standing::RESTARTED_LABEL) {
        return terms;
    }
    if compact {
        Some(format!("{} {}", terms.unwrap_or_default(), standing::restart_words_compact()))
    } else {
        Some(format!("{} {}", terms.unwrap_or_default(), standing::restart_words(goal)))
    }
}

pub(crate) fn unix_now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|since| since.as_secs() as i64).unwrap_or_default()
}

/// What this run shares with the tasks that start agents.
fn lock<T>(shared: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    shared.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The fleet's bound terminals: a binding is read back from the labels, so a
/// terminal started some other way with the same labels is bound too.
pub(crate) fn bound(fleet: &RuntimeFleet, url: &str, principal: &str) -> Vec<Terminal> {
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
                exited: !agent.interactive_ready && agent.status != Status::Blocked && pane.labels.contains_key(crate::board::STARTED_LABEL),
                since: agent.episode.0,
                goal: goals::goal_label(&pane.labels),
                driver: crate::board::is_driver(&pane.labels),
            })
        })
        .collect()
}

/// How long to wait before asking again after a poll: none when it brought
/// events or held for its wait, else what is left of [`MIN_EMPTY_POLL`].
fn empty_poll_pause(empty: bool, took: Duration) -> Option<Duration> {
    Some(MIN_EMPTY_POLL.saturating_sub(took)).filter(|wait| empty && !wait.is_zero())
}

/// What the tail hands the loop: an event, or that a page is handled up to
/// its cursor.
#[derive(Debug)]
enum Fed {
    Event(Box<Event>),
    Page(String),
}

/// The feed, one long-poll after another, handed over one event at a time,
/// after `missed`, the events read from a kept cursor at start. A page's
/// cursor follows its events, so the loop keeps it only once it handled them.
async fn tail(client: Client, mut after: Option<String>, missed: Vec<Event>, events: mpsc::Sender<Fed>) {
    for event in missed {
        if events.send(Fed::Event(Box::new(event))).await.is_err() {
            return;
        }
    }
    loop {
        let asked = tokio::time::Instant::now();
        match client.events(after.as_deref()).await {
            Ok(page) => {
                let empty = page.events.is_empty();
                for event in page.events {
                    if events.send(Fed::Event(Box::new(event))).await.is_err() {
                        return;
                    }
                }
                if let Some(cursor) = page.cursor {
                    if events.send(Fed::Page(cursor.clone())).await.is_err() {
                        return;
                    }
                    after = Some(cursor);
                }
                if let Some(wait) = empty_poll_pause(empty, asked.elapsed()) {
                    tokio::time::sleep(wait).await;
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
pub(crate) mod tests {
    use super::*;
    use at_proto::{NoticeState, ServerMsg};
    use crate::runtime::fake::{fleet_with, pane as fake_pane, workspace as fake_workspace, Call};
    use crate::runtime::Runtime as _;
    use crate::runtime::{RuntimeAgent, Status};
    use crate::testing::recording_vb;

    pub(crate) fn agent_on(pane: &str, status: Status, episode: u64) -> crate::runtime::RuntimeAgent {
        crate::runtime::RuntimeAgent {
            pane_id: pane.into(),
            kind: Some("hermes".into()),
            name: Some("hermes-2".into()),
            status,
            completion_seq: None,
            episode: crate::runtime::Episode(episode),
            interactive_ready: true,
            session: None,
        }
    }

    #[test]
    fn a_poll_the_board_answers_at_once_with_nothing_is_not_repeated_in_a_hot_loop() {
        assert_eq!(empty_poll_pause(true, Duration::from_millis(5)), Some(Duration::from_millis(995)));
        assert_eq!(empty_poll_pause(true, Duration::from_secs(25)), None, "a long-poll that held its wait");
        assert_eq!(empty_poll_pause(false, Duration::ZERO), None, "events are handled, then the next page is asked for");
    }

    #[test]
    fn a_fleet_binding_comes_from_the_labels_not_from_what_the_host_remembers() {
        let mut labelled = fake_pane("t2", "w1", Some("/home/u/src/redil"));
        labelled.labels.insert(crate::board::PROFILE_LABEL.into(), "codex-2".into());
        labelled.labels.insert(crate::board::CHANNEL_LABEL.into(), "redil".into());
        let plain = fake_pane("t1", "w1", Some("/home/u/src/redil"));
        let agent = |pane: &str, status: Status, since: u64| RuntimeAgent {
            kind: Some("codex".into()),
            name: None,
            ..agent_on(pane, status, since)
        };
        let fleet = fleet_with(
            vec![fake_workspace("w1", "redil", None)],
            vec![plain, labelled],
            vec![agent("t1", Status::Idle, 1), agent("t2", Status::Working, 7)],
        );
        let bound = bound(&fleet, "http://127.0.0.1:4100/api/board", "local:user:ada");
        assert_eq!(
            bound,
            vec![Terminal {
                kind: Some("codex".into()),
                cwd: Some("/home/u/src/redil".into()),
                status: Status::Working,
                since: 7,
                ..Terminal::test("t2", "codex-2")
            }],
            "the unlabelled terminal is not bound, and a labelled one is"
        );
    }

    #[test]
    fn bound_marks_driver_terminals() {
        let labelled = |id: &str, driver: Option<&str>| {
            let mut pane = fake_pane(id, "w1", Some("/home/u/src/redil"));
            pane.labels.insert(crate::board::PROFILE_LABEL.into(), format!("hermes-{id}"));
            pane.labels.insert(crate::board::CHANNEL_LABEL.into(), "redil".into());
            if let Some(socket) = driver {
                pane.labels.insert(crate::board::DRIVER_LABEL.into(), socket.into());
            }
            pane
        };
        let agent = |pane: &str| RuntimeAgent { name: None, ..agent_on(pane, Status::Idle, 1) };
        let fleet = fleet_with(
            vec![fake_workspace("w1", "redil", None)],
            vec![labelled("t1", None), labelled("t2", Some("/run/redil/t2.sock"))],
            vec![agent("t1"), agent("t2")],
        );
        let marks: Vec<(String, bool)> = bound(&fleet, "http://127.0.0.1:4100/api/board", "local:user:ada")
            .into_iter()
            .map(|terminal| (terminal.pane, terminal.driver))
            .collect();
        assert_eq!(marks, vec![("t1".to_owned(), false), ("t2".to_owned(), true)]);
    }

    #[test]
    fn a_labelled_terminal_with_no_agent_in_it_is_not_a_place_to_type() {
        let mut shell = fake_pane("t2", "w1", None);
        shell.labels.insert(crate::board::PROFILE_LABEL.into(), "codex".into());
        shell.labels.insert(crate::board::CHANNEL_LABEL.into(), "redil".into());
        let fleet = fleet_with(vec![fake_workspace("w1", "redil", None)], vec![shell], Vec::new());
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

    /// One claimed task, held by `codex-2` until `until`.
    fn claimed(until: &str) -> String {
        format!(
            r#"{{"tasks":[{{"message":{{"id":"12","channel":"redil","text":"fix it","task":{{"state":"claimed","epoch":2,"claim":{{"actor":"local:user:ada+codex-2","until":"{until}"}}}}}},"replies":0}}],"cursor":"9"}}"#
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
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), recording_vb(&dir, &record, exit), channels::Shared::new());
        let terminal = Terminal {
            kind: Some("codex".into()),
            cwd: Some("/home/u/src/redil".into()),
            status,
            ..Terminal::test("t1", "codex-2")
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
    fn a_blocked_event_stores_the_time_the_board_wrote_it() {
        let directory = channels::Shared::new();
        let glue = Glue::new(
            Client::for_test("http://127.0.0.1:4100/api/board", "local:user:ada"),
            PathBuf::from("vb"),
            directory.clone(),
        );
        let blocked: Event = serde_json::from_str(
            r#"{"cursor":"4","type":"task.blocked","createdAt":"2026-11-23T10:20:00.000Z","payload":{"id":"12","by":{"actor":"local:user:ada+codex-2","principal":"local:user:ada","profile":"codex-2"}}}"#,
        )
        .expect("an event");

        glue.note_task_event(&mut Doorbell::new(), &blocked);

        let hold = directory.hold_of("12").expect("the hold");
        assert_eq!(hold.actor, "local:user:ada+codex-2");
        assert_eq!(hold.at, at_seconds("2026-11-23T10:20:00.000Z"));
    }

    #[test]
    fn an_unblocked_task_forgets_its_holder_and_may_ring_them_again() {
        let directory = channels::Shared::new();
        directory.remember_blocked("12", "local:user:ada+codex-2", 1);
        let glue = Glue::new(
            Client::for_test("http://127.0.0.1:4100/api/board", "local:user:ada"),
            PathBuf::from("vb"),
            directory.clone(),
        );
        let idle = vec![Terminal { kind: Some("codex".into()), ..Terminal::test("t1", "codex-2") }];
        let note = Note::Mention {
            id: "12".into(),
            root: "12".into(),
            channel: "redil".into(),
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
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        let notes = glue.notes_of(&event("task.created", "2"), &[]).await;
        assert_eq!(notes, vec![Note::Ready { id: "2".into(), channel: "wordcount".into(), assigned: None, wanted: None, goal: None }]);
    }

    #[tokio::test]
    async fn a_task_label_asking_for_a_kind_travels_with_the_note() {
        let url = fake_board(
            r#"{"message":{"id":"3","channel":"wordcount","text":"add --lines","labels":{"agent":"claude"},"task":{"state":"ready","for":null,"epoch":0}},"replies":[],"cursor":"4"}"#,
        )
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        let notes = glue.notes_of(&event("task.created", "3"), &[]).await;
        assert_eq!(
            notes,
            vec![Note::Ready { id: "3".into(), channel: "wordcount".into(), assigned: None, wanted: Some("claude".into()), goal: None }]
        );
    }

    #[tokio::test]
    async fn a_task_that_waits_on_others_rings_nobody_when_it_is_made() {
        let url = fake_board(
            r#"{"message":{"id":"4","channel":"wordcount","text":"review","task":{"state":"waiting","for":null,"epoch":0}},"replies":[],"cursor":"5"}"#,
        )
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        assert_eq!(glue.notes_of(&event("task.created", "4"), &[]).await, Vec::new());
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
        let ready = |assigned: Option<&str>| Note::Ready { id: "11".into(), channel: "greet".into(), assigned: assigned.map(str::to_owned), wanted: None, goal: None };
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
        let glue = Glue::new(Client::for_test("http://127.0.0.1:9/api/board", "local:user:aguxez"), PathBuf::from("vb"), channels::Shared::new());
        assert_eq!(
            glue.notes_of(&event, &[]).await,
            vec![Note::Mention { id: "2".into(), root: "2".into(), channel: "greet".into(), actor: "local:user:aguxez+codex".into() }]
        );
    }

    #[tokio::test]
    async fn the_persons_top_level_post_opens_a_goal_and_an_agents_opens_none() {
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
        let glue = Glue::new(Client::for_test("http://127.0.0.1:9/api/board", "local:user:aguxez"), PathBuf::from("vb"), channels::Shared::new());
        let person = posted("local:user:aguxez", "null");
        assert_eq!(goal_post(&person, "local:user:aguxez"), Some(("25".to_owned(), "channel-trial".to_owned())));
        assert_eq!(glue.notes_of(&person, &[]).await, Vec::new(), "a goal rings its own lead once it has one, not the channel's");
        let agent = posted("local:user:aguxez+hermes", "\"hermes\"");
        assert_eq!(goal_post(&agent, "local:user:aguxez"), None, "an agent's post opens no goal");
        assert_eq!(glue.notes_of(&agent, &[]).await, Vec::new(), "and rings nobody");
    }

    /// A board that answers by method and path (`*` for any other request),
    /// one request per connection, and records `METHOD /path body` of each.
    /// A board that answers any call with `ok`, and reads each goal's root back
    /// with no terms: what a lead's start asks before it launches.
    fn with_goal_reads() -> Vec<(&'static str, &'static str, u16, &'static str)> {
        vec![
            ("GET", "/messages/40", 200, r#"{"message":{"id":"40","channel":"redil","text":"g","labels":{"goal":"40"}},"replies":[]}"#),
            ("GET", "/messages/41", 200, r#"{"message":{"id":"41","channel":"redil","text":"g","labels":{"goal":"41"}},"replies":[]}"#),
            ("GET", "/messages/42", 200, r#"{"message":{"id":"42","channel":"redil","text":"g","labels":{"goal":"42"}},"replies":[]}"#),
            ("GET", "/messages/43", 200, r#"{"message":{"id":"43","channel":"redil","text":"g","labels":{"goal":"43"}},"replies":[]}"#),
            ("*", "", 200, r#"{"ok":true}"#),
        ]
    }

    pub(crate) async fn recording_board(routes: Vec<(&'static str, &'static str, u16, &'static str)>) -> (String, Arc<Mutex<Vec<String>>>) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("a port");
        let port = listener.local_addr().expect("the port it took").port();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let routes = routes.clone();
                let log = log.clone();
                tokio::spawn(async move {
                    let mut buffer = Vec::new();
                    let mut chunk = [0_u8; 4096];
                    let (head, body) = loop {
                        let read = match socket.read(&mut chunk).await {
                            Ok(0) | Err(_) => return,
                            Ok(read) => read,
                        };
                        buffer.extend_from_slice(&chunk[..read]);
                        let Some(end) = buffer.windows(4).position(|window| window == b"\r\n\r\n") else { continue };
                        let head = String::from_utf8_lossy(&buffer[..end]).into_owned();
                        let length = head
                            .lines()
                            .find_map(|line| {
                                let (name, value) = line.split_once(':')?;
                                name.trim().eq_ignore_ascii_case("content-length").then(|| value.trim().parse().ok())?
                            })
                            .unwrap_or(0);
                        if buffer.len() >= end + 4 + length {
                            break (head, String::from_utf8_lossy(&buffer[end + 4..end + 4 + length]).into_owned());
                        }
                    };
                    if crate::testing::is_port_probe(&head) {
                        return;
                    }
                    let mut first = head.lines().next().unwrap_or_default().split_whitespace();
                    let method = first.next().unwrap_or_default().to_owned();
                    let full = first.next().unwrap_or_default().trim_start_matches("/api/board").to_owned();
                    let path = full.split('?').next().unwrap_or_default().to_owned();
                    lock(&log).push(format!("{method} {path} {body}").trim_end().to_owned());
                    let (status, answer) = routes
                        .iter()
                        .find(|(want, at, _, _)| *want == method && *at == full)
                        .or_else(|| routes.iter().find(|(want, at, _, _)| *want == method && *at == path))
                        .or_else(|| routes.iter().find(|(want, _, _, _)| *want == "*"))
                        .map_or((404, r#"{"error":{"code":"not_found","message":"nope"}}"#), |(_, _, status, body)| (*status, *body));
                    let reason = match status {
                        200 => "200 OK",
                        409 => "409 Conflict",
                        _ => "404 Not Found",
                    };
                    let reply = format!("HTTP/1.1 {reason}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{answer}", answer.len());
                    let _ = socket.write_all(reply.as_bytes()).await;
                });
            }
        });
        (format!("http://127.0.0.1:{port}/api/board"), seen)
    }

    const CHECKOUT: &str = "/home/u/src/redil";

    /// A host on core with the redil checkout as workspace `w1` and
    /// no agent in it yet, whose runtime opens `tabs` in order.
    pub(crate) async fn goal_host(url: &str, tabs: &[(&str, &str)]) -> (Arc<Host>, Arc<crate::runtime::fake::FakeRuntime>) {
        goal_host_at(url, tabs, CHECKOUT).await
    }

    async fn goal_host_at(
        url: &str,
        tabs: &[(&str, &str)],
        checkout: &str,
    ) -> (Arc<Host>, Arc<crate::runtime::fake::FakeRuntime>) {
        goal_host_granting_at(url, tabs, Arc::new(crate::board::hardline::Store::none()), checkout).await
    }

    async fn goal_host_granting(
        url: &str,
        tabs: &[(&str, &str)],
        grants: Arc<crate::board::hardline::Store>,
    ) -> (Arc<Host>, Arc<crate::runtime::fake::FakeRuntime>) {
        goal_host_granting_at(url, tabs, grants, CHECKOUT).await
    }

    async fn goal_host_granting_at(
        url: &str,
        tabs: &[(&str, &str)],
        grants: Arc<crate::board::hardline::Store>,
        checkout: &str,
    ) -> (Arc<Host>, Arc<crate::runtime::fake::FakeRuntime>) {
        let mut workspace = fake_workspace("w1", "redil", Some((checkout, false)));
        if let Some(tree) = workspace.worktree.as_mut() {
            tree.repo_key = format!("{checkout}/.git");
        }
        let fleet = fleet_with(vec![workspace], vec![fake_pane("w1:p1", "w1", Some(checkout))], Vec::new());
        let mut runtime = crate::runtime::fake::FakeRuntime::new(fleet);
        for (tab, pane) in tabs {
            runtime = runtime.with_tab(tab, pane);
        }
        let runtime = Arc::new(runtime);
        let host = Arc::new(Host::new(
            runtime.clone(),
            "at-hh".into(),
            "devbox".into(),
            crate::uploads::Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            Some(Client::for_test(url, "local:user:ada")),
        ).with_grants(grants));
        host.refresh().await.expect("the fleet");
        (host, runtime)
    }

    /// A goal as the channel's task list shows it.
    fn goal_thread(id: &str, state: &str) -> crate::board::client::TaskThread {
        serde_json::from_str(&format!(
            r#"{{"message":{{"id":"{id}","channel":"redil","text":"goal {id}","labels":{{"goal":"{id}"}},"task":{{"state":"{state}","by":"local:user:ada"}}}}}}"#
        ))
        .expect("a goal")
    }

    fn starts_of_agents(runtime: &crate::runtime::fake::FakeRuntime) -> Vec<(String, Vec<String>)> {
        runtime
            .calls()
            .into_iter()
            .filter_map(|call| match call {
                Call::StartAgent { pane, args, .. } => Some((pane, args)),
                _ => None,
            })
            .collect()
    }

    async fn until(what: &str, done: impl Fn() -> bool) {
        for _ in 0..100 {
            if done() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        panic!("{what} never happened");
    }

    #[tokio::test]
    async fn a_fleet_that_cannot_be_read_is_no_fleet_not_an_empty_one() {
        let (url, _saw) = recording_board(with_goal_reads()).await;
        let (host, runtime) = goal_host(&url, &[]).await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());

        assert!(glue.terminals(&host, "local:user:ada", &mut Doorbell::new()).await.is_some(), "a fleet read answers");
        runtime.set_unreadable(true);
        assert_eq!(
            glue.terminals(&host, "local:user:ada", &mut Doorbell::new()).await,
            None,
            "a failed read gives no terminals to plan against, so no lead starts as if none ran"
        );
        assert_eq!(glue.settle(&host, "local:user:ada", &mut Doorbell::new()).await, None, "and the pass that plans is skipped");
    }

    #[tokio::test]
    async fn two_goals_each_start_their_own_lead_at_once_on_the_configured_lead() {
        let (url, saw) = recording_board(with_goal_reads()).await;
        let (host, runtime) = goal_host(&url, &[("w1:t2", "w1:p2"), ("w1:t3", "w1:p3")]).await;
        let directory = host.directory();
        directory.put("redil", vec![goal_thread("40", "ready"), goal_thread("41", "ready")]);
        let lead = crate::agents::Role {
            harness: "hermes".into(),
            model: Some(at_harness::models::Model { provider: Some("anthropic".into()), id: "claude-opus-5-5".into() }),
            effort: Some("high".into()),
        };
        let agents = crate::agents::AgentsConfig { lead: Some(lead), ..Default::default() };
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory).with_agents(Some(Arc::new(agents)));

        glue.lead_goals(&host, &[]).await;
        until("both leads started", || starts_of_agents(&runtime).len() == 2).await;
        // A lead is queued to be rung after its goal is kept for it: its start is over once it boots no more.
        until("none booting", || lock(&glue.goals).booting.is_empty()).await;

        let starts = starts_of_agents(&runtime);
        for (_, args) in &starts {
            assert_eq!(args, &["--tui", "--provider", "anthropic", "-m", "claude-opus-5-5"], "the config's lead role, its effort in its home");
        }
        let fleet = runtime.snapshot().await.expect("the fleet");
        let goal_of = |pane: &str| fleet.panes.iter().find(|candidate| candidate.id == pane).and_then(|found| found.labels.get("goal").cloned());
        assert_eq!((goal_of("w1:p2").as_deref(), goal_of("w1:p3").as_deref()), (Some("40"), Some("41")), "a lead each, bound to its goal");
        let calls = runtime.calls();
        assert!(
            calls.iter().all(|call| !matches!(call, Call::CreateTab { parent: Some(_), .. })),
            "a goal's lead hangs under nobody: {calls:?}"
        );
        assert!(
            calls.iter().filter(|call| matches!(call, Call::CreateTab { cwd: Some(cwd), .. } if cwd == CHECKOUT)).count() == 2,
            "both in the channel's checkout: {calls:?}"
        );
        let labelled = calls.iter().position(|call| matches!(call, Call::Label { pane, labels } if pane == "w1:p2" && labels.contains_key("goal")));
        let started = calls.iter().position(|call| matches!(call, Call::StartAgent { pane, .. } if pane == "w1:p2"));
        assert!(labelled < started, "the goal label is on before the binding is: {calls:?}");
        let assigned: Vec<String> = lock(&saw).iter().filter(|line| line.contains("/assign")).cloned().collect();
        assert!(assigned.iter().any(|line| line.starts_with("POST /tasks/40/assign") && line.contains("local:user:ada+hermes")), "{assigned:?}");

        let opened = std::mem::take(&mut lock(&glue.goals).opened);
        let mut goals: Vec<(String, String)> = opened
            .iter()
            .map(|(profile, introduction, note)| {
                assert!(introduction.starts_with(&format!("You are board profile {profile}. Work in {CHECKOUT}.")), "{introduction}");
                (note.goal().unwrap_or_default().to_owned(), note.line())
            })
            .collect();
        goals.sort();
        assert_eq!(goals.iter().map(|(goal, _)| goal.as_str()).collect::<Vec<_>>(), ["40", "41"]);
        assert!(goals[0].1.starts_with("board: you lead goal #40 in channel redil"), "{}", goals[0].1);
    }

    #[tokio::test]
    async fn a_goal_starts_on_the_channels_settings_and_its_workers_keep_them_through_a_change() {
        use crate::agents::{AgentsConfig, Role};
        use crate::channel_settings::Store;
        use at_proto::AgentRole;

        let (url, _) = recording_board(with_goal_reads()).await;
        let (host, runtime) = goal_host(&url, &[("w1:t2", "w1:p2")]).await;
        let directory = host.directory();
        directory.put("redil", vec![goal_thread("40", "ready")]);
        let config = AgentsConfig {
            lead: Some(Role { harness: "hermes".into(), model: None, effort: None }),
            worker: Some(Role { harness: "hermes".into(), model: None, effort: None }),
            ..Default::default()
        };
        let settings = Arc::new(Store::in_memory());
        let sol = Role { harness: "codex".into(), model: Some(at_harness::models::Model { provider: None, id: "gpt-6.2-sol".into() }), effort: Some("xhigh".into()) };
        settings.set("redil", AgentRole::Lead, Some(Role { harness: "claude".into(), model: None, effort: Some("high".into()) })).expect("set");
        settings.set("redil", AgentRole::Workers, Some(sol.clone())).expect("set");
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory)
            .with_agents(Some(Arc::new(config)))
            .with_channel_settings(settings.clone());

        glue.lead_goals(&host, &[]).await;
        until("the lead started", || starts_of_agents(&runtime).len() == 1).await;
        until("none booting", || lock(&glue.goals).booting.is_empty()).await;
        let kinds: Vec<String> = runtime
            .calls()
            .into_iter()
            .filter_map(|call| match call {
                Call::StartAgent { kind, .. } => Some(kind),
                _ => None,
            })
            .collect();
        assert_eq!(kinds, ["claude"], "the channel's lead over the config's");
        let fleet = runtime.snapshot().await.expect("the fleet");
        let labels = &fleet.panes.iter().find(|pane| pane.id == "w1:p2").expect("the lead").labels;
        assert_eq!(
            (labels.get("worker.harness").map(String::as_str), labels.get("worker.model").map(String::as_str), labels.get("worker.effort").map(String::as_str)),
            (Some("codex"), Some("gpt-6.2-sol"), Some("xhigh"))
        );
        let opened = lock(&glue.goals).opened.clone();
        assert!(
            opened.iter().any(|(_, introduction, _)| introduction.contains("Configured workers: codex (gpt-6.2-sol, effort xhigh).")),
            "{opened:?}"
        );

        let claude = Role { harness: "claude".into(), model: None, effort: None };
        settings.set("redil", AgentRole::Workers, Some(claude.clone())).expect("a change mid-goal");
        let terminals = glue.terminals(&host, "local:user:ada", &mut Doorbell::new()).await.expect("fleet");
        assert_eq!(glue.worker_for("redil", Some("40"), &terminals), Some(sol), "goal 40 keeps what it started under");
        assert_eq!(glue.worker_for("redil", None, &terminals), Some(claude), "a goal-less task takes the channel's setting now");
        let ready = Note::Ready { id: "41".into(), channel: "redil".into(), assigned: None, wanted: Some("hermes".into()), goal: Some("40".into()) };
        let starts = workers::plan_with(&[ready], &terminals, &Ledger::default(), &|channel, goal| glue.worker_for(channel, goal, &terminals));
        assert_eq!(starts.iter().map(|start| (start.kind.as_str(), start.effort.as_deref())).collect::<Vec<_>>(), [("codex", Some("xhigh"))], "the goal's choice over the task's label");

        settings.set("redil", AgentRole::Workers, None).expect("cleared");
        assert_eq!(glue.worker_for("redil", None, &terminals), Some(Role { harness: "hermes".into(), model: None, effort: None }), "the config once the channel has none");
    }

    #[tokio::test]
    async fn every_open_goal_gets_its_lead_at_once() {
        let (url, _) = recording_board(with_goal_reads()).await;
        let tabs = [("w1:t2", "w1:p2"), ("w1:t3", "w1:p3"), ("w1:t4", "w1:p4"), ("w1:t5", "w1:p5")];
        let (host, runtime) = goal_host(&url, &tabs).await;
        let directory = host.directory();
        let mut goals: Vec<_> = ["40", "41", "42", "43"].iter().map(|id| goal_thread(id, "ready")).collect();
        directory.put("redil", goals.clone());
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory.clone());

        glue.lead_goals(&host, &[]).await;
        until("four leads up", || starts_of_agents(&runtime).len() == 4).await;
        until("none booting", || lock(&glue.goals).booting.is_empty()).await;
        let fleet = runtime.snapshot().await.expect("the fleet");
        glue.lead_goals(&host, &bound(&fleet, &url, "local:user:ada")).await;
        assert_eq!(starts_of_agents(&runtime).len(), 4, "nothing more once each goal has its lead");
        assert!(fleet.panes.iter().any(|pane| pane.id == "w1:p5" && pane.labels.get("goal").map(String::as_str) == Some("43")));

        goals[0] = goal_thread("40", "completed");
        directory.put("redil", goals);
        assert!(host.end_goal_lead("w1:p2", 1, "redil", "40").await.expect("goal 40's lead ends"));
        assert_eq!(
            host.ended().leads_of("redil"),
            BTreeMap::from([("40".to_owned(), "hermes 01".to_owned())]),
            "the name it closed its goal under outlives it"
        );
    }

    /// A lead of `goal` and the channel's own lead, idle, both Hermes.
    pub(crate) fn goal_terminals() -> Vec<Terminal> {
        let terminal = |pane: &str, profile: &str, goal: Option<&str>, parent: Option<&str>| Terminal {
            kind: Some("hermes".into()),
            parent: parent.map(str::to_owned),
            cwd: Some(CHECKOUT.into()),
            goal: goal.map(str::to_owned),
            ..Terminal::test(pane, profile)
        };
        vec![
            terminal("t2", "hermes", None, None),
            terminal("t5", "hermes-2", Some("40"), None),
            terminal("t6", "hermes-3", Some("41"), None),
            terminal("t7", "hermes-4", Some("40"), Some("t5")),
        ]
    }

    fn posted_reply(id: &str, re: &str) -> Event {
        serde_json::from_str(&format!(
            r#"{{"cursor":"9","type":"message.posted","payload":{{"channel":"redil","text":"more","re":"{re}","by":{{"actor":"local:user:ada","principal":"local:user:ada","profile":null}}}},
                "message":{{"id":"{id}","channel":"redil","text":"more","re":"{re}","by":{{"actor":"local:user:ada","principal":"local:user:ada","profile":null}}}}}}"#
        ))
        .expect("an event")
    }

    #[tokio::test]
    async fn a_reply_in_a_goals_thread_rings_that_goals_lead_only() {
        let (url, _) = recording_board(vec![(
            "GET",
            "/messages/40",
            200,
            r#"{"message":{"id":"40","channel":"redil","text":"goal","labels":{"goal":"40"},"task":{"state":"claimed"}},"replies":[]}"#,
        )])
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        let terminals = goal_terminals();
        let notes = glue.notes_of(&posted_reply("44", "40"), &terminals).await;
        assert_eq!(notes, vec![Note::said("44", "40", "redil", Some("40"), None)]);
        let mut bell = Doorbell::new();
        let rings: Vec<String> = notes.into_iter().filter_map(|note| bell.note(note, &terminals)).map(|ring| ring.pane).collect();
        assert_eq!(rings, ["t5"], "goal 40's lead, not 41's and not the channel's");
    }

    fn replies(json: &str) -> Vec<Message> {
        serde_json::from_str(json).expect("replies")
    }

    #[test]
    fn only_a_reply_after_the_message_answers_it() {
        let thread = replies(
            r#"[{"id":"41","by":"local:user:ada+hermes-2"},{"id":"44","by":"local:user:ada"},{"id":"45","by":"local:user:ada+hermes-2"}]"#,
        );
        assert!(!replied_after(&thread[..2], "44", "local:user:ada+hermes-2"), "the lead's reply came before the person's");
        assert!(replied_after(&thread, "44", "local:user:ada+hermes-2"), "and one after it answers");
        assert!(!replied_after(&thread, "45", "local:user:ada+hermes-3"), "another profile's does not");
        assert!(replied_after(&thread, "40", "local:user:ada+hermes-2"), "a mention that is the root is answered by any reply");
    }

    #[tokio::test]
    async fn a_reply_in_a_task_thread_rings_the_goals_lead_and_with_no_goal_the_channels() {
        let (url, _) = recording_board(vec![
            (
                "GET",
                "/messages/60",
                200,
                r#"{"message":{"id":"60","channel":"redil","text":"part of 40","labels":{"goal":"40"},"task":{"state":"claimed"}},"replies":[]}"#,
            ),
            (
                "GET",
                "/messages/61",
                200,
                r#"{"message":{"id":"61","channel":"redil","text":"loose","labels":{},"task":{"state":"blocked"}},"replies":[]}"#,
            ),
        ])
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        let terminals = goal_terminals();

        let notes = glue.notes_of(&posted_reply("70", "60"), &terminals).await;
        assert_eq!(notes, vec![Note::said("70", "60", "redil", Some("40"), Some("60"))]);
        let ring = Doorbell::new().note(notes[0].clone(), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t5", "goal 40's lead");
        assert_eq!(
            ring.line,
            "board: a message for you, the lead of goal #40, in #70 on task #60 in channel redil; read it with vb read 70"
        );

        let notes = glue.notes_of(&posted_reply("71", "61"), &terminals).await;
        assert_eq!(notes, vec![Note::said("71", "61", "redil", None, Some("61"))], "a hold's answer tells the lead as well");
        let ring = Doorbell::new().note(notes[0].clone(), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t2", "no goal: the channel's lead");
    }

    #[tokio::test]
    async fn the_persons_reply_in_a_goal_the_host_gave_up_on_lets_the_next_pass_start_its_lead() {
        let (url, _) = recording_board(vec![(
            "GET",
            "/messages/40",
            200,
            r#"{"message":{"id":"40","channel":"redil","text":"goal","labels":{"goal":"40"},"task":{"state":"ready"}},"replies":[]}"#,
        )])
        .await;
        let directory = channels::Shared::new();
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory.clone());
        for goal in ["40", "41"] {
            lock(&glue.goals).gave_up.insert(goal.into());
            directory.set_unstarted(goal, "no workspace serves redil");
        }
        glue.notes_of(&posted_reply("44", "40"), &goal_terminals()).await;
        assert!(!lock(&glue.goals).gave_up.contains("40"), "the plan may start it again");
        assert!(!directory.unstarted().contains_key("40"));
        assert!(lock(&glue.goals).gave_up.contains("41") && directory.unstarted().contains_key("41"), "another goal's is left");
    }

    #[tokio::test]
    async fn a_thread_from_before_goals_still_rings_the_channels_old_lead() {
        let (url, _) = recording_board(vec![(
            "GET",
            "/messages/12",
            200,
            r#"{"message":{"id":"12","channel":"redil","text":"from before"},"replies":[]}"#,
        )])
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        let terminals = goal_terminals();
        let notes = glue.notes_of(&posted_reply("44", "12"), &terminals).await;
        assert_eq!(notes, vec![Note::said("44", "12", "redil", None, None)]);
        let ring = Doorbell::new().note(notes[0].clone(), &terminals).expect("a ring");
        assert_eq!(ring.pane, "t2");
        assert_eq!(ring.line, "board: a message for you, the lead, in #44 in channel redil; read it with vb read 44");
    }

    #[tokio::test]
    async fn a_task_a_goals_lead_made_is_that_goals_and_its_done_line_rings_that_lead() {
        let (url, saw) = recording_board(vec![
            (
                "GET",
                "/messages/50",
                200,
                r#"{"message":{"id":"50","channel":"redil","text":"part of 40","labels":{},"task":{"state":"ready","by":"local:user:ada+hermes-2"}},"replies":[]}"#,
            ),
            ("POST", "/messages/50/labels", 200, r#"{"ok":true}"#),
        ])
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        let mut terminals = goal_terminals();
        terminals[2].status = Status::Working;
        let notes = glue.notes_of(&event("task.created", "50"), &terminals).await;
        assert_eq!(
            notes,
            vec![Note::Ready { id: "50".into(), channel: "redil".into(), assigned: None, wanted: None, goal: Some("40".into()) }]
        );
        assert!(lock(&saw).iter().any(|line| line == r#"POST /messages/50/labels {"set":{"goal":"40"}}"#), "{:?}", lock(&saw));
        let mut bell = Doorbell::new();
        let ring = bell.note(notes[0].clone(), &terminals).expect("a ring");
        assert!(["t5", "t7"].contains(&ring.pane.as_str()), "goal 40's own idle terminals only, never t2 or t6: {}", ring.pane);

        let completed: Event = serde_json::from_str(
            r#"{"cursor":"30","type":"task.completed","payload":{"id":"50","by":{"actor":"local:user:ada+hermes-4","principal":"local:user:ada","profile":"hermes-4"}}}"#,
        )
        .expect("an event");
        let done = done_by_worker(&completed, &terminals).expect("a done line");
        assert_eq!(done.goal(), Some("40"));
        assert_eq!(Doorbell::new().note(done, &terminals).map(|ring| ring.pane), Some("t5".to_owned()), "its goal's lead hears it");
    }

    #[tokio::test]
    async fn a_task_of_a_finished_goal_rings_nobody_and_starts_no_worker() {
        let (url, _) = recording_board(vec![
            (
                "GET",
                "/messages/50",
                200,
                r#"{"message":{"id":"50","channel":"redil","text":"part of 40","labels":{"goal":"40"},"task":{"state":"ready","by":"local:user:ada+hermes-2"}},"replies":[]}"#,
            ),
            ("GET", "/tasks", 200, r#"{"tasks":[{"id":"50","channel":"redil","text":"part of 40","labels":{"goal":"40"},"task":{"state":"ready"}}],"cursor":null}"#),
        ])
        .await;
        let (host, runtime) = goal_host(&url, &[("w1:t9", "w1:p9")]).await;
        let directory = host.directory();
        directory.put("redil", vec![goal_thread("40", "canceled")]);
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory);
        let terminals = goal_terminals();
        assert_eq!(glue.notes_of(&event("task.created", "50"), &terminals).await, Vec::new(), "a canceled goal's lead made it");

        let ready = Note::Ready { id: "50".into(), channel: "redil".into(), assigned: None, wanted: None, goal: Some("40".into()) };
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        glue.work(&host, &terminals, vec![ready.clone()], &ledger).await;
        assert!(starts_of_agents(&runtime).is_empty());
        let ring = Doorbell::new().note(ready, &terminals).expect("a ring queued before the close");
        assert!(!glue.still_wanted(&ring).await, "a ring queued before the close is dropped");
    }

    #[tokio::test]
    async fn a_finished_goal_cancels_what_it_left_open_as_the_person_and_once() {
        let (url, saw) = recording_board(vec![("*", "", 200, r#"{"ok":true}"#)]).await;
        let directory = channels::Shared::new();
        let task = |id: &str, goal: &str, state: &str| -> crate::board::client::TaskThread {
            serde_json::from_str(&format!(
                r#"{{"message":{{"id":"{id}","channel":"redil","text":"t","labels":{{"goal":"{goal}"}},"task":{{"state":"{state}","by":"local:user:ada+hermes-3"}}}}}}"#
            ))
            .expect("a task")
        };
        directory.remember_blocked("50", "local:user:ada+hermes-3", 1);
        directory.put(
            "redil",
            vec![
                goal_thread("40", "completed"),
                task("50", "40", "blocked"),
                task("51", "40", "ready"),
                task("52", "40", "completed"),
                goal_thread("41", "claimed"),
                task("60", "41", "blocked"),
            ],
        );
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory.clone());

        glue.cancel_orphans(&goal_terminals()).await;
        let cancels: Vec<String> = lock(&saw).iter().filter(|line| line.starts_with("POST")).cloned().collect();
        assert_eq!(
            cancels,
            [
                r#"POST /tasks/50/cancel {"reason":"goal #40 finished"}"#,
                r#"POST /tasks/51/cancel {"reason":"goal #40 finished"}"#,
            ],
            "the hold and the ready task of the finished goal, as the person; a finished one and another goal's stay"
        );
        assert_eq!(directory.blocked_by("50"), None, "the hold leaves the cache with its task");

        glue.cancel_orphans(&goal_terminals()).await;
        let again = lock(&saw).iter().filter(|line| line.starts_with("POST")).count();
        assert_eq!(again, 2, "a second pass cancels nothing a second time");
    }

    #[tokio::test]
    async fn the_persons_post_is_labelled_a_goal_then_made_a_task_and_a_task_already_stays_one() {
        let (url, saw) = recording_board(vec![
            ("GET", "/messages/25", 200, r#"{"message":{"id":"25","channel":"redil","text":"g"},"replies":[]}"#),
            ("POST", "/messages/25/labels", 200, r#"{"ok":true}"#),
            ("POST", "/tasks", 200, r#"{"task":{"id":"25"}}"#),
        ])
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        glue.open_goal("25", "redil").await;
        assert_eq!(
            *lock(&saw),
            ["GET /messages/25", r#"POST /messages/25/labels {"set":{"goal":"25"}}"#, r#"POST /tasks {"re":"25"}"#]
        );

        let (url, saw) = recording_board(vec![
            ("GET", "/messages/26", 200, r#"{"message":{"id":"26","channel":"redil","text":"g"},"replies":[]}"#),
            ("POST", "/messages/26/labels", 200, r#"{"ok":true}"#),
            ("POST", "/tasks", 409, r#"{"error":{"code":"already_a_task","message":"a task already"}}"#),
        ])
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        glue.open_goal("26", "redil").await;
        assert_eq!(
            lock(&saw).last().map(String::as_str),
            Some(r#"POST /messages/26/labels {"unset":["goal"]}"#),
            "made a task by someone else between the read and the write: {:?}",
            lock(&saw)
        );

        let (url, saw) = recording_board(vec![(
            "GET",
            "/messages/27",
            200,
            r#"{"message":{"id":"27","channel":"redil","text":"t","task":{"state":"ready"}},"replies":[]}"#,
        )])
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        glue.open_goal("27", "redil").await;
        assert_eq!(*lock(&saw), ["GET /messages/27"], "a post made a task already stays a plain task, untouched");
    }

    #[tokio::test]
    async fn the_first_goal_of_a_workspace_with_no_lead_and_no_channel_yet_starts_one() {
        const FOLDER: &str = "/home/u/workspace/datfit-app";
        let (url, saw) = recording_board(vec![
            ("GET", "/messages/50", 200, r#"{"message":{"id":"50","channel":"datfit-app","text":"cut the first load"},"replies":[]}"#),
            ("GET", "/tasks", 200, r#"{"tasks":[{"message":{"id":"50","channel":"datfit-app","text":"cut the first load","labels":{"goal":"50"},"task":{"state":"ready","by":"local:user:ada"}}}]}"#),
            ("*", "", 200, r#"{"ok":true}"#),
        ])
        .await;
        // herdr names no repo here, so the fleet takes the channel from the
        // folder, not the label.
        let fleet = fleet_with(vec![fake_workspace("w1", "datfit", None)], vec![fake_pane("w1:p1", "w1", Some(FOLDER))], Vec::new());
        let runtime = Arc::new(crate::runtime::fake::FakeRuntime::new(fleet).with_tab("w1:t2", "w1:p2"));
        let host = Arc::new(Host::new(
            runtime.clone(),
            "at-hh".into(),
            "devbox".into(),
            crate::uploads::Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            Some(Client::for_test(&url, "local:user:ada")),
        ));
        host.refresh().await.expect("the fleet");
        let phone = host.fleet().await.workspaces[0].channel.clone().expect("a channel to post to");
        assert_eq!(phone.id.0, "datfit-app");

        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        glue.open_goal("50", &phone.id.0).await;
        glue.refresh_channels(&host).await;
        let terminals = glue.terminals(&host, "local:user:ada", &mut Doorbell::new()).await.expect("fleet");
        assert!(terminals.is_empty(), "nobody leads or works here yet");
        glue.lead_goals(&host, &terminals).await;
        until("the lead started", || starts_of_agents(&runtime).len() == 1).await;
        until("the goal kept for it", || lock(&saw).iter().any(|line| line.starts_with("POST /tasks/50/assign"))).await;

        assert!(
            runtime.calls().iter().any(|call| matches!(call, Call::CreateTab { cwd: Some(cwd), parent: None, .. } if cwd == FOLDER)),
            "a lead in the workspace's folder: {:?}",
            runtime.calls()
        );
        let labels = runtime.snapshot().await.expect("the fleet").panes.into_iter().find(|pane| pane.id == "w1:p2").expect("the lead").labels;
        assert_eq!((labels.get("goal").map(String::as_str), labels.get("channel").map(String::as_str)), (Some("50"), Some("datfit-app")));
    }

    #[tokio::test]
    async fn a_question_from_before_this_run_gets_its_asker_and_time_from_the_tasks_history() {
        let (url, saw) = recording_board(vec![
            ("GET", "/tasks", 200, r#"{"tasks":[{"message":{"id":"40","channel":"redil","text":"Reminders","labels":{"goal":"40"},"task":{"state":"claimed","by":"local:user:ada"}}},{"message":{"id":"41","channel":"redil","text":"Migrate","labels":{"goal":"40"},"task":{"state":"blocked","epoch":1,"blocked":{"reason":"apply it on staging?"}}}}]}"#),
            ("GET", "/events", 200, r#"{"events":[{"cursor":"44","type":"task.blocked","createdAt":"2026-12-02T10:20:00.000Z","payload":{"id":"41","reason":"apply it on staging?","by":{"actor":"local:user:ada+codex-2","principal":"local:user:ada","profile":"codex-2"}}}]}"#),
            ("*", "", 200, r#"{"ok":true}"#),
        ])
        .await;
        let (host, _runtime) = goal_host(&url, &[]).await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        glue.refresh_channels(&host).await;

        let channel = host.fleet().await.workspaces[0].channel.clone().expect("a channel");
        let goal = &channel.goals[0];
        assert_eq!((goal.id.0.as_str(), goal.title.as_str(), goal.done, goal.tasks), ("40", "Reminders", 0, 1));
        assert_eq!(
            goal.questions,
            vec![at_proto::GoalQuestion {
                task: at_proto::TaskId("41".into()),
                by: at_proto::Author::Agent { pane: None, profile: "codex-2".into() },
                text: "apply it on staging?".into(),
                at: at_seconds("2026-12-02T10:20:00.000Z"),
            }]
        );

        let reads = || lock(&saw).iter().filter(|line| line.starts_with("GET /events")).count();
        let before = reads();
        glue.refresh_channels(&host).await;
        assert_eq!(reads(), before, "a hold already known is not read again");
    }

    #[tokio::test]
    async fn a_goals_own_task_rings_nobody() {
        let (url, _) = recording_board(vec![(
            "GET",
            "/messages/40",
            200,
            r#"{"message":{"id":"40","channel":"redil","text":"goal","labels":{"goal":"40"},"task":{"state":"ready"}},"replies":[]}"#,
        )])
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        assert_eq!(glue.notes_of(&event("task.created", "40"), &goal_terminals()).await, Vec::new(), "it is its lead's, not any idle terminal's");
    }

    /// A git checkout with `main` holding one commit, and a branch whose
    /// commit was squashed into it: the shas of the squashed and of an
    /// unmerged commit.
    fn checkout(dir: &Path) -> (String, String) {
        let git = |args: &[&str]| {
            let out = std::process::Command::new("git")
                .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main"])
                .args(args)
                .current_dir(dir)
                .output()
                .expect("git runs");
            assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
            String::from_utf8_lossy(&out.stdout).trim().to_owned()
        };
        std::fs::create_dir_all(dir).expect("a dir");
        git(&["init", "-q"]);
        std::fs::write(dir.join("a"), "one\n").expect("a file");
        git(&["add", "a"]);
        git(&["commit", "-qm", "one"]);
        git(&["checkout", "-qb", "board/hermes-4"]);
        std::fs::write(dir.join("b"), "two\n").expect("a file");
        git(&["add", "b"]);
        git(&["commit", "-qm", "two"]);
        let merged = git(&["rev-parse", "HEAD"]);
        git(&["checkout", "-qb", "board/hermes-5", "main"]);
        std::fs::write(dir.join("c"), "three\n").expect("a file");
        git(&["add", "c"]);
        git(&["commit", "-qm", "three"]);
        let unmerged = git(&["rev-parse", "HEAD"]);
        git(&["checkout", "-q", "main"]);
        git(&["merge", "-q", "--squash", "board/hermes-4"]);
        git(&["commit", "-qm", "two, squashed"]);
        (merged, unmerged)
    }

    #[tokio::test]
    async fn a_commit_squashed_into_main_is_in_and_an_unmerged_one_is_not() {
        let dir = std::env::temp_dir().join(format!("at-board-in-main-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let (merged, unmerged) = checkout(&dir);
        let repo = dir.to_string_lossy().into_owned();
        assert!(worktree::in_main(&repo, &merged).await.expect("git answers"));
        assert!(!worktree::in_main(&repo, &unmerged).await.expect("git answers"));
        assert!(!worktree::in_main(&repo, "0123456789abcdef").await.expect("git answers"), "a commit git does not know");
        let base = std::process::Command::new("git").args(["rev-parse", "main~1"]).current_dir(&dir).output().expect("git runs");
        let base = String::from_utf8_lossy(&base.stdout).trim().to_owned();
        assert!(
            !worktree::in_main(&repo, &base).await.expect("git answers"),
            "a commit main already had, like the base a branch was cut from, names no work that landed"
        );
        assert!(worktree::clean(&repo).await.expect("git answers"));
        std::fs::write(dir.join("a"), "changed\n").expect("an edit");
        assert!(!worktree::clean(&repo).await.expect("git answers"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_goal_whose_tasks_are_completed_and_in_main_completes_and_ends_its_lead() {
        let dir = std::env::temp_dir().join(format!("at-board-settled-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let (merged, _) = checkout(&dir);
        let repo = dir.to_string_lossy().into_owned();
        let (url, saw) = recording_board(vec![
            ("POST", "/tasks/40/claim", 200, r#"{"task":{"id":"40"},"claim":{"epoch":3,"token":"tok","until":"x"}}"#),
            ("GET", "/tasks", 200, r#"{"tasks":[]}"#),
            ("*", "", 200, r#"{"ok":true}"#),
        ])
        .await;
        let directory = channels::Shared::new();
        let task: crate::board::client::TaskThread = serde_json::from_str(&format!(
            r#"{{"message":{{"id":"50","channel":"redil","text":"part","labels":{{"goal":"40"}},"task":{{"state":"completed","result":"landed {}"}}}}}}"#,
            &merged[..10]
        ))
        .expect("a task");
        let mut goal = goal_thread("40", "ready");
        if let Some(task) = goal.message.task.as_mut() {
            task.assigned = Some("local:user:ada+hermes-2".into());
        }
        directory.put("redil", vec![goal, task]);
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory.clone());
        let mut terminals = goal_terminals();
        terminals.retain(|terminal| terminal.pane == "t5");
        terminals[0].cwd = Some(repo.clone());

        glue.settle_goals(&terminals).await;
        let writes: Vec<String> = lock(&saw).iter().filter(|line| line.starts_with("POST")).cloned().collect();
        assert_eq!(
            writes,
            [
                format!(r#"POST /messages/40/labels {{"set":{{"settled":"{}"}}}}"#, &merged[..10]),
                r#"POST /tasks/40/assign {"for":null}"#.to_owned(),
                "POST /tasks/40/claim {}".to_owned(),
                r#"POST /tasks/40/complete {"epoch":3,"result":"every task of this goal is completed and in main","token":"tok"}"#.to_owned(),
            ],
            "marked with the commit it was checked by, freed from its lead, claimed and completed as the person"
        );
        assert!(lock(&glue.goals).settling.contains("40"), "its lead's claim is no longer kept");

        let (url, _) = recording_board(with_goal_reads()).await;
        let (host, runtime) = goal_host(&url, &[]).await;
        runtime.label("w1:p1", &[("goal", "40")]).await.expect("w1:p1 leads goal 40");
        runtime.set_agent(agent_on("w1:p1", Status::Idle, 1));
        directory.put("redil", vec![goal_thread("40", "completed")]);
        let mut lead = terminals[0].clone();
        lead.pane = "w1:p1".into();
        glue.end_goals(&host, &[lead.clone()], &BTreeSet::new()).await;
        assert!(runtime.calls().iter().any(|call| matches!(call, Call::ClosePane(pane) if pane == "w1:p1")), "the lead ends with its goal");

        std::fs::write(dir.join("a"), "unsaved\n").expect("an edit");
        let (host, runtime) = goal_host(&url, &[]).await;
        directory.put("redil", vec![goal_thread("40", "canceled")]);
        glue.end_goals(&host, &[lead.clone()], &BTreeSet::new()).await;
        assert!(!runtime.calls().iter().any(|call| matches!(call, Call::ClosePane(_))), "a checkout with unsaved work keeps its lead");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_finished_goals_receipt_says_which_hard_lines_it_went_past_from_the_grants_alone() {
        use at_harness::guard::HardLine;

        let dir = std::env::temp_dir().join(format!("at-board-receipt-grants-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let grants = Arc::new(crate::board::hardline::Store::at(dir.clone()));
        grants.widen("40", HardLine::DeleteData).expect("a widening is kept");
        grants.allow_once("40", HardLine::ForcePush, "50").expect("an allow once is kept");
        grants.allow_once("40", HardLine::MergeToMain, "51").expect("another is kept");
        let path = grants.path("40").expect("a grants path");
        std::fs::File::create(crate::guard::spent_mark(&path, "50-1")).expect("the guard spent the first");

        let (url, saw) = recording_board(vec![("*", "", 200, r#"{"ok":true}"#)]).await;
        let (host, _) = goal_host_granting(&url, &[], grants.clone()).await;
        let mut goal = goal_thread("40", "completed");
        let terms = at_proto::GoalTerms { done: at_proto::DoneMeans::Pr, access: at_proto::Access::Full, back: None, ask: at_proto::AskWhen::AtBack };
        goal.message.labels.extend(crate::board::terms::labels(&terms));
        let directory = channels::Shared::new();
        directory.put("redil", vec![goal]);
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory);

        glue.write_receipts(&host).await;
        let labelled: Vec<String> = lock(&saw).iter().filter(|line| line.starts_with("POST /messages/40/labels")).cloned().collect();
        assert_eq!(labelled.len(), 1, "{labelled:?}");
        let receipt = &labelled[0];
        assert!(receipt.contains("delete-data") && receipt.contains("force-push"), "{receipt}");
        assert!(!receipt.contains("merge-to-main"), "a grant nobody used is not a line the goal went past: {receipt}");
        assert!(!path.exists(), "the grants end with the goal once its receipt is kept");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_goal_the_person_canceled_ends_its_lead() {
        let dir = std::env::temp_dir().join(format!("at-board-canceled-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        checkout(&dir);
        let (url, _) = recording_board(with_goal_reads()).await;
        let (host, runtime) = goal_host(&url, &[]).await;
        let directory = host.directory();
        directory.put("redil", vec![goal_thread("40", "canceled"), goal_thread("41", "claimed")]);
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory);
        let mut terminals = goal_terminals();
        terminals.retain(|terminal| terminal.pane == "t5" || terminal.pane == "t6");
        for terminal in &mut terminals {
            terminal.cwd = Some(dir.to_string_lossy().into_owned());
            runtime.set_agent(agent_on(&terminal.pane, Status::Idle, terminal.since));
        }
        glue.end_goals(&host, &terminals, &BTreeSet::new()).await;
        let closed: Vec<String> = runtime
            .calls()
            .into_iter()
            .filter_map(|call| match call {
                Call::ClosePane(pane) => Some(pane),
                _ => None,
            })
            .collect();
        assert_eq!(closed, ["t5"], "the canceled goal's lead; goal 41 is still open");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_goals_lead_starts_in_the_goals_own_tree_under_its_terms() {
        let dir = std::env::temp_dir().join(format!("at-hh-lead-governed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let repo = dir.join("redil");
        checkout(&repo);
        let checkout = repo.to_string_lossy().into_owned();
        let (host, runtime) = goal_host_at("http://127.0.0.1:1", &[("w1:t2", "w1:p2")], &checkout).await;
        let roots = crate::launch::Roots { program: "/opt/redil/redil".into(), state: dir.join("state"), user_home: dir.join("home"), hermes_base: dir.join("hermes") };
        let host = Arc::new(Arc::try_unwrap(host).unwrap_or_else(|_| panic!("one owner")).with_launch_roots(Some(roots)));
        let terms = at_proto::GoalTerms { done: at_proto::DoneMeans::Merge, access: at_proto::Access::Full, back: None, ask: at_proto::AskWhen::AtBack };
        let codex = crate::agents::Role { harness: "codex".into(), model: None, effort: None };
        let lead = host.start_goal_lead("redil", "40", &codex, None, Some(&terms)).await.expect("the lead is up");
        let tree = format!("{checkout}-goal-40");
        assert_eq!(lead.folder, tree, "the lead is told its own tree");
        assert!(std::path::Path::new(&tree).is_dir(), "the host made it");
        let calls = runtime.calls();
        assert!(
            calls.iter().any(|call| matches!(call, Call::CreateTab { cwd: Some(cwd), .. } if cwd == &tree)),
            "its terminal starts there: {calls:?}"
        );
        let (args, env) = calls
            .into_iter()
            .find_map(|call| match call {
                Call::StartAgent { args, env, .. } => Some((args, env)),
                _ => None,
            })
            .expect("the lead started");
        assert_eq!(args, ["-a", "never", "-s", "danger-full-access", "-c", "features.hooks=true", "-c", "check_for_update_on_startup=false"]);
        let get = |name: &str| env.iter().find(|(key, _)| key == name).map(|(_, value)| value.as_str());
        assert_eq!(get("AT_GUARD_GOAL"), Some("40"));
        assert_eq!(get("AT_GUARD_TASK"), Some("40"), "a lead's task is the goal: its Allow once is granted there");
        assert_eq!(get("AT_GUARD_ACCESS"), Some("full"));
        assert_eq!(get("AT_GUARD_DONE"), Some("merge"));
        assert_eq!(get("AT_GUARD_BRANCH"), Some("goal-40"));
        assert_eq!(get("AT_GUARD_WORKTREE"), Some(tree.as_str()));
        let branch = std::process::Command::new("git")
            .arg("-C")
            .arg(&tree)
            .args(["rev-parse", "--abbrev-ref", "HEAD"])
            .output()
            .expect("git answers");
        assert_eq!(String::from_utf8_lossy(&branch.stdout).trim(), "goal-40");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A workspace folder with a note in it and no repository, and its parent;
    /// it is named for the channel it serves.
    fn plain_folder(name: &str) -> (PathBuf, String) {
        let dir = std::env::temp_dir().join(format!("at-board-plain-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let notes = dir.join(CHANNEL);
        std::fs::create_dir_all(&notes).expect("a plain folder");
        std::fs::write(notes.join("idea.md"), "idea\n").expect("a note");
        let folder = notes.display().to_string();
        (dir, folder)
    }

    /// The folder holds what it held, nothing was made beside it, and no
    /// repository was started in it.
    fn left_alone(dir: &std::path::Path, folder: &str) {
        let names = |at: &std::path::Path| {
            let mut names: Vec<String> =
                std::fs::read_dir(at).expect("a folder").map(|entry| entry.expect("an entry").file_name().to_string_lossy().into_owned()).collect();
            names.sort();
            names
        };
        assert_eq!(names(std::path::Path::new(folder)), ["idea.md"]);
        assert_eq!(std::fs::read_to_string(std::path::Path::new(folder).join("idea.md")).expect("the note"), "idea\n");
        let beside = format!("{CHANNEL}-");
        assert!(!names(dir).iter().any(|name| name.starts_with(&beside)), "{:?}", names(dir));
    }

    /// A host whose workspace `w1` is a plain folder, as the runtime shows one:
    /// no checkout, its folder read from its panes.
    async fn plain_host(
        url: &str,
        dir: &std::path::Path,
        panes: Vec<crate::runtime::RuntimePane>,
        tabs: &[(&str, &str)],
    ) -> (Host, Arc<crate::runtime::fake::FakeRuntime>) {
        let agents = panes.iter().filter(|pane| !pane.labels.is_empty()).map(|pane| agent_on(&pane.id, Status::Idle, 1)).collect();
        let mut runtime = crate::runtime::fake::FakeRuntime::new(fleet_with(vec![fake_workspace("w1", CHANNEL, None)], panes, agents));
        for (tab, pane) in tabs {
            runtime = runtime.with_tab(tab, pane);
        }
        let runtime = Arc::new(runtime);
        let host = Host::new(
            runtime.clone(),
            "at-plain".into(),
            "devbox".into(),
            crate::uploads::Uploads::new(dir.join("bin/uploads")),
            Arc::default(),
            Some(Client::for_test(url, PRINCIPAL)),
        );
        host.refresh().await.expect("the fleet");
        (host, runtime)
    }

    #[tokio::test]
    async fn a_goals_lead_and_its_worker_start_in_a_folder_outside_git() {
        let (dir, folder) = plain_folder("start");
        let (host, runtime) = plain_host("http://127.0.0.1:1", &dir, vec![fake_pane("w1:p1", "w1", Some(&folder))], &[("w1:t2", "w1:p2"), ("w1:t3", "w1:p3")]).await;
        let roots = crate::launch::Roots { program: "/opt/redil/redil".into(), state: dir.join("state"), user_home: dir.join("home"), hermes_base: dir.join("hermes") };
        let host = Arc::new(host.with_launch_roots(Some(roots)));
        let terms = at_proto::GoalTerms { done: at_proto::DoneMeans::Report, access: at_proto::Access::Branch, back: None, ask: at_proto::AskWhen::AtBack };
        let codex = crate::agents::Role { harness: "codex".into(), model: None, effort: None };
        let lead = host.start_goal_lead("redil", "40", &codex, None, Some(&terms)).await.expect("the lead is up");
        assert_eq!(lead.folder, folder, "it works in the folder itself");

        let tree = worktree::make(&lead.folder, "codex", std::slice::from_ref(&lead.profile)).await.expect("no tree of its own");
        assert_eq!(tree.path, folder);
        let of = crate::serve::WorkerOf { goal: "40", task: "50", terms: Some(&terms) };
        host.start_worker(&lead.pane, &codex, "redil", &tree, Some(of)).await.expect("the worker is up");

        let calls = runtime.calls();
        let opened: Vec<&String> = calls
            .iter()
            .filter_map(|call| match call {
                Call::CreateTab { cwd: Some(cwd), .. } => Some(cwd),
                _ => None,
            })
            .collect();
        assert_eq!(opened, [&folder, &folder], "{calls:?}");
        let held: Vec<(String, String)> = calls
            .iter()
            .filter_map(|call| match call {
                Call::StartAgent { env, .. } => {
                    let get = |name: &str| env.iter().find(|(key, _)| key == name).map(|(_, value)| value.clone());
                    Some((get("AT_GUARD_BRANCH")?, get("AT_GUARD_WORKTREE")?))
                }
                _ => None,
            })
            .collect();
        assert_eq!(held, [("goal-40".to_owned(), folder.clone()), (tree.branch.clone(), folder.clone())]);
        left_alone(&dir, &folder);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn workers_in_a_folder_outside_git_retire_and_the_folder_stays() {
        let (dir, folder) = plain_folder("retire");
        std::fs::create_dir_all(dir.join("bin")).expect("a folder for the host's own files");
        let vb = crate::testing::logging_vb(&dir.join("bin"), &dir.join("bin/vb.log"));
        let (url, saw) = recording_board(vec![("*", "", 200, r#"{"ok":true}"#)]).await;
        let started = unix_now() - 60;
        let mut lead = fake_pane("w1:p1", "w1", Some(&folder));
        lead.labels.insert(crate::board::PROFILE_LABEL.into(), "hermes-lead".into());
        lead.labels.insert(crate::board::CHANNEL_LABEL.into(), CHANNEL.into());
        lead.labels.insert(goals::GOAL_LABEL.into(), "40".into());
        let worker = |id: &str, profile: &str, goal: &str, driver: bool| {
            let mut pane = fake_pane(id, "w1", Some(&folder));
            pane.parent = Some("w1:p1".into());
            pane.labels.insert(crate::board::CHANNEL_LABEL.into(), CHANNEL.into());
            pane.labels.insert(crate::board::PROFILE_LABEL.into(), profile.into());
            pane.labels.insert(crate::board::STARTED_LABEL.into(), started.to_string());
            pane.labels.insert(goals::GOAL_LABEL.into(), goal.into());
            if driver {
                pane.labels.insert(crate::board::DRIVER_LABEL.into(), "/nowhere.sock".into());
            }
            pane
        };
        let panes = vec![lead, worker("w1:p2", "codex", "41", false), worker("w1:p3", "codex-2", "40", false), worker("w1:p4", "hermes", "40", true)];
        let (host, runtime) = plain_host(&url, &dir, panes, &[]).await;
        let host = Arc::new(host);
        let drivers = Arc::new(crate::board::drivers::Drivers::new(
            crate::board::as_profile::Vb::new(vb.display().to_string(), url.clone()),
            Client::for_test(&url, PRINCIPAL),
            dir.join("bin"),
            PathBuf::from("/opt/redil"),
            None,
        ));
        let glue = Glue::new(Client::for_test(&url, PRINCIPAL), vb, host.directory()).with_drivers(Some(drivers));
        let done: TaskThread = serde_json::from_str(
            r#"{"message":{"id":"51","channel":"redil","text":"t","labels":{"goal":"41"},"task":{"state":"completed","epoch":1}}}"#,
        )
        .expect("task 51");
        let directory = host.directory();
        directory.remember_history(
            "51",
            channels::Seen::of(&done).expect("seen 51"),
            channels::History { closer: Some(format!("{PRINCIPAL}+codex")), finished: Some(started + 30), ask: None, started: None },
        );
        let mut finished = goal_thread("40", "completed");
        let terms = at_proto::GoalTerms { done: at_proto::DoneMeans::Report, access: at_proto::Access::Full, back: None, ask: at_proto::AskWhen::AtBack };
        finished.message.labels.extend(crate::board::terms::labels(&terms));
        directory.put(CHANNEL, vec![finished, goal_thread("41", "ready"), done]);

        let mut bell = Doorbell::default();
        let terminals = glue.terminals(&host, PRINCIPAL, &mut bell).await.expect("terminals");

        let part: TaskThread = serde_json::from_str(
            r#"{"message":{"id":"52","channel":"redil","text":"t","labels":{"goal":"40"},"task":{"state":"completed","epoch":1,"result":"wrote deadbeef1"}}}"#,
        )
        .expect("task 52");
        let running = directory.tasks(CHANNEL);
        directory.put(CHANNEL, vec![goal_thread("40", "ready"), part]);
        glue.settle_goals(&terminals).await;
        assert!(!lock(&saw).iter().any(|line| line.starts_with("POST")), "with no main to check, the goal is its lead's to complete");
        directory.put(CHANNEL, running);

        glue.write_receipts(&host).await;
        let receipts = lock(&saw).iter().filter(|line| line.starts_with("POST /messages/40/labels")).count();
        assert_eq!(receipts, 1, "the finished goal still gets its receipt");

        glue.retire(&host, &terminals, &BTreeSet::new()).await;
        glue.end_goals(&host, &terminals, &BTreeSet::new()).await;
        glue.sweep(&terminals).await;
        let calls = runtime.calls();
        for pane in ["w1:p2", "w1:p3", "w1:p4"] {
            assert!(calls.contains(&Call::ClosePane(pane.into())), "{pane} ends: {calls:?}");
        }
        left_alone(&dir, &folder);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_goal_sent_without_terms_gets_a_lead_that_starts_as_before() {
        let (host, runtime) = goal_host("http://127.0.0.1:1", &[("w1:t2", "w1:p2")]).await;
        host.start_goal_lead("redil", "40", &crate::agents::Role { harness: "codex".into(), model: None, effort: None }, None, None).await.expect("the lead is up");
        let started = runtime.calls().into_iter().find_map(|call| match call {
            Call::StartAgent { args, env, .. } => Some((args, env)),
            _ => None,
        });
        assert_eq!(started, Some((vec!["--approve-for-me".to_owned()], Vec::new())));
    }

    #[tokio::test]
    async fn a_restarted_host_rings_a_goals_lead_that_never_claimed_it_again() {
        let ready = r#"{"tasks":[{"message":{"id":"40","channel":"redil","text":"goal","labels":{"goal":"40"},"task":{"state":"ready","for":"local:user:ada+codex"}},"replies":0}]}"#;
        let (url, _) = recording_board(vec![("GET", "/tasks", 200, ready)]).await;
        let (host, runtime) = goal_host(&url, &[("w1:t2", "w1:p2")]).await;
        host.start_goal_lead("redil", "40", &crate::agents::Role { harness: "codex".into(), model: None, effort: None }, None, None).await.expect("the lead is up");
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut bell = Doorbell::new();
        glue.catch_up(&host, "local:user:ada", &mut bell).await;
        let typed: Vec<String> = runtime
            .calls()
            .into_iter()
            .filter_map(|call| match call {
                Call::Prompt { pane, text } | Call::TypeRaw { pane, text } if pane == "w1:p2" => Some(text),
                _ => None,
            })
            .collect();
        assert!(
            typed.iter().any(|text| text.starts_with("You are board profile codex.") && text.contains("you lead goal #40")),
            "{typed:?}"
        );
    }

    #[tokio::test]
    async fn a_second_delivery_of_a_goals_post_leaves_the_goal_as_it_is() {
        let (url, saw) = recording_board(vec![
            (
                "GET",
                "/messages/25",
                200,
                r#"{"message":{"id":"25","channel":"redil","text":"g","labels":{"goal":"25"},"task":{"state":"claimed"}},"replies":[]}"#,
            ),
            ("POST", "/messages/25/labels", 200, r#"{"ok":true}"#),
            ("POST", "/tasks", 409, r#"{"error":{"code":"already_a_task","message":"a task already"}}"#),
        ])
        .await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new());
        glue.open_goal("25", "redil").await;
        let writes: Vec<String> = lock(&saw).iter().filter(|line| line.starts_with("POST")).cloned().collect();
        assert_eq!(writes, Vec::<String>::new(), "a running goal keeps its label");
    }

    #[tokio::test]
    async fn a_goal_lead_that_took_a_turn_since_the_pass_read_it_is_not_closed() {
        let dir = std::env::temp_dir().join(format!("at-board-turned-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        checkout(&dir);
        let (url, _) = recording_board(with_goal_reads()).await;
        let directory = channels::Shared::new();
        directory.put("redil", vec![goal_thread("40", "completed")]);
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory);
        let mut lead = goal_terminals().remove(1);
        lead.pane = "w1:p1".into();
        lead.cwd = Some(dir.to_string_lossy().into_owned());

        let (host, runtime) = goal_host(&url, &[]).await;
        runtime.set_agent(agent_on("w1:p1", Status::Working, 2));
        glue.end_goals(&host, &[lead.clone()], &BTreeSet::new()).await;
        assert!(!runtime.calls().iter().any(|call| matches!(call, Call::ClosePane(_))), "a turn started in between");

        let (host, runtime) = goal_host(&url, &[]).await;
        runtime.set_agent(agent_on("w1:p1", Status::Idle, 2));
        glue.end_goals(&host, &[lead.clone()], &BTreeSet::new()).await;
        assert!(!runtime.calls().iter().any(|call| matches!(call, Call::ClosePane(_))), "idle again, but after a turn the pass never saw");

        let (host, runtime) = goal_host(&url, &[]).await;
        runtime.set_agent(agent_on("w1:p1", Status::Idle, 1));
        glue.end_goals(&host, &[lead], &BTreeSet::new()).await;
        assert!(runtime.calls().iter().any(|call| matches!(call, Call::ClosePane(pane) if pane == "w1:p1")), "the same idle stretch");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_finished_goals_lead_is_closed_after_a_rung_turn_nobody_saw() {
        let dir = std::env::temp_dir().join(format!("at-board-unseen-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        checkout(&dir);
        let (url, _) = recording_board(with_goal_reads()).await;
        let directory = channels::Shared::new();
        directory.put("redil", vec![goal_thread("40", "completed")]);
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory);
        let mut lead = goal_terminals().remove(1);
        lead.pane = "w1:p1".into();
        lead.cwd = Some(dir.to_string_lossy().into_owned());
        let mut bell = Doorbell::new();
        let done = Note::done("41", "redil", "claude-24", Some("40"));
        assert!(bell.note(done, std::slice::from_ref(&lead)).is_some());

        lead.since = 2;
        let (host, runtime) = goal_host(&url, &[]).await;
        runtime.set_agent(agent_on("w1:p1", Status::Idle, 2));
        bell.observe(std::slice::from_ref(&lead));
        glue.end_goals(&host, &[lead], &bell.owed()).await;
        assert!(runtime.calls().iter().any(|call| matches!(call, Call::ClosePane(pane) if pane == "w1:p1")));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_new_leads_first_ring_waits_for_a_pass_that_sees_the_lead() {
        let (url, _) = recording_board(with_goal_reads()).await;
        let (host, _) = goal_host(&url, &[]).await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        lock(&glue.goals).opened.push((
            "hermes-2".into(),
            "You are board profile hermes-2.".into(),
            Note::Opened { goal: "40".into(), channel: "redil".into(), terms: None },
        ));
        glue.ring_opened(&host, &mut Doorbell::new(), &[]).await;
        assert_eq!(lock(&glue.goals).opened.len(), 1, "a pass whose fleet read failed keeps it");
        glue.ring_opened(&host, &mut Doorbell::new(), &goal_terminals()).await;
        assert!(lock(&glue.goals).opened.is_empty(), "a pass that sees the lead rings it");
    }

    #[tokio::test]
    async fn a_restarted_host_rings_a_bound_goal_lead_its_goal_was_never_kept_for() {
        let ready = r#"{"tasks":[{"message":{"id":"40","channel":"redil","text":"goal","labels":{"goal":"40"},"task":{"state":"ready"}},"replies":0}]}"#;
        let (url, _) = recording_board(vec![("GET", "/tasks", 200, ready), ("*", "", 200, r#"{"ok":true}"#)]).await;
        let (host, runtime) = goal_host(&url, &[("w1:t2", "w1:p2")]).await;
        host.start_goal_lead("redil", "40", &crate::agents::Role { harness: "codex".into(), model: None, effort: None }, None, None).await.expect("the lead is up");
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        glue.catch_up(&host, "local:user:ada", &mut Doorbell::new()).await;
        let typed: Vec<String> = runtime
            .calls()
            .into_iter()
            .filter_map(|call| match call {
                Call::Prompt { pane, text } | Call::TypeRaw { pane, text } if pane == "w1:p2" => Some(text),
                _ => None,
            })
            .collect();
        assert!(typed.iter().any(|text| text.contains("you lead goal #40")), "the host died before keeping the goal for it: {typed:?}");
    }

    fn kept_cursor(name: &str, cursor: Option<&str>) -> (PathBuf, crate::board::cursor::Cursor) {
        let dir = std::env::temp_dir().join(format!("at-board-start-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let kept = crate::board::cursor::Cursor::at(dir.join("board-cursor"));
        if let Some(cursor) = cursor {
            kept.save(cursor).expect("kept");
        }
        (dir, kept)
    }

    const POSTED_25: &str = r#"{"cursor":"260","type":"message.posted","payload":{"channel":"redil","text":"while down","re":null,"by":{"actor":"local:user:ada","principal":"local:user:ada","profile":null}},"message":{"id":"25","channel":"redil","text":"while down","re":null,"by":{"actor":"local:user:ada","principal":"local:user:ada","profile":null}}}"#;

    #[tokio::test]
    async fn a_restarted_host_reads_on_from_its_kept_cursor_and_a_new_one_starts_at_the_head() {
        let page = Box::leak(format!(r#"{{"events":[{POSTED_25}],"cursor":"288"}}"#).into_boxed_str());
        let (url, saw) = recording_board(vec![
            ("GET", "/events?wait=0", 200, r#"{"events":[],"cursor":"288"}"#),
            ("GET", "/events?wait=0&after=250", 200, page),
        ])
        .await;
        let (dir, kept) = kept_cursor("resume", Some("250"));
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new()).with_cursor(Some(kept));
        let (after, missed) = glue.start_point().await;
        assert_eq!(after.as_deref(), Some("288"));
        assert_eq!(missed.iter().map(|event| event.cursor.as_str()).collect::<Vec<_>>(), ["260"], "the post made while it was down");
        assert_eq!(goal_post(&missed[0], "local:user:ada"), Some(("25".to_owned(), "redil".to_owned())));

        let (fresh_dir, none) = kept_cursor("fresh", None);
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new()).with_cursor(Some(none));
        lock(&saw).clear();
        let (after, missed) = glue.start_point().await;
        assert_eq!((after.as_deref(), missed.len()), (Some("288"), 0), "no kept cursor: the head, so the first start replays nothing");
        assert_eq!(*lock(&saw), ["GET /events"], "nothing read from before the head");
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&fresh_dir);
    }

    #[tokio::test]
    async fn a_gap_longer_than_a_page_reads_one_page_and_goes_on_from_the_head() {
        let page = Box::leak(format!(r#"{{"events":[{POSTED_25}],"cursor":"300"}}"#).into_boxed_str());
        let (url, _) = recording_board(vec![
            ("GET", "/events?wait=0", 200, r#"{"events":[],"cursor":"900"}"#),
            ("GET", "/events?wait=0&after=100", 200, page),
        ])
        .await;
        let (dir, kept) = kept_cursor("gap", Some("100"));
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new()).with_cursor(Some(kept));
        let (after, missed) = glue.start_point().await;
        assert_eq!((after.as_deref(), missed.len()), (Some("900"), 1), "one page handled, the rest of the gap skipped");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn the_tail_hands_over_the_missed_page_then_each_page_and_its_cursor_after_its_events() {
        let page = Box::leak(format!(r#"{{"events":[{}],"cursor":"301"}}"#, POSTED_25.replace(r#""cursor":"260""#, r#""cursor":"300""#)).into_boxed_str());
        let (url, _) = recording_board(vec![("GET", "/events", 200, page)]).await;
        let missed: Event = serde_json::from_str(POSTED_25).expect("an event");
        let (sender, mut feed) = mpsc::channel(8);
        let tail = tokio::spawn(tail(Client::for_test(&url, "local:user:ada"), Some("288".into()), vec![missed], sender));
        let mut seen = Vec::new();
        for _ in 0..3 {
            match feed.recv().await.expect("the tail") {
                Fed::Event(event) => seen.push(format!("event {}", event.cursor)),
                Fed::Page(cursor) => seen.push(format!("page {cursor}")),
            }
        }
        tail.abort();
        assert_eq!(seen, ["event 260", "event 300", "page 301"]);

        let (dir, kept) = kept_cursor("keep", None);
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), channels::Shared::new()).with_cursor(Some(kept.clone()));
        glue.keep_cursor("301");
        assert_eq!(kept.load().as_deref(), Some("301"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    const HELD_289: &str = r#"{"tasks":[{"message":{"id":"289","channel":"redil","text":"fixes","task":{"state":"claimed","epoch":1,"claim":{"actor":"local:user:ada+hermes-3","until":"2026-11-23T12:00:00.000Z"}}},"replies":0}]}"#;

    /// A channel's lead in w1:p1 and its worker hermes-3 in w1:p2, which holds
    /// task #289, on a board at `url`.
    async fn stuck_team(url: &str, worker: Status) -> (Arc<Host>, Arc<crate::runtime::fake::FakeRuntime>) {
        let mut lead = fake_pane("w1:p1", "w1", Some(CHECKOUT));
        lead.labels = [(crate::board::PROFILE_LABEL.to_owned(), "hermes".to_owned()), (crate::board::CHANNEL_LABEL.to_owned(), "redil".to_owned())].into();
        let mut worker_pane = fake_pane("w1:p2", "w1", Some(CHECKOUT));
        worker_pane.parent = Some("w1:p1".into());
        worker_pane.labels = [(crate::board::PROFILE_LABEL.to_owned(), "hermes-3".to_owned()), (crate::board::CHANNEL_LABEL.to_owned(), "redil".to_owned())].into();
        let fleet = fleet_with(
            vec![fake_workspace("w1", "redil", Some((CHECKOUT, false)))],
            vec![lead, worker_pane],
            vec![agent_on("w1:p1", Status::Idle, 1), agent_on("w1:p2", worker, 4)],
        );
        let runtime = Arc::new(crate::runtime::fake::FakeRuntime::new(fleet));
        let host = Arc::new(Host::new(
            runtime.clone(),
            "at-hh".into(),
            "devbox".into(),
            crate::uploads::Uploads::new(std::env::temp_dir().join("at-hh-test-uploads")),
            Arc::default(),
            Some(Client::for_test(url, "local:user:ada")),
        ));
        host.refresh().await.expect("the fleet");
        (host, runtime)
    }

    pub(crate) fn typed_into(runtime: &crate::runtime::fake::FakeRuntime, into: &str) -> Vec<String> {
        runtime
            .calls()
            .into_iter()
            .filter_map(|call| match call {
                Call::Prompt { pane, text } | Call::TypeRaw { pane, text } if pane == into => Some(text),
                _ => None,
            })
            .collect()
    }

    fn mark_on(runtime: &crate::runtime::fake::FakeRuntime, pane: &str) -> Option<String> {
        let fleet = runtime.fleet_now();
        fleet.panes.iter().find(|candidate| candidate.id == pane)?.labels.get(&crate::board::stuck::mark_key("289")).cloned()
    }

    pub(crate) fn you(text: &str) -> at_proto::Turn {
        at_proto::Turn::You { text: text.into(), at: None, answered: false, queued: false, media: Vec::new() }
    }

    #[tokio::test]
    async fn a_notice_the_lead_never_records_stays_owed_and_is_typed_again_after_a_backoff() {
        use crate::board::took::{BACKOFF, PATIENCE};
        let (host, runtime) = stuck_team("http://127.0.0.1:9/api/board", Status::Working).await;
        host.give_transcript("w1:p1", Vec::new());
        let glue = Glue::new(Client::for_test("http://127.0.0.1:9/api/board", "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut bell = Doorbell::new();
        let idle = lead_of_40("w1:p1", Status::Idle);
        let notice = host.notices().add(direct_draft("redil", "40"));
        let state = || host.notices().get(&notice.id).map(|notice| notice.state);
        let start = unix_now();
        let missed = start + PATIENCE as i64 + 5;

        glue.tell_leads(&host, &mut bell, &idle).await;
        glue.settle_told(&host, &mut bell, &idle, start).await;
        glue.settle_told(&host, &mut bell, &idle, missed).await;
        glue.settle_told(&host, &mut bell, &idle, missed + BACKOFF as i64 - 1).await;
        assert_eq!((typed_into(&runtime, "w1:p1").len(), state()), (1, Some(NoticeState::Telling)));

        glue.settle_told(&host, &mut bell, &idle, missed + BACKOFF as i64).await;
        let typed = typed_into(&runtime, "w1:p1");
        assert_eq!(typed.len(), 2, "{typed:?}");
        assert_eq!(typed[0], typed[1]);

        host.give_transcript("w1:p1", vec![you(&typed[1])]);
        glue.settle_told(&host, &mut bell, &idle, unix_now()).await;
        assert_eq!((typed_into(&runtime, "w1:p1").len(), state()), (2, Some(NoticeState::Told)));
    }

    #[tokio::test]
    async fn a_notice_the_lead_already_has_is_told_without_typing_it() {
        let (host, runtime) = stuck_team("http://127.0.0.1:9/api/board", Status::Working).await;
        let glue = Glue::new(Client::for_test("http://127.0.0.1:9/api/board", "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut bell = Doorbell::new();
        let notice = host.notices().add(direct_draft("redil", "40"));
        host.give_transcript("w1:p1", vec![you(&Note::direct(&notice).line())]);
        glue.tell_leads(&host, &mut bell, &lead_of_40("w1:p1", Status::Idle)).await;
        assert_eq!(typed_into(&runtime, "w1:p1"), Vec::<String>::new());
        assert_eq!(host.notices().get(&notice.id).map(|notice| notice.state), Some(NoticeState::Told));
    }

    fn direct_draft(channel: &str, goal: &str) -> direct::Draft {
        direct::Draft {
            at: 1_796_206_380,
            heard: direct::Heard { channel: channel.into(), goal: goal.into(), task: "42".into(), lead: None },
            worker: at_proto::PaneId("w1:p2".into()),
            profile: "hermes-3".into(),
            name: "hermes 02".into(),
            text: "use sqlite, not postgres".into(),
            with_files: None,
            lead_name: None,
        }
    }

    pub(crate) fn lead_of_40(pane: &str, status: Status) -> Vec<Terminal> {
        vec![Terminal { goal: Some("40".into()), kind: Some("hermes".into()), status, ..Terminal::test(pane, "hermes") }]
    }

    #[tokio::test]
    async fn a_busy_lead_hears_of_a_direct_message_once_it_is_idle_and_the_phone_is_told() {
        let (host, runtime) = stuck_team("http://127.0.0.1:9/api/board", Status::Working).await;
        let glue = Glue::new(Client::for_test("http://127.0.0.1:9/api/board", "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut events = host.subscribe();
        let mut bell = Doorbell::new();
        let notice = host.notices().add(direct_draft("redil", "40"));

        glue.tell_leads(&host, &mut bell, &lead_of_40("w1:p1", Status::Working)).await;
        assert_eq!(typed_into(&runtime, "w1:p1"), Vec::<String>::new(), "mid-turn");
        assert_eq!(host.notices().get(&notice.id).map(|notice| notice.state), Some(NoticeState::Telling));

        for ring in bell.observe(&lead_of_40("w1:p1", Status::Idle)) {
            glue.deliver(&host, &mut bell, ring).await;
        }
        glue.tell_leads(&host, &mut bell, &lead_of_40("w1:p1", Status::Idle)).await;
        assert_eq!(host.notices().get(&notice.id).map(|notice| notice.state), Some(NoticeState::Telling), "typed, not yet seen taken");
        runtime.set_agent(agent_on("w1:p1", Status::Working, 2));
        glue.settle_told(&host, &mut bell, &lead_of_40("w1:p1", Status::Working), unix_now()).await;
        let typed = typed_into(&runtime, "w1:p1");
        assert_eq!(
            typed,
            ["board: a notice for you, the lead of goal #40 in channel redil: at 2026-12-02 10:13 UTC the person wrote to hermes-3 directly, while it holds task #42. hermes-3 already has the message. Their words in full: \"use sqlite, not postgres\". Treat them as a new instruction from the person for task #42, and replan if they conflict with your plan. This is not a task or a question: there is nothing to claim or answer"],
        );
        assert_eq!(typed_into(&runtime, "w1:p2"), Vec::<String>::new(), "the worker is told nothing more");
        let told = std::iter::from_fn(|| events.try_recv().ok()).find_map(|message| match message {
            ServerMsg::LeadNotice(notice) => Some(notice),
            _ => None,
        });
        assert_eq!(told.map(|notice| (notice.state, notice.lead)), Some((NoticeState::Told, Some(at_proto::PaneId("w1:p1".into())))));
    }

    #[tokio::test]
    async fn a_direct_message_no_lead_can_hear_fails_and_can_be_tried_again() {
        let (host, runtime) = stuck_team("http://127.0.0.1:9/api/board", Status::Working).await;
        let glue = Glue::new(Client::for_test("http://127.0.0.1:9/api/board", "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut bell = Doorbell::new();
        let state = |id: &str| host.notices().get(id).map(|notice| notice.state);
        let failed = |id: &str| matches!(state(id), Some(NoticeState::Failed { .. }));

        let gone = host.notices().add(direct_draft("redil", "40"));
        glue.tell_leads(&host, &mut bell, &lead_of_40("w1:p9", Status::Idle)).await;
        assert!(failed(&gone.id), "an idle lead that did not take the line: {:?}", state(&gone.id));

        host.notices().again(&gone.id).expect("it failed");
        glue.tell_leads(&host, &mut bell, &lead_of_40("w1:p1", Status::Idle)).await;
        assert_eq!(typed_into(&runtime, "w1:p1").len(), 1);
        host.give_transcript("w1:p1", vec![you(&typed_into(&runtime, "w1:p1")[0])]);
        glue.settle_told(&host, &mut bell, &lead_of_40("w1:p1", Status::Idle), unix_now()).await;
        assert_eq!(state(&gone.id), Some(NoticeState::Told));

        let unstarted = host.notices().add(direct_draft("redil", "41"));
        glue.tell_leads(&host, &mut bell, &[]).await;
        assert_eq!(state(&unstarted.id), Some(NoticeState::Telling), "its lead may still start");
        lock(&glue.goals).gave_up.insert("41".into());
        glue.tell_leads(&host, &mut bell, &[]).await;
        assert!(failed(&unstarted.id));

        let over = host.notices().add(direct_draft("redil", "40"));
        glue.tell_leads(&host, &mut bell, &lead_of_40("w1:p1", Status::Working)).await;
        let done = serde_json::from_str(r#"{"message":{"id":"40","channel":"redil","text":"g","labels":{"goal":"40"},"task":{"state":"completed"}},"replies":0}"#).expect("a goal");
        host.directory().put("redil", vec![done]);
        glue.tell_leads(&host, &mut bell, &lead_of_40("w1:p1", Status::Working)).await;
        assert!(failed(&over.id));
        assert!(bell.observe(&lead_of_40("w1:p1", Status::Idle)).is_empty(), "nothing is left to type");
    }

    #[tokio::test]
    async fn an_idle_claimant_is_nudged_once_and_its_lead_hears_with_its_screen_when_it_stays_quiet() {
        use crate::board::stuck::STUCK;
        let (url, _) = recording_board(vec![("GET", "/tasks", 200, HELD_289)]).await;
        let (host, runtime) = stuck_team(&url, Status::Done).await;
        runtime.set_screen(
            "w1:p2",
            "● Fixes are done.\nexport GH_TOKEN=abc123\n\n\u{1b}[2mShould I go ahead with the commit and the push?\n ─ ready │ opus 5.5 │ 41.3k/1M │ 9m 59s\n atmedia ❯\n",
        );
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut bell = Doorbell::new();
        let start = 1_795_400_000;

        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, start).await;
        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, start + STUCK - 60).await;
        assert_eq!(typed_into(&runtime, "w1:p2"), Vec::<String>::new(), "not before {STUCK} s");

        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, start + STUCK).await;
        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, start + STUCK + 60).await;
        let nudges = typed_into(&runtime, "w1:p2");
        assert_eq!(nudges.len(), 1, "exactly one: {nudges:?}");
        assert_eq!(
            nudges[0],
            "board: you hold task #289 and have been idle for 15 min; finish and complete it, or ask with vb tasks block 289 \"<question>\""
        );
        assert_eq!(mark_on(&runtime, "w1:p2"), Some(format!("nudged 1 {}", start + STUCK)));

        // The host restarts: a new glue and watch over the same terminals.
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut bell = Doorbell::new();
        let restarted = start + STUCK + 120;
        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, restarted).await;
        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, restarted + STUCK - 1).await;
        assert_eq!(typed_into(&runtime, "w1:p2").len(), 1, "a restart does not nudge twice");
        assert_eq!(typed_into(&runtime, "w1:p1"), Vec::<String>::new());

        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, restarted + STUCK).await;
        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, restarted + 3 * STUCK).await;
        let lead = typed_into(&runtime, "w1:p1");
        assert_eq!(lead.len(), 1, "the lead hears once: {lead:?}");
        assert!(lead[0].starts_with("board: hermes 02 holds task #289 in channel redil and has been idle for 15 min"), "named as the app numbers it: {}", lead[0]);
        assert!(
            lead[0].contains("Its screen ends: ● Fixes are done. | Should I go ahead with the commit and the push?. Answer it in the thread with vb reply 289"),
            "{}",
            lead[0]
        );
        assert_eq!(mark_on(&runtime, "w1:p2"), Some(format!("escalated 1 {}", restarted + STUCK)));
        assert_eq!(typed_into(&runtime, "w1:p2").len(), 1, "the worker is not nudged again while its lead has it");
    }

    async fn nudged_after_a_stretch(url: &str, host: &Arc<Host>) {
        use crate::board::stuck::STUCK;
        let glue = Glue::new(Client::for_test(url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut bell = Doorbell::new();
        glue.watch_claimants_at(host, "local:user:ada", &mut bell, 0).await;
        glue.watch_claimants_at(host, "local:user:ada", &mut bell, STUCK).await;
    }

    #[tokio::test]
    async fn no_nudge_lands_on_a_running_turn_a_draft_or_a_pane_the_host_cannot_read() {
        let (url, _) = recording_board(vec![("GET", "/tasks", 200, HELD_289)]).await;
        for (name, screen) in [
            ("a running turn the last read missed", include_str!("../../../hermes/tests/fixtures/tui/composer-working.txt")),
            ("the person typing", include_str!("../../../hermes/tests/fixtures/tui/composer-held.txt")),
        ] {
            let (host, runtime) = stuck_team(&url, Status::Done).await;
            runtime.set_screen("w1:p2", screen);
            nudged_after_a_stretch(&url, &host).await;
            assert_eq!(typed_into(&runtime, "w1:p2"), Vec::<String>::new(), "{name}");
            assert_eq!(mark_on(&runtime, "w1:p2"), None, "{name}: nothing said, nothing marked");
        }

        let (host, runtime) = stuck_team(&url, Status::Done).await;
        runtime.set_screen("w1:p2", include_str!("../../../hermes/tests/fixtures/tui/composer-empty.txt"));
        nudged_after_a_stretch(&url, &host).await;
        assert_eq!(typed_into(&runtime, "w1:p2").len(), 1, "an empty Hermes composer at rest takes the nudge");

        let (host, runtime) = stuck_team(&url, Status::Done).await;
        let mut unknown = agent_on("w1:p2", Status::Idle, 4);
        unknown.kind = Some("aider".into());
        runtime.set_agent(unknown);
        host.refresh().await.expect("the fleet");
        nudged_after_a_stretch(&url, &host).await;
        assert_eq!(typed_into(&runtime, "w1:p2"), Vec::<String>::new(), "no adapter: its status was never read");
    }

    #[tokio::test]
    async fn a_mark_whose_claim_is_gone_is_cleared_on_the_next_pass() {
        let (url, _) = recording_board(vec![("GET", "/tasks", 200, r#"{"tasks":[]}"#)]).await;
        let (host, runtime) = stuck_team(&url, Status::Done).await;
        let old = crate::board::stuck::Mark { said: crate::board::stuck::Said::Escalated, epoch: 1, at: 5 }.value();
        runtime.label("w1:p2", &[(crate::board::stuck::mark_key("289").as_str(), old.as_str())]).await.expect("marked");
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        glue.watch_claimants_at(&host, "local:user:ada", &mut Doorbell::new(), 100).await;
        assert_eq!(mark_on(&runtime, "w1:p2").as_deref(), Some(""), "completed or held: the next claim starts clean");
    }

    const HELD_40: &str = r#"{"tasks":[{"message":{"id":"40","channel":"redil","text":"g","task":{"state":"claimed","epoch":1,"claim":{"actor":"local:user:ada+hermes","until":"2026-11-23T12:00:00.000Z"}}},"replies":1}]}"#;
    const READ_BACK_WAITS: &str = r#"{"message":{"id":"40","channel":"redil","text":"g","labels":{"goal":"40","terms.done":"pr","terms.access":"branch"},"task":{"state":"claimed"}},"replies":[{"id":"55","channel":"redil","text":"I will","re":"40","labels":{"goal.readback":"1"},"by":{"actor":"local:user:ada+hermes","principal":"local:user:ada","profile":"hermes"}}]}"#;
    const AGREED: &str = r#"{"message":{"id":"40","channel":"redil","text":"g","labels":{"goal":"40","terms.done":"pr","terms.access":"branch","goal.agreed":"55@1795400000"},"task":{"state":"claimed"}},"replies":[{"id":"55","channel":"redil","text":"I will","re":"40","labels":{"goal.readback":"1"},"by":{"actor":"local:user:ada+hermes","principal":"local:user:ada","profile":"hermes"}}]}"#;

    /// The lines typed into goal #40's lead over two idle stretches, with its
    /// thread as `detail` and the goal `settling` or not.
    async fn nudges_of_a_goals_lead(detail: &'static str, settling: bool) -> Vec<String> {
        use crate::board::stuck::STUCK;
        let (url, _) = recording_board(vec![("GET", "/tasks", 200, HELD_40), ("GET", "/messages/40", 200, detail)]).await;
        let (host, runtime) = stuck_team(&url, Status::Done).await;
        runtime.label("w1:p1", &[(goals::GOAL_LABEL, "40")]).await.expect("labelled");
        runtime.label("w1:p2", &[(goals::GOAL_LABEL, "40")]).await.expect("labelled");
        host.refresh().await.expect("the fleet");
        let directory = host.directory();
        directory.put("redil", vec![goal_thread("40", "claimed")]);
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), directory);
        if settling {
            lock(&glue.goals).settling.insert("40".into());
        }
        let mut bell = Doorbell::new();
        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, 0).await;
        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, STUCK).await;
        typed_into(&runtime, "w1:p1")
    }

    #[tokio::test]
    async fn a_goals_lead_waiting_on_looks_right_or_on_the_host_is_not_nudged() {
        assert_eq!(nudges_of_a_goals_lead(READ_BACK_WAITS, false).await, Vec::<String>::new(), "the person has not said Looks right");
        assert_eq!(nudges_of_a_goals_lead(AGREED, true).await, Vec::<String>::new(), "the goal settled: the host completes it");
        let nudged = nudges_of_a_goals_lead(AGREED, false).await;
        assert!(matches!(nudged.as_slice(), [line] if line.starts_with("board: you hold task #40")), "{nudged:?}");
    }

    #[test]
    fn a_goal_waits_on_its_open_tasks_and_on_a_cache_that_has_not_read_it() {
        let directory = crate::board::channels::Shared::new();
        let open: crate::board::client::TaskThread = serde_json::from_str(
            r#"{"message":{"id":"41","channel":"redil","text":"t","labels":{"goal":"40"},"task":{"state":"claimed"}}}"#,
        )
        .expect("a task");
        directory.put("redil", vec![goal_thread("40", "claimed"), open, goal_thread("42", "claimed")]);
        let glue = Glue::new(Client::for_test("http://127.0.0.1:9", "local:user:ada"), PathBuf::from("vb"), directory);
        let mut terminals = goal_terminals();
        terminals[2].goal = Some("44".into());
        let unfinished = glue.unfinished_goals(&terminals);
        assert!(unfinished.contains("40"), "task #41 is still open");
        assert!(!unfinished.contains("42"), "nothing open in goal 42");
        assert!(unfinished.contains("44"), "a goal the cache has not read is not known to be done");
    }

    #[tokio::test]
    async fn a_working_claimant_and_a_claimant_with_no_claim_are_never_nudged() {
        use crate::board::stuck::STUCK;
        let (url, _) = recording_board(vec![("GET", "/tasks", 200, HELD_289)]).await;
        let (host, runtime) = stuck_team(&url, Status::Working).await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut bell = Doorbell::new();
        for minute in 0..=40 {
            glue.watch_claimants_at(&host, "local:user:ada", &mut bell, minute * 60).await;
        }
        assert_eq!(typed_into(&runtime, "w1:p2"), Vec::<String>::new(), "working, its own renewals or not");

        let (url, _) = recording_board(vec![("GET", "/tasks", 200, r#"{"tasks":[]}"#)]).await;
        let (host, runtime) = stuck_team(&url, Status::Done).await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("vb"), host.directory());
        let mut bell = Doorbell::new();
        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, 0).await;
        glue.watch_claimants_at(&host, "local:user:ada", &mut bell, 3 * STUCK).await;
        assert_eq!(typed_into(&runtime, "w1:p2"), Vec::<String>::new(), "completed or on hold: the board shows no claim");
    }

    #[test]
    fn a_hermes_worker_that_reports_no_status_is_still_read_idle_from_its_screen() {
        use crate::runtime::core::hc;
        // As herdr-core lists a Hermes terminal on devbox (`hc get t16`,
        // 2026-11-23): no 7501 status, `reported: false`, an `agent` label.
        let hermes: hc::Terminal = serde_json::from_value(serde_json::json!({
            "address": "t16", "cwd": CHECKOUT, "state": "live", "argv": ["/bin/bash"], "cols": 200, "rows": 50,
            "created_ms": 1_795_390_014_725_u64, "reported": false, "turn": 0,
            "foreground": { "name": "python3", "argv": ["python3"], "cwd": CHECKOUT },
            "labels": { "agent": "hermes", "board": "hermes-3", "channel": "redil" }
        }))
        .expect("a core terminal");
        let derived: BTreeMap<String, hc::Derived> =
            [("t16".to_owned(), hc::Derived { word: Status::Done, since_ms: 1_795_400_000_000, turn: 1 })].into();
        let terminals = bound(&hc::fleet_of(&[hermes], &derived), "http://127.0.0.1:4291/api/board", "local:user:ada");
        assert_eq!(terminals.len(), 1);
        assert_eq!((terminals[0].status, terminals[0].ready), (Status::Done, true), "the host's screen read, not 7501");
        let mut watch = crate::board::stuck::Watch::new();
        watch.observe(&terminals, 0);
        let claims = [Claimed { task: "289".into(), epoch: 1, actor: "local:user:ada+hermes-3".into(), until: 0 }];
        let acts = crate::board::stuck::due(&terminals, &claims, &BTreeMap::new(), &BTreeSet::new(), &watch, crate::board::stuck::STUCK);
        assert!(matches!(acts.as_slice(), [crate::board::stuck::Act::Nudge { pane, .. }] if pane == "t16"), "{acts:?}");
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

    /// A lead of goal 40, mid-turn, in a real checkout; a host whose runtime
    /// opens `tabs`; driver workers whose sockets and `vb` log are in `dir`.
    struct Rig {
        dir: PathBuf,
        repo: String,
        log: PathBuf,
        host: Arc<Host>,
        runtime: Arc<crate::runtime::fake::FakeRuntime>,
        drivers: Arc<crate::board::drivers::Drivers>,
        glue: Glue,
        url: String,
    }

    const PRINCIPAL: &str = "local:user:ada";
    const CHANNEL: &str = "redil";

    impl Rig {
        async fn new(name: &str, tabs: &[(&str, &str)]) -> Self {
            Self::led(name, tabs, "40").await
        }

        /// A rig whose lead leads `goal`.
        async fn led(name: &str, tabs: &[(&str, &str)], goal: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("gd-{}-{name}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            let repo_dir = dir.join("repo");
            checkout(&repo_dir);
            let repo = repo_dir.display().to_string();
            let log = dir.join("vb.log");
            let vb = crate::testing::logging_vb(&dir, &log);
            let (url, _) = recording_board(vec![
                ("GET", "/messages/50", 200, r#"{"message":{"id":"50","channel":"redil","text":"slow","labels":{"goal":"40"},"task":{"state":"ready"}},"replies":[]}"#),
                ("GET", "/messages/51", 200, r#"{"message":{"id":"51","channel":"redil","text":"slow","labels":{"goal":"40"},"task":{"state":"ready"}},"replies":[]}"#),
                // Goal #40 was sent without terms, so its workers may run headless.
                ("GET", "/messages/40", 200, r#"{"message":{"id":"40","channel":"redil","text":"g","labels":{"goal":"40"}},"replies":[]}"#),
                // Goal #44 was sent with full access: its workers run headless under the preset.
                ("GET", "/messages/44", 200, r#"{"message":{"id":"44","channel":"redil","text":"g","labels":{"goal":"44","terms.done":"pr","terms.access":"full","terms.ask":"at_back"}},"replies":[]}"#),
                // Goal #45 asks before every command: its workers stay terminals.
                ("GET", "/messages/45", 200, r#"{"message":{"id":"45","channel":"redil","text":"g","labels":{"goal":"45","terms.done":"pr","terms.access":"ask","terms.ask":"at_back"}},"replies":[]}"#),
                // Goal #46 has branch access: its workers run headless under the branch preset.
                ("GET", "/messages/46", 200, r#"{"message":{"id":"46","channel":"redil","text":"g","labels":{"goal":"46","terms.done":"pr","terms.access":"branch","terms.ask":"at_back"}},"replies":[]}"#),
            ])
            .await;
            let mut lead = fake_pane("w1:p1", "w1", Some(&repo));
            lead.labels.insert(crate::board::PROFILE_LABEL.into(), "hermes-lead".into());
            lead.labels.insert(crate::board::CHANNEL_LABEL.into(), CHANNEL.into());
            lead.labels.insert(goals::GOAL_LABEL.into(), goal.into());
            let fleet = fleet_with(
                vec![fake_workspace("w1", CHANNEL, Some((&repo, false)))],
                vec![lead],
                vec![agent_on("w1:p1", Status::Working, 3)],
            );
            let mut runtime = crate::runtime::fake::FakeRuntime::new(fleet);
            for (tab, pane) in tabs {
                runtime = runtime.with_tab(tab, pane);
            }
            let runtime = Arc::new(runtime);
            let roots = crate::launch::Roots { program: "/opt/redil/redil".into(), state: dir.join("state"), user_home: dir.join("home"), hermes_base: dir.join("hermes") };
            let host = Arc::new(
                Host::new(
                    runtime.clone(),
                    "at-gd".into(),
                    "devbox".into(),
                    crate::uploads::Uploads::new(dir.join("uploads")),
                    Arc::default(),
                    Some(Client::for_test(&url, PRINCIPAL)),
                )
                .with_launch_roots(Some(roots)),
            );
            host.refresh().await.expect("the fleet");
            let drivers = Arc::new(crate::board::drivers::Drivers::new(
                crate::board::as_profile::Vb::new(vb.display().to_string(), url.clone()),
                Client::for_test(&url, PRINCIPAL),
                dir.clone(),
                PathBuf::from("/opt/redil"),
                None,
            )
            .with_settle_backoff(Vec::new()));
            let glue = Glue::new(Client::for_test(&url, PRINCIPAL), vb, host.directory()).with_drivers(Some(drivers.clone()));
            Self { dir, repo, log, host, runtime, drivers, glue, url }
        }

        /// A `redil agent hermes` over the fake ACP agent, on `profile`'s socket.
        fn driver(&self, profile: &str) -> tokio::task::JoinHandle<Result<()>> {
            tokio::spawn(crate::agent::run::run(crate::agent::run::AgentOptions {
                harness: crate::agent::run::Harness::Hermes,
                socket: crate::board::drivers::socket_for(&self.dir, profile),
                cwd: self.dir.clone(),
                model: None,
                resume: None,
                command: vec!["python3".into(), "-I".into(), concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/fake_acp.py").into()],
                harness_args: Vec::new(),
                task_file: None,
                access: None,
                read_only: false,
            }))
        }

        /// A started driver worker `hermes` of goal 40, in a tree of its own.
        async fn started(&self) -> (tokio::task::JoinHandle<Result<()>>, worktree::Made) {
            let tree = worktree::make(&self.repo, "hermes", &[]).await.expect("a tree");
            let driver = self.driver(&tree.profile);
            let start = workers::Start { channel: CHANNEL.into(), kind: "hermes".into(), lead: "w1:p1".into(), task: "1".into(), goal: Some("40".into()), model: None, effort: None };
            self.drivers.start_governed(&self.host, &start, &tree, None).await.expect("the driver starts");
            (driver, tree)
        }

        async fn terminals(&self) -> Vec<Terminal> {
            bound(&self.host.runtime_fleet().await.expect("the fleet"), &self.url, PRINCIPAL)
        }

        fn calls(&self) -> Vec<String> {
            std::fs::read_to_string(&self.log).unwrap_or_default().lines().map(str::to_owned).collect()
        }

        async fn logged(&self, prefix: &str) -> Vec<String> {
            until(&format!("a vb call {prefix}"), || self.calls().iter().any(|call| call.starts_with(prefix))).await;
            self.calls()
        }

        fn typed_into(&self, pane: &str) -> Vec<Call> {
            self.runtime
                .calls()
                .into_iter()
                .filter(|call| match call {
                    Call::TypeRaw { pane: at, .. } | Call::TypeInput { pane: at, .. } | Call::Press { pane: at, .. } | Call::Prompt { pane: at, .. } => at == pane,
                    _ => false,
                })
                .collect()
        }

        fn cleanup(self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    fn ready_in_40(id: &str, wanted: Option<&str>) -> Note {
        Note::Ready { id: id.into(), channel: CHANNEL.into(), assigned: None, wanted: wanted.map(str::to_owned), goal: Some("40".into()) }
    }

    #[tokio::test]
    async fn a_ready_task_goes_to_an_idle_driver_not_the_doorbell() {
        let rig = Rig::new("idle", &[("w1:t2", "w1:p2")]).await;
        let (driver, tree) = rig.started().await;
        let terminals = rig.terminals().await;
        let mut bell = Doorbell::new().with_drivers(true);
        assert_eq!(bell.note(ready_in_40("50", None), &terminals), None, "no ring for the idle driver");
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let served = rig.glue.work(&rig.host, &terminals, bell.unserved(), &ledger).await;
        assert_eq!(served, BTreeSet::from(["50".to_owned()]));
        bell.served(&served);
        assert!(bell.unserved().is_empty());
        let calls = rig.logged("tasks complete 50").await;
        assert!(calls[0].starts_with(&format!("tasks claim 50 --as {}", tree.profile)), "{calls:?}");
        assert!(calls.iter().any(|call| call.starts_with(&format!("tasks complete 50 --as {}", tree.profile))), "the driver had the task's text: {calls:?}");
        assert!(rig.typed_into("w1:p2").is_empty(), "{:?}", rig.runtime.calls());
        assert!(!lock(&ledger).knows(CHANNEL, "50"), "no worker started");
        driver.abort();
        rig.cleanup();
    }

    #[tokio::test]
    async fn two_ready_tasks_and_one_idle_driver_send_one() {
        let rig = Rig::new("two", &[("w1:t2", "w1:p2"), ("w1:t3", "w1:p3")]).await;
        let (driver, _) = rig.started().await;
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let for_it = Note::Ready { id: "52".into(), channel: CHANNEL.into(), assigned: Some(format!("{PRINCIPAL}+hermes")), wanted: None, goal: Some("40".into()) };
        let served = rig.glue.work(&rig.host, &terminals, vec![ready_in_40("50", None), ready_in_40("51", None), for_it], &ledger).await;
        assert_eq!(served, BTreeSet::from(["50".to_owned()]), "the others stay ready, the one for it too while it is busy");
        let claims: Vec<String> = rig.calls().into_iter().filter(|call| call.starts_with("tasks claim")).collect();
        assert_eq!(claims.len(), 1, "{claims:?}");
        until("the other gets a driver of its own", || opened_drivers(&rig.runtime) == 2).await;
        assert!(!lock(&ledger).knows(CHANNEL, "52"), "the one for the busy driver starts nobody");
        driver.abort();
        rig.cleanup();
    }

    fn detail(json: &str) -> crate::board::client::Detail {
        serde_json::from_str(json).expect("a thread")
    }

    #[test]
    fn a_task_back_from_a_hard_line_is_sent_with_the_persons_answer() {
        let back = detail(
            r#"{"message":{"id":"53","text":"push it","labels":{"hardline":"force-push"}},"replies":[
                {"id":"60","text":"I need to force-push","by":"local:user:ada+hermes-2"},
                {"id":"61","text":"allowed once: force-push. Run it again; it is allowed one time.","by":"local:user:ada"}]}"#,
        );
        assert_eq!(handed_text(&back), "push it\n\nallowed once: force-push. Run it again; it is allowed one time.");
        let first = detail(r#"{"message":{"id":"53","text":"push it","labels":{}},"replies":[{"id":"61","text":"hi","by":"local:user:ada"}]}"#);
        assert_eq!(handed_text(&first), "push it", "a task never held is sent as it is");
    }

    fn opened_argv(runtime: &crate::runtime::fake::FakeRuntime) -> Option<Vec<String>> {
        runtime.calls().into_iter().find_map(|call| match call {
            Call::OpenDriver { argv, .. } => Some(argv),
            _ => None,
        })
    }

    #[tokio::test]
    async fn a_worker_of_a_full_access_goal_runs_headless_under_its_preset_and_guard() {
        let rig = Rig::led("terms-full", &[("w1:t2", "w1:p2")], "44").await;
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let held = Note::Ready { id: "53".into(), channel: CHANNEL.into(), assigned: None, wanted: Some("hermes".into()), goal: Some("44".into()) };
        rig.glue.work(&rig.host, &terminals, vec![held], &ledger).await;
        until("a driver opens", || opened_drivers(&rig.runtime) == 1).await;
        let argv = opened_argv(&rig.runtime).expect("a driver opened");
        let profile = rig
            .runtime
            .calls()
            .into_iter()
            .find_map(|call| match call {
                Call::OpenDriver { labels, .. } => labels.get(crate::runtime::core::hc::NAME_LABEL).cloned(),
                _ => None,
            })
            .expect("the driver is named");
        let preset_home = rig.dir.join(format!("state/launch/full/hermes-{profile}/hermes")).display().to_string();
        for want in ["AT_GUARD_GOAL=44", "AT_GUARD_ACCESS=full", "AT_GUARD_TASK=53", "HERMES_ACCEPT_HOOKS=1", "--harness-arg=--yolo"] {
            assert!(argv.iter().any(|arg| arg == want), "{want} missing: {argv:?}");
        }
        assert!(argv.iter().any(|arg| arg == &format!("HERMES_HOME={preset_home}")), "the preset's own home: {argv:?}");
        assert!(argv.iter().any(|arg| arg.starts_with("AT_GUARD_TASK_FILE=") && arg.ends_with(".sock.task")), "{argv:?}");
        let locks = rig.dir.join(format!("state/launch/full/hermes-{profile}/hermes-locks")).display().to_string();
        assert!(argv.iter().any(|arg| arg == &format!("HERMES_GATEWAY_LOCK_DIR={locks}")), "its own gateway, not the lead's: {argv:?}");
        assert!(std::path::Path::new(&preset_home).join("config.yaml").is_file(), "the preset's files are written first");
        assert!(starts_of_agents(&rig.runtime).is_empty(), "no terminal worker");
        rig.cleanup();
    }

    #[tokio::test]
    async fn a_worker_of_an_ask_goal_stays_a_terminal() {
        let rig = Rig::led("terms-ask", &[("w1:t2", "w1:p2")], "45").await;
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let held = Note::Ready { id: "53".into(), channel: CHANNEL.into(), assigned: None, wanted: Some("hermes".into()), goal: Some("45".into()) };
        rig.glue.work(&rig.host, &terminals, vec![held], &ledger).await;
        until("a terminal worker starts", || starts_of_agents(&rig.runtime).len() == 1).await;
        assert_eq!(opened_drivers(&rig.runtime), 0, "its every command asks, and a driver's question reaches nobody yet");
        rig.cleanup();
    }

    #[tokio::test]
    async fn a_hermes_start_opens_a_driver_and_a_claude_start_a_tui() {
        let rig = Rig::new("starts", &[("w1:t2", "w1:p2"), ("w1:t3", "w1:p3")]).await;
        let driver = rig.driver("hermes");
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let served = rig.glue.work(&rig.host, &terminals, vec![ready_in_40("50", Some("hermes")), ready_in_40("51", Some("claude"))], &ledger).await;
        assert!(served.is_empty(), "no driver was there to take either");
        let calls = rig.logged("tasks complete 50 --as hermes").await;
        assert!(calls.iter().any(|call| call.starts_with("tasks claim 50 --as hermes")), "{calls:?}");
        until("the claude worker starts", || starts_of_agents(&rig.runtime).len() == 1).await;
        let runtime = rig.runtime.calls();
        let drivers: Vec<&Vec<String>> = runtime.iter().filter_map(|call| match call { Call::OpenDriver { argv, .. } => Some(argv), _ => None }).collect();
        assert_eq!(drivers.len(), 1, "{runtime:?}");
        assert!(drivers[0].iter().any(|arg| arg == "hermes"), "{:?}", drivers[0]);
        let tuis: Vec<&str> = runtime.iter().filter_map(|call| match call { Call::StartAgent { kind, .. } => Some(kind.as_str()), _ => None }).collect();
        assert_eq!(tuis, ["claude"], "{runtime:?}");
        assert_eq!(runtime.iter().filter(|call| matches!(call, Call::CreateTab { .. })).count(), 1, "{runtime:?}");
        driver.abort();
        rig.cleanup();
    }

    #[tokio::test]
    async fn with_claude_in_the_kinds_a_claude_start_opens_a_driver() {
        let mut rig = Rig::new("claude-optin", &[("w1:t2", "w1:p2")]).await;
        rig.glue = rig.glue.with_driver_kinds(DriverKinds::parse("hermes,codex,claude").expect("parses"));
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        rig.glue.work(&rig.host, &terminals, vec![ready_in_40("50", Some("claude"))], &ledger).await;
        until("a claude driver opens", || opened_drivers(&rig.runtime) == 1).await;
        let argv = opened_argv(&rig.runtime).expect("a driver opened");
        assert!(argv.iter().any(|arg| arg == "claude"), "{argv:?}");
        assert!(starts_of_agents(&rig.runtime).is_empty(), "no terminal worker");
        rig.cleanup();
    }

    #[tokio::test]
    async fn a_full_access_codex_driver_has_the_presets_codex_home_hooks_and_access() {
        let rig = Rig::led("codex-full", &[("w1:t2", "w1:p2")], "44").await;
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let held = Note::Ready { id: "53".into(), channel: CHANNEL.into(), assigned: None, wanted: Some("codex".into()), goal: Some("44".into()) };
        rig.glue.work(&rig.host, &terminals, vec![held], &ledger).await;
        until("a codex driver opens", || opened_drivers(&rig.runtime) == 1).await;
        let argv = opened_argv(&rig.runtime).expect("a driver opened");
        let preset_home = rig.dir.join("state/launch/full/codex/codex").display().to_string();
        for want in [
            format!("CODEX_HOME={preset_home}"),
            "--harness-arg=-c".to_owned(),
            "--harness-arg=features.hooks=true".to_owned(),
            "--access".to_owned(),
            "full".to_owned(),
        ] {
            assert!(argv.iter().any(|arg| arg == &want), "{want} missing: {argv:?}");
        }
        assert!(std::path::Path::new(&preset_home).join("hooks.json").is_file(), "the preset's hooks are written");
        assert!(starts_of_agents(&rig.runtime).is_empty(), "no terminal worker");
        rig.cleanup();
    }

    #[tokio::test]
    async fn a_branch_claude_driver_has_the_presets_mode_and_settings() {
        let mut rig = Rig::led("claude-branch", &[("w1:t2", "w1:p2")], "46").await;
        rig.glue = rig.glue.with_driver_kinds(DriverKinds::parse("hermes,codex,claude").expect("parses"));
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let held = Note::Ready { id: "53".into(), channel: CHANNEL.into(), assigned: None, wanted: Some("claude".into()), goal: Some("46".into()) };
        rig.glue.work(&rig.host, &terminals, vec![held], &ledger).await;
        until("a claude driver opens", || opened_drivers(&rig.runtime) == 1).await;
        let argv = opened_argv(&rig.runtime).expect("a driver opened");
        let settings = rig.dir.join("state/launch/branch/claude/claude-settings.json").display().to_string();
        for want in [
            "--harness-arg=--permission-mode".to_owned(),
            "--harness-arg=acceptEdits".to_owned(),
            "--harness-arg=--settings".to_owned(),
            format!("--harness-arg={settings}"),
            "--access".to_owned(),
            "branch".to_owned(),
        ] {
            assert!(argv.iter().any(|arg| arg == &want), "{want} missing: {argv:?}");
        }
        assert!(std::path::Path::new(&settings).is_file(), "the preset's settings are written");
        assert!(starts_of_agents(&rig.runtime).is_empty(), "no terminal worker");
        rig.cleanup();
    }

    #[tokio::test]
    async fn an_ask_goal_keeps_codex_and_claude_workers_terminals() {
        let mut rig = Rig::led("ask-codex-claude", &[("w1:t2", "w1:p2"), ("w1:t3", "w1:p3")], "45").await;
        rig.glue = rig.glue.with_driver_kinds(DriverKinds::parse("hermes,codex,claude").expect("parses"));
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let c = Note::Ready { id: "53".into(), channel: CHANNEL.into(), assigned: None, wanted: Some("codex".into()), goal: Some("45".into()) };
        let l = Note::Ready { id: "54".into(), channel: CHANNEL.into(), assigned: None, wanted: Some("claude".into()), goal: Some("45".into()) };
        rig.glue.work(&rig.host, &terminals, vec![c, l], &ledger).await;
        until("both terminal workers start", || starts_of_agents(&rig.runtime).len() == 2).await;
        assert_eq!(opened_drivers(&rig.runtime), 0, "ask goals keep every harness a terminal");
        rig.cleanup();
    }

    #[tokio::test]
    async fn a_ready_task_whose_end_the_board_missed_is_settled_again_not_sent_again() {
        let rig = Rig::new("resettle", &[("w1:t2", "w1:p2")]).await;
        let (driver, tree) = rig.started().await;
        let vb = rig.dir.join("vb");
        crate::testing::write_script(
            &vb,
            &format!(
                "#!/bin/sh\nin=$(cat)\nprintf '%s <%s>\\n' \"$*\" \"$in\" >> {}\n[ \"$1 $2\" = \"tasks complete\" ] && exit 1\nexit 0\n",
                rig.log.display()
            ),
        );
        let task = at_a2a::TaskId("50".into());
        assert!(rig.drivers.dispatch(&tree.profile, &task, "ping").await.expect("dispatched"));
        rig.logged("tasks complete 50").await;
        until("the settle gives up", || !rig.drivers.registry().settling(&task)).await;
        assert!(rig.drivers.registry().owes(&task), "the board never heard");
        crate::testing::logging_vb(&rig.dir, &rig.log);
        let before = rig.calls().len();

        // Its claim ran out, so the board shows it ready again.
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        let served = rig.glue.work(&rig.host, &terminals, vec![ready_in_40("50", None)], &ledger).await;
        assert_eq!(served, BTreeSet::from(["50".to_owned()]));
        let calls = rig.calls();
        assert_eq!(
            calls[before..].iter().map(|call| call.split(" --url").next().unwrap_or_default()).collect::<Vec<_>>(),
            [format!("tasks claim 50 --as {}", tree.profile), format!("tasks complete 50 --as {}", tree.profile)],
            "claimed back and completed, never sent to a worker: {calls:?}"
        );
        assert_eq!(calls.iter().filter(|call| call.starts_with("reply 50 ")).count(), 1, "the reply was posted once: {calls:?}");
        assert!(!rig.drivers.registry().owes(&task));
        assert!(!lock(&ledger).knows(CHANNEL, "50"), "no worker started for it");
        driver.abort();
        rig.cleanup();
    }

    fn opened_drivers(runtime: &crate::runtime::fake::FakeRuntime) -> usize {
        runtime.calls().iter().filter(|call| matches!(call, Call::OpenDriver { .. })).count()
    }

    #[tokio::test]
    async fn a_driver_start_that_fails_is_tried_again_by_a_later_pass() {
        let rig = Rig::new("restart", &[("w1:t2", "w1:p2"), ("w1:t3", "w1:p3")]).await;
        let drivers = Arc::new(
            crate::board::drivers::Drivers::new(
                crate::board::as_profile::Vb::new(rig.dir.join("vb").display().to_string(), rig.url.clone()),
                Client::for_test(&rig.url, PRINCIPAL),
                rig.dir.clone(),
                PathBuf::from("/opt/redil"),
                None,
            )
            .with_ready_within(Duration::from_millis(300)),
        );
        let glue = Glue::new(Client::for_test(&rig.url, PRINCIPAL), rig.dir.join("vb"), rig.host.directory())
            .with_drivers(Some(drivers.clone()))
            .with_driver_retry(Duration::ZERO);
        let terminals = rig.terminals().await;
        let ledger = Arc::new(Mutex::new(Ledger::default()));
        // Nothing listens on the driver's socket, so it never says Ready.
        glue.work(&rig.host, &terminals, vec![ready_in_40("50", Some("hermes"))], &ledger).await;
        until("the start fails", || !lock(&ledger).knows(CHANNEL, "50")).await;
        assert_eq!(opened_drivers(&rig.runtime), 1);
        glue.work(&rig.host, &terminals, vec![ready_in_40("50", Some("hermes"))], &ledger).await;
        until("the second start fails", || !lock(&ledger).knows(CHANNEL, "50")).await;
        assert_eq!(opened_drivers(&rig.runtime), 2, "a later pass starts a driver for the task again");
        rig.cleanup();
    }

    #[tokio::test]
    async fn a_task_whose_worktree_cannot_be_made_fails_on_the_board() {
        let (url, recorded) = recording_board(vec![
            ("GET", "/messages/40", 200, r#"{"message":{"id":"40","channel":"redil","text":"g","labels":{"goal":"40"}},"replies":[]}"#),
            ("POST", "/tasks/50/claim", 200, r#"{"claim":{"epoch":1,"token":"tok","actor":"local:user:ada","until":"2030-01-01T00:00:00Z"}}"#),
            ("POST", "/tasks/50/fail", 200, r#"{"ok":true}"#),
        ])
        .await;
        let missing = std::env::temp_dir().join(format!("gd-missing-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&missing);
        let missing = missing.display().to_string();
        let mut lead = fake_pane("w1:p1", "w1", Some(&missing));
        lead.labels.insert(crate::board::PROFILE_LABEL.into(), "hermes-lead".into());
        lead.labels.insert(crate::board::CHANNEL_LABEL.into(), CHANNEL.into());
        lead.labels.insert(goals::GOAL_LABEL.into(), "40".into());
        let fleet = fleet_with(
            vec![fake_workspace("w1", CHANNEL, Some((&missing, false)))],
            vec![lead],
            vec![agent_on("w1:p1", Status::Working, 3)],
        );
        let runtime = Arc::new(crate::runtime::fake::FakeRuntime::new(fleet));
        let host = Arc::new(Host::new(
            runtime,
            "at-gd".into(),
            "devbox".into(),
            crate::uploads::Uploads::new(std::env::temp_dir().join(format!("gd-missing-up-{}", std::process::id()))),
            Arc::default(),
            Some(Client::for_test(&url, PRINCIPAL)),
        ));
        host.refresh().await.expect("the fleet");
        let glue = Glue::new(Client::for_test(&url, PRINCIPAL), PathBuf::from("vb"), host.directory());
        let terminals = glue.terminals(&host, PRINCIPAL, &mut Doorbell::new()).await.expect("terminals");
        let ledger = Arc::new(Mutex::new(Ledger::default()));

        glue.work(&host, &terminals, vec![ready_in_40("50", Some("claude"))], &ledger).await;
        until("the board receives claim and fail", || {
            lock(&recorded).iter().any(|entry| entry.starts_with("POST /tasks/50/fail"))
        })
        .await;
        let calls = lock(&recorded).clone();
        let fail_call = calls.iter().find(|entry| entry.starts_with("POST /tasks/50/fail")).expect("fail call");
        assert!(fail_call.contains("has no worktree"), "{fail_call}");
    }

    #[tokio::test]
    async fn driver_workers_are_not_retired_after_a_task_but_end_with_their_goal() {
        let rig = Rig::new("retire", &[("w1:t2", "w1:p2")]).await;
        let (driver, tree) = rig.started().await;
        let terminals = rig.terminals().await;
        let actor = format!("{PRINCIPAL}+{}", tree.profile);
        let done: TaskThread = serde_json::from_str(
            r#"{"message":{"id":"50","channel":"redil","text":"slow","labels":{"goal":"40"},"task":{"state":"completed","epoch":1}}}"#,
        )
        .expect("a task");
        let directory = rig.host.directory();
        directory.remember_history(
            "50",
            channels::Seen::of(&done).expect("a task"),
            channels::History { closer: Some(actor.clone()), finished: Some(unix_now() + 60), ask: None, started: None },
        );
        directory.put(CHANNEL, vec![goal_thread("40", "claimed"), done.clone()]);
        let everyone: BTreeSet<String> = terminals.iter().map(|terminal| terminal.actor.clone()).collect();
        assert!(
            workers::retirable(&terminals, &BTreeSet::new(), &BTreeSet::new(), &everyone).iter().any(|retire| retire.pane == "w1:p2"),
            "as a TUI it would end now"
        );
        rig.glue.retire(&rig.host, &terminals, &BTreeSet::new()).await;
        rig.glue.end_goals(&rig.host, &terminals, &BTreeSet::new()).await;
        assert!(!rig.runtime.calls().contains(&Call::ClosePane("w1:p2".into())), "it stays for its goal's next task");
        assert!(rig.drivers.registry().knows(&tree.profile));

        directory.put(CHANNEL, vec![goal_thread("40", "completed"), done]);
        rig.glue.end_goals(&rig.host, &terminals, &BTreeSet::new()).await;
        assert!(rig.runtime.calls().contains(&Call::ClosePane("w1:p2".into())), "{:?}", rig.runtime.calls());
        assert!(!rig.drivers.registry().knows(&tree.profile));
        assert!(Path::new(&tree.path).exists(), "a tree whose work is not in the lead's checkout stays");
        driver.abort();
        rig.cleanup();
    }

    #[tokio::test]
    async fn tui_workers_retire_when_tree_is_deleted_or_dirty_on_finished_goal() {
        let dir = std::env::temp_dir().join(format!("gd-{}-tui-retire", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let repo_dir = dir.join("repo");
        checkout(&repo_dir);
        let repo = repo_dir.display().to_string();
        let vb = crate::testing::logging_vb(&dir, &dir.join("vb.log"));
        let (url, _) = recording_board(vec![]).await;

        let tree_deleted = format!("{repo}-claude-13 (deleted)");
        let tree_dirty_over = worktree::make(&repo, "claude", &[]).await.expect("dirty over tree");
        std::fs::write(Path::new(&tree_dirty_over.path).join("scratch.txt"), "unsaved").expect("dirty file");
        let tree_dirty_open = worktree::make(&repo, "claude", std::slice::from_ref(&tree_dirty_over.profile)).await.expect("dirty open tree");
        std::fs::write(Path::new(&tree_dirty_open.path).join("scratch.txt"), "unsaved").expect("dirty file");

        let started = unix_now() - 60;
        let mut lead = fake_pane("w1:p1", "w1", Some(&repo));
        lead.labels.insert(crate::board::PROFILE_LABEL.into(), "hermes-lead".into());
        lead.labels.insert(crate::board::CHANNEL_LABEL.into(), CHANNEL.into());
        lead.labels.insert(goals::GOAL_LABEL.into(), "40".into());

        let worker_pane = |id: &str, profile: &str, cwd: &str, goal: &str| {
            let mut pane = fake_pane(id, "w1", Some(cwd));
            pane.parent = Some("w1:p1".into());
            pane.labels.insert(crate::board::CHANNEL_LABEL.into(), CHANNEL.into());
            pane.labels.insert(crate::board::PROFILE_LABEL.into(), profile.into());
            pane.labels.insert(crate::board::STARTED_LABEL.into(), started.to_string());
            pane.labels.insert(goals::GOAL_LABEL.into(), goal.into());
            pane
        };
        let fleet = fleet_with(
            vec![fake_workspace("w1", CHANNEL, Some((&repo, false)))],
            vec![
                lead,
                worker_pane("w1:p2", "claude-13", &tree_deleted, "40"),
                worker_pane("w1:p3", &tree_dirty_over.profile, &tree_dirty_over.path, "40"),
                worker_pane("w1:p4", &tree_dirty_open.profile, &tree_dirty_open.path, "41"),
            ],
            vec![
                agent_on("w1:p1", Status::Idle, 1),
                agent_on("w1:p2", Status::Idle, 1),
                agent_on("w1:p3", Status::Idle, 1),
                agent_on("w1:p4", Status::Idle, 1),
            ],
        );
        let runtime = Arc::new(crate::runtime::fake::FakeRuntime::new(fleet));
        let host = Arc::new(Host::new(
            runtime.clone(),
            "at-gd".into(),
            "devbox".into(),
            crate::uploads::Uploads::new(dir.join("uploads")),
            Arc::default(),
            Some(Client::for_test(&url, PRINCIPAL)),
        ));
        host.refresh().await.expect("refresh");
        let glue = Glue::new(Client::for_test(&url, PRINCIPAL), vb, host.directory());

        let done_open: TaskThread = serde_json::from_str(
            r#"{"message":{"id":"51","channel":"redil","text":"t","labels":{"goal":"41"},"task":{"state":"completed","epoch":1}}}"#,
        )
        .expect("task 51");
        let directory = host.directory();
        directory.remember_history(
            "51",
            channels::Seen::of(&done_open).expect("seen 51"),
            channels::History { closer: Some(format!("{PRINCIPAL}+{}", tree_dirty_open.profile)), finished: Some(started + 30), ask: None, started: None },
        );
        directory.put(CHANNEL, vec![goal_thread("40", "completed"), goal_thread("41", "claimed"), done_open]);

        let mut bell = Doorbell::default();
        let terminals = glue.terminals(&host, PRINCIPAL, &mut bell).await.expect("terminals");
        glue.retire(&host, &terminals, &BTreeSet::new()).await;
        let calls = runtime.calls();
        assert!(calls.contains(&Call::ClosePane("w1:p2".into())), "deleted worktree retires: {calls:?}");
        assert!(calls.contains(&Call::ClosePane("w1:p3".into())), "dirty tree still retires once goal finished: {calls:?}");
        assert!(!calls.contains(&Call::ClosePane("w1:p4".into())), "dirty tree on open goal still stays: {calls:?}");
        assert!(Path::new(&tree_dirty_over.path).exists(), "dirty worktree stays on disk");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_worker_counts_as_finished_when_someone_else_finished_the_task_it_was_started_for() {
        let rig = Rig::new("labelled", &[("w1:t2", "w1:p2")]).await;
        let (driver, tree) = rig.started().await;
        let terminals = rig.terminals().await;
        let lead = format!("{PRINCIPAL}+lead");
        let wrapper: TaskThread = serde_json::from_str(
            r#"{"message":{"id":"50","channel":"redil","text":"Do board task #51","labels":{"goal":"40"},"task":{"state":"canceled","epoch":1}}}"#,
        )
        .expect("a task");
        let directory = rig.host.directory();
        directory.remember_history(
            "50",
            channels::Seen::of(&wrapper).expect("a task"),
            channels::History { closer: Some(lead), finished: Some(unix_now() + 60), ask: None, started: None },
        );
        directory.put(CHANNEL, vec![goal_thread("40", "claimed"), wrapper]);
        let actor = format!("{PRINCIPAL}+{}", tree.profile);
        let none = BTreeSet::new();
        assert_eq!(rig.glue.finishers(&rig.host, &terminals, &none, &none).await, BTreeSet::new(), "no label, and the lead closed it");
        rig.runtime.label("w1:p2", &[(crate::board::TASK_LABEL, "50")]).await.expect("labelled");
        rig.host.refresh().await.expect("the fleet");
        assert_eq!(rig.glue.finishers(&rig.host, &terminals, &none, &none).await, BTreeSet::from([actor]));
        driver.abort();
        rig.cleanup();
    }

    async fn completion_rings(collect: bool) -> Option<Note> {
        let rig = Rig::new(if collect { "collected" } else { "uncollected" }, &[("w1:t2", "w1:p2")]).await;
        let (driver, tree) = rig.started().await;
        let terminals = rig.terminals().await;
        let task = at_a2a::TaskId("50".into());
        assert!(rig.drivers.dispatch(&tree.profile, &task, "ping").await.expect("dispatched"));
        if collect {
            let view = rig.drivers.wait(&task, Duration::from_secs(10)).await.expect("a view");
            assert_eq!(view.state, at_a2a::TaskState::Completed);
        }
        rig.logged("tasks complete 50").await;
        let completed: Event = serde_json::from_str(&format!(
            r#"{{"cursor":"30","type":"task.completed","payload":{{"id":"50","by":{{"actor":"{PRINCIPAL}+{}","principal":"{PRINCIPAL}","profile":"{}"}}}}}}"#,
            tree.profile, tree.profile
        ))
        .expect("an event");
        let note = rig.glue.done_of(&completed, &terminals).await;
        driver.abort();
        rig.cleanup();
        note
    }

    #[tokio::test]
    async fn a_collected_completion_does_not_ring_the_lead() {
        assert_eq!(completion_rings(true).await, None, "the lead's wait had the reply");
    }

    #[tokio::test]
    async fn an_uncollected_one_does() {
        assert_eq!(completion_rings(false).await, Some(Note::done("50", CHANNEL, "hermes", Some("40"))));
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
            actor: format!("local:user:aguxez+{profile}"),
            channel: "channel-trial".into(),
            kind: Some("codex".into()),
            parent: parent.map(str::to_owned),
            ..Terminal::test(pane, profile)
        };
        let terminals = vec![terminal("t9", "hermes", None), terminal("t11", "codex-2", Some("t9"))];
        assert_eq!(done_by_worker(&completed("codex-2"), &terminals), Some(Note::done("6", "channel-trial", "codex-2", None)));
        assert_eq!(done_by_worker(&completed("hermes"), &terminals), None, "a lead completing its own task tells nobody");
        assert_eq!(done_by_worker(&event("task.claimed", "6"), &terminals), None);
    }
}
