//! A workspace's channel: the board path its agents post to.
//!
//! A board channel is lowercase segments of `[a-z0-9][a-z0-9_-]*` joined by
//! `/`, which a folder name is not always: `Agent Terminal` would be refused,
//! so it is `agent-terminal`. Every workspace has one, made from the checkout
//! it is (the repo's own name, so a worktree shares its main checkout's
//! channel), else its folder, else its label.

/// The channel a workspace serves, from its repo key, folder and label.
pub fn of(repo: Option<&str>, label: &str, path: Option<&str>) -> String {
    let name = repo.and_then(name_of).or_else(|| path.and_then(name_of));
    slug(name.unwrap_or(label))
}

/// The channel of a workspace as the gateway fleet holds it, which is the one
/// the phone posts to. Everything that reads a workspace's channel reads it
/// here: herdr alone does not say which folder or repo a workspace is.
pub fn of_workspace(workspace: &at_proto::Workspace) -> String {
    of(workspace.repo.as_deref(), &workspace.label, workspace.path.as_deref())
}

/// Every channel a fleet's workspaces serve, whether anybody is bound in one
/// or not.
pub fn served(workspaces: &[at_proto::Workspace]) -> std::collections::BTreeSet<String> {
    workspaces.iter().map(of_workspace).collect()
}

/// The name a checkout goes by. A `repo_key` is the common git dir, and its own
/// name is `.git`, so the repo is the folder holding it.
fn name_of(path: &str) -> Option<&str> {
    let trimmed = path.trim_end_matches('/');
    let last = trimmed.rsplit('/').next()?;
    let name = if last == ".git" { trimmed.rsplit('/').nth(1)? } else { last };
    (!name.is_empty()).then_some(name)
}

/// One channel segment: lowercase, letters, digits, `-` and `_`; every run of
/// anything else becomes one `-`, and a name with nothing left is
/// `workspace`.
pub fn slug(name: &str) -> String {
    let mut slugged = String::with_capacity(name.len());
    let mut dash = false;
    for character in name.chars() {
        let lower = character.to_ascii_lowercase();
        if lower.is_ascii_alphanumeric() || (lower == '_' && !slugged.is_empty()) {
            slugged.push(lower);
            dash = false;
        } else if !dash && !slugged.is_empty() {
            slugged.push('-');
            dash = true;
        }
    }
    let trimmed = slugged.trim_end_matches(['-', '_']);
    if trimmed.is_empty() {
        "workspace".to_owned()
    } else {
        trimmed.to_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_repo_names_the_channel_its_worktrees_share() {
        assert_eq!(of(Some("/home/u/src/agent-terminal/.git"), "agent-terminal", None), "agent-terminal");
        assert_eq!(
            of(Some("/home/u/src/agent-terminal/.git"), "board-glue", Some("/home/u/src/agent-terminal-board-glue")),
            "agent-terminal",
            "a worktree serves its repo's channel"
        );
        assert_eq!(of(None, "notes", Some("/home/u/.herdr/worktrees/nails/feat-sms")), "feat-sms");
    }

    #[test]
    fn an_awkward_folder_name_becomes_a_channel_the_board_takes() {
        assert_eq!(of(None, "Agent Terminal", Some("/home/u/src/Agent Terminal")), "agent-terminal");
        assert_eq!(of(None, "Notes", Some("/home/u/notes/")), "notes");
        assert_eq!(of(None, "nails_2", None), "nails_2");
        assert_eq!(of(None, "dev env (copy)", None), "dev-env-copy");
        assert_eq!(of(None, "  ", None), "workspace");
        assert_eq!(of(None, "___", None), "workspace");
        assert_eq!(of(Some("/.git"), "", None), "workspace");
        assert_eq!(of(Some("/home/u/.git"), "", None), "u");
        assert_eq!(of(None, "2026-Q1", None), "2026-q1");
    }

    #[test]
    fn every_segment_the_board_reads_is_one_it_accepts() {
        for name in ["Agent Terminal", "src/../..", "café", "-x-", "a b c", "..."].map(slug) {
            assert!(!name.is_empty());
            let first = name.chars().next().unwrap_or('-');
            assert!(first.is_ascii_lowercase() || first.is_ascii_digit(), "{name}");
            assert!(
                name.chars().all(|character| character.is_ascii_lowercase() || character.is_ascii_digit() || "-_".contains(character)),
                "{name}"
            );
            assert!(!name.starts_with('-') && !name.ends_with('-'), "{name}");
        }
    }
}
