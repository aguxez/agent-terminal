//! The git worktree a worker gets, made by the host with git itself.
//!
//! herdr-core has no worktrees, and a shared tree is not an option: parallel
//! tasks collide in one git index, and Codex's sandbox cannot commit in a tree
//! it did not get to itself. So a worker branches off the lead's main checkout
//! into `<repo parent>/<repo name>-<profile>` on a new branch
//! `board/<profile>`, and its terminal starts there.
//!
//! A worktree is never removed here: it holds the worker's commits, and the
//! plan leaves merging and cleanup to a person.

use std::path::Path;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};

use crate::launch;

/// git answers in milliseconds; one that does not is a lock or a broken
/// checkout, not something to wait on.
const GIT_TIMEOUT: Duration = Duration::from_secs(15);
/// A repo with this many taken profile names is not a repo this host should
/// keep guessing in.
const NAMES: usize = 64;

static MAKING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// The tree a worker starts in, and the branch its commits land on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Made {
    /// The name the worker writes as on the board, and the branch's suffix.
    pub profile: String,
    pub branch: String,
    pub path: String,
}

/// Branch `board/<profile>` off `lead_cwd`'s checkout into a tree of its own.
///
/// `taken` are the agent names live terminals carry, so a worker's profile is a
/// name nothing else writes as; a name whose branch or folder already exists is
/// skipped the same way, so a restart never collides with an old tree.
pub async fn make(lead_cwd: &str, kind: &str, taken: &[String]) -> Result<Made> {
    // Starts run on tasks of their own, so two workers for one repo would
    // otherwise both find the same name free.
    let _one_at_a_time = MAKING.lock().await;
    let Some(checkout) = crate::checkout::lookup(lead_cwd).await else {
        bail!("{lead_cwd} is not a git checkout")
    };
    if checkout.linked {
        bail!("{lead_cwd} is a linked worktree; a worker branches from the main checkout")
    }
    let repo = git(lead_cwd, &["rev-parse", "--show-toplevel"]).await?;
    let repo = repo.trim();
    let root = Path::new(repo);
    let name = root.file_name().and_then(|name| name.to_str()).filter(|name| !name.is_empty());
    let parent = root.parent();
    let (Some(name), Some(parent)) = (name, parent) else {
        bail!("{repo} has no folder name to name a worker's tree after")
    };

    let mut blocked: Vec<String> = taken.to_vec();
    for _ in 0..NAMES {
        let profile = launch::free_name(kind, blocked.iter().map(String::as_str));
        let path = parent.join(format!("{name}-{profile}"));
        let branch = branch_of(&profile);
        if path.exists() || branch_exists(repo, &branch).await? {
            blocked.push(profile);
            continue;
        }
        git(repo, &["worktree", "add", "-b", &branch, &path.to_string_lossy(), "HEAD"]).await?;
        return Ok(Made { profile, branch, path: path.to_string_lossy().into_owned() });
    }
    bail!("no free {kind} profile name in {repo} after {NAMES} tries")
}

fn branch_of(profile: &str) -> String {
    format!("board/{profile}")
}

async fn branch_exists(repo: &str, branch: &str) -> Result<bool> {
    let output = output(repo, &["show-ref", "--verify", "--quiet", &format!("refs/heads/{branch}")]).await?;
    Ok(output.status.success())
}

async fn git(repo: &str, args: &[&str]) -> Result<String> {
    let ran = output(repo, args).await?;
    if !ran.status.success() {
        let said = String::from_utf8_lossy(&ran.stderr);
        let first = said.lines().map(str::trim).find(|line| !line.is_empty()).unwrap_or("it failed");
        bail!("git {} failed: {first}", args.join(" "));
    }
    Ok(String::from_utf8_lossy(&ran.stdout).into_owned())
}

async fn output(repo: &str, args: &[&str]) -> Result<std::process::Output> {
    let run = tokio::process::Command::new("git").arg("-C").arg(repo).args(args).kill_on_drop(true).output();
    let ran = tokio::time::timeout(GIT_TIMEOUT, run)
        .await
        .map_err(|_| anyhow!("git {} did not answer within {}s", args.join(" "), GIT_TIMEOUT.as_secs()))?
        .with_context(|| format!("running git {} in {repo}", args.join(" ")))?;
    Ok(ran)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn command(dir: &Path, args: &[&str]) -> bool {
        std::process::Command::new("git").current_dir(dir).args(args).output().map(|out| out.status.success()).unwrap_or(false)
    }

    /// A repo with one commit, and its folder.
    fn repo(name: &str) -> std::path::PathBuf {
        let base = std::env::temp_dir().join(format!("at-worker-tree-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let repo = base.join("textstats");
        std::fs::create_dir_all(&repo).expect("the repo folder");
        assert!(command(&repo, &["init", "-q", "-b", "main"]));
        assert!(command(&repo, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "i"]));
        base
    }

    fn head(dir: &Path) -> String {
        String::from_utf8_lossy(&std::process::Command::new("git").arg("-C").arg(dir).args(["rev-parse", "HEAD"]).output().expect("git").stdout)
            .trim()
            .to_owned()
    }

    #[tokio::test]
    async fn a_worker_gets_a_tree_of_its_own_off_the_leads_head() {
        let base = repo("own");
        let lead = base.join("textstats");
        let made = make(&lead.to_string_lossy(), "codex", &[]).await.expect("a tree");

        assert_eq!(made.profile, "codex");
        assert_eq!(made.branch, "board/codex");
        assert_eq!(made.path, base.join("textstats-codex").to_string_lossy());
        let tree = std::path::Path::new(&made.path);
        assert!(tree.is_dir(), "the tree exists");
        let branch = String::from_utf8_lossy(
            &std::process::Command::new("git").arg("-C").arg(tree).args(["rev-parse", "--abbrev-ref", "HEAD"]).output().expect("git").stdout,
        )
        .trim()
        .to_owned();
        assert_eq!(branch, "board/codex");
        assert_eq!(head(tree), head(&lead), "it starts where the lead's checkout is");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn a_name_a_terminal_carries_or_a_branch_already_holds_is_skipped() {
        let base = repo("taken");
        let lead = base.join("textstats");
        let made = make(&lead.to_string_lossy(), "codex", &["codex".to_owned()]).await.expect("a tree");
        assert_eq!((made.profile.as_str(), made.branch.as_str()), ("codex-2", "board/codex-2"));

        assert!(command(&lead, &["branch", "board/codex-3"]));
        let next = make(&lead.to_string_lossy(), "codex", &["codex".to_owned()]).await.expect("a tree");
        assert_eq!(next.profile, "codex-4", "a branch nobody's terminal carries still holds its name");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn a_lead_inside_a_linked_worktree_is_refused() {
        let base = repo("linked");
        let lead = base.join("textstats");
        assert!(command(&lead, &["worktree", "add", "-q", "-b", "feat", "../textstats-feat"]));
        let linked = base.join("textstats-feat");
        let error = make(&linked.to_string_lossy(), "codex", &[]).await.expect_err("refused").to_string();
        assert!(error.contains("linked worktree"), "{error}");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn a_folder_outside_git_is_refused() {
        let base = repo("plain");
        let plain = base.join("notes");
        std::fs::create_dir_all(&plain).expect("a plain folder");
        let error = make(&plain.to_string_lossy(), "codex", &[]).await.expect_err("refused").to_string();
        assert!(error.contains("not a git checkout"), "{error}");
        let _ = std::fs::remove_dir_all(&base);
    }
}
