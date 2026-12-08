//! What the glue does for the canvas (goal #8283): end the agents of a parked
//! goal, give a restarted one a fresh lead, tell leads of notes handed to
//! their goals, and run the thoughts the person asked for.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use anyhow::{anyhow, Context, Result};
use at_a2a::TaskId;

use super::{lock, unix_now, Glue};
use crate::agents::Role;
use crate::board::as_profile::Vb;
use crate::board::channels::finished;
use crate::board::client::TaskThread;
use crate::board::doorbell::{Doorbell, Note, Terminal};
use crate::board::took::Subject;
use crate::board::drivers::{read_only_args, think::Question};
use crate::board::{goals, links, notes, standing, workers};
use crate::runtime::Status;
use crate::serve::Host;

/// Thoughts answered at once.
const THINKING: usize = 2;
/// The harnesses a thought may go to when the channel's workers cannot take
/// it, in the order tried.
const THINKERS: [&str; 3] = ["codex", "claude", "agy"];

/// What this run remembers of the canvas's passes.
#[derive(Debug, Default)]
pub(super) struct Runs {
    /// The goals seen parked, so their ready tasks ring again once they are not.
    resting: BTreeSet<String>,
    /// The thoughts an agent is on now.
    thinking: BTreeSet<String>,
    /// `(thought, message)` already answered or given up on by this run.
    tried: BTreeSet<(String, String)>,
}

impl Glue {
    pub(super) async fn tend_goals(&self, host: &Host, bell: &mut Doorbell, terminals: &[Terminal]) {
        for channel in self.directory.channels() {
            let open: Vec<_> = self
                .directory
                .tasks(&channel)
                .into_iter()
                .map(|thread| thread.message)
                .filter(|message| goals::is_goal(message) && message.task.as_ref().is_some_and(|task| !finished(&task.state)))
                .collect();
            for root in open {
                if standing::parked(&root).is_some() {
                    lock(&self.canvas).resting.insert(root.id.clone());
                    self.rest_goal(host, terminals, &channel, &root.id).await;
                    continue;
                }
                let woke = lock(&self.canvas).resting.remove(&root.id);
                if woke {
                    self.wake_goal(host, bell, terminals, &channel, &root.id).await;
                }
                if root.labels.contains_key(standing::RESTART_LABEL) {
                    self.restart_goal(host, terminals, &channel, &root.id).await;
                }
            }
        }
    }

    /// End each agent of a parked goal that is not mid-turn; one that is ends
    /// on a later pass. Workers go before their lead.
    async fn rest_goal(&self, host: &Host, terminals: &[Terminal], channel: &str, goal: &str) {
        lock(&self.goals).opened.retain(|(_, _, note)| note.goal() != Some(goal));
        let mut theirs: Vec<&Terminal> =
            terminals.iter().filter(|terminal| terminal.channel == channel && terminal.goal.as_deref() == Some(goal)).collect();
        theirs.sort_by_key(|terminal| terminal.parent.is_none());
        let mut ended = false;
        for terminal in theirs {
            if terminal.ready && terminal.status != Status::Working && self.close_agent(host, terminals, terminal).await {
                eprintln!("board: {} ended: goal #{goal} is parked", terminal.profile);
                self.let_go(terminal).await;
                ended = true;
            }
        }
        if ended {
            self.read_channel(channel).await;
        }
    }

    async fn wake_goal(&self, host: &Host, bell: &mut Doorbell, terminals: &[Terminal], channel: &str, goal: &str) {
        self.retry_goal(goal);
        let ready = match self.client.tasks("ready", Some(channel)).await {
            Ok(tasks) => tasks,
            Err(error) => {
                eprintln!("board: reading the ready tasks of goal #{goal} failed: {error:#}");
                return;
            }
        };
        for task in ready.iter().filter(|task| !goals::is_goal(task) && goals::goal_of(task, terminals).as_deref() == Some(goal)) {
            bell.readmit(&task.id);
            let worker = self.worker_for(channel, Some(goal), terminals);
            let note = Note::Ready {
                id: task.id.clone(),
                channel: channel.to_owned(),
                assigned: task.task.as_ref().and_then(|task| task.assigned.clone()),
                wanted: self.wanted(&task.id, &task.labels, worker.as_ref()),
                goal: Some(goal.to_owned()),
            };
            if let Some(ring) = bell.note(note, terminals) {
                self.deliver(host, bell, ring).await;
            }
        }
    }

    /// End the goal's lead, whatever it is doing, and let the next pass start
    /// another. Its workers carry on; their words go to the new lead.
    async fn restart_goal(&self, host: &Host, terminals: &[Terminal], channel: &str, goal: &str) {
        if lock(&self.goals).booting.contains(goal) {
            return;
        }
        if let Some(lead) = workers::lead_for(channel, Some(goal), terminals) {
            if !self.close_agent(host, terminals, lead).await {
                return;
            }
            eprintln!("board: {} ended: goal #{goal} restarts", lead.profile);
            self.let_go(lead).await;
        }
        lock(&self.goals).opened.retain(|(_, _, note)| note.goal() != Some(goal));
        self.retry_goal(goal);
        if let Err(error) = host.untell(&self.client, channel, goal).await {
            eprintln!("board: goal #{goal} restarts without its notes said again: {error}");
        }
        let restarted = BTreeMap::from([(standing::RESTARTED_LABEL.to_owned(), unix_now().to_string())]);
        let written = match self.client.label(goal, &restarted).await {
            Ok(()) => self.client.unlabel(goal, &[standing::RESTART_LABEL]).await,
            failed => failed,
        };
        if let Err(error) = written {
            eprintln!("board: keeping that goal #{goal} restarted failed: {error:#}");
        }
        self.read_channel(channel).await;
    }

    async fn close_agent(&self, host: &Host, terminals: &[Terminal], terminal: &Terminal) -> bool {
        match &self.drivers {
            Some(drivers) if terminal.driver => {
                // Ended as it stands, a task it waits inside of would fail.
                drivers.give_back(&terminal.profile).await;
                self.end_driver(host, drivers, &terminal.profile, &terminal.pane, terminals).await
            }
            _ => match host.close_driver(&terminal.pane).await {
                Ok(()) => true,
                Err(error) => {
                    eprintln!("board: ending {} failed: {error}", terminal.profile);
                    false
                }
            },
        }
    }

    /// Free what an agent the host ended still held, so another may take it.
    async fn let_go(&self, terminal: &Terminal) {
        let vb = Vb::new(self.cli.display().to_string(), self.client.url());
        match self.client.tasks("claimed", Some(&terminal.channel)).await {
            Ok(claimed) => {
                let held = claimed.iter().filter(|task| {
                    task.task.as_ref().and_then(|task| task.claim.as_ref()).is_some_and(|claim| claim.actor == terminal.actor)
                });
                for task in held {
                    if let Err(error) = vb.release(&terminal.profile, &TaskId(task.id.clone())).await {
                        eprintln!("board: freeing #{} from {} failed: {error:#}", task.id, terminal.profile);
                    }
                }
            }
            Err(error) => eprintln!("board: reading what {} held failed: {error:#}", terminal.profile),
        }
        let kept = self.directory.tasks(&terminal.channel).into_iter().map(|thread| thread.message).filter(|message| {
            message.task.as_ref().is_some_and(|task| !finished(&task.state) && task.assigned.as_deref() == Some(terminal.actor.as_str()))
        });
        for task in kept {
            if let Err(error) = self.client.assign(&task.id, None).await {
                eprintln!("board: freeing #{} from {} failed: {error:#}", task.id, terminal.profile);
            }
        }
    }

    /// Type to each idle lead the notes handed to its goal that it has not
    /// heard of.
    pub(super) async fn tell_notes(&self, host: &Host, terminals: &[Terminal]) {
        for channel in host.served_channels().await {
            let threads = match self.note_threads(host, &channel).await {
                Ok(threads) => threads,
                Err(error) => {
                    eprintln!("board: reading the notes in {channel} failed: {error:#}");
                    continue;
                }
            };
            let mut owed: BTreeMap<&str, Vec<_>> = BTreeMap::new();
            for (note, goal) in notes::untold(&threads) {
                owed.entry(goal).or_default().push(note);
            }
            let tasks = self.directory.tasks(&channel);
            for (goal, mut handed) in owed {
                let resting = tasks.iter().map(|thread| &thread.message).find(|message| message.id == goal).is_none_or(|root| {
                    standing::parked(root).is_some()
                        || root.labels.contains_key(standing::RESTART_LABEL)
                        || root.task.as_ref().is_none_or(|task| finished(&task.state))
                });
                // A new lead hears which goal it leads before anything else.
                let unintroduced = lock(&self.goals).opened.iter().any(|(_, _, note)| note.goal() == Some(goal));
                handed.retain(|note| !lock(&self.owed).holds_back(&note.id));
                if resting || unintroduced || handed.is_empty() {
                    continue;
                }
                let Some(lead) = workers::lead_for(&channel, Some(goal), terminals) else { continue };
                if host.quiet(&lead.pane).await.is_err() {
                    continue;
                }
                let line = notes::told_line(goal, &handed);
                // A line the lead already has, typed by an earlier run or with
                // its label never written, is not typed twice.
                if host.holds(&lead.pane, &line).await == Some(true) {
                    for note in handed {
                        lock(&self.owed).forget(&note.id);
                        self.note_told(&note.id).await;
                    }
                    continue;
                }
                if let Err(error) = host.ring(&lead.pane, &line).await {
                    eprintln!("board: telling {} of its notes failed: {error:#}", lead.profile);
                    continue;
                }
                let now = unix_now().unsigned_abs();
                let mut owed = lock(&self.owed);
                for note in handed {
                    owed.typed(&note.id, &lead.pane, &lead.profile, &line, Subject::Note { goal: goal.to_owned() }, now);
                }
            }
        }
    }

    /// Write on note `id` that its goal's lead has it.
    pub(super) async fn note_told(&self, id: &str) {
        let told = BTreeMap::from([(notes::TOLD_LABEL.to_owned(), unix_now().to_string())]);
        if let Err(error) = self.client.label(id, &told).await {
            eprintln!("board: keeping that note #{id} was told failed: {error:#}");
        }
        self.directory.bump();
    }

    /// Type to each idle lead the linked open goals it has not heard of yet.
    pub(super) async fn tell_links(&self, host: &Host, terminals: &[Terminal]) {
        for channel in host.served_channels().await {
            let tasks = self.directory.tasks(&channel);
            let roots: BTreeMap<&str, &crate::board::client::Message> =
                tasks.iter().map(|thread| (thread.message.id.as_str(), &thread.message)).collect();
            for (goal, mut others) in links::untold(&tasks) {
                let unintroduced = lock(&self.goals).opened.iter().any(|(_, _, note)| note.goal() == Some(goal.as_str()));
                others.retain(|other| !lock(&self.owed).holds_back(&links::owed_key(&goal, other)));
                if unintroduced || others.is_empty() {
                    continue;
                }
                let Some(lead) = workers::lead_for(&channel, Some(&goal), terminals) else { continue };
                if host.quiet(&lead.pane).await.is_err() {
                    continue;
                }
                let described: Vec<(String, String, Option<String>)> = others
                    .iter()
                    .map(|other| {
                        let title = roots
                            .get(other.as_str())
                            .map(|msg| msg.text.lines().next().unwrap_or_default().trim().to_owned())
                            .unwrap_or_default();
                        let other_lead = workers::lead_for(&channel, Some(other), terminals).map(|term| term.profile.clone());
                        (other.clone(), title, other_lead)
                    })
                    .collect();
                let line = links::told_line(&goal, &described);
                if host.holds(&lead.pane, &line).await == Some(true) {
                    for other in others {
                        lock(&self.owed).forget(&links::owed_key(&goal, &other));
                        self.link_told(&goal, &other).await;
                    }
                    continue;
                }
                if let Err(error) = host.ring(&lead.pane, &line).await {
                    eprintln!("board: telling {} of linked goals failed: {error:#}", lead.profile);
                    continue;
                }
                let now = unix_now().unsigned_abs();
                let mut owed = lock(&self.owed);
                for other in others {
                    owed.typed(
                        &links::owed_key(&goal, &other),
                        &lead.pane,
                        &lead.profile,
                        &line,
                        Subject::Link { goal: goal.clone(), other },
                        now,
                    );
                }
            }
        }
    }

    /// Write on `goal` that its lead has been told of its link with `other`.
    pub(super) async fn link_told(&self, goal: &str, other: &str) {
        let told = BTreeMap::from([(links::told_label(other), unix_now().to_string())]);
        if let Err(error) = self.client.label(goal, &told).await {
            eprintln!("board: keeping that link #{goal}<->#{other} was told failed: {error:#}");
        }
        self.directory.bump();
    }

    /// A channel's note threads, each note as its edits left it.
    async fn note_threads(&self, host: &Host, channel: &str) -> Result<Vec<TaskThread>> {
        let threads = self.client.labelled_threads(channel, notes::NOTE_LABEL).await?;
        host.current_notes(&self.client, threads).await.map_err(|reason| anyhow!(reason))
    }

    /// Start an agent on each thought that owes the person an answer, up to
    /// [`THINKING`] at once. Read from the board, so a restarted host takes up
    /// what it was on.
    pub(super) async fn think_pass(self: &Arc<Self>, host: &Arc<Host>) {
        for channel in host.served_channels().await {
            let threads = match self.client.labelled_threads(&channel, notes::THINK_LABEL).await {
                Ok(threads) => threads,
                Err(error) => {
                    eprintln!("board: reading the thoughts in {channel} failed: {error:#}");
                    continue;
                }
            };
            for thread in notes::shown(&threads) {
                let Some(owed) = notes::owed(&thread.message, thread.last.as_ref(), self.client.principal()) else { continue };
                let (id, owed) = (thread.message.id.clone(), owed.to_owned());
                {
                    let mut runs = lock(&self.canvas);
                    let known = runs.thinking.contains(&id) || runs.tried.contains(&(id.clone(), owed.clone()));
                    if known || runs.thinking.len() >= THINKING {
                        continue;
                    }
                    runs.thinking.insert(id.clone());
                }
                let (glue, host, channel) = (Arc::clone(self), Arc::clone(host), channel.clone());
                tokio::spawn(async move { glue.answer_thought(&host, &channel, id, owed).await });
            }
        }
    }

    async fn answer_thought(&self, host: &Host, channel: &str, id: String, owed: String) {
        if let Err(error) = self.say_thought(host, channel, &id, &owed).await {
            eprintln!("board: thought #{id} in {channel} got no answer: {error:#}");
            if let Err(error) = self.client.label(&id, &notes::failed_labels(&owed, &format!("{error:#}"))).await {
                eprintln!("board: keeping why thought #{id} failed failed: {error:#}");
            }
        }
        {
            let mut runs = lock(&self.canvas);
            runs.thinking.remove(&id);
            runs.tried.insert((id, owed));
        }
        self.directory.bump();
        self.directory.wake();
    }

    /// Ask an agent about thought `id` and post its reply, unless the person
    /// has said more meanwhile, which asks again.
    async fn say_thought(&self, host: &Host, channel: &str, id: &str, owed: &str) -> Result<()> {
        let drivers = self.drivers.as_ref().context("this host runs no headless agents")?;
        let role = self.thinker(channel).ok_or_else(|| anyhow!("no headless codex, claude or agy to ask"))?;
        let detail = self.client.thread(id).await?;
        let asked = self.note_threads(host, channel).await?;
        let open = notes::open_homes(&self.directory.tasks(channel), &host.faces(&self.client));
        let (_, checkout) = host.checkout_of(channel).await.with_context(|| format!("no workspace in this session serves {channel}"))?;
        let reply = drivers
            .think(Question {
                id,
                kind: &role.harness,
                model: role.model.as_ref().map(|model| model.id.as_str()),
                effort: role.effort.as_deref(),
                checkout: &checkout,
                prompt: notes::prompt(&detail, &asked, &open, self.client.principal()),
            })
            .await?;
        let now = self.client.thread(id).await?;
        if notes::owed(&now.message, now.replies.last(), self.client.principal()) != Some(owed) {
            return Ok(());
        }
        let vb = Vb::new(self.cli.display().to_string(), self.client.url());
        vb.reply(&notes::thinker_profile(&role.harness, id), &TaskId(id.to_owned()), &reply).await
    }

    /// The headless harness a channel's thoughts go to: its workers' when that
    /// can be held to reading, else the first driver kind that can.
    fn thinker(&self, channel: &str) -> Option<Role> {
        let reads = |kind: &str| read_only_args(kind).is_some();
        let driven = |kind: &str| self.driver_kinds.has(kind);
        crate::channel_settings::workers(&self.own(channel), self.agents.as_deref())
            // `--driver-kinds` keeps a worker a TUI because a driver's asks reach
            // nobody; a thought's are all refused. agy stays opt-in for its terms.
            .filter(|role| reads(&role.harness) && (role.harness != "agy" || driven("agy")))
            .or_else(|| {
                THINKERS.into_iter().find(|kind| driven(kind) && reads(kind)).map(|kind| Role { harness: kind.to_owned(), model: None, effort: None })
            })
    }
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;
    use at_harness::models::Model;
    use crate::board::client::Client;
    use crate::board::drivers::DriverKinds;
    use crate::board::glue::tests::{agent_on, goal_host, goal_terminals, lead_of_40, recording_board, typed_into, you};
    use crate::board::took::{BACKOFF, PATIENCE};
    use crate::runtime::fake::Call;
    use at_proto::AgentRole;

    const NO_NOTES: (&str, &str, u16, &str) = ("GET", "/threads", 200, r#"{"threads":[]}"#);

    async fn tended(tasks: &'static str, terminals: &[Terminal]) -> (Vec<String>, Vec<String>) {
        let routes = vec![("GET", "/tasks", 200, tasks), NO_NOTES, ("*", "", 200, r#"{"ok":true}"#)];
        let (url, seen) = recording_board(routes).await;
        let (host, runtime) = goal_host(&url, &[]).await;
        // `true` stands in for the board's CLI, which the release goes through.
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("true"), host.directory());
        let read: Vec<TaskThread> =
            serde_json::from_value(serde_json::from_str::<serde_json::Value>(tasks).expect("tasks")["tasks"].clone()).expect("threads");
        glue.directory.put("redil", read);
        let mut bell = Doorbell::new();
        glue.tend_goals(&host, &mut bell, terminals).await;
        let closed = runtime
            .calls()
            .into_iter()
            .filter_map(|call| match call {
                Call::ClosePane(pane) => Some(pane),
                _ => None,
            })
            .collect();
        let written = lock(&seen).iter().filter(|line| line.starts_with("POST")).cloned().collect();
        (closed, written)
    }

    #[tokio::test]
    async fn a_parked_goal_ends_its_idle_agents_and_leaves_one_mid_turn() {
        let parked = r#"{"tasks":[{"message":{"id":"40","channel":"redil","text":"g","labels":{"goal":"40","goal.parked":"5"},"task":{"state":"ready"}}}]}"#;
        let mut terminals = goal_terminals();
        terminals.iter_mut().filter(|terminal| terminal.pane == "t7").for_each(|worker| worker.status = Status::Working);
        let (closed, _) = tended(parked, &terminals).await;
        assert_eq!(closed, ["t5"], "neither the worker mid-turn nor another goal's lead");
    }

    #[tokio::test]
    async fn a_restart_ends_the_lead_alone_and_marks_the_goal_restarted() {
        let restart = r#"{"tasks":[{"message":{"id":"40","channel":"redil","text":"g","labels":{"goal":"40","goal.restart":"5"},"task":{"state":"claimed"}}}]}"#;
        let (closed, written) = tended(restart, &goal_terminals()).await;
        assert_eq!(closed, ["t5"]);
        assert!(written.iter().any(|line| line.starts_with("POST /messages/40/labels") && line.contains("goal.restarted")), "{written:?}");
        assert!(written.iter().any(|line| line.contains(r#""unset":["goal.restart"]"#)), "{written:?}");
    }

    const HANDED: &str = r#"{"threads":[{"message":{"id":"61","channel":"redil","text":"Status","labels":{"note":"1","note.goal":"40"}},"replies":0}]}"#;

    /// Goal 40 with note 61 handed to it, and its lead in `w1:p1`.
    async fn noted() -> (Arc<Host>, Arc<crate::runtime::fake::FakeRuntime>, Glue, Arc<std::sync::Mutex<Vec<String>>>) {
        let (url, seen) = recording_board(vec![("GET", "/threads", 200, HANDED), ("*", "", 200, r#"{"ok":true}"#)]).await;
        let (host, runtime) = goal_host(&url, &[]).await;
        runtime.set_agent(agent_on("w1:p1", Status::Idle, 1));
        host.refresh().await.expect("the lead");
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("true"), host.directory());
        let goal = r#"{"message":{"id":"40","channel":"redil","text":"g","labels":{"goal":"40"},"task":{"state":"claimed"}},"replies":0}"#;
        glue.directory.put("redil", vec![serde_json::from_str(goal).expect("a goal")]);
        (host, runtime, glue, seen)
    }

    fn told(seen: &std::sync::Mutex<Vec<String>>) -> usize {
        lock(seen).iter().filter(|line| line.starts_with("POST /messages/61/labels") && line.contains("note.told")).count()
    }

    #[tokio::test]
    async fn a_note_the_lead_never_records_stays_owed_and_is_typed_again_only_after_a_backoff() {
        let (host, runtime, glue, seen) = noted().await;
        host.give_transcript("w1:p1", Vec::new());
        let idle = lead_of_40("w1:p1", Status::Idle);
        let mut bell = Doorbell::new();
        let missed = unix_now() + PATIENCE as i64 + 5;

        glue.tell_notes(&host, &idle).await;
        glue.tell_notes(&host, &idle).await;
        assert!(!glue.settle_told(&host, &mut bell, &idle, missed).await);
        glue.tell_notes(&host, &idle).await;
        assert_eq!((typed_into(&runtime, "w1:p1").len(), told(&seen)), (1, 0));

        assert!(glue.settle_told(&host, &mut bell, &idle, missed + BACKOFF as i64).await, "a note is due");
        glue.tell_notes(&host, &idle).await;
        let typed = typed_into(&runtime, "w1:p1");
        assert_eq!((typed.len(), told(&seen)), (2, 0), "{typed:?}");

        host.give_transcript("w1:p1", vec![you(&typed[1])]);
        glue.settle_told(&host, &mut bell, &idle, unix_now()).await;
        glue.tell_notes(&host, &idle).await;
        assert_eq!(typed_into(&runtime, "w1:p1").len(), 2);
        assert!(told(&seen) >= 1);
    }

    #[tokio::test]
    async fn a_note_the_lead_already_has_is_labelled_told_and_not_typed() {
        let (host, runtime, glue, seen) = noted().await;
        let line = "board: note #61 was added to your goal #40. Status Read each with: vb read <id>";
        host.give_transcript("w1:p1", vec![you(line)]);
        glue.tell_notes(&host, &lead_of_40("w1:p1", Status::Idle)).await;
        assert_eq!((typed_into(&runtime, "w1:p1").len(), told(&seen)), (0, 1));
    }

    #[tokio::test]
    async fn a_lead_whose_transcript_cannot_be_read_takes_a_note_by_starting_a_turn() {
        let (host, runtime, glue, seen) = noted().await;
        let mut bell = Doorbell::new();
        let idle = lead_of_40("w1:p1", Status::Idle);
        glue.tell_notes(&host, &idle).await;
        glue.settle_told(&host, &mut bell, &idle, unix_now()).await;
        assert_eq!(told(&seen), 0, "an emptied composer is no proof");
        runtime.set_agent(agent_on("w1:p1", Status::Working, 2));
        glue.settle_told(&host, &mut bell, &lead_of_40("w1:p1", Status::Working), unix_now()).await;
        assert_eq!((typed_into(&runtime, "w1:p1").len(), told(&seen)), (1, 1));
    }

    fn thinker_for(workers: Role) -> Option<Role> {
        thinker_with(DriverKinds::default(), workers)
    }

    fn thinker_with(kinds: DriverKinds, workers: Role) -> Option<Role> {
        let client = Client::for_test("http://127.0.0.1:9/api/board", "local:user:ada");
        let glue = Glue::new(client, PathBuf::from("true"), crate::board::channels::Shared::new()).with_driver_kinds(kinds);
        glue.settings.set("redil", AgentRole::Workers, Some(workers)).expect("the workers choice");
        glue.thinker("redil")
    }

    fn bare(harness: &str) -> Role {
        Role { harness: harness.to_owned(), model: None, effort: None }
    }

    #[test]
    fn claude_workers_think_on_claude_though_it_is_no_default_driver_kind() {
        let workers = Role {
            harness: "claude".to_owned(),
            model: Some(Model { provider: None, id: "sonnet".to_owned() }),
            effort: Some("high".to_owned()),
        };
        assert_eq!(thinker_for(workers.clone()), Some(workers));
    }

    #[test]
    fn hermes_workers_think_on_codex() {
        assert_eq!(thinker_for(bare("hermes")), Some(bare("codex")));
    }

    #[test]
    fn agy_workers_think_on_codex_unless_agy_is_a_driver_kind() {
        assert_eq!(thinker_for(bare("agy")), Some(bare("codex")));
        assert_eq!(thinker_with(DriverKinds::parse("codex,agy").expect("parses"), bare("agy")), Some(bare("agy")));
    }

    #[tokio::test]
    async fn a_lead_and_a_thinker_read_a_note_as_its_edits_left_it() {
        let listed = r#"{"threads":[{"message":{"id":"61","channel":"redil","text":"old words","labels":{"note":"1","note.blank":"1","note.files":"70"}},"replies":1,
            "last":{"id":"70","re":"61","text":"files","attachments":[{"id":"a2","name":"prices.pdf"}]}}]}"#;
        let (url, seen) = recording_board(vec![("GET", "/threads", 200, listed)]).await;
        let (host, _) = goal_host(&url, &[]).await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("true"), host.directory());
        let read = glue.note_threads(&host, "redil").await.expect("the notes");
        let names: Vec<&str> = read[0].message.attachments.iter().map(|file| file.name.as_str()).collect();
        assert_eq!((read[0].message.text.as_str(), names), ("", vec!["prices.pdf"]));
        assert_eq!(lock(&seen).len(), 1, "the listing's last reply holds the files");
    }

    #[tokio::test]
    async fn a_note_and_a_thought_open_no_goal() {
        let note = r#"{"message":{"id":"61","channel":"redil","text":"dark mode","labels":{"note":"1"}},"replies":[]}"#;
        let (url, seen) = recording_board(vec![("GET", "/messages/61", 200, note), ("*", "", 200, r#"{"ok":true}"#)]).await;
        let glue = Glue::new(Client::for_test(&url, "local:user:ada"), PathBuf::from("true"), crate::board::channels::Shared::new());
        glue.open_goal("61", "redil").await;
        assert_eq!(*lock(&seen), ["GET /messages/61"]);
    }
}
