//! Starting an agent from the phone: which agents the host offers, and the
//! name herdr gets for a new one. herdr refuses a name already used in the
//! session (`agent_name_taken`), so a second hermes becomes `hermes-2`.

use at_proto::Launcher;

/// The workspace menu's "Agents" list, in order.
pub fn launchers() -> Vec<Launcher> {
    vec![Launcher { kind: "hermes".into(), args: vec!["--tui".into()] }]
}

pub fn find(kind: &str) -> Option<Launcher> {
    launchers().into_iter().find(|launcher| launcher.kind == kind)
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
}
