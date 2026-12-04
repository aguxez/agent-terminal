//! Which workspaces are git checkouts. herdr reports a workspace's checkout
//! (`worktree.repo_key`) only for repos whose worktrees it knows of, so a plain
//! repo it never branched reads as a folder. git answers for those, keyed the
//! way herdr keys them (the common git dir), so the phone can offer New worktree
//! on any main checkout and group a repo's worktrees under it.

use std::collections::HashMap;
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

use at_harness::permission::{on_branch, Request};
use at_proto::Fleet;

/// A folder's checkout as git sees it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Checkout {
    /// The common git dir, herdr's `repo_key`.
    pub repo: String,
    pub linked: bool,
}

const GIT_TIMEOUT: Duration = Duration::from_secs(2);

/// Reads `git rev-parse --git-common-dir --git-dir` output (absolute paths).
pub fn parse(output: &str) -> Option<Checkout> {
    let mut lines = output.lines().map(str::trim).filter(|line| !line.is_empty());
    let common = lines.next()?;
    let own = lines.next()?;
    if !common.starts_with('/') || !own.starts_with('/') {
        return None;
    }
    Some(Checkout { repo: common.to_owned(), linked: own != common })
}

/// None for a folder outside git, or when git does not answer in time.
pub async fn lookup(path: &str) -> Option<Checkout> {
    let run = tokio::process::Command::new("git")
        .args(["-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir", "--git-dir"])
        .kill_on_drop(true)
        .output();
    let output = tokio::time::timeout(GIT_TIMEOUT, run).await.ok()?.ok()?;
    if !output.status.success() {
        return None;
    }
    parse(&String::from_utf8_lossy(&output.stdout))
}

/// The repository's git folder a linked worktree at `tree` works through: the
/// one its `.git` file leads to, shared with the main checkout. None for a
/// checkout that holds its own `.git`, and for a folder outside git.
pub fn linked_git_dir(tree: &Path) -> Option<PathBuf> {
    let file = std::fs::read_to_string(tree.join(".git")).ok()?;
    let own = tree.join(file.strip_prefix("gitdir:")?.trim());
    let common = match std::fs::read_to_string(own.join("commondir")) {
        Ok(relative) => own.join(relative.trim()),
        Err(_) => own,
    };
    std::fs::canonicalize(common).ok()
}

/// [`on_branch`] for `request` as it would land on disk: the links in its
/// paths and in `tree` followed.
pub fn stays_on_branch(request: &Request, tree: &Path) -> bool {
    let request = match request {
        Request::Edit(paths) => match paths.iter().map(|path| resolved(path)).collect::<Option<_>>() {
            Some(paths) => Request::Edit(paths),
            None => return false,
        },
        other => other.clone(),
    };
    resolved(tree).is_some_and(|tree| on_branch(&request, &tree))
}

/// Where a write to `path` lands: the links of the part that exists followed,
/// the part still to be made kept as written. None for a path that climbs, or
/// whose existing part does not resolve (a link to nowhere).
fn resolved(path: &Path) -> Option<PathBuf> {
    if !path.is_absolute() || path.components().any(|part| part == Component::ParentDir) {
        return None;
    }
    let mut there = path;
    let mut missing = Vec::new();
    while there.symlink_metadata().is_err() {
        missing.push(there.file_name()?);
        there = there.parent()?;
    }
    let mut real = there.canonicalize().ok()?;
    real.extend(missing.into_iter().rev());
    Some(real)
}

/// Whether `path` or a folder above it holds a repository's `.git`: the file of
/// a linked worktree, or a directory with a `HEAD`.
pub fn marked(path: &Path) -> bool {
    let path = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    path.ancestors().any(|folder| {
        let git = folder.join(".git");
        git.is_file() || git.join("HEAD").exists()
    })
}

/// Whether `path` is a folder outside git, to be worked in as it is: no `git`
/// command that changes anything and no removal is ever run on one. A checkout
/// git is slow or refuses to answer for still carries its `.git`, so it is
/// never taken for one; neither is a folder that is not there.
pub async fn plain(path: &str) -> bool {
    Path::new(path).is_dir() && !marked(Path::new(path)) && lookup(path).await.is_none()
}

/// Answers per folder, kept for the host's life: a folder rarely turns into a
/// repo, and git must not run on every refresh.
#[derive(Default)]
pub struct Checkouts {
    known: Mutex<HashMap<String, Option<Checkout>>>,
}

impl Checkouts {
    /// Fills `repo` and `linked_worktree` for the workspaces herdr left without.
    pub async fn fill(&self, fleet: &mut Fleet) {
        for workspace in fleet.workspaces.iter_mut().filter(|workspace| workspace.repo.is_none()) {
            let Some(path) = workspace.path.clone() else { continue };
            let known = self.known.lock().ok().and_then(|known| known.get(&path).cloned());
            let found = match known {
                Some(found) => found,
                None => {
                    let found = lookup(&path).await;
                    if let Ok(mut known) = self.known.lock() {
                        known.insert(path, found.clone());
                    }
                    found
                }
            };
            if let Some(found) = found {
                workspace.repo = Some(found.repo);
                workspace.linked_worktree = found.linked;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use at_proto::{Revision, Workspace, WorkspaceId};

    #[test]
    fn a_main_checkout_and_a_linked_worktree_share_the_common_dir() {
        assert_eq!(
            parse("/home/u/nails/.git\n/home/u/nails/.git\n"),
            Some(Checkout { repo: "/home/u/nails/.git".into(), linked: false })
        );
        assert_eq!(
            parse("/home/u/nails/.git\n/home/u/nails/.git/worktrees/app\n"),
            Some(Checkout { repo: "/home/u/nails/.git".into(), linked: true })
        );
        assert_eq!(parse(".git\n.git\n"), None, "relative paths mean an old git ignored --path-format");
        assert_eq!(parse(""), None);
    }

    fn workspace(id: &str, path: Option<String>, repo: Option<&str>) -> Workspace {
        Workspace {
            id: WorkspaceId(id.into()),
            label: id.into(),
            repo: repo.map(str::to_owned),
            linked_worktree: false,
            path,
            panes: Vec::new(),
            channel: None,
        }
    }

    #[test]
    fn only_a_linked_worktree_leads_to_a_git_folder_elsewhere() {
        let dir = std::env::temp_dir().join(format!("at-linked-git-{}", std::process::id()));
        let repo = dir.join("repo");
        std::fs::create_dir_all(&repo).expect("repo dir");
        let git = |args: &[&str]| {
            std::process::Command::new("git").current_dir(&repo).args(args).output().map(|out| out.status.success())
        };
        assert_eq!(git(&["init", "-q", "-b", "main"]).ok(), Some(true));
        assert_eq!(git(&["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "i"]).ok(), Some(true));
        assert_eq!(git(&["worktree", "add", "-q", "-b", "goal-1", "../repo-goal-1"]).ok(), Some(true));
        let common = std::fs::canonicalize(repo.join(".git")).expect("git dir");
        assert_eq!(linked_git_dir(&dir.join("repo-goal-1")), Some(common));
        assert_eq!(linked_git_dir(&repo), None, "its .git is inside it");
        assert_eq!(linked_git_dir(&dir), None, "outside git");
        std::fs::remove_dir_all(&dir).expect("cleaned");
    }

    #[tokio::test]
    async fn git_names_the_checkouts_herdr_left_out() {
        let dir = std::env::temp_dir().join(format!("at-checkout-{}", std::process::id()));
        let repo = dir.join("repo");
        let plain = dir.join("plain");
        std::fs::create_dir_all(&repo).expect("repo dir");
        std::fs::create_dir_all(&plain).expect("plain dir");
        let git = |args: &[&str]| {
            std::process::Command::new("git").current_dir(&repo).args(args).output().map(|out| out.status.success())
        };
        assert_eq!(git(&["init", "-q", "-b", "main"]).ok(), Some(true));
        assert_eq!(git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "i"]).ok(), Some(true));
        assert_eq!(git(&["worktree", "add", "-q", "-b", "feat", "../feat"]).ok(), Some(true));
        let common = std::fs::canonicalize(repo.join(".git")).expect("git dir").to_string_lossy().into_owned();
        let at = |p: &std::path::Path| Some(std::fs::canonicalize(p).expect("path").to_string_lossy().into_owned());

        let mut fleet = Fleet {
            revision: Revision(1),
            workspaces: vec![
                workspace("w1", at(&repo), None),
                workspace("w2", at(&dir.join("feat")), None),
                workspace("w3", at(&plain), None),
                workspace("w4", at(&plain), Some("/herdr/said/.git")),
                workspace("w5", None, None),
            ],
        };
        let checkouts = Checkouts::default();
        checkouts.fill(&mut fleet).await;
        let read: Vec<(Option<String>, bool)> =
            fleet.workspaces.iter().map(|w| (w.repo.clone(), w.linked_worktree)).collect();
        assert_eq!(
            read,
            vec![
                (Some(common.clone()), false),
                (Some(common), true),
                (None, false),
                (Some("/herdr/said/.git".into()), false),
                (None, false),
            ],
            "herdr's own answer wins; a folder outside git stays one"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn only_a_folder_that_is_there_and_carries_no_repository_is_plain() {
        let dir = std::env::temp_dir().join(format!("at-plain-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let notes = dir.join("notes");
        std::fs::create_dir_all(notes.join("deeper")).expect("a folder");
        std::fs::create_dir_all(dir.join("empty/.git")).expect("a stray .git folder");
        std::fs::create_dir_all(dir.join("broken/sub")).expect("a folder");
        std::fs::write(dir.join("broken/.git"), "gitdir: /nowhere\n").expect("a link to a lost repo");
        let said = |p: &std::path::Path| p.to_string_lossy().into_owned();
        assert!(plain(&said(&notes)).await);
        assert!(plain(&said(&notes.join("deeper"))).await);
        assert!(plain(&said(&dir.join("empty"))).await, "an empty .git folder is no repository");
        assert!(!plain(&said(&dir.join("gone"))).await, "a folder that is not there");
        assert!(!plain(&said(&dir.join("broken/sub"))).await, "a checkout git cannot read is still a checkout");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
