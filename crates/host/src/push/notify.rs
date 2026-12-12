//! What to tell which phone. A function of (state, event), no I/O: the host
//! feeds it what it already publishes and reads, and hands the notes out.
//!
//! Rules (decision AL): one notification per pane per blocked episode; a
//! resolution only reaches the phones that got that ask; a failed turn
//! notifies once; a phone only hears the kinds it switched on; nothing is
//! ever sent for an agent that merely finished. A hold notifies once per task
//! until it is lifted, and its lift reaches only the phones told; a failed goal
//! notifies once, under Failed turns; a goal its lead completed notifies once
//! per completion, under Finished goals; one the person closed never does.

use std::collections::{HashMap, HashSet};

use at_proto::{ChannelId, NotifyKind, PaneId, PushNote, PushRegistration, TaskId};

use crate::push::question_kind;

/// Something the host saw.
#[derive(Debug, Clone)]
pub enum Event {
    /// A question opened: `PushNote::Asked`. The same episode twice is one ask.
    Asked(PushNote),
    /// That episode is over: `PushNote::Resolved`.
    Resolved(PushNote),
    /// The same question came back under a new episode (herdr's status
    /// flickered): the phones that were told get the new episode in place,
    /// which their OS shows without alerting again.
    Replaced { resolved: Box<PushNote>, asked: Box<PushNote> },
    /// A turn failed; `key` tells two failures of one pane apart.
    Failed { note: PushNote, key: String },
    /// The screen shows no failure any more, so the same one later is new.
    FailureGone(PaneId),
    /// A task or goal went on hold for the person: `PushNote::Held`.
    Held(PushNote),
    /// That hold is over: `PushNote::HoldLifted`.
    HoldLifted(PushNote),
    /// A goal failed: `PushNote::GoalFailed`.
    GoalFailed(PushNote),
    /// A failed goal the host saw before any phone could have been told, so it
    /// is never announced later.
    GoalFailedBefore { channel: ChannelId, goal: TaskId },
    /// A goal its lead (or itself) completed: `PushNote::GoalDone`. `finished`
    /// is when, so a goal reopened and done again is a new one.
    GoalDone { note: PushNote, finished: Option<i64> },
    /// A done goal the host saw before any phone could have been told.
    GoalDoneBefore { channel: ChannelId, goal: TaskId, finished: Option<i64> },
}

/// One note for one phone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outgoing {
    pub registration: PushRegistration,
    pub note: PushNote,
    /// Which switch the note belongs to, so the channel and the log line
    /// match even when the note is a resolution.
    pub kind: NotifyKind,
}

#[derive(Default)]
pub struct Notifier {
    /// the kind and the phones told about each (pane, episode), so a repeat is
    /// silent and a resolution reaches only them
    asked: HashMap<(PaneId, u64), (NotifyKind, Vec<String>)>,
    /// the failure each pane showed last, so one failed turn notifies once
    failed: HashMap<PaneId, String>,
    /// the phones told about each hold, so a lift reaches only them
    held: HashMap<(ChannelId, TaskId), Vec<String>>,
    /// the failed goals already told (or seen before anyone could be)
    goals_failed: HashSet<(ChannelId, TaskId)>,
    /// The completion each goal was last told or primed for.
    goals_done: HashMap<(ChannelId, TaskId), Option<i64>>,
}

impl Notifier {
    pub fn decide(&mut self, event: Event, phones: &[PushRegistration]) -> Vec<Outgoing> {
        match event {
            Event::Asked(note) => self.asked(note, phones),
            Event::Resolved(note) => self.resolved(note, phones),
            Event::Replaced { resolved, asked } => self.replaced(*resolved, *asked, phones),
            Event::Failed { note, key } => self.failed(note, key, phones),
            Event::FailureGone(pane) => {
                self.failed.remove(&pane);
                Vec::new()
            }
            Event::Held(note) => self.held(note, phones),
            Event::HoldLifted(note) => self.lifted(note, phones),
            Event::GoalFailed(note) => self.goal_failed(note, phones),
            Event::GoalDone { note, finished } => self.goal_done(note, finished, phones),
            Event::GoalDoneBefore { channel, goal, finished } => {
                self.goals_done.insert((channel, goal), finished);
                Vec::new()
            }
            Event::GoalFailedBefore { channel, goal } => {
                self.goals_failed.insert((channel, goal));
                Vec::new()
            }
        }
    }

    /// The holds the phones were told about, so the host can lift the ones
    /// that are gone.
    pub fn holds(&self) -> Vec<(ChannelId, TaskId)> {
        self.held.keys().cloned().collect()
    }

    /// Whether this failed goal was already told or primed.
    pub fn knows_goal_failed(&self, channel: &ChannelId, goal: &TaskId) -> bool {
        self.goals_failed.contains(&(channel.clone(), goal.clone()))
    }

    fn held(&mut self, note: PushNote, phones: &[PushRegistration]) -> Vec<Outgoing> {
        let PushNote::Held { channel, task, .. } = &note else { return Vec::new() };
        // A hold stays open until it is lifted, so a phone that registers or
        // switches Holds on meanwhile still hears of it, once.
        let told = self.held.entry((channel.clone(), task.clone())).or_default();
        let new = phones
            .iter()
            .filter(|phone| phone.kinds.contains(&NotifyKind::Holds) && !told.contains(&phone.key))
            .cloned()
            .collect::<Vec<_>>();
        told.extend(new.iter().map(|phone| phone.key.clone()));
        new.into_iter().map(|registration| Outgoing { registration, note: note.clone(), kind: NotifyKind::Holds }).collect()
    }

    fn lifted(&mut self, note: PushNote, phones: &[PushRegistration]) -> Vec<Outgoing> {
        let PushNote::HoldLifted { channel, task, .. } = &note else { return Vec::new() };
        let Some(told) = self.held.remove(&(channel.clone(), task.clone())) else { return Vec::new() };
        phones
            .iter()
            .filter(|phone| told.contains(&phone.key))
            .map(|registration| Outgoing { registration: registration.clone(), note: note.clone(), kind: NotifyKind::Holds })
            .collect()
    }

    fn goal_failed(&mut self, note: PushNote, phones: &[PushRegistration]) -> Vec<Outgoing> {
        let PushNote::GoalFailed { channel, goal, .. } = &note else { return Vec::new() };
        if !self.goals_failed.insert((channel.clone(), goal.clone())) {
            return Vec::new();
        }
        phones
            .iter()
            .filter(|phone| phone.kinds.contains(&NotifyKind::Failed))
            .map(|registration| Outgoing { registration: registration.clone(), note: note.clone(), kind: NotifyKind::Failed })
            .collect()
    }

    /// Whether this completion of the goal was already told or primed.
    pub fn knows_goal_done(&self, channel: &ChannelId, goal: &TaskId, finished: Option<i64>) -> bool {
        self.goals_done.get(&(channel.clone(), goal.clone())) == Some(&finished)
    }

    fn goal_done(&mut self, note: PushNote, finished: Option<i64>, phones: &[PushRegistration]) -> Vec<Outgoing> {
        let PushNote::GoalDone { channel, goal, .. } = &note else { return Vec::new() };
        if self.goals_done.insert((channel.clone(), goal.clone()), finished) == Some(finished) {
            return Vec::new();
        }
        phones
            .iter()
            .filter(|phone| phone.kinds.contains(&NotifyKind::Done))
            .map(|registration| Outgoing { registration: registration.clone(), note: note.clone(), kind: NotifyKind::Done })
            .collect()
    }

    /// The episodes the phones were told about, so a broadcast the host lost can
    /// be worked out again from the fleet.
    pub fn asked_episodes(&self) -> Vec<(PaneId, u64)> {
        self.asked.keys().cloned().collect()
    }

    /// Whether the phones were told about this episode.
    pub fn told_about(&self, pane: &PaneId, episode: u64) -> bool {
        self.asked.contains_key(&(pane.clone(), episode))
    }

    /// Whether the notifier holds a failure for this pane at all.
    pub fn knows_failure(&self, pane: &PaneId) -> bool {
        self.failed.contains_key(pane)
    }

    fn asked(&mut self, note: PushNote, phones: &[PushRegistration]) -> Vec<Outgoing> {
        let PushNote::Asked { question, .. } = &note else { return Vec::new() };
        let slot = (question.pane.clone(), question.episode);
        if self.asked.contains_key(&slot) {
            return Vec::new();
        }
        let kind = question_kind(&question.kind);
        let told = phones.iter().filter(|phone| phone.kinds.contains(&kind)).cloned().collect::<Vec<_>>();
        self.asked.insert(slot, (kind, told.iter().map(|phone| phone.key.clone()).collect()));
        told.into_iter().map(|registration| Outgoing { registration, note: note.clone(), kind }).collect()
    }

    fn resolved(&mut self, note: PushNote, phones: &[PushRegistration]) -> Vec<Outgoing> {
        let PushNote::Resolved { pane, episode, .. } = &note else { return Vec::new() };
        let Some((kind, told)) = self.asked.remove(&(pane.clone(), *episode)) else { return Vec::new() };
        phones
            .iter()
            .filter(|phone| told.contains(&phone.key))
            .map(|registration| Outgoing { registration: registration.clone(), note: note.clone(), kind })
            .collect()
    }

    fn replaced(&mut self, resolved: PushNote, asked: PushNote, phones: &[PushRegistration]) -> Vec<Outgoing> {
        let (PushNote::Resolved { pane, episode, .. }, PushNote::Asked { question, .. }) = (&resolved, &asked) else {
            return Vec::new();
        };
        let Some((was, told)) = self.asked.remove(&(pane.clone(), *episode)) else {
            return self.asked(asked, phones);
        };
        // The new question may belong to another switch, so it goes out as its
        // own kind and only to the phones that were told and have that kind on.
        let kind = question_kind(&question.kind);
        let mut reached = Vec::new();
        let mut out = Vec::new();
        for phone in phones.iter().filter(|phone| told.contains(&phone.key)) {
            if phone.kinds.contains(&kind) {
                reached.push(phone.key.clone());
                out.push(Outgoing { registration: phone.clone(), note: asked.clone(), kind });
            } else {
                // This phone switched the new kind off, so the notification it
                // shows is about an episode that is over and has to clear.
                out.push(Outgoing { registration: phone.clone(), note: resolved.clone(), kind: was });
            }
        }
        self.asked.insert((question.pane.clone(), question.episode), (kind, reached));
        out
    }

    fn failed(&mut self, note: PushNote, key: String, phones: &[PushRegistration]) -> Vec<Outgoing> {
        let PushNote::Failed { pane, .. } = &note else { return Vec::new() };
        if self.failed.get(pane) == Some(&key) {
            return Vec::new();
        }
        self.failed.insert(pane.clone(), key);
        phones
            .iter()
            .filter(|phone| phone.kinds.contains(&NotifyKind::Failed))
            .map(|registration| Outgoing { registration: registration.clone(), note: note.clone(), kind: NotifyKind::Failed })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{Harness, PushPlatform, Question, QuestionKind};

    fn pane() -> PaneId {
        PaneId("w1:p1".into())
    }

    fn phone(key: &str, kinds: &[NotifyKind]) -> PushRegistration {
        PushRegistration { platform: PushPlatform::Android, token: format!("token-{key}"), key: key.into(), device: "device-key".into(), kinds: kinds.to_vec() }
    }

    fn approve() -> QuestionKind {
        QuestionKind::Approve { command: None, more: Vec::new() }
    }

    fn asked(pane: &PaneId, episode: u64, kind: QuestionKind) -> PushNote {
        PushNote::Asked {
            host: "devbox".into(),
            session: "pi".into(),
            at: 1,
            harness: Harness::Hermes,
            agent: "hermes 01".into(),
            place: "screens › tab 1".into(),
            question: Question { pane: pane.clone(), episode, text: "Run it?".into(), kind },
        }
    }

    fn resolved(pane: &PaneId, episode: u64) -> PushNote {
        PushNote::Resolved { host: "devbox".into(), session: "pi".into(), at: 1, pane: pane.clone(), episode }
    }

    fn failed_note(pane: &PaneId) -> PushNote {
        PushNote::Failed {
            host: "devbox".into(),
            session: "pi".into(),
            at: 1,
            harness: Harness::Hermes,
            agent: "hermes 01".into(),
            place: "screens › tab 1".into(),
            pane: pane.clone(),
            text: Some("⚠️ No key.".into()),
        }
    }

    fn keys(out: &[Outgoing]) -> Vec<&str> {
        out.iter().map(|outgoing| outgoing.registration.key.as_str()).collect()
    }

    fn held(task: &str) -> PushNote {
        PushNote::Held {
            host: "devbox".into(),
            session: "pi".into(),
            at: 1,
            channel: ChannelId("nails".into()),
            task: TaskId(task.into()),
            goal: false,
            harness: Harness::Hermes,
            agent: "hermes-8".into(),
            place: "nails › #6".into(),
            text: "commit it?".into(),
        }
    }

    fn lifted(task: &str) -> PushNote {
        PushNote::HoldLifted { host: "devbox".into(), session: "pi".into(), at: 2, channel: ChannelId("nails".into()), task: TaskId(task.into()) }
    }

    fn goal_failed(goal: &str) -> PushNote {
        PushNote::GoalFailed { host: "devbox".into(), session: "pi".into(), at: 3, channel: ChannelId("nails".into()), goal: TaskId(goal.into()), agent: Some("hermes-3".into()), place: "nails › #30".into(), reason: Some("tests failed".into()) }
    }

    fn goal_done(goal: &str, finished: i64) -> Event {
        Event::GoalDone {
            note: PushNote::GoalDone { host: "devbox".into(), session: "pi".into(), at: 3, channel: ChannelId("nails".into()), goal: TaskId(goal.into()), agent: None, place: "nails › #31".into(), result: Some("shipped".into()) },
            finished: Some(finished),
        }
    }

    #[test]
    fn a_done_goal_is_told_once_per_completion_and_only_under_finished_goals() {
        let phones = [phone("a", &[NotifyKind::Done]), phone("b", &[NotifyKind::Failed])];
        let mut notifier = Notifier::default();
        let out = notifier.decide(goal_done("31", 10), &phones);
        assert_eq!(out.len(), 1);
        assert_eq!((out[0].registration.key.as_str(), out[0].kind), ("a", NotifyKind::Done));
        assert!(notifier.decide(goal_done("31", 10), &phones).is_empty(), "once");
        assert_eq!(notifier.decide(goal_done("31", 20), &phones).len(), 1, "reopened and done again");
        notifier.decide(Event::GoalDoneBefore { channel: ChannelId("nails".into()), goal: TaskId("32".into()), finished: Some(5) }, &phones);
        assert!(notifier.decide(goal_done("32", 5), &phones).is_empty(), "done before the phones were told");
    }

    #[test]
    fn every_kind_is_named_as_the_apps_android_channel_is() {
        // app/lib/notify/actions.dart `notifyChannels` ids; the match has no
        // wildcard, so a new kind does not compile until it is named here.
        let channel = |kind: NotifyKind| match kind {
            NotifyKind::Approvals => "approvals",
            NotifyKind::Questions => "questions",
            NotifyKind::Secrets => "secrets",
            NotifyKind::Failed => "failed",
            NotifyKind::Holds => "holds",
            NotifyKind::Done => "done",
        };
        for kind in [NotifyKind::Approvals, NotifyKind::Questions, NotifyKind::Secrets, NotifyKind::Failed, NotifyKind::Holds, NotifyKind::Done] {
            assert_eq!(kind.as_str(), channel(kind));
            assert_eq!(serde_json::to_value(kind).expect("json"), serde_json::json!(channel(kind)), "the wire name a registration carries");
        }
    }

    #[test]
    fn a_hold_notifies_once_the_phones_with_holds_on_and_its_lift_reaches_only_them() {
        let phones = [phone("a", &[NotifyKind::Holds]), phone("b", &[NotifyKind::Approvals])];
        let mut notifier = Notifier::default();
        let out = notifier.decide(Event::Held(held("6")), &phones);
        assert_eq!(keys(&out), vec!["a"]);
        assert!(out.iter().all(|outgoing| outgoing.kind == NotifyKind::Holds));
        assert!(notifier.decide(Event::Held(held("6")), &phones).is_empty(), "the same hold read again is not a new alert");
        // a phone that switches holds on later is not told about the lift of a hold it never saw
        let later = [phone("a", &[NotifyKind::Holds]), phone("b", &[NotifyKind::Holds])];
        assert_eq!(keys(&notifier.decide(Event::HoldLifted(lifted("6")), &later)), vec!["a"]);
        assert!(notifier.decide(Event::HoldLifted(lifted("6")), &later).is_empty());
        assert_eq!(keys(&notifier.decide(Event::Held(held("6")), &later)), vec!["a", "b"], "a new hold on the same task notifies again");
    }

    #[test]
    fn a_failed_goal_notifies_once_under_failed_turns_and_never_when_seen_before() {
        let phones = [phone("a", &[NotifyKind::Failed]), phone("b", &[NotifyKind::Holds])];
        let mut notifier = Notifier::default();
        let out = notifier.decide(Event::GoalFailed(goal_failed("30")), &phones);
        assert_eq!(keys(&out), vec!["a"]);
        assert_eq!(out[0].kind, NotifyKind::Failed);
        assert!(notifier.decide(Event::GoalFailed(goal_failed("30")), &phones).is_empty());
        notifier.decide(Event::GoalFailedBefore { channel: ChannelId("nails".into()), goal: TaskId("31".into()) }, &phones);
        assert!(notifier.decide(Event::GoalFailed(goal_failed("31")), &phones).is_empty(), "a failure from before the phones were told stays quiet");
    }

    #[test]
    fn an_ask_notifies_every_phone_that_switched_its_kind_on() {
        let phones = [phone("a", &[NotifyKind::Approvals]), phone("b", &[NotifyKind::Questions])];
        let mut notifier = Notifier::default();
        let out = notifier.decide(Event::Asked(asked(&pane(), 3, QuestionKind::Approve { command: None, more: Vec::new() })), &phones);
        assert_eq!(keys(&out), vec!["a"]);
        let out = notifier.decide(Event::Asked(asked(&pane(), 4, QuestionKind::Text)), &phones);
        assert_eq!(keys(&out), vec!["b"]);
    }

    #[test]
    fn one_episode_notifies_once() {
        let phones = [phone("a", &[NotifyKind::Approvals])];
        let mut notifier = Notifier::default();
        let note = asked(&pane(), 3, QuestionKind::Approve { command: None, more: Vec::new() });
        assert_eq!(notifier.decide(Event::Asked(note.clone()), &phones).len(), 1);
        assert!(notifier.decide(Event::Asked(note), &phones).is_empty());
    }

    #[test]
    fn a_new_episode_is_a_new_ask() {
        let phones = [phone("a", &[NotifyKind::Approvals])];
        let mut notifier = Notifier::default();
        notifier.decide(Event::Asked(asked(&pane(), 3, QuestionKind::Approve { command: None, more: Vec::new() })), &phones);
        assert_eq!(notifier.decide(Event::Asked(asked(&pane(), 4, QuestionKind::Approve { command: None, more: Vec::new() })), &phones).len(), 1);
    }

    #[test]
    fn a_phone_with_every_kind_off_hears_nothing() {
        let mut notifier = Notifier::default();
        assert!(notifier.decide(Event::Asked(asked(&pane(), 3, QuestionKind::Text)), &[phone("a", &[])]).is_empty());
        assert!(notifier.decide(Event::Failed { note: failed_note(&pane()), key: "k".into() }, &[phone("a", &[NotifyKind::Approvals])]).is_empty());
    }

    #[test]
    fn a_resolution_reaches_only_the_phones_that_got_the_ask() {
        let mut notifier = Notifier::default();
        notifier.decide(Event::Asked(asked(&pane(), 3, QuestionKind::Text)), &[phone("a", &[NotifyKind::Questions])]);
        let joined = [phone("a", &[NotifyKind::Questions]), phone("b", &[NotifyKind::Questions])];
        assert_eq!(keys(&notifier.decide(Event::Resolved(resolved(&pane(), 3)), &joined)), vec!["a"]);
    }

    #[test]
    fn a_resolution_for_an_episode_nobody_was_told_about_sends_nothing() {
        let mut notifier = Notifier::default();
        assert!(notifier.decide(Event::Resolved(resolved(&pane(), 3)), &[phone("a", &[NotifyKind::Questions])]).is_empty());
        notifier.decide(Event::Asked(asked(&pane(), 3, QuestionKind::Text)), &[phone("a", &[NotifyKind::Questions])]);
        assert!(notifier.decide(Event::Resolved(resolved(&pane(), 4)), &[phone("a", &[NotifyKind::Questions])]).is_empty());
    }

    #[test]
    fn an_episode_resolves_once() {
        let phones = [phone("a", &[NotifyKind::Questions])];
        let mut notifier = Notifier::default();
        notifier.decide(Event::Asked(asked(&pane(), 3, QuestionKind::Text)), &phones);
        assert_eq!(notifier.decide(Event::Resolved(resolved(&pane(), 3)), &phones).len(), 1);
        assert!(notifier.decide(Event::Resolved(resolved(&pane(), 3)), &phones).is_empty());
    }

    #[test]
    fn a_resolution_keeps_the_kind_of_its_ask() {
        let phones = [phone("a", &[NotifyKind::Secrets])];
        let mut notifier = Notifier::default();
        notifier.decide(Event::Asked(asked(&pane(), 3, QuestionKind::Secret { need: "code".into(), lines: vec![] })), &phones);
        let out = notifier.decide(Event::Resolved(resolved(&pane(), 3)), &phones);
        assert_eq!(out[0].kind, NotifyKind::Secrets);
    }

    #[test]
    fn a_phone_that_left_between_ask_and_resolution_is_skipped() {
        let mut notifier = Notifier::default();
        notifier.decide(Event::Asked(asked(&pane(), 3, QuestionKind::Text)), &[phone("a", &[NotifyKind::Questions])]);
        assert!(notifier.decide(Event::Resolved(resolved(&pane(), 3)), &[]).is_empty());
    }

    #[test]
    fn a_replaced_ask_goes_only_to_the_phones_told_and_its_new_episode_resolves_later() {
        let phones = [phone("a", &[NotifyKind::Approvals]), phone("b", &[NotifyKind::Questions])];
        let mut notifier = Notifier::default();
        notifier.decide(Event::Asked(asked(&pane(), 5, QuestionKind::Approve { command: None, more: Vec::new() })), &phones);
        let replaced = Event::Replaced {
            resolved: Box::new(resolved(&pane(), 5)),
            asked: Box::new(asked(&pane(), 6, QuestionKind::Approve { command: None, more: Vec::new() })),
        };
        let out = notifier.decide(replaced, &phones);
        assert_eq!(keys(&out), ["a"]);
        assert!(notifier.decide(Event::Resolved(resolved(&pane(), 5)), &phones).is_empty(), "episode 5 is gone");
        assert_eq!(keys(&notifier.decide(Event::Resolved(resolved(&pane(), 6)), &phones)), ["a"]);
    }

    #[test]
    fn a_replacement_belongs_to_the_new_questions_kind() {
        let phones = [phone("a", &[NotifyKind::Approvals]), phone("b", &[NotifyKind::Approvals, NotifyKind::Questions])];
        let mut notifier = Notifier::default();
        notifier.decide(Event::Asked(asked(&pane(), 5, approve())), &phones);
        let changed = Event::Replaced {
            resolved: Box::new(resolved(&pane(), 5)),
            asked: Box::new(asked(&pane(), 6, QuestionKind::Choose { options: vec!["red".into()] })),
        };
        let out = notifier.decide(changed, &phones);
        assert_eq!(out.len(), 2);
        assert_eq!(out[0].registration.key, "a");
        assert_eq!(out[0].kind, NotifyKind::Approvals, "its old ask's kind, for the clear");
        assert!(matches!(&out[0].note, PushNote::Resolved { episode: 5, .. }), "a never switched Questions on, so its ask clears");
        assert_eq!((out[1].registration.key.as_str(), out[1].kind), ("b", NotifyKind::Questions));
        assert!(matches!(&out[1].note, PushNote::Asked { question, .. } if question.episode == 6));

        assert_eq!(keys(&notifier.decide(Event::Resolved(resolved(&pane(), 6)), &phones)), ["b"], "only the phone that was told");
        assert!(notifier.decide(Event::Resolved(resolved(&pane(), 5)), &phones).is_empty());
    }

    #[test]
    fn a_phone_that_switched_the_new_kind_off_has_its_notification_cleared() {
        let phones = [phone("a", &[NotifyKind::Approvals])];
        let mut notifier = Notifier::default();
        notifier.decide(Event::Asked(asked(&pane(), 5, approve())), &phones);
        let changed = Event::Replaced {
            resolved: Box::new(resolved(&pane(), 5)),
            asked: Box::new(asked(&pane(), 6, QuestionKind::Text)),
        };
        let out = notifier.decide(changed, &phones);
        assert_eq!(out.len(), 1);
        assert!(matches!(out[0].note, PushNote::Resolved { episode: 5, .. }), "the ask it shows is over");
        assert!(notifier.decide(Event::Resolved(resolved(&pane(), 6)), &phones).is_empty(), "it was never told about 6");
    }

    #[test]
    fn a_failed_turn_notifies_once_until_the_screen_moves_on() {
        let phones = [phone("a", &[NotifyKind::Failed])];
        let mut notifier = Notifier::default();
        assert_eq!(notifier.decide(Event::Failed { note: failed_note(&pane()), key: "no key".into() }, &phones).len(), 1);
        assert!(notifier.decide(Event::Failed { note: failed_note(&pane()), key: "no key".into() }, &phones).is_empty());
        notifier.decide(Event::FailureGone(pane()), &phones);
        assert_eq!(notifier.decide(Event::Failed { note: failed_note(&pane()), key: "no key".into() }, &phones).len(), 1, "a retry that fails the same way is a new turn");
        assert_eq!(notifier.decide(Event::Failed { note: failed_note(&pane()), key: "refused".into() }, &phones).len(), 1);
    }

    #[test]
    fn a_finished_agent_has_no_event_and_so_notifies_nothing() {
        let phones = [phone("a", &[NotifyKind::Approvals, NotifyKind::Questions, NotifyKind::Secrets, NotifyKind::Failed])];
        let mut notifier = Notifier::default();
        // Resolved and FailureGone are the only other events; neither sends on its own.
        assert!(notifier.decide(Event::Resolved(resolved(&pane(), 3)), &phones).is_empty());
        assert!(notifier.decide(Event::FailureGone(pane()), &phones).is_empty());
    }

    #[test]
    fn a_secret_ask_names_itself_and_carries_no_value() {
        let phones = [phone("a", &[NotifyKind::Secrets])];
        let mut notifier = Notifier::default();
        let note = asked(&pane(), 2, QuestionKind::Secret { need: "sudo password".into(), lines: vec!["Password:".into()] });
        let out = notifier.decide(Event::Asked(note.clone()), &phones);
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].note, note);
        assert!(serde_json::to_string(&out[0].note).expect("json").contains("sudo password"));
    }
}
