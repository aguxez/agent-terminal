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
    fn every_adapter_says_where_it_lists_its_models() {
        use at_harness::models::ModelsRead;
        let sources: Vec<(&str, String)> = ALL
            .iter()
            .map(|adapter| match adapter.models_read() {
                ModelsRead::File { path, .. } => (adapter.agent(), path.to_owned()),
                ModelsRead::Command { argv, .. } => (adapter.agent(), argv.join(" ")),
                ModelsRead::Session { argv, .. } => (adapter.agent(), argv.join(" ")),
                ModelsRead::NotListed(why) => panic!("{}: {why}", adapter.agent()),
            })
            .collect();
        assert_eq!(sources[0], ("hermes", ".hermes/provider_models_cache.json".to_owned()));
        assert_eq!(sources[2], ("codex", ".codex/models_cache.json".to_owned()));
        assert_eq!(sources[3], ("agy", "agy models".to_owned()));
        assert!(sources[1].1.starts_with("claude -p "), "{sources:?}");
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

    #[test]
    fn every_adapter_declares_its_efforts_and_arguments() {
        let args: Vec<(&str, bool, Vec<String>)> = ALL
            .iter()
            .map(|adapter| (adapter.agent(), adapter.efforts().is_some(), adapter.effort_args("high")))
            .collect();
        assert_eq!(
            args,
            vec![
                ("hermes", true, Vec::new()),
                ("claude", true, vec!["--effort".to_owned(), "high".to_owned()]),
                ("codex", true, vec!["-c".to_owned(), "model_reasoning_effort=\"high\"".to_owned()]),
                ("agy", false, Vec::new()),
            ]
        );
    }

    #[test]
    fn every_adapter_declares_its_skills_dir_and_ref() {
        let skills: Vec<(&str, &str, String)> =
            ALL.iter().map(|adapter| (adapter.agent(), adapter.skills_dir(), adapter.skill_ref("redil-lead"))).collect();
        assert_eq!(
            skills,
            vec![
                ("hermes", ".hermes/skills", "redil-lead".to_owned()),
                ("claude", ".claude/skills", "redil-lead".to_owned()),
                ("codex", ".codex/skills", "$redil-lead".to_owned()),
                ("agy", ".agents/skills", "redil-lead".to_owned()),
            ]
        );
    }
}
