//! Pure mapping from a herdr session snapshot to the gateway `Fleet`.
//!
//! Everything here is data in, data out: the host fetches snapshots and pushes
//! the deltas, so this module can be tested against a captured snapshot.

use std::collections::{BTreeMap, HashMap};

use at_proto::{
    AgentStatus, Fleet, GridSize, Harness, Pane, PaneId, PaneKind, Revision, Workspace, WorkspaceId,
};

use crate::adapters;
use crate::runtime::{RuntimeAgent, RuntimeFleet, RuntimePane, RuntimeWorkspace, Status};
use at_harness::text::strip_status_glyph;

/// The runtime's agent for `pane_id`, when the runtime recognised an agent there.
pub fn agent_of<'a>(fleet: &'a RuntimeFleet, pane_id: &str) -> Option<&'a RuntimeAgent> {
    fleet
        .agents
        .iter()
        .find(|agent| agent.pane_id == pane_id && agent.kind.is_some())
}

/// The gateway's status for the harness's pane kind.
fn agent_status(status: Status) -> AgentStatus {
    match status {
        Status::Working => AgentStatus::Working,
        Status::Blocked => AgentStatus::Blocked,
        Status::Done => AgentStatus::Done,
        Status::Idle => AgentStatus::Idle,
    }
}

/// 1-based tab position inside its workspace: herdr's `number` is a session-wide
/// id, so the position comes from the snapshot's tab order.
fn tab_positions(fleet: &RuntimeFleet) -> HashMap<(String, String), u16> {
    let mut positions = HashMap::new();
    let mut seen: BTreeMap<&str, u16> = BTreeMap::new();
    for tab in &fleet.tabs {
        let slot = seen.entry(tab.workspace_id.as_str()).or_insert(0);
        *slot += 1;
        positions.insert((tab.workspace_id.clone(), tab.id.clone()), *slot);
    }
    positions
}

/// Pane grid size from the pane's layout rectangle.
fn pane_sizes(fleet: &RuntimeFleet) -> HashMap<&str, GridSize> {
    let mut sizes = HashMap::new();
    for layout in &fleet.layouts {
        for pane in &layout.panes {
            if let (Ok(cols), Ok(rows)) =
                (u16::try_from(pane.cols), u16::try_from(pane.rows))
            {
                if cols > 0 && rows > 0 {
                    sizes.insert(pane.pane_id.as_str(), GridSize { cols, rows });
                }
            }
        }
    }
    sizes
}

fn title_of(pane: &RuntimePane) -> String {
    let candidates = [
        pane.title.as_deref(),
        pane.raw_title.as_deref(),
        pane.label.as_deref(),
        pane.display_agent.as_deref(),
    ];
    for candidate in candidates.into_iter().flatten() {
        let title = strip_status_glyph(candidate);
        if !title.is_empty() {
            return title.to_owned();
        }
    }
    String::new()
}

/// Which completion the app has already looked at, per pane: `Opened` stores the
/// `completion_seq` the app reported, so a later completion shows as unseen again.
#[derive(Debug, Clone, Default)]
pub struct Seen {
    opened: HashMap<PaneId, u64>,
}

impl Seen {
    pub fn opened(&mut self, pane: PaneId, completion_seq: u64) {
        let slot = self.opened.entry(pane).or_insert(0);
        *slot = (*slot).max(completion_seq);
    }

    pub fn is_seen(&self, pane: &PaneId, completion_seq: u64) -> bool {
        self.opened.get(pane).is_some_and(|seen| *seen >= completion_seq)
    }
}

/// The runtime's agent as the gateway's pane kind. The runtime is the only
/// source of an episode: it is what an answer has to name.
pub fn kind_of(agent: &RuntimeAgent) -> PaneKind {
    PaneKind::Agent {
        harness: adapters::harness_of(agent.kind.as_deref().unwrap_or("")),
        status: agent_status(agent.status),
        completion_seq: agent.completion_seq.unwrap_or(0),
        state_change_seq: agent.episode.0,
    }
}

/// Build the gateway fleet for one read of the runtime.
pub fn build(runtime: &RuntimeFleet, seen: &Seen, revision: Revision) -> Fleet {
    let positions = tab_positions(runtime);
    let sizes = pane_sizes(runtime);
    let mut workspaces = Vec::with_capacity(runtime.workspaces.len());

    for workspace in &runtime.workspaces {
        let mut panes: Vec<Pane> = runtime
            .panes
            .iter()
            .filter(|pane| pane.workspace_id == workspace.id)
            .map(|pane| {
                let id = PaneId(pane.id.clone());
                let kind = agent_of(runtime, &pane.id).map_or(PaneKind::Shell, kind_of);
                let seen_flag = match &kind {
                    PaneKind::Agent { completion_seq, .. } => seen.is_seen(&id, *completion_seq),
                    PaneKind::Shell => true,
                };
                Pane {
                    id,
                    tab: positions
                        .get(&(pane.workspace_id.clone(), pane.tab_id.clone()))
                        .copied()
                        .unwrap_or(1),
                    kind,
                    title: title_of(pane),
                    size: sizes.get(pane.id.as_str()).copied(),
                    seen: seen_flag,
                    subagents: 0,
                    member: None,
                }
            })
            .collect();
        panes.sort_by(|left, right| left.tab.cmp(&right.tab).then_with(|| left.id.cmp(&right.id)));

        workspaces.push(Workspace {
            id: WorkspaceId(workspace.id.clone()),
            label: workspace.label.clone(),
            repo: workspace.worktree.as_ref().map(|worktree| worktree.repo_key.clone()),
            linked_worktree: workspace.worktree.as_ref().is_some_and(|worktree| worktree.linked),
            path: workspace_path(runtime, workspace),
            panes,
            channel: None,
        });
    }

    Fleet { revision, workspaces }
}

/// Where a new tab starts: the checkout for a repo, else the folder of the workspace's first pane.
fn workspace_path(runtime: &RuntimeFleet, workspace: &RuntimeWorkspace) -> Option<String> {
    let checkout = workspace
        .worktree
        .as_ref()
        .map(|worktree| worktree.checkout_path.clone())
        .filter(|path| !path.is_empty());
    checkout.or_else(|| {
        runtime
            .panes
            .iter()
            .filter(|pane| pane.workspace_id == workspace.id)
            .find_map(|pane| pane.cwd.clone().filter(|cwd| !cwd.is_empty()))
    })
}

/// Mark every workspace with the channel it serves and every bound pane with
/// its place in it, from the board's cache.
///
/// The channel comes from the workspace itself (its repo, its folder, its
/// label), so a workspace with no member still shows the row the menu opens.
pub fn apply_board(fleet: &mut Fleet, view: &crate::board::channels::View) {
    for workspace in &mut fleet.workspaces {
        let channel = crate::board::channel::of_workspace(workspace);
        let counts = view.counts.get(&channel).copied().unwrap_or_default();
        let goals = view.goals.get(&channel).cloned().unwrap_or_default();
        workspace.channel = Some(counts.summary(&channel, goals));
    }
    for pane in fleet.workspaces.iter_mut().flat_map(|workspace| workspace.panes.iter_mut()) {
        pane.member = view.members.get(&pane.id).cloned();
    }
}

/// What changed between two fleets, as gateway messages worth sending.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Delta {
    Changed { workspace: WorkspaceId, pane: Box<Pane> },
    Gone { pane: PaneId },
}

pub fn diff(old: &Fleet, new: &Fleet, revision: Revision) -> Vec<Delta> {
    let old_panes: HashMap<(&WorkspaceId, &PaneId), &Pane> = old
        .workspaces
        .iter()
        .flat_map(|workspace| workspace.panes.iter().map(move |pane| ((&workspace.id, &pane.id), pane)))
        .collect();
    let new_panes: HashMap<(&WorkspaceId, &PaneId), &Pane> = new
        .workspaces
        .iter()
        .flat_map(|workspace| workspace.panes.iter().map(move |pane| ((&workspace.id, &pane.id), pane)))
        .collect();

    let mut deltas = Vec::new();
    for (key, pane) in &new_panes {
        match old_panes.get(key) {
            Some(previous) if *previous == *pane => {}
            _ => deltas.push(Delta::Changed { workspace: key.0.clone(), pane: Box::new((*pane).clone()) }),
        }
    }
    for (_, pane_id) in old_panes.keys() {
        if !new_panes.keys().any(|(_, id)| *id == *pane_id) {
            deltas.push(Delta::Gone { pane: (*pane_id).clone() });
        }
    }
    deltas.sort_by(|left, right| format!("{left:?}").cmp(&format!("{right:?}")));
    let _ = revision;
    deltas
}

/// Panes whose workspace metadata changed, so the app can repaint the whole workspace.
/// Whether any workspace's channel summary moved. `Changed` carries a pane and
/// no workspace fields, so this is told with a whole `Fleet`.
pub fn channels_changed(old: &Fleet, new: &Fleet) -> bool {
    new.workspaces.iter().any(|workspace| {
        old.workspaces
            .iter()
            .find(|candidate| candidate.id == workspace.id)
            .is_some_and(|previously| previously.channel != workspace.channel)
    })
}

pub fn changed_workspaces(old: &Fleet, new: &Fleet) -> Vec<WorkspaceId> {
    new.workspaces
        .iter()
        .filter(|workspace| match old.workspaces.iter().find(|candidate| candidate.id == workspace.id) {
            None => true,
            Some(previously) => {
                previously.label != workspace.label
                    || previously.repo != workspace.repo
                    || previously.linked_worktree != workspace.linked_worktree
            }
        })
        .map(|workspace| workspace.id.clone())
        .collect()
}

/// The name the app gives an agent everywhere, `codex 01`: its harness and its
/// place among that harness's agents in fleet order (the app's
/// `agentNumbers`). Kept for a pane about to leave the fleet, whose name the
/// app can no longer work out (decision BM).
pub fn agent_name(fleet: &Fleet, pane: &PaneId) -> Option<String> {
    let mut counts: BTreeMap<String, u32> = BTreeMap::new();
    for candidate in fleet.workspaces.iter().flat_map(|workspace| &workspace.panes) {
        let PaneKind::Agent { harness, .. } = &candidate.kind else { continue };
        let name = harness_name(harness);
        let count = counts.entry(name.to_owned()).or_insert(0);
        *count += 1;
        if &candidate.id == pane {
            return Some(format!("{name} {count:02}"));
        }
    }
    None
}

/// A harness as the app names it: `hermes`, `claude`, `codex`, `agy`, or
/// herdr's own name for any other.
fn harness_name(harness: &Harness) -> &str {
    match harness {
        Harness::Hermes => "hermes",
        Harness::Claude => "claude",
        Harness::Codex => "codex",
        Harness::Antigravity => "agy",
        Harness::Other(name) => name,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pi_snapshot() -> RuntimeFleet {
        crate::runtime::tui::captured(include_str!("../tests/fixtures/pi-snapshot.json"))
    }

    fn at_snapshot() -> RuntimeFleet {
        crate::runtime::tui::captured(include_str!("../tests/fixtures/at-test-snapshot.json"))
    }

    #[test]
    fn a_workspace_starts_new_tabs_in_its_checkout_or_its_first_pane_folder() {
        let fleet = build(&pi_snapshot(), &Seen::default(), Revision(1));
        let path = |label: &str| {
            fleet.workspaces.iter().find(|workspace| workspace.label == label).and_then(|workspace| workspace.path.clone())
        };
        assert_eq!(path("nails").as_deref(), Some("/home/aguxez/workspace/nails-development"));
        assert_eq!(path("screens").as_deref(), Some("/home/aguxez/src/datfit/.worktrees/screens"));
        assert_eq!(path("workspace").as_deref(), Some("/home/aguxez/workspace"), "no repo: the first pane's folder");
    }

    #[test]
    fn maps_every_workspace_and_pane_of_a_real_session() {
        let snapshot = pi_snapshot();
        let fleet = build(&snapshot, &Seen::default(), Revision(1));
        assert_eq!(fleet.workspaces.len(), snapshot.workspaces.len());
        let panes: usize = fleet.workspaces.iter().map(|w| w.panes.len()).sum();
        assert_eq!(panes, snapshot.panes.len());

        let nails = fleet
            .workspaces
            .iter()
            .find(|workspace| workspace.label == "nails")
            .expect("the nails workspace");
        assert_eq!(nails.id, WorkspaceId("w17".into()));
        assert!(nails.repo.is_some(), "w17 is a checkout, so it carries a repo key");
        assert!(!nails.linked_worktree);

        let tabs: Vec<u16> = nails.panes.iter().map(|pane| pane.tab).collect();
        assert_eq!(tabs, vec![1, 2, 3, 4], "tab position, not herdr's session-wide number");

        let hermes = nails
            .panes
            .iter()
            .find(|pane| pane.id == PaneId("w17:p38".into()))
            .expect("the hermes pane");
        match &hermes.kind {
            PaneKind::Agent { harness, status, completion_seq, state_change_seq } => {
                assert_eq!(harness, &Harness::Hermes);
                assert_eq!(status, &AgentStatus::Idle);
                assert_eq!(*completion_seq, 5148);
                assert_eq!(*state_change_seq, 5148);
            }
            other => panic!("expected an agent pane, got {other:?}"),
        }
        assert_eq!(hermes.title, "Two-way content creation ap… · claude-opus-5-5 · …space/nails-development");
        assert_eq!(hermes.size, Some(GridSize { cols: 52, rows: 48 }));
        assert!(!hermes.seen, "no Opened reported yet, so the completion is still unseen");

        let shell = nails
            .panes
            .iter()
            .find(|pane| pane.id == PaneId("w17:p32".into()))
            .expect("the shell pane");
        assert_eq!(shell.kind, PaneKind::Shell);
        assert!(shell.seen);
    }

    #[test]
    fn opened_marks_a_completion_seen_and_a_later_one_unseen() {
        let snapshot = pi_snapshot();
        let mut seen = Seen::default();
        let id = PaneId("w17:p38".into());
        seen.opened(id.clone(), 5148);
        let fleet = build(&snapshot, &seen, Revision(1));
        let pane = fleet.workspaces[0]
            .panes
            .iter()
            .find(|pane| pane.id == id)
            .expect("the hermes pane");
        assert!(pane.seen);

        seen.opened(id.clone(), 5149);
        assert!(seen.is_seen(&id, 5148), "older completions stay seen");
        assert!(!seen.is_seen(&id, 5160), "a new completion is unseen");
    }

    #[test]
    fn blocked_episode_maps_to_a_blocked_agent() {
        let snapshot = at_snapshot();
        let fleet = build(&snapshot, &Seen::default(), Revision(1));
        let blocked: Vec<&Pane> = fleet
            .workspaces
            .iter()
            .flat_map(|workspace| workspace.panes.iter())
            .filter(|pane| {
                matches!(pane.kind, PaneKind::Agent { status: AgentStatus::Blocked, .. })
            })
            .collect();
        assert_eq!(blocked.len(), 1, "the fixture holds one blocked hermes pane");
        match &blocked[0].kind {
            PaneKind::Agent { harness, state_change_seq, .. } => {
                assert_eq!(harness, &Harness::Hermes);
                assert_eq!(*state_change_seq, 3, "herdr numbers the blocked episode itself");
            }
            other => panic!("expected an agent pane, got {other:?}"),
        }
    }

    #[test]
    fn a_hold_appearing_on_a_bound_pane_is_a_changed_pane() {
        let snapshot = pi_snapshot();
        let mut fleet = build(&snapshot, &Seen::default(), Revision(1));
        let pane = fleet.workspaces[0].panes[0].id.clone();
        let member = at_proto::Member { lead: true, worker_of: None, hold: None, goal: None, tells: None };
        let mut members = std::collections::BTreeMap::new();
        members.insert(pane.clone(), member);
        apply_board(&mut fleet, &crate::board::channels::View { members, ..Default::default() });
        let before = fleet.clone();

        let held = at_proto::Member { lead: true, worker_of: None, hold: Some(at_proto::TaskId("6".into())), goal: None, tells: None };
        let mut members = std::collections::BTreeMap::new();
        members.insert(pane.clone(), held.clone());
        apply_board(&mut fleet, &crate::board::channels::View { members, ..Default::default() });

        let deltas = diff(&before, &fleet, Revision(2));
        assert_eq!(deltas.len(), 1, "only the held pane moved: {deltas:?}");
        match &deltas[0] {
            Delta::Changed { pane: changed, .. } => {
                assert_eq!(changed.id, pane);
                assert_eq!(changed.member, Some(held), "the app learns whose task is on hold");
            }
            other => panic!("expected a changed pane, got {other:?}"),
        }
    }

    #[test]
    fn diff_reports_changed_and_gone_panes() {
        let snapshot = pi_snapshot();
        let mut before = build(&snapshot, &Seen::default(), Revision(1));
        let mut after = before.clone();

        after.workspaces[0].panes[0].title = "renamed".into();
        let deltas = diff(&before, &after, Revision(2));
        assert_eq!(deltas.len(), 1);
        assert!(matches!(&deltas[0], Delta::Changed { pane, .. } if pane.title == "renamed"));

        let removed = after.workspaces[0].panes.remove(0);
        let deltas = diff(&after, &after.clone(), Revision(3));
        assert!(deltas.is_empty(), "identical fleets have no deltas");
        let deltas = diff(&before, &after, Revision(3));
        assert!(deltas.iter().any(|delta| matches!(delta, Delta::Gone { pane } if *pane == removed.id)));
        before.workspaces[0].panes.clear();
    }

    #[test]
    fn workspace_metadata_changes_are_reported() {
        let snapshot = pi_snapshot();
        let before = build(&snapshot, &Seen::default(), Revision(1));
        let mut after = before.clone();
        after.workspaces[0].label = "renamed".into();
        assert_eq!(changed_workspaces(&before, &after), vec![before.workspaces[0].id.clone()]);
        assert!(changed_workspaces(&before, &before).is_empty());
    }

    #[test]
    fn every_workspace_carries_its_channel_and_its_counts() {
        let snapshot = pi_snapshot();
        let mut fleet = build(&snapshot, &Seen::default(), Revision(1));
        let mut counts = std::collections::BTreeMap::new();
        counts.insert(
            "nails".to_owned(),
            crate::board::channels::Counts { on_hold: 1, in_play: 3 },
        );
        let view = crate::board::channels::View { counts, ..Default::default() };
        apply_board(&mut fleet, &view);
        for workspace in &fleet.workspaces {
            let channel = workspace.channel.as_ref().expect("every workspace has a channel");
            assert_eq!(channel.id, at_proto::ChannelId(crate::board::channel::of(
                workspace.repo.as_deref(),
                &workspace.label,
                workspace.path.as_deref()
            )));
            let expected = if channel.id.0 == "nails" { (1, 3) } else { (0, 0) };
            assert_eq!((channel.on_hold, channel.in_play), expected, "{}", workspace.label);
        }
    }

    #[test]
    fn a_bound_pane_carries_its_place_in_the_channel() {
        let snapshot = pi_snapshot();
        let mut fleet = build(&snapshot, &Seen::default(), Revision(1));
        let pane = fleet.workspaces[0].panes[0].id.clone();
        let member = at_proto::Member { lead: true, worker_of: None, hold: None, goal: None, tells: None };
        let mut members = std::collections::BTreeMap::new();
        members.insert(pane.clone(), member.clone());
        apply_board(&mut fleet, &crate::board::channels::View { members, ..Default::default() });
        assert_eq!(fleet.workspaces[0].panes[0].member, Some(member));
        assert!(fleet.workspaces[0].panes[1..].iter().all(|pane| pane.member.is_none()));
    }

    #[test]
    fn a_count_change_is_a_channel_change_and_not_a_rename() {
        let snapshot = pi_snapshot();
        let mut before = build(&snapshot, &Seen::default(), Revision(1));
        apply_board(&mut before, &crate::board::channels::View::default());
        let mut after = before.clone();
        let channel = after.workspaces[0].channel.as_mut().expect("a channel");
        channel.on_hold += 1;
        assert!(channels_changed(&before, &after));
        assert!(!channels_changed(&before, &before));
        assert!(changed_workspaces(&before, &after).is_empty());
    }

    #[test]
    fn an_agent_is_named_as_the_app_numbers_it_across_workspaces() {
        let pane = |id: &str, kind: PaneKind| Pane {
            id: PaneId(id.into()),
            tab: 1,
            kind,
            title: String::new(),
            size: None,
            seen: false,
            subagents: 0,
            member: None,
        };
        let agent = |harness: Harness| PaneKind::Agent { harness, status: AgentStatus::Idle, completion_seq: 0, state_change_seq: 0 };
        let workspace = |id: &str, panes: Vec<Pane>| Workspace {
            id: WorkspaceId(id.into()),
            label: id.into(),
            repo: None,
            linked_worktree: false,
            path: None,
            panes,
            channel: None,
        };
        let fleet = Fleet {
            revision: Revision(1),
            workspaces: vec![
                workspace("w1", vec![pane("t1", agent(Harness::Codex)), pane("t2", PaneKind::Shell), pane("t3", agent(Harness::Hermes))]),
                workspace("w2", vec![pane("t4", agent(Harness::Codex)), pane("t5", agent(Harness::Other("pi".into())))]),
            ],
        };
        let name = |id: &str| agent_name(&fleet, &PaneId(id.into()));
        assert_eq!(name("t1").as_deref(), Some("codex 01"));
        assert_eq!(name("t3").as_deref(), Some("hermes 01"));
        assert_eq!(name("t4").as_deref(), Some("codex 02"), "numbered across workspaces, as the app does");
        assert_eq!(name("t5").as_deref(), Some("pi 01"));
        assert_eq!(name("t2"), None, "a shell has no agent name");
        assert_eq!(name("t9"), None);
    }
}
