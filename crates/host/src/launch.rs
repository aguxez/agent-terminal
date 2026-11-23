//! Starting an agent from the phone: which agents the host offers (one per
//! adapter), and the name herdr gets for a new one. herdr refuses a name
//! already used in the session (`agent_name_taken`), so a second hermes
//! becomes `hermes-2`.

use at_proto::Launcher;

use crate::adapters;

pub fn find(kind: &str) -> Option<Launcher> {
    adapters::launchers().into_iter().find(|launcher| launcher.kind == kind)
}

/// `kind`'s launcher, started on `model` when one is given: the harness's own
/// arguments for it after the fixed ones.
pub fn on_model(kind: &str, model: Option<&at_harness::models::Model>) -> Option<Launcher> {
    let mut launcher = find(kind)?;
    if let (Some(model), Some(adapter)) = (model, adapters::by_agent(kind)) {
        launcher.args.extend(adapter.model_args(model));
    }
    Some(launcher)
}

/// `kind` when it is free, else `kind-N` with the smallest free N from 2.
pub fn free_name<'a>(kind: &str, taken: impl IntoIterator<Item = &'a str>) -> String {
    let taken: Vec<&str> = taken.into_iter().collect();
    if !taken.contains(&kind) {
        return kind.to_owned();
    }
    (2_u32..)
        .map(|n| format!("{kind}-{n}"))
        .find(|name| !taken.contains(&name.as_str()))
        .unwrap_or_else(|| kind.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_free_kind_keeps_its_own_name() {
        assert_eq!(free_name("hermes", ["claude"]), "hermes");
    }

    #[test]
    fn a_taken_name_gets_the_lowest_free_number() {
        assert_eq!(free_name("hermes", ["hermes"]), "hermes-2");
        assert_eq!(free_name("hermes", ["hermes", "hermes-2", "hermes-4"]), "hermes-3");
    }

    #[test]
    fn only_registered_kinds_can_start() {
        assert_eq!(find("hermes").map(|launcher| launcher.args), Some(vec!["--tui".to_owned()]));
        assert!(find("bash").is_none());
    }

    #[test]
    fn a_configured_model_follows_the_fixed_arguments() {
        let model = at_harness::models::Model { provider: Some("anthropic".into()), id: "claude-sonnet-5-5".into() };
        assert_eq!(
            on_model("hermes", Some(&model)).map(|launcher| launcher.args),
            Some(vec!["--tui".into(), "--provider".into(), "anthropic".into(), "-m".into(), "claude-sonnet-5-5".into()])
        );
        assert_eq!(on_model("hermes", None), find("hermes"), "no model, the launcher as it was");
        assert!(on_model("bash", Some(&model)).is_none());
    }
}
