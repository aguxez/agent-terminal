//! What a phone needs to be told, decided without I/O (`notify`) and handed
//! to a sender (`sender`); the note itself is sealed per phone (`seal`); the
//! phones this host knows are the store (`store`).
//!
//! Decisions come from events the host already produces: `ServerMsg::Asked`
//! and `ServerMsg::Resolved` on its broadcast, and the failures its adapters
//! read off a pane's screen. Nothing here needs a connected client, which is
//! the point: the phone gets told while the app is closed.

pub mod fcm;
pub mod links;
pub mod notify;
pub mod seal;
pub mod settle;
pub mod sender;
pub mod store;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use at_proto::{Fleet, Harness, NotifyKind, PaneId, PaneKind, PushNote, PushPlatform, PushRegistration, QuestionKind};

use tokio::sync::{mpsc, oneshot};

pub use links::Links;
pub use notify::{Event, Notifier, Outgoing};
pub use settle::Settle;
pub use seal::{seal, SealError};
pub use sender::{Delivery, Outbox, PushSender, SendError};
pub use store::Store;

/// Now in Unix seconds, what a note says about when it was sealed.
pub fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|span| span.as_secs()).unwrap_or(0)
}

/// A pane as the app names it (decision AL: the shade matches the sheet).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Named {
    pub harness: Harness,
    pub agent: String,
    pub place: String,
}

/// `hermes`, `claude`, `codex`, `agy`, or herdr's own name for a harness with no adapter.
fn harness_name(harness: &Harness) -> &str {
    match harness {
        Harness::Hermes => "hermes",
        Harness::Claude => "claude",
        Harness::Codex => "codex",
        Harness::Antigravity => "agy",
        Harness::Other(name) => name,
    }
}

/// Number the agents the way the app does: `<harness> NN`, counting one
/// harness's agents across the whole fleet in fleet order (`agentNumbers` and
/// `AppState.agents` in `app/lib/state/`), and name the place
/// `<workspace> › tab <n>`.
///
/// One per fleet: naming a pane is a pass over every pane, and the notifier
/// names every pane it reads.
#[derive(Default)]
pub struct Names(HashMap<PaneId, Named>);

impl Names {
    pub fn of(fleet: &Fleet) -> Self {
        let mut counts: HashMap<&str, u16> = HashMap::new();
        let mut names = HashMap::new();
        for workspace in &fleet.workspaces {
            for pane in &workspace.panes {
                let PaneKind::Agent { harness, .. } = &pane.kind else { continue };
                let count = {
                    let slot = counts.entry(harness_name(harness)).or_insert(0);
                    *slot += 1;
                    *slot
                };
                names.insert(
                    pane.id.clone(),
                    Named {
                        harness: harness.clone(),
                        agent: format!("{} {count:02}", harness_name(harness)),
                        place: format!("{} › tab {}", workspace.label, pane.tab),
                    },
                );
            }
        }
        Self(names)
    }

    pub fn get(&self, pane: &PaneId) -> Option<&Named> {
        self.0.get(pane)
    }

    /// A pane bound to a board profile is named by it (`hermes-8`), in the
    /// subtitle and the group summary (goal #1488's redraw, answer 3a); the
    /// rest stay numbered as the app numbers them.
    pub fn with_profiles(mut self, profiles: impl IntoIterator<Item = (PaneId, String)>) -> Self {
        for (pane, profile) in profiles {
            if let Some(named) = self.0.get_mut(&pane) {
                named.agent = profile;
            }
        }
        self
    }
}

/// The harness a board profile runs, for an agent whose terminal the fleet
/// no longer holds: the profile's name before its number (`hermes-8`).
pub fn harness_of_profile(profile: &str) -> Harness {
    let base = profile.rsplit_once('-').filter(|(_, n)| n.chars().all(|c| c.is_ascii_digit())).map_or(profile, |(base, _)| base);
    match base {
        "hermes" => Harness::Hermes,
        "claude" => Harness::Claude,
        "codex" => Harness::Codex,
        "agy" | "antigravity" => Harness::Antigravity,
        other => Harness::Other(other.to_owned()),
    }
}

/// One pane's name, for a caller that holds no map of the fleet.
pub fn named(fleet: &Fleet, pane: &PaneId) -> Option<Named> {
    Names::of(fleet).get(pane).cloned()
}

/// Which switch a question asks about. Anything the adapter could not read
/// still asks you something, so it belongs to Questions.
pub fn question_kind(kind: &QuestionKind) -> NotifyKind {
    match kind {
        QuestionKind::Approve { .. } => NotifyKind::Approvals,
        QuestionKind::Choose { .. } | QuestionKind::Text | QuestionKind::Unreadable { .. } => NotifyKind::Questions,
        QuestionKind::Secret { .. } => NotifyKind::Secrets,
    }
}

/// What a note is about, for a log line that names no text: the pane, or
/// `<channel>#<task>` for a hold or a goal, which have none.
pub fn note_pane(note: &PushNote) -> PaneId {
    match note {
        PushNote::Asked { question, .. } => question.pane.clone(),
        PushNote::Resolved { pane, .. } | PushNote::Failed { pane, .. } => pane.clone(),
        PushNote::Held { channel, task, .. } | PushNote::HoldLifted { channel, task, .. } => {
            PaneId(format!("{}#{}", channel.0, task.0))
        }
        PushNote::GoalFailed { channel, goal, .. } | PushNote::GoalDone { channel, goal, .. } => {
            PaneId(format!("{}#{}", channel.0, goal.0))
        }
    }
}

/// The id an ask and its resolution share: answering anywhere replaces the
/// notification instead of leaving it to be cleared one by one.
pub fn collapse(note: &PushNote) -> String {
    match note {
        // One per pane, not per episode: a question that comes back under a
        // new episode, and its resolution, replace the same notification.
        PushNote::Asked { host, session, question, .. } => format!("ask:{}:{}", scope(host, session), question.pane.0),
        PushNote::Resolved { host, session, pane, .. } => format!("ask:{}:{}", scope(host, session), pane.0),
        PushNote::Failed { host, session, pane, .. } => format!("failed:{}:{}", scope(host, session), pane.0),
        // A hold and its lift share one id, as an ask and its resolution do.
        PushNote::Held { host, session, channel, task, .. } | PushNote::HoldLifted { host, session, channel, task, .. } => {
            format!("hold:{}:{}", scope(host, session), scope(&channel.0, &task.0))
        }
        PushNote::GoalFailed { host, session, channel, goal, .. } => {
            format!("goal:{}:{}", scope(host, session), scope(&channel.0, &goal.0))
        }
        PushNote::GoalDone { host, session, channel, goal, .. } => {
            format!("done:{}:{}", scope(host, session), scope(&channel.0, &goal.0))
        }
    }
}

/// Which host and session a pane id belongs to, as six hex digits: a phone
/// paired with several hosts sees the same pane ids on each, and the push
/// service sees the collapse id, so the names stay out of it.
fn scope(host: &str, session: &str) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(format!("{host}\0{session}"));
    digest[..3].iter().map(|byte| format!("{byte:02x}")).collect()
}

/// The registrations this host holds, and where a sealed note goes.
pub struct Push {
    phones: Arc<Phones>,
    sender: Option<Arc<dyn PushSender>>,
    /// Where a `Desktop` registration's notes go instead of the sender.
    links: Links,
    /// The devices file of osewa: a registration belongs to one of its lines,
    /// and goes when the line does. None checks nothing (tests).
    devices: Option<PathBuf>,
    /// The queue one worker sends from, started by the first note: a slow push
    /// service lags only itself, never the stream of events the notifier reads.
    queue: OnceLock<mpsc::Sender<Queued>>,
}

/// A short name for a phone's push key in a log line: the key is public, but a
/// line need not carry it whole, and the token never appears.
fn fingerprint(key: &str) -> String {
    use sha2::{Digest, Sha256};
    Sha256::digest(key.as_bytes())[..4].iter().map(|byte| format!("{byte:02x}")).collect()
}

/// The registrations, shared with the send queue so it can forget a phone the
/// push service says is gone.
struct Phones {
    store: Mutex<Store>,
    /// One register or unregister at a time. Each one computes the new list from
    /// the old one and then writes it off the worker, holding neither the
    /// store's lock nor a tokio worker across the write: two that ran at once
    /// would each look at the same old list and one would be lost.
    writing: tokio::sync::Mutex<()>,
}

impl Phones {
    fn lock(&self) -> std::sync::MutexGuard<'_, Store> {
        crate::state::lock(&self.store)
    }

    /// Forget the phone a note was sealed to, when the push service said its
    /// token is dead. Only while it still holds that token: a phone that
    /// registered again since (a new token) stays. Returns whether it went.
    async fn forget_gone(&self, gone: &PushRegistration) -> Result<bool, String> {
        let _serial = self.writing.lock().await;
        let (path, kept) = {
            let store = self.lock();
            let kept: Vec<PushRegistration> =
                store.phones().iter().filter(|phone| !(phone.key == gone.key && phone.token == gone.token)).cloned().collect();
            if kept.len() == store.phones().len() {
                return Ok(false);
            }
            (store.path().map(Path::to_path_buf), kept)
        };
        save(path, &kept).await?;
        self.lock().keep(kept);
        Ok(true)
    }
}

/// How many sealed notes may wait for the sender before the newest is dropped.
const QUEUE_DEPTH: usize = 256;

/// How long one send may take before the next note goes ahead of it.
const SEND_PATIENCE: Duration = Duration::from_secs(20);

enum Queued {
    Send(Box<Delivery>),
    /// Answered once every note queued before it has been handled.
    Drained(oneshot::Sender<()>),
}

impl Push {
    pub fn new(store: Store, sender: Option<Box<dyn PushSender>>) -> Self {
        Self {
            phones: Arc::new(Phones { store: Mutex::new(store), writing: tokio::sync::Mutex::new(()) }),
            sender: sender.map(Arc::from),
            links: Links::default(),
            devices: None,
            queue: OnceLock::new(),
        }
    }

    /// Bind every registration to a line of osewa's devices file `path`.
    pub fn with_devices(mut self, path: PathBuf) -> Self {
        self.devices = Some(path);
        self
    }

    /// A host with no store on disk and no sender: tests, and a host built
    /// before it is given the real one.
    pub fn none() -> Self {
        Self::new(Store::in_memory(), None)
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Store> {
        self.phones.lock()
    }

    /// The device keys osewa enrolls now, or None when there is no file to
    /// check against or it cannot be read: a file that will not read is not
    /// "everyone left", and no phone is dropped on it.
    fn enrolled(&self) -> Option<HashSet<String>> {
        let path = self.devices.as_ref()?;
        match crate::enroll_name::read_devices(path) {
            Ok(lines) => Some(lines.into_iter().map(|line| line.key).collect()),
            Err(error) => {
                eprintln!("push: the devices file could not be read ({error:#}); no registration is checked against it");
                None
            }
        }
    }

    pub async fn register(&self, phone: PushRegistration) -> Result<(), String> {
        if let Some(enrolled) = self.enrolled() {
            if !enrolled.contains(&phone.device) {
                return Err("this device is not enrolled with this host".into());
            }
        }
        let _serial = self.phones.writing.lock().await;
        let (path, phones) = {
            let store = self.lock();
            (store.path().map(Path::to_path_buf), store.replaced_by(phone)?)
        };
        save(path, &phones).await?;
        self.lock().keep(phones);
        Ok(())
    }

    pub async fn unregister(&self, key: &str) -> Result<(), String> {
        let _serial = self.phones.writing.lock().await;
        let (path, phones) = {
            let store = self.lock();
            (store.path().map(Path::to_path_buf), store.without(key)?)
        };
        let Some(phones) = phones else { return Ok(()) };
        save(path, &phones).await?;
        self.lock().keep(phones);
        Ok(())
    }

    /// Forget the phones whose device osewa no longer enrolls (unpaired or
    /// forgotten), so a note is never sealed to a phone that left. Returns how
    /// many went.
    pub async fn drop_unenrolled(&self) -> Result<usize, String> {
        let Some(enrolled) = self.enrolled() else { return Ok(0) };
        if self.with_phones(|phones| phones.iter().all(|phone| enrolled.contains(&phone.device))) {
            return Ok(0);
        }
        let _serial = self.phones.writing.lock().await;
        let (path, kept, dropped) = {
            let store = self.lock();
            let kept: Vec<PushRegistration> =
                store.phones().iter().filter(|phone| enrolled.contains(&phone.device)).cloned().collect();
            (store.path().map(Path::to_path_buf), kept.clone(), store.phones().len() - kept.len())
        };
        if dropped == 0 {
            return Ok(0);
        }
        save(path, &kept).await?;
        self.lock().keep(kept);
        Ok(dropped)
    }

    /// The phones as the caller needs them, under the store's lock: a note is
    /// decided per phone, and a host with ten registrations need not copy the
    /// list for every event.
    pub fn with_phones<T>(&self, use_them: impl FnOnce(&[PushRegistration]) -> T) -> T {
        use_them(self.lock().phones())
    }

    /// Whether any phone switched this kind on; a host with none needs no reads.
    pub fn wants(&self, kind: NotifyKind) -> bool {
        self.with_phones(|phones| phones.iter().any(|phone| phone.kinds.contains(&kind)))
    }

    pub fn links(&self) -> &Links {
        &self.links
    }

    /// Queue one sealed note for the sender, in the order notes were decided.
    /// A desktop's goes straight to its open connections, or nowhere.
    /// `false` means there is no sender, or the queue is full and this note was
    /// dropped (a phone that misses one is told again by the next).
    pub fn enqueue(&self, delivery: Delivery) -> bool {
        if delivery.registration.platform == PushPlatform::Desktop {
            if self.links.deliver(&delivery.registration.device, &delivery.envelope) > 0 {
                eprintln!("push: {} for {} sent", delivery.kind.as_str(), delivery.pane.0);
            }
            return true;
        }
        let Some(sender) = &self.sender else { return false };
        self.queue(sender).try_send(Queued::Send(Box::new(delivery))).is_ok()
    }

    /// Wait until every note queued so far has been sent or has failed.
    pub async fn drain(&self) {
        let Some(sender) = &self.sender else { return };
        let (done, drained) = oneshot::channel();
        if self.queue(sender).send(Queued::Drained(done)).await.is_ok() {
            let _ = drained.await;
        }
    }

    fn queue(&self, sender: &Arc<dyn PushSender>) -> &mpsc::Sender<Queued> {
        self.queue.get_or_init(|| {
            let (queued, mut waiting) = mpsc::channel(QUEUE_DEPTH);
            let sender = Arc::clone(sender);
            let phones = Arc::clone(&self.phones);
            tokio::spawn(async move {
                while let Some(item) = waiting.recv().await {
                    match item {
                        Queued::Send(delivery) => {
                            let (kind, pane) = (delivery.kind, delivery.pane.0.clone());
                            match tokio::time::timeout(SEND_PATIENCE, sender.send(&delivery)).await {
                                Ok(Ok(())) => eprintln!("push: {} for {pane} sent", kind.as_str()),
                                Ok(Err(SendError::Gone(why))) => {
                                    let phone = fingerprint(&delivery.registration.key);
                                    match phones.forget_gone(&delivery.registration).await {
                                        Ok(true) => eprintln!("push: {} for {pane} not sent, phone {phone} forgotten: {why}", kind.as_str()),
                                        Ok(false) => eprintln!("push: {} for {pane} not sent, phone {phone} already re-registered: {why}", kind.as_str()),
                                        Err(error) => eprintln!("push: {} for {pane} not sent, phone {phone} gone but not forgotten ({error}): {why}", kind.as_str()),
                                    }
                                }
                                Ok(Err(error)) => eprintln!("push: {} for {pane} was not sent: {error}", kind.as_str()),
                                Err(_) => eprintln!("push: {} for {pane} was not sent: the push service did not answer", kind.as_str()),
                            }
                        }
                        Queued::Drained(done) => {
                            let _ = done.send(());
                        }
                    }
                }
            });
            queued
        })
    }

    /// Whether a note has anywhere to go.
    pub fn sends(&self) -> bool {
        self.sender.is_some()
    }

    /// Where notes go, for a log line that names no token and no text.
    pub fn destination(&self) -> Option<String> {
        self.sender.as_ref().map(|sender| sender.describe())
    }
}

/// Writes the list off the worker: a save is one small file and an fsync, which
/// is enough to hold a tokio worker (and a phone waiting for its answer) up.
async fn save(path: Option<PathBuf>, phones: &[PushRegistration]) -> Result<(), String> {
    let written = phones.to_vec();
    tokio::task::spawn_blocking(move || store::save(path.as_deref(), &written))
        .await
        .map_err(|error| format!("saving the phone list failed: {error}"))?
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{AgentStatus, Pane, Revision, Workspace, WorkspaceId};

    fn agent(pane: &str, tab: u16, harness: Harness) -> Pane {
        Pane {
            id: PaneId(pane.into()),
            tab,
            kind: PaneKind::Agent { harness, status: AgentStatus::Blocked, completion_seq: 1, state_change_seq: 1 },
            title: String::new(),
            size: None,
            seen: false,
            subagents: 0,
            member: None,
        }
    }

    fn shell(pane: &str, tab: u16) -> Pane {
        Pane { id: PaneId(pane.into()), tab, kind: PaneKind::Shell, title: String::new(), size: None, seen: true, subagents: 0, member: None }
    }

    /// The fleet the app's own screenshots use: two hermes in one workspace,
    /// a shell between them, then a claude and a codex elsewhere.
    fn fleet() -> Fleet {
        Fleet {
            revision: Revision(1),
            workspaces: vec![
                Workspace {
                    id: WorkspaceId("w1".into()),
                    label: "screens".into(),
                    repo: None,
                    linked_worktree: false,
                    path: None,
                    channel: None,
                    panes: vec![agent("w1:p1", 1, Harness::Hermes), shell("w1:p2", 2), agent("w1:p3", 3, Harness::Hermes)],
                },
                Workspace {
                    id: WorkspaceId("w2".into()),
                    label: "nails".into(),
                    repo: None,
                    linked_worktree: false,
                    path: None,
                    channel: None,
                    panes: vec![agent("w2:p1", 1, Harness::Claude), agent("w2:p2", 2, Harness::Other("opencode".into()))],
                },
            ],
        }
    }

    #[test]
    fn agents_are_numbered_per_harness_in_fleet_order() {
        let fleet = fleet();
        let named = |pane: &str| named(&fleet, &PaneId(pane.into())).expect("the pane is an agent");
        assert_eq!(named("w1:p1").agent, "hermes 01");
        assert_eq!(named("w1:p3").agent, "hermes 02");
        assert_eq!(named("w2:p1").agent, "claude 01");
        assert_eq!(named("w2:p2").agent, "opencode 01");
    }

    #[test]
    fn a_board_agent_takes_its_profile_and_the_rest_keep_their_numbers() {
        let names = Names::of(&fleet()).with_profiles([(PaneId("w1:p3".into()), "hermes-8".into()), (PaneId("w9:p9".into()), "ghost".into())]);
        let agent = |pane: &str| names.get(&PaneId(pane.into())).expect("an agent").agent.clone();
        assert_eq!(agent("w1:p3"), "hermes-8");
        assert_eq!(agent("w1:p1"), "hermes 01", "numbers stay as the app counts them");
        assert!(names.get(&PaneId("w9:p9".into())).is_none(), "a profile with no pane in the fleet names nothing");
    }

    #[test]
    fn a_place_is_the_workspace_and_its_tab_position() {
        let fleet = fleet();
        let place = |pane: &str| named(&fleet, &PaneId(pane.into())).expect("an agent").place;
        assert_eq!(place("w1:p1"), "screens › tab 1");
        assert_eq!(place("w1:p3"), "screens › tab 3");
        assert_eq!(place("w2:p2"), "nails › tab 2");
    }

    #[test]
    fn a_shell_or_a_pane_that_left_has_no_name() {
        let fleet = fleet();
        assert!(named(&fleet, &PaneId("w1:p2".into())).is_none());
        assert!(named(&fleet, &PaneId("w9:p9".into())).is_none());
    }

    #[test]
    fn a_harness_the_host_does_not_know_keeps_herdrs_name() {
        let fleet = fleet();
        let found = named(&fleet, &PaneId("w2:p2".into())).expect("an agent");
        assert_eq!(found.harness, Harness::Other("opencode".into()));
        assert_eq!(found.agent, "opencode 01");
    }

    #[test]
    fn each_question_kind_belongs_to_one_switch() {
        assert_eq!(question_kind(&QuestionKind::Approve { command: None, more: Vec::new() }), NotifyKind::Approvals);
        assert_eq!(question_kind(&QuestionKind::Choose { options: vec!["a".into()] }), NotifyKind::Questions);
        assert_eq!(question_kind(&QuestionKind::Text), NotifyKind::Questions);
        assert_eq!(question_kind(&QuestionKind::Unreadable { tail: vec![] }), NotifyKind::Questions);
        assert_eq!(question_kind(&QuestionKind::Secret { need: "sudo".into(), lines: vec![] }), NotifyKind::Secrets);
    }

    fn registration(device: &str) -> PushRegistration {
        use base64::engine::general_purpose::STANDARD as BASE64;
        use base64::Engine;
        PushRegistration {
            platform: at_proto::PushPlatform::Android,
            token: format!("token-{device}"),
            key: BASE64.encode([7u8; 32]),
            device: device.into(),
            kinds: vec![NotifyKind::Approvals],
        }
    }

    fn devices_file(lines: &[&str]) -> PathBuf {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|span| span.as_nanos()).unwrap_or(0);
        let dir = std::env::temp_dir().join(format!("at-push-devices-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a scratch folder");
        let path = dir.join("devices");
        rewrite_devices(&path, lines);
        path
    }

    fn rewrite_devices(path: &Path, lines: &[&str]) {
        let body: String = lines.iter().map(|key| format!("{{\"name\":\"phone\",\"key\":\"{key}\"}}\n")).collect();
        std::fs::write(path, body).expect("the devices file");
    }

    #[tokio::test]
    async fn a_registration_belongs_to_an_enrolled_device_and_goes_with_it() {
        let devices = devices_file(&["mine"]);
        let push = Push::new(Store::in_memory(), None).with_devices(devices.clone());
        assert!(push.register(registration("stranger")).await.is_err(), "a device osewa does not enroll is refused");
        push.register(registration("mine")).await.expect("an enrolled device registers");
        assert!(push.wants(NotifyKind::Approvals));

        rewrite_devices(&devices, &["someone-else"]);
        assert_eq!(push.drop_unenrolled().await, Ok(1), "unpairing the device drops its registration");
        assert!(!push.wants(NotifyKind::Approvals));
    }

    #[tokio::test]
    async fn an_unreadable_devices_file_drops_nobody() {
        let devices = devices_file(&["mine"]);
        let push = Push::new(Store::in_memory(), None).with_devices(devices.clone());
        push.register(registration("mine")).await.expect("registered");
        std::fs::remove_file(&devices).expect("remove");
        std::fs::create_dir(&devices).expect("a directory where the file was");
        assert_eq!(push.drop_unenrolled().await, Ok(0));
        assert!(push.wants(NotifyKind::Approvals));
    }

    /// A push service that takes a long while to answer.
    struct Slow(std::sync::atomic::AtomicUsize);

    impl PushSender for Slow {
        fn send<'a>(&'a self, _: &'a Delivery) -> sender::SendFuture<'a> {
            Box::pin(async move {
                tokio::time::sleep(Duration::from_millis(150)).await;
                self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(())
            })
        }

        fn describe(&self) -> String {
            "slow".into()
        }
    }

    #[tokio::test]
    async fn a_slow_push_service_is_waited_on_off_the_caller() {
        let slow = Arc::new(Slow(std::sync::atomic::AtomicUsize::new(0)));
        struct Shared(Arc<Slow>);
        impl PushSender for Shared {
            fn send<'a>(&'a self, delivery: &'a Delivery) -> sender::SendFuture<'a> {
                self.0.send(delivery)
            }
            fn describe(&self) -> String {
                self.0.describe()
            }
        }
        let push = Push::new(Store::in_memory(), Some(Box::new(Shared(Arc::clone(&slow)))));
        let delivery = || Delivery {
            kind: NotifyKind::Approvals,
            pane: PaneId("w1:p1".into()),
            registration: registration("mine"),
            envelope: at_proto::PushEnvelope { v: 1, epk: String::new(), nonce: String::new(), ct: String::new() },
            collapse: "ask:w1:p1".into(),
            thread: "devbox".into(),
        };
        let started = std::time::Instant::now();
        assert!(push.enqueue(delivery()));
        assert!(push.enqueue(delivery()));
        assert!(started.elapsed() < Duration::from_millis(100), "queueing a note does not wait for the service");
        assert_eq!(slow.0.load(std::sync::atomic::Ordering::SeqCst), 0);
        push.drain().await;
        assert_eq!(slow.0.load(std::sync::atomic::Ordering::SeqCst), 2, "both went, in order");
    }

    /// A push service that answers every note with the same refusal.
    struct Answers(SendError);

    impl PushSender for Answers {
        fn send<'a>(&'a self, _: &'a Delivery) -> sender::SendFuture<'a> {
            let answer = self.0.clone();
            Box::pin(async move { Err(answer) })
        }

        fn describe(&self) -> String {
            "a refusing service".into()
        }
    }

    fn note_to(phone: PushRegistration) -> Delivery {
        Delivery {
            kind: NotifyKind::Approvals,
            pane: PaneId("w1:p1".into()),
            registration: phone,
            envelope: at_proto::PushEnvelope { v: 1, epk: String::new(), nonce: String::new(), ct: String::new() },
            collapse: "ask:w1:p1".into(),
            thread: "devbox".into(),
        }
    }

    fn scratch_store() -> (Store, PathBuf) {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|span| span.as_nanos()).unwrap_or(0);
        let dir = std::env::temp_dir().join(format!("at-push-gone-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a scratch folder");
        let path = dir.join("push.json");
        (Store::open(path.clone()).expect("a store"), path)
    }

    #[tokio::test]
    async fn a_phone_the_push_service_calls_gone_is_forgotten_on_disk_too() {
        let (store, path) = scratch_store();
        let push = Push::new(store, Some(Box::new(Answers(SendError::Gone("UNREGISTERED".into())))));
        push.register(registration("mine")).await.expect("registered");
        assert!(push.enqueue(note_to(registration("mine"))));
        push.drain().await;
        assert!(!push.wants(NotifyKind::Approvals), "no later note is sealed to it");
        let reopened = Store::open(path.clone()).expect("the store reopens");
        assert!(reopened.phones().is_empty(), "the file forgot it too");
        std::fs::remove_dir_all(path.parent().expect("its folder")).ok();
    }

    #[tokio::test]
    async fn a_phone_that_registered_a_new_token_since_is_kept() {
        let push = Push::new(Store::in_memory(), Some(Box::new(Answers(SendError::Gone("UNREGISTERED".into())))));
        let mut fresh = registration("mine");
        fresh.token = "token-after-reinstall".into();
        push.register(fresh).await.expect("registered");
        assert!(push.enqueue(note_to(registration("mine"))), "a note sealed before it registered again");
        push.drain().await;
        assert!(push.wants(NotifyKind::Approvals), "the old token's death is not the new one's");
    }

    #[tokio::test]
    async fn any_other_refusal_keeps_the_phone() {
        let push = Push::new(Store::in_memory(), Some(Box::new(Answers(SendError::Failed("FCM answered 500".into())))));
        push.register(registration("mine")).await.expect("registered");
        assert!(push.enqueue(note_to(registration("mine"))));
        push.drain().await;
        assert!(push.wants(NotifyKind::Approvals));
    }
}
