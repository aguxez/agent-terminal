//! herdr's wire shapes in the host's own terms: the only place the TUI
//! runtime's snapshot is read.

use crate::runtime::tui::herdr;
use crate::runtime::{
    Episode, RuntimeAgent, RuntimeFleet, RuntimeLayout, RuntimeLayoutPane, RuntimePane, RuntimeTab, RuntimeWorkspace,
    RuntimeWorktree, Scroll, Status,
};

/// herdr's snapshot in the host's shape. Fields the host never reads (protocol
/// numbers, focus, counts) are dropped rather than carried.
pub fn fleet_of(snapshot: &herdr::Snapshot) -> RuntimeFleet {
    RuntimeFleet {
        workspaces: snapshot
            .workspaces
            .iter()
            .map(|workspace| RuntimeWorkspace {
                id: workspace.workspace_id.clone(),
                label: workspace.label.clone(),
                worktree: workspace.worktree.as_ref().map(|worktree| RuntimeWorktree {
                    repo_key: worktree.repo_key.clone(),
                    checkout_path: worktree.checkout_path.clone(),
                    linked: worktree.is_linked_worktree,
                }),
            })
            .collect(),
        tabs: snapshot
            .tabs
            .iter()
            .map(|tab| RuntimeTab { id: tab.tab_id.clone(), workspace_id: tab.workspace_id.clone() })
            .collect(),
        panes: snapshot
            .panes
            .iter()
            .map(pane_of)
            .collect(),
        layouts: snapshot
            .layouts
            .iter()
            .map(|layout| RuntimeLayout {
                panes: layout
                    .panes
                    .iter()
                    .map(|pane| RuntimeLayoutPane {
                        pane_id: pane.pane_id.clone(),
                        cols: pane.rect.width,
                        rows: pane.rect.height,
                    })
                    .collect(),
            })
            .collect(),
        agents: snapshot
            .agents
            .iter()
            .map(agent_of)
            .collect(),
    }
}

/// A captured herdr answer, read the way the host reads a live session.
#[cfg(test)]
pub(crate) fn captured(raw: &str) -> RuntimeFleet {
    let value: serde_json::Value = serde_json::from_str(raw).expect("fixture is JSON");
    let snapshot: herdr::Snapshot = serde_json::from_value(value["result"]["snapshot"].clone()).expect("fixture decodes");
    fleet_of(&snapshot)
}

pub(crate) fn pane_of(pane: &herdr::PaneInfo) -> RuntimePane {
    RuntimePane {
        id: pane.pane_id.clone(),
        workspace_id: pane.workspace_id.clone(),
        tab_id: pane.tab_id.clone(),
        // herdr's socket carries no parent relation between panes.
        parent: None,
        cwd: pane.cwd.clone(),
        foreground_cwd: pane.foreground_cwd.clone(),
        label: pane.label.clone(),
        title: pane.terminal_title_stripped.clone(),
        raw_title: pane.terminal_title.clone(),
        display_agent: pane.display_agent.clone(),
        scroll: pane.scroll.as_ref().map(|scroll| Scroll {
            offset_from_bottom: scroll.offset_from_bottom,
            max_offset_from_bottom: scroll.max_offset_from_bottom,
            viewport_rows: scroll.viewport_rows,
        }),
        // herdr's pane label is one display string, not key/value labels, so a
        // TUI pane carries no board binding.
        labels: std::collections::BTreeMap::new(),
    }
}

pub(crate) fn agent_of(agent: &herdr::AgentInfo) -> RuntimeAgent {
    RuntimeAgent {
        pane_id: agent.pane_id.clone(),
        kind: agent.agent.clone(),
        name: agent.name.clone(),
        status: Status::of_word(&agent.agent_status),
        completion_seq: agent.completion_seq,
        episode: Episode(agent.state_change_seq),
        interactive_ready: agent.interactive_ready,
        session: agent.agent_session.as_ref().map(|session| session.value.clone()),
    }
}

