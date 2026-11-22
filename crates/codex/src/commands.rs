//! Codex's slash list. Codex completes only its built-in commands after `/`
//! (skills go under `$`), and those live in its TUI with no command to list
//! them, so `commands.txt` is the popup as Codex 0.166.0 drew it, in its own
//! order. Recapture it when Codex changes: type `/m` in a Codex pane, delete
//! the `m`, and walk the popup with Down.

use at_proto::{SlashCommand, SlashKind};

const POPUP: &str = include_str!("commands.txt");

pub fn slash_commands() -> Vec<SlashCommand> {
    POPUP
        .lines()
        .filter_map(|line| {
            let (name, description) = line.trim().strip_prefix('/')?.split_once(' ')?;
            Some(SlashCommand { name: name.to_owned(), description: description.trim().to_owned(), kind: SlashKind::Command })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_captured_popup_reads_in_codex_order() {
        let commands = slash_commands();
        assert_eq!(commands.len(), 56);
        assert_eq!(
            commands[0],
            SlashCommand { name: "model".into(), description: "choose what model and reasoning effort to use".into(), kind: SlashKind::Command }
        );
        assert!(commands.iter().any(|command| command.name == "compact"));
        assert!(commands.iter().all(|command| !command.name.is_empty() && !command.description.is_empty()));
    }

    #[test]
    fn the_fresh_command_is_one_codex_lists() {
        use at_harness::Adapter;
        let fresh = crate::Codex.fresh_command().trim_start_matches('/');
        assert!(slash_commands().iter().any(|command| command.name == fresh), "codex lists /{fresh}");
    }
}
