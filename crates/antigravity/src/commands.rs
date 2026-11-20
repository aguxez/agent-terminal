use at_proto::{SlashCommand, SlashKind};

pub fn slash_commands() -> Vec<SlashCommand> {
    include_str!("commands.txt").lines().filter_map(|line| {
        let (name, description) = line.strip_prefix('/')?.split_once(' ')?;
        Some(SlashCommand { name: name.to_owned(), description: description.to_owned(), kind: SlashKind::Command })
    }).collect()
}
