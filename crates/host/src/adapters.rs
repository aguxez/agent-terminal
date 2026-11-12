//! The harness adapters this host knows. Everything the host does to an agent
//! (questions, answers, prompts, stops, the working bar, zen turns, subagents)
//! goes through the pane's adapter; a harness without one shows its herdr
//! status and opens raw. Adding a harness is one more entry in [`ALL`].

use at_harness::Adapter;
use at_hermes::Hermes;
use at_proto::{Harness, Launcher, PaneKind};

/// Every adapter, in the order the workspace menu lists their launchers.
pub static ALL: &[&dyn Adapter] = &[&Hermes];

/// The adapter for herdr's agent name (`hermes`).
pub fn by_agent(agent: &str) -> Option<&'static dyn Adapter> {
    ALL.iter().copied().find(|adapter| adapter.agent() == agent)
}

pub fn for_pane(kind: &PaneKind) -> Option<&'static dyn Adapter> {
    match kind {
        PaneKind::Agent { harness, .. } => for_harness(harness),
        PaneKind::Shell => None,
    }
}

pub fn for_harness(harness: &Harness) -> Option<&'static dyn Adapter> {
    ALL.iter().copied().find(|adapter| &adapter.harness() == harness)
}

/// herdr's agent name as the gateway names the harness.
pub fn harness_of(agent: &str) -> Harness {
    by_agent(agent).map_or_else(|| Harness::Other(agent.to_owned()), |adapter| adapter.harness())
}

/// The workspace menu's "Agents" list: one launcher per adapter.
pub fn launchers() -> Vec<Launcher> {
    ALL.iter()
        .map(|adapter| Launcher {
            kind: adapter.agent().to_owned(),
            args: adapter.launch_args().iter().map(|arg| (*arg).to_owned()).collect(),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn herdr_names_map_to_their_adapter_or_stay_other() {
        assert_eq!(harness_of("hermes"), Harness::Hermes);
        assert_eq!(harness_of("claude"), Harness::Other("claude".to_owned()));
        assert!(for_harness(&Harness::Other("claude".to_owned())).is_none());
        assert!(for_pane(&PaneKind::Shell).is_none());
    }
}
