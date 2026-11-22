use at_proto::{SlashCommand, SlashKind};

pub fn slash_commands() -> Vec<SlashCommand> {
    include_str!("commands.txt").lines().filter_map(|line| {
        let (name, description) = line.strip_prefix('/')?.split_once(' ')?;
        Some(SlashCommand { name: name.to_owned(), description: description.to_owned(), kind: SlashKind::Command })
    }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_harness::Adapter;

    #[test]
    fn the_fresh_command_is_one_antigravity_lists() {
        let fresh = crate::Antigravity.fresh_command().trim_start_matches('/');
        assert!(slash_commands().iter().any(|command| command.name == fresh), "agy lists /{fresh}");
    }
}
