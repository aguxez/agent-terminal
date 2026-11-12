//! Pure mapping from a herdr session snapshot to the gateway `Fleet`.
//!
//! Everything here is data in, data out: the host fetches snapshots and pushes
//! the deltas, so this module can be tested against a captured snapshot.

use std::collections::{BTreeMap, HashMap};

use at_proto::{
    AgentStatus, Fleet, GridSize, Harness, Pane, PaneId, PaneKind, Revision, Workspace, WorkspaceId,
};

use crate::herdr::{AgentInfo, PaneInfo, Snapshot, WorkspaceInfo};

/// herdr's per-pane agent state for `pane_id`, when herdr recognised an agent there.
pub fn agent_of<'a>(snapshot: &'a Snapshot, pane_id: &str) -> Option<&'a AgentInfo> {
    snapshot
        .agents
        .iter()
        .find(|agent| agent.pane_id == pane_id && agent.agent.is_some())
}

/// herdr reports `unknown` for an agent it cannot classify; the gateway has no
/// such state, and an agent that is present but unclassifiable is not working.
pub fn status_of(raw: &str) -> AgentStatus {
    match raw {
        "working" => AgentStatus::Working,
        "blocked" => AgentStatus::Blocked,
        "done" => AgentStatus::Done,
        _ => AgentStatus::Idle,
    }
}

pub fn harness_of(agent: &str) -> Harness {
    match agent {
        "hermes" => Harness::Hermes,
        other => Harness::Other(other.to_owned()),
    }
}

const STATUS_GLYPHS: [char; 18] = [
    '✓', '✔', '✗', '✘', '✳', '✻', '✽', '✶', '●', '○', '◐', '◓', '◑', '◒', '◔', '⚡', '⏺', '⚙',
];

/// Drop herdr's leading status glyph and the space after it.
pub fn strip_status_glyph(title: &str) -> &str {
    let trimmed = title.trim_start();
    let mut rest = trimmed;
    while let Some(first) = rest.chars().next() {
        if STATUS_GLYPHS.contains(&first) || is_legacy_symbol(first) {
            rest = &rest[first.len_utf8()..];
        } else {
            break;
        }
    }
    if rest.len() == trimmed.len() {
        trimmed
    } else {
        rest.trim_start()
    }
}

fn is_legacy_symbol(c: char) -> bool {
    matches!(c, '·' | '•' | '∗') || (c.is_ascii() && !c.is_ascii_alphanumeric() && !c.is_whitespace())
}

/// 1-based tab position inside its workspace: herdr's `number` is a session-wide
/// id, so the position comes from the snapshot's tab order.
fn tab_positions(snapshot: &Snapshot) -> HashMap<(String, String), u16> {
    let mut positions = HashMap::new();
    let mut seen: BTreeMap<&str, u16> = BTreeMap::new();
    for tab in &snapshot.tabs {
        let slot = seen.entry(tab.workspace_id.as_str()).or_insert(0);
        *slot += 1;
        positions.insert((tab.workspace_id.clone(), tab.tab_id.clone()), *slot);
    }
    positions
}

/// Pane grid size from the pane's layout rectangle.
fn pane_sizes(snapshot: &Snapshot) -> HashMap<&str, GridSize> {
    let mut sizes = HashMap::new();
    for layout in &snapshot.layouts {
        for pane in &layout.panes {
            if let (Ok(cols), Ok(rows)) =
                (u16::try_from(pane.rect.width), u16::try_from(pane.rect.height))
            {
                if cols > 0 && rows > 0 {
                    sizes.insert(pane.pane_id.as_str(), GridSize { cols, rows });
                }
            }
        }
    }
    sizes
}

fn title_of(pane: &PaneInfo) -> String {
    let candidates = [
        pane.terminal_title_stripped.as_deref(),
        pane.terminal_title.as_deref(),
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

    pub fn map(&self) -> &HashMap<PaneId, u64> {
        &self.opened
    }

    pub fn from_map(map: HashMap<PaneId, u64>) -> Self {
        Self { opened: map }
    }
}

/// Build the gateway fleet for one snapshot.
pub fn build(snapshot: &Snapshot, seen: &Seen, revision: Revision) -> Fleet {
    let positions = tab_positions(snapshot);
    let sizes = pane_sizes(snapshot);
    let mut workspaces = Vec::with_capacity(snapshot.workspaces.len());

    for workspace in &snapshot.workspaces {
        let mut panes: Vec<Pane> = snapshot
            .panes
            .iter()
            .filter(|pane| pane.workspace_id == workspace.workspace_id)
            .map(|pane| {
                let id = PaneId(pane.pane_id.clone());
                let kind = match agent_of(snapshot, &pane.pane_id) {
                    Some(agent) => {
                        let completion_seq = agent.completion_seq.unwrap_or(0);
                        PaneKind::Agent {
                            harness: harness_of(agent.agent.as_deref().unwrap_or("")),
                            status: status_of(&agent.agent_status),
                            completion_seq,
                            state_change_seq: agent.state_change_seq,
                        }
                    }
                    None => PaneKind::Shell,
                };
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
                    size: sizes.get(pane.pane_id.as_str()).copied(),
                    seen: seen_flag,
                }
            })
            .collect();
        panes.sort_by(|left, right| left.tab.cmp(&right.tab).then_with(|| left.id.cmp(&right.id)));

        workspaces.push(Workspace {
            id: WorkspaceId(workspace.workspace_id.clone()),
            label: workspace.label.clone(),
            repo: workspace.worktree.as_ref().map(|worktree| worktree.repo_key.clone()),
            linked_worktree: workspace
                .worktree
                .as_ref()
                .is_some_and(|worktree| worktree.is_linked_worktree),
            path: workspace_path(snapshot, workspace),
            panes,
        });
    }

    Fleet { revision, workspaces }
}

/// Where a new tab starts: the checkout for a repo, else the folder of the workspace's first pane.
fn workspace_path(snapshot: &Snapshot, workspace: &WorkspaceInfo) -> Option<String> {
    let checkout = workspace
        .worktree
        .as_ref()
        .map(|worktree| worktree.checkout_path.clone())
        .filter(|path| !path.is_empty());
    checkout.or_else(|| {
        snapshot
            .panes
            .iter()
            .filter(|pane| pane.workspace_id == workspace.workspace_id)
            .find_map(|pane| pane.cwd.clone().filter(|cwd| !cwd.is_empty()))
    })
}

/// What changed between two fleets, as gateway messages worth sending.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Delta {
    Changed { workspace: WorkspaceId, pane: Pane },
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
            _ => deltas.push(Delta::Changed { workspace: key.0.clone(), pane: (*pane).clone() }),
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
pub fn changed_workspaces(old: &Fleet, new: &Fleet) -> Vec<WorkspaceId> {
    let old_meta: HashMap<&WorkspaceId, (&str, Option<&str>, bool)> = old
        .workspaces
        .iter()
        .map(|w| (&w.id, (w.label.as_str(), w.repo.as_deref(), w.linked_worktree)))
        .collect();
    new.workspaces
        .iter()
        .filter(|workspace| {
            old_meta
                .get(&workspace.id)
                .is_none_or(|(label, repo, linked)| {
                    *label != workspace.label.as_str()
                        || *repo != workspace.repo.as_deref()
                        || *linked != workspace.linked_worktree
                })
        })
        .map(|workspace| workspace.id.clone())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn pi_snapshot() -> Snapshot {
        let raw = include_str!("../tests/fixtures/pi-snapshot.json");
        let value: Value = serde_json::from_str(raw).expect("fixture is JSON");
        serde_json::from_value(value["result"]["snapshot"].clone()).expect("fixture decodes")
    }

    fn at_snapshot() -> Snapshot {
        let raw = include_str!("../tests/fixtures/at-test-snapshot.json");
        let value: Value = serde_json::from_str(raw).expect("fixture is JSON");
        serde_json::from_value(value["result"]["snapshot"].clone()).expect("fixture decodes")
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

        let mut later = Seen::from_map(seen.map().clone());
        let newer = build(&snapshot, &later, Revision(2));
        assert!(newer.workspaces[0].panes.iter().any(|pane| pane.seen));
        later.opened(id, 5149);
        assert!(later.is_seen(&PaneId("w17:p38".into()), 5148), "older completions stay seen");
        assert!(!later.is_seen(&PaneId("w17:p38".into()), 5160), "a new completion is unseen");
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
    fn strips_herdr_status_glyphs_from_titles() {
        assert_eq!(strip_status_glyph("✓ Two-way content"), "Two-way content");
        assert_eq!(strip_status_glyph("✳ Screenshots pipeline"), "Screenshots pipeline");
        assert_eq!(strip_status_glyph("aguxez@devbox: /tmp"), "aguxez@devbox: /tmp");
        assert_eq!(strip_status_glyph("  ✓  spaced"), "spaced");
        assert_eq!(strip_status_glyph(""), "");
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
}
