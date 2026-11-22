//! Fallback for herdr sessions whose detection manifest predates the Hermes
//! waiting fix (docs/DECISIONS.md 9).
//!
//! A running herdr server keeps the manifest it started with, so a Hermes pane
//! waiting on an approval or clarification panel still reports `working`. While
//! that is true the host asks the adapter about every working pane that has
//! one and shows the pane as blocked when the adapter reads a question from it.
//!
//! The reads are the fallback's only source of truth, so they are rate-limited
//! (`POLL_INTERVAL`) and only panes herdr calls `working` are read.

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use at_proto::{AgentStatus, Fleet, Pane, PaneId, PaneKind, Question};

use crate::adapters;

/// How often one working pane may be read.
pub const POLL_INTERVAL: Duration = Duration::from_millis(1500);

/// Panes herdr calls `working` on a Hermes agent can still be waiting on a panel.
#[derive(Debug, Default)]
pub struct Waiting {
    /// panes shown as blocked, with the episode they were asked in
    overridden: HashMap<PaneId, u64>,
    /// when the adapter last looked at a pane
    last_read: HashMap<PaneId, Instant>,
}

/// What one adapter read means for a pane.
#[derive(Debug)]
pub enum Decision {
    /// The adapter read a question: the pane is blocked from this episode on.
    Asked { pane: PaneId, episode: u64, question: Question },
    /// Nothing readable: the pane is no longer waiting.
    Silent { pane: PaneId },
}

fn panes(fleet: &Fleet) -> impl Iterator<Item = &Pane> {
    fleet.workspaces.iter().flat_map(|workspace| workspace.panes.iter())
}

fn candidates(fleet: &Fleet) -> impl Iterator<Item = &Pane> {
    panes(fleet).filter(|pane| {
        matches!(pane.kind, PaneKind::Agent { status: AgentStatus::Working, .. })
            && adapters::for_pane(&pane.kind).is_some()
    })
}

fn episode_of(pane: &Pane) -> u64 {
    match pane.kind {
        PaneKind::Agent { state_change_seq, .. } => state_change_seq,
        PaneKind::Shell => 0,
    }
}

impl Waiting {
    pub fn overrides(&self) -> &HashMap<PaneId, u64> {
        &self.overridden
    }

    /// Panes due for an adapter read: working panes with an adapter nobody read recently.
    /// Marks them read, so a caller that loops cannot outrun `POLL_INTERVAL`.
    pub fn due(&mut self, fleet: &Fleet, now: Instant) -> Vec<(PaneId, u64)> {
        let mut due = Vec::new();
        for pane in candidates(fleet) {
            if !self.is_due(&pane.id, now) {
                continue;
            }
            self.last_read.insert(pane.id.clone(), now);
            due.push((pane.id.clone(), episode_of(pane)));
        }
        due
    }

    fn is_due(&self, pane: &PaneId, now: Instant) -> bool {
        self.last_read
            .get(pane)
            .is_none_or(|read| now.saturating_duration_since(*read) >= POLL_INTERVAL)
    }

    /// Whether a read would happen now, without changing anything.
    pub fn any_due(&self, fleet: &Fleet, now: Instant) -> bool {
        candidates(fleet).any(|pane| self.is_due(&pane.id, now))
    }

    /// Fold one adapter read in. `None` means nothing was readable, which also
    /// lifts the override: herdr's own status shows again.
    pub fn record(&mut self, pane: &PaneId, episode: u64, question: Option<Question>) -> Decision {
        match question {
            Some(question) => {
                self.overridden.insert(pane.clone(), episode);
                Decision::Asked { pane: pane.clone(), episode, question }
            }
            None => {
                self.overridden.remove(pane);
                Decision::Silent { pane: pane.clone() }
            }
        }
    }

    /// Forget panes herdr no longer calls working, and panes that left the session.
    pub fn retain(&mut self, fleet: &Fleet) {
        let live: HashSet<&PaneId> = candidates(fleet).map(|pane| &pane.id).collect();
        self.overridden.retain(|pane, _| live.contains(pane));
        self.last_read.retain(|pane, _| live.contains(pane));
    }
}

/// Show the overridden panes as blocked, in the episode they were asked in.
pub fn apply(fleet: &mut Fleet, overridden: &HashMap<PaneId, u64>) {
    for pane in fleet.workspaces.iter_mut().flat_map(|workspace| workspace.panes.iter_mut()) {
        let Some(episode) = overridden.get(&pane.id).copied() else { continue };
        if let PaneKind::Agent { status, state_change_seq, .. } = &mut pane.kind {
            if *status == AgentStatus::Working {
                *status = AgentStatus::Blocked;
                *state_change_seq = episode;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{Harness, QuestionKind, Revision, Workspace, WorkspaceId};

    fn agent(pane: &str, status: AgentStatus, seq: u64) -> Pane {
        Pane {
            id: PaneId(pane.into()),
            tab: 1,
            kind: PaneKind::Agent {
                harness: Harness::Hermes,
                status,
                completion_seq: 3,
                state_change_seq: seq,
            },
            title: "task".into(),
            size: None,
            seen: false,
            subagents: 0,
            member: None,
        }
    }

    fn fleet(panes: Vec<Pane>) -> Fleet {
        Fleet {
            revision: Revision(1),
            workspaces: vec![Workspace {
                id: WorkspaceId("w1".into()),
                label: "at".into(),
                repo: None,
                linked_worktree: false,
                path: None,
                panes,
                channel: None,
            }],
        }
    }

    fn fake_question(pane: &str, episode: u64) -> Question {
        Question {
            pane: PaneId(pane.into()),
            episode,
            text: "Allow this command?".into(),
            kind: QuestionKind::Approve { command: Some("rm -rf build".into()), more: Vec::new() },
        }
    }

    fn status(fleet: &Fleet, pane: &str) -> AgentStatus {
        match &fleet.workspaces[0].panes.iter().find(|p| p.id.0 == pane).expect("pane").kind {
            PaneKind::Agent { status, .. } => *status,
            PaneKind::Shell => panic!("shell"),
        }
    }

    #[test]
    fn a_working_hermes_pane_with_a_question_shows_as_blocked() {
        let mut fleet = fleet(vec![agent("w1:p1", AgentStatus::Working, 11), agent("w1:p2", AgentStatus::Idle, 4)]);
        let mut waiting = Waiting::default();

        let due = waiting.due(&fleet, Instant::now());
        assert_eq!(due, vec![(PaneId("w1:p1".into()), 11)], "only the working pane is read");

        let decision = waiting.record(&PaneId("w1:p1".into()), 11, Some(fake_question("w1:p1", 11)));
        assert!(matches!(&decision, Decision::Asked { question, .. } if question.text == "Allow this command?"));

        apply(&mut fleet, waiting.overrides());
        assert_eq!(status(&fleet, "w1:p1"), AgentStatus::Blocked, "the fallback overrides herdr's working");
        assert_eq!(status(&fleet, "w1:p2"), AgentStatus::Idle, "panes without a readable question keep herdr's status");
    }

    #[test]
    fn a_question_that_disappears_restores_herdrs_status() {
        let raw = fleet(vec![agent("w1:p1", AgentStatus::Working, 11)]);
        let mut waiting = Waiting::default();
        waiting.record(&PaneId("w1:p1".into()), 11, Some(fake_question("w1:p1", 11)));
        let mut overridden = raw.clone();
        apply(&mut overridden, waiting.overrides());
        assert_eq!(status(&overridden, "w1:p1"), AgentStatus::Blocked);

        let decision = waiting.record(&PaneId("w1:p1".into()), 11, None);
        assert!(matches!(decision, Decision::Silent { .. }));
        let mut rebuilt = raw.clone();
        apply(&mut rebuilt, waiting.overrides());
        assert_eq!(status(&rebuilt, "w1:p1"), AgentStatus::Working, "herdr's status comes back");
    }

    #[test]
    fn a_pane_is_read_at_most_once_per_interval() {
        let fleet = fleet(vec![agent("w1:p1", AgentStatus::Working, 11)]);
        let mut waiting = Waiting::default();
        let now = Instant::now();
        assert_eq!(waiting.due(&fleet, now).len(), 1);
        assert!(waiting.due(&fleet, now + Duration::from_millis(200)).is_empty());
        assert!(!waiting.any_due(&fleet, now + Duration::from_millis(200)));
        assert_eq!(waiting.due(&fleet, now + POLL_INTERVAL).len(), 1);
    }

    #[test]
    fn only_hermes_panes_herdr_calls_working_are_read() {
        let other = Pane {
            id: PaneId("w1:p9".into()),
            tab: 2,
            kind: PaneKind::Agent {
                harness: Harness::Other("codex".into()),
                status: AgentStatus::Working,
                completion_seq: 1,
                state_change_seq: 2,
            },
            title: "codex".into(),
            size: None,
            seen: true,
            subagents: 0,
            member: None,
        };
        let shell = Pane { id: PaneId("w1:p8".into()), tab: 3, kind: PaneKind::Shell, title: "shell".into(), size: None, seen: true, subagents: 0, member: None };
        let fleet = fleet(vec![agent("w1:p1", AgentStatus::Working, 11), other, shell]);
        let mut waiting = Waiting::default();
        let due: Vec<PaneId> = waiting.due(&fleet, Instant::now()).into_iter().map(|(pane, _)| pane).collect();
        assert_eq!(due, vec![PaneId("w1:p1".into())]);
    }

    #[test]
    fn an_override_lifts_when_herdr_stops_calling_the_pane_working() {
        let mut waiting = Waiting::default();
        waiting.record(&PaneId("w1:p1".into()), 11, Some(fake_question("w1:p1", 11)));
        let blocked = fleet(vec![agent("w1:p1", AgentStatus::Working, 11)]);
        waiting.retain(&blocked);
        assert!(waiting.overrides().contains_key(&PaneId("w1:p1".into())));

        let done = fleet(vec![agent("w1:p1", AgentStatus::Done, 12)]);
        waiting.retain(&done);
        assert!(waiting.overrides().is_empty(), "herdr moved on, so the fallback lets go");
    }
}
