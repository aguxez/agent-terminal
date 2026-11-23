//! The harness adapters this host knows. Everything the host does to an agent
//! (questions, answers, prompts, stops, the working bar, zen turns, subagents)
//! goes through the pane's adapter; a harness without one shows its herdr
//! status and opens raw. Adding a harness is one more entry in [`ALL`].

use at_antigravity::Antigravity;
use at_claude::Claude;
use at_codex::Codex;
use at_harness::Adapter;
use at_hermes::Hermes;
use at_proto::{Harness, Launcher, PaneKind};

/// Every adapter, in the order the workspace menu lists their launchers.
pub static ALL: &[&dyn Adapter] = &[&Hermes, &Claude, &Codex, &Antigravity];

/// The adapter for herdr's agent kind (`hermes`, `claude`, `codex`).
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
        assert_eq!(harness_of("claude"), Harness::Claude);
        assert_eq!(harness_of("codex"), Harness::Codex);
        assert_eq!(harness_of("agy"), Harness::Antigravity);
        assert_eq!(harness_of("opencode"), Harness::Other("opencode".to_owned()));
        assert!(for_harness(&Harness::Other("opencode".to_owned())).is_none());
        assert!(for_pane(&PaneKind::Shell).is_none());
    }

    #[test]
    fn every_adapter_is_found_by_its_own_harness_and_kind() {
        for adapter in ALL {
            assert_eq!(for_harness(&adapter.harness()).map(|found| found.agent()), Some(adapter.agent()));
            assert_eq!(by_agent(adapter.agent()).map(|found| found.harness()), Some(adapter.harness()));
        }
    }

    #[test]
    fn the_menu_offers_every_adapter_with_its_arguments() {
        let offered: Vec<(String, Vec<String>)> = launchers().into_iter().map(|launcher| (launcher.kind, launcher.args)).collect();
        assert_eq!(
            offered,
            vec![("hermes".to_owned(), vec!["--tui".to_owned()]), ("claude".to_owned(), vec![]), ("codex".to_owned(), vec!["--approve-for-me".to_owned()]), ("agy".to_owned(), vec![])]
        );
    }

    #[test]
    fn hermes_lists_its_models_and_the_others_say_why_not() {
        let home = std::env::temp_dir().join("at-host-adapters-no-home");
        for adapter in ALL {
            match (adapter.agent(), adapter.models(&home)) {
                ("hermes", Err(at_harness::models::ModelsError::Unreadable(_))) => {}
                (_, Err(at_harness::models::ModelsError::NotListed(why))) => assert!(!why.is_empty()),
                (agent, other) => panic!("{agent}: {other:?}"),
            }
        }
    }

    #[test]
    fn every_adapter_starts_on_a_model() {
        let model = at_harness::models::Model { provider: Some("anthropic".into()), id: "claude-opus-5-5".into() };
        let args: Vec<(&str, Vec<String>)> = ALL.iter().map(|adapter| (adapter.agent(), adapter.model_args(&model))).collect();
        let flag = |name: &str| vec![name.to_owned(), "claude-opus-5-5".to_owned()];
        assert_eq!(
            args,
            vec![
                ("hermes", vec!["--provider".to_owned(), "anthropic".to_owned(), "-m".to_owned(), "claude-opus-5-5".to_owned()]),
                ("claude", flag("--model")),
                ("codex", flag("--model")),
                ("agy", flag("--model")),
            ]
        );
    }
}
