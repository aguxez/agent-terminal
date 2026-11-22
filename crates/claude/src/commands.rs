//! Claude Code's slash list: what its composer completes after `/`, built-in
//! commands and skills alike. The host asks a non-interactive Claude for it
//! through the SDK control protocol (an `initialize` request answered with
//! `commands`), which makes no model call and writes no session.

use at_proto::{SlashCommand, SlashKind};
use serde_json::Value;

/// The argv the host runs, with the request written to its stdin. Hooks are
/// off so a catalog read never fires the user's SessionStart hooks.
pub const CATALOG_ARGV: [&str; 8] = [
    "claude",
    "-p",
    "--settings",
    r#"{"disableAllHooks":true}"#,
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
];

/// `--verbose` is required with `--output-format stream-json` in print mode.
pub const CATALOG_VERBOSE: &str = "--verbose";

pub const CATALOG_REQUEST: &str = r#"{"type":"control_request","request_id":"catalog","request":{"subtype":"initialize"}}"#;

/// The slash list from one line of Claude's output; None for any other line.
/// Skills carry their source in brackets at the end of the description
/// (`… (user)`); that suffix marks them as skills and is dropped.
pub fn slash_commands(line: &str) -> Option<Vec<SlashCommand>> {
    let message: Value = serde_json::from_str(line.trim()).ok()?;
    if message.get("type").and_then(Value::as_str) != Some("control_response") {
        return None;
    }
    let commands = message.get("response")?.get("response")?.get("commands")?.as_array()?;
    Some(
        commands
            .iter()
            .filter_map(|command| {
                let name = command.get("name")?.as_str()?;
                // `__`-prefixed entries are Claude Code internals it never offers.
                if name.starts_with("__") {
                    return None;
                }
                let description = command.get("description").and_then(Value::as_str).unwrap_or_default().trim();
                let (description, kind) = match source_suffix(description) {
                    Some(stripped) => (stripped, SlashKind::Skill),
                    None => (description, SlashKind::Command),
                };
                Some(SlashCommand { name: name.to_owned(), description: description.to_owned(), kind })
            })
            .collect(),
    )
}

/// `text` without a trailing `(user)` / `(project)` / `(plugin…)` source tag.
fn source_suffix(description: &str) -> Option<&str> {
    let open = description.rfind(" (")?;
    let tag = description[open + 2..].strip_suffix(')')?;
    let source = matches!(tag, "user" | "project" | "managed") || tag.starts_with("plugin");
    source.then(|| description[..open].trim_end())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_initialize_answer_lists_commands_and_skills() {
        let line = std::fs::read_to_string(format!("{}/tests/fixtures/initialize.json", env!("CARGO_MANIFEST_DIR"))).expect("fixture");
        let commands = slash_commands(&line).expect("a catalog");
        let find = |name: &str| commands.iter().find(|command| command.name == name).cloned();
        assert_eq!(
            find("compact"),
            Some(SlashCommand { name: "compact".into(), description: "Free up context by summarizing the conversation so far".into(), kind: SlashKind::Command })
        );
        let skill = find("ab-testing").expect("a user skill");
        assert_eq!(skill.kind, SlashKind::Skill);
        assert!(skill.description.ends_with("see cro."), "{}", skill.description);
        assert!(commands.iter().all(|command| !command.name.starts_with("__")));
        assert_eq!(commands.len(), 147);
    }

    #[test]
    fn the_fresh_command_is_one_claude_lists() {
        use at_harness::Adapter;
        let line = std::fs::read_to_string(format!("{}/tests/fixtures/initialize.json", env!("CARGO_MANIFEST_DIR"))).expect("fixture");
        let fresh = crate::Claude.fresh_command().trim_start_matches('/');
        let commands = slash_commands(&line).expect("a catalog");
        assert!(commands.iter().any(|command| command.name == fresh), "claude lists /{fresh}");
    }

    #[test]
    fn other_lines_are_not_a_catalog() {
        assert_eq!(slash_commands(r#"{"type":"system","subtype":"hook_started"}"#), None);
        assert_eq!(slash_commands("not json"), None);
    }

    #[test]
    fn only_source_tags_are_dropped() {
        assert_eq!(source_suffix("Review a diff (user)"), Some("Review a diff"));
        assert_eq!(source_suffix("Deploy it (plugin:vercel)"), Some("Deploy it"));
        assert_eq!(source_suffix("Set the model (default: opus)"), None);
    }
}
