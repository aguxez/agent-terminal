//! A headless harness's permission request, as its driver weighs it under a
//! goal's access. The adapter says what its own harness's tool call is
//! ([`Adapter::permission_request`](crate::Adapter::permission_request)); what
//! the driver may allow by itself is decided here, once for every harness.

use std::path::{Component, Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Request {
    /// A shell command. The guard's `PreToolUse` hook has judged it already: a
    /// command it refuses never gets as far as asking.
    Command,
    /// A write to these files.
    Edit(Vec<PathBuf>),
    /// Anything else.
    Other,
}

/// Whether the driver of a goal under *stay on the branch* or *go full* allows
/// `request` itself: a command the guard cleared, or an edit that stays in
/// `tree`. The paths and `tree` are compared as written, so the caller resolves
/// links first. The repository's own data and the guard's hook file are asked
/// for even inside the tree: writing either undoes what holds the agent.
pub fn on_branch(request: &Request, tree: &Path) -> bool {
    match request {
        Request::Command => true,
        Request::Edit(paths) => !paths.is_empty() && paths.iter().all(|path| editable(path, tree)),
        Request::Other => false,
    }
}

fn editable(path: &Path, tree: &Path) -> bool {
    if !path.is_absolute() || path.components().any(|part| part == Component::ParentDir) {
        return false;
    }
    let Ok(inside) = path.strip_prefix(tree) else { return false };
    inside.components().next().is_some() && !inside.components().any(|part| part.as_os_str() == ".git") && !inside.ends_with(".agents/hooks.json")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn edit(paths: &[&str]) -> Request {
        Request::Edit(paths.iter().map(PathBuf::from).collect())
    }

    #[test]
    fn a_cleared_command_and_an_edit_in_the_tree_are_allowed() {
        let tree = Path::new("/src/tree");
        assert!(on_branch(&Request::Command, tree));
        assert!(on_branch(&edit(&["/src/tree/README.md", "/src/tree/a/b.rs"]), tree));
        assert!(on_branch(&edit(&["/src/tree/.agents/skills/x.md"]), tree));
    }

    #[test]
    fn anything_else_is_asked() {
        let tree = Path::new("/src/tree");
        assert!(!on_branch(&Request::Other, tree));
        for paths in [
            &[][..],
            &["/src/other/x"],
            &["/src/tree-2/x"],
            &["/src/tree"],
            &["/src/tree/../other/x"],
            &["README.md"],
            &["/src/tree/ok", "/etc/hosts"],
            &["/src/tree/.git/config"],
            &["/src/tree/sub/.git/hooks/pre-commit"],
            &["/src/tree/.agents/hooks.json"],
        ] {
            assert!(!on_branch(&edit(paths), tree), "{paths:?}");
        }
    }
}
