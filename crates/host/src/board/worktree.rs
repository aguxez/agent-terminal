//! The git worktree a worker gets, made by the host with git itself.
//!
//! herdr-core has no worktrees, and a shared tree is not an option: parallel
//! tasks collide in one git index, and Codex's sandbox cannot commit in a tree
//! it did not get to itself. So a worker branches off the lead's checkout into
//! `<repo parent>/<repo name>-<profile>` on a new branch `board/<profile>`,
//! and its terminal starts there. A goal's lead works in a linked worktree of
//! its own, so its workers' names come from that tree's folder and their
//! branches start at its HEAD: the lead absorbs them into its own branch.
//!
//! A worktree is removed only once the lead's checkout already has everything
//! its branch changed ([`absorbed`]), so nothing removed holds work the lead
//! lacks; bringing the work in is the lead's job. A tree whose terminal is gone
//! without that ([`leftovers`]) is removed later, once it is clean and its
//! branch is in `main` ([`verdict`]).
//!
//! A folder outside git ([`crate::checkout::plain`]) has no trees: its lead and
//! the workers work in the folder itself, under the names a branch would carry,
//! and nothing is ever removed from it.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};

use crate::launch;

/// git answers in milliseconds; one that does not is a lock or a broken
/// checkout, not something to wait on.
const GIT_TIMEOUT: Duration = Duration::from_secs(15);
/// A repo with this many taken profile names is not a repo this host should
/// keep guessing in.
const NAMES: usize = 64;

const BOARD_PREFIX: &str = "board/";
/// Used when the repo already has a branch named `board`, which blocks
/// `refs/heads/board/*` in git's ref store; flat so no ref can shadow it.
const FALLBACK_PREFIX: &str = "redil-board-";

static MAKING: tokio::sync::Mutex<Vec<Handed>> = tokio::sync::Mutex::const_new(Vec::new());

/// A worker's name given out in a plain folder, where no branch holds it until
/// its terminal is in the fleet.
struct Handed {
    folder: String,
    profile: String,
    at: Instant,
}

/// The tree a worker starts in, and the branch its commits land on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Made {
    /// The name the worker writes as on the board, and the branch's suffix.
    pub profile: String,
    pub branch: String,
    pub path: String,
}

/// The goal's tree beside `checkout`, on `goal-<goal>`, branched from `main`.
///
/// A tree or a branch already there is reused as it is: a lead that starts
/// again gets its own work back, and two starts of one goal make one tree. A
/// plain folder is the goal's tree itself, and its branch only a name.
pub async fn goal_tree(checkout: &str, goal: &str) -> Result<(String, PathBuf)> {
    if crate::checkout::plain(checkout).await {
        return Ok((launch::goal_branch(goal), PathBuf::from(checkout)));
    }
    let _one_at_a_time = MAKING.lock().await;
    let (branch, path) = launch::goal_tree(Path::new(checkout), goal)
        .ok_or_else(|| anyhow!("{checkout} has no folder name to name goal #{goal}'s tree after"))?;
    if path.is_dir() {
        return Ok((branch, path));
    }
    // A tree somebody removed by hand leaves its entry behind, and git refuses
    // to put the branch in a second place while it believes that one is there.
    let _ = git(checkout, &["worktree", "prune"]).await;
    if branch_exists(checkout, &branch).await? {
        git(checkout, &["worktree", "add", &path.to_string_lossy(), &branch]).await?;
    } else {
        // A repo whose default branch is not `main` still gets its tree.
        let base = if branch_exists(checkout, "main").await? { "main" } else { "HEAD" };
        git(checkout, &["worktree", "add", "-b", &branch, &path.to_string_lossy(), base]).await?;
    }
    Ok((branch, path))
}

/// Branch `board/<profile>` off `lead_cwd`'s checkout into a tree of its own.
///
/// `taken` are the agent names live terminals carry, so a worker's profile is a
/// name nothing else writes as; a name whose branch or folder already exists is
/// skipped the same way, so a restart never collides with an old tree. A lead
/// in a linked worktree (a goal's lead) starts its workers at that tree's HEAD,
/// so their branch holds what the lead has. In a plain folder the worker works
/// in the lead's own folder.
pub async fn make(lead_cwd: &str, kind: &str, taken: &[String]) -> Result<Made> {
    // Starts run on tasks of their own, so two workers for one repo would
    // otherwise both find the same name free.
    let mut handed = MAKING.lock().await;
    if crate::checkout::plain(lead_cwd).await {
        return Ok(in_folder(&mut handed, lead_cwd, kind, taken));
    }
    if crate::checkout::lookup(lead_cwd).await.is_none() {
        bail!("{lead_cwd} is not a git checkout")
    }
    let repo = git(lead_cwd, &["rev-parse", "--show-toplevel"]).await?;
    let repo = repo.trim();
    let root = Path::new(repo);
    let name = root.file_name().and_then(|name| name.to_str()).filter(|name| !name.is_empty());
    let parent = root.parent();
    let (Some(name), Some(parent)) = (name, parent) else {
        bail!("{repo} has no folder name to name a worker's tree after")
    };

    let _ = git(repo, &["worktree", "prune"]).await;
    let prefix = worker_branch_prefix(repo).await?;
    let mut blocked: Vec<String> = taken.to_vec();
    for _ in 0..NAMES {
        let profile = launch::free_name(kind, blocked.iter().map(String::as_str));
        let path = parent.join(format!("{name}-{profile}"));
        let branch = format!("{prefix}{profile}");
        if path.exists() || branch_exists(repo, &branch).await? {
            blocked.push(profile);
            continue;
        }
        git(repo, &["worktree", "add", "-b", &branch, &path.to_string_lossy(), "HEAD"]).await?;
        return Ok(Made { profile, branch, path: path.to_string_lossy().into_owned() });
    }
    bail!("no free {kind} profile name in {repo} after {NAMES} tries")
}

fn in_folder(handed: &mut Vec<Handed>, folder: &str, kind: &str, taken: &[String]) -> Made {
    handed.retain(|name| name.at.elapsed() < BOOT_GRACE);
    let held = handed.iter().filter(|name| name.folder == folder).map(|name| name.profile.as_str());
    let profile = launch::free_name(kind, taken.iter().map(String::as_str).chain(held));
    handed.push(Handed { folder: folder.to_owned(), profile: profile.clone(), at: Instant::now() });
    Made { branch: branch_of(&profile), path: folder.to_owned(), profile }
}

/// Whether the worker did something and the lead has all of it: its tree is
/// clean, its branch moved since it was made (its reflog's first entry), and
/// merging the branch into `lead_cwd`'s HEAD gives the lead's own tree. That
/// last test holds after a merge, a cherry-pick or a squash-merge the lead
/// already has, and fails while any change is missing or the two conflict. A
/// worker that never committed stays: nothing says it is done.
pub async fn absorbed(lead_cwd: &str, tree: &str, profile: &str) -> Result<bool> {
    if crate::checkout::plain(lead_cwd).await || crate::checkout::plain(tree).await || !clean(tree).await? {
        return Ok(false);
    }
    let branch = branch_for(lead_cwd, profile).await?;
    let history = git(lead_cwd, &["reflog", "show", "--format=%H", &format!("refs/heads/{branch}")]).await?;
    let (Some(tip), Some(made)) = (history.lines().next(), history.lines().last()) else {
        return Ok(false);
    };
    if tip == made {
        return Ok(false);
    }
    adds_nothing(lead_cwd, "HEAD", &branch).await
}

/// Whether merging `other` into `base` gives back `base`'s own tree: `other`
/// has nothing `base` lacks, whether it got there by a merge, a cherry-pick
/// or a squash-merge. A conflict is a no.
async fn adds_nothing(repo: &str, base: &str, other: &str) -> Result<bool> {
    let merged = output(repo, &["merge-tree", "--write-tree", base, other]).await?;
    if !merged.status.success() {
        return Ok(false);
    }
    let tree = git(repo, &["rev-parse", &format!("{base}^{{tree}}")]).await?;
    let merged = String::from_utf8_lossy(&merged.stdout);
    Ok(merged.lines().next().map(str::trim) == Some(tree.trim()))
}

/// Whether `commit` is `main`'s own or one of its ancestors.
async fn reaches_main(repo: &str, commit: &str) -> Result<bool> {
    Ok(output(repo, &["merge-base", "--is-ancestor", commit, "main"]).await?.status.success())
}

/// Whether a checkout has nothing uncommitted: a goal's lead ends only then,
/// so nothing it left unsaved goes with its terminal.
pub async fn clean(repo: &str) -> Result<bool> {
    Ok(git(repo, &["status", "--porcelain"]).await?.trim().is_empty())
}

/// Whether the checkout's `main` already has everything `commit` changed: the
/// same `merge-tree` test as [`absorbed`], so a squash-merged pull request
/// counts as in. A commit the repo does not know is not in, and neither is one
/// `main` already reaches: that names a base the work was cut from (`branch
/// board/x from 8b648b6`), not work that landed, and since the repo
/// squash-merges, a merged worker commit is never an ancestor of `main`.
pub async fn in_main(repo: &str, commit: &str) -> Result<bool> {
    if reaches_main(repo, commit).await? {
        return Ok(false);
    }
    adds_nothing(repo, "main", commit).await
}

/// A worker's tree as `git worktree list` names it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Tree {
    pub path: String,
    pub profile: String,
    pub head: String,
}

/// The trees of a checkout that sit on a `board/<profile>` branch, from
/// `git worktree list --porcelain`. The first entry is the main checkout and
/// is never one of them; a detached tree or one on another branch is not a
/// worker's.
pub fn trees(porcelain: &str) -> Vec<Tree> {
    porcelain
        .split("\n\n")
        .skip(1)
        .filter_map(|entry| {
            let field = |name: &str| entry.lines().find_map(|line| line.strip_prefix(name)).map(str::trim);
            let profile = field("branch refs/heads/board/").or_else(|| field("branch refs/heads/redil-board-"))?;
            Some(Tree { path: field("worktree ")?.to_owned(), profile: profile.to_owned(), head: field("HEAD ")?.to_owned() })
        })
        .collect()
}

/// The trees no live terminal works in: `live` are the folders the fleet's
/// terminals run in.
pub fn leftovers(trees: Vec<Tree>, live: &std::collections::BTreeSet<String>) -> Vec<Tree> {
    trees.into_iter().filter(|tree| !live.contains(&tree.path)).collect()
}

/// A worker is given a tree before its terminal is in the fleet; one younger
/// than this may still be booting.
pub const BOOT_GRACE: Duration = Duration::from_secs(600);

/// What to do with a leftover tree: remove it, or why it stays.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    Remove,
    Stays(&'static str),
}

/// Whether a leftover tree of `repo` holds nothing to lose: its branch is older
/// than `grace`, its tree is clean, and its work is in `main`, either because the tip
/// is already reachable from it (the branch never moved past where it was
/// made, or was merged) or because [`in_main`] finds a squash-merge has all
/// of it.
pub async fn verdict(repo: &str, tree: &Tree, grace: Duration) -> Result<Verdict> {
    let branch = branch_for(repo, &tree.profile).await?;
    // The reflog entry's own time (`@{<unix>}`), not `%ct`: a branch made
    // just now from an old commit carries that commit's date.
    let history = git(repo, &["reflog", "show", "--date=unix", "--format=%gd", &format!("refs/heads/{branch}")]).await?;
    let made = history
        .lines()
        .last()
        .and_then(|line| line.trim().rsplit_once("@{")?.1.strip_suffix('}')?.parse::<u64>().ok());
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |since| since.as_secs());
    match made {
        Some(made) if now.saturating_sub(made) >= grace.as_secs() => {}
        Some(_) => return Ok(Verdict::Stays("it was made minutes ago and may be booting")),
        None => return Ok(Verdict::Stays("its branch has no history to date it by")),
    }
    if !clean(&tree.path).await? {
        return Ok(Verdict::Stays("it has unsaved changes"));
    }
    if reaches_main(repo, &tree.head).await? || in_main(repo, &tree.head).await? {
        Ok(Verdict::Remove)
    } else {
        Ok(Verdict::Stays("its work is not in main"))
    }
}

/// The main checkout of `repo`'s worktrees and the board trees among them.
pub async fn listed(repo: &str) -> Result<(String, Vec<Tree>)> {
    let porcelain = git(repo, &["worktree", "list", "--porcelain"]).await?;
    let main = porcelain
        .lines()
        .find_map(|line| line.strip_prefix("worktree "))
        .map(str::to_owned)
        .ok_or_else(|| anyhow!("{repo} lists no worktrees"))?;
    Ok((main, trees(&porcelain)))
}

/// Remove a worker's tree and branch. `worktree remove` without `--force`
/// refuses a tree that changed since [`absorbed`] read it.
pub async fn remove(lead_cwd: &str, tree: &str, profile: &str) -> Result<()> {
    let branch = branch_for(lead_cwd, profile).await?;
    git(lead_cwd, &["worktree", "remove", tree]).await?;
    git(lead_cwd, &["branch", "-D", &branch]).await?;
    Ok(())
}

/// A throwaway tree of `checkout`'s HEAD at `path`, on no branch, for an agent
/// that only reads; one left at `path` by an earlier run goes first.
pub async fn detached(checkout: &str, path: &Path) -> Result<()> {
    let _one_at_a_time = MAKING.lock().await;
    if path.exists() {
        discard(checkout, path).await?;
    }
    let _ = git(checkout, &["worktree", "prune"]).await;
    git(checkout, &["worktree", "add", "--detach", &path.to_string_lossy(), "HEAD"]).await?;
    Ok(())
}

/// Remove a [`detached`] tree and whatever was left in it.
pub async fn discard(checkout: &str, path: &Path) -> Result<()> {
    git(checkout, &["worktree", "remove", "--force", &path.to_string_lossy()]).await?;
    Ok(())
}

pub(crate) fn branch_of(profile: &str) -> String {
    format!("{BOARD_PREFIX}{profile}")
}

/// The worker branch for `profile` in `repo`: `board/<profile>` unless a branch
/// named `board` occupies that ref namespace, in which case `redil-board-<profile>`.
pub(crate) async fn branch_for(repo: &str, profile: &str) -> Result<String> {
    if crate::checkout::plain(repo).await {
        return Ok(branch_of(profile));
    }
    let standard = branch_of(profile);
    if branch_exists(repo, &standard).await? {
        return Ok(standard);
    }
    let fallback = format!("{FALLBACK_PREFIX}{profile}");
    if branch_exists(repo, &fallback).await? {
        return Ok(fallback);
    }
    Ok(format!("{}{profile}", worker_branch_prefix(repo).await?))
}

async fn worker_branch_prefix(repo: &str) -> Result<&'static str> {
    if branch_exists(repo, "board").await? {
        Ok(FALLBACK_PREFIX)
    } else {
        Ok(BOARD_PREFIX)
    }
}

async fn branch_exists(repo: &str, branch: &str) -> Result<bool> {
    let output = output(repo, &["show-ref", "--verify", "--quiet", &format!("refs/heads/{branch}")]).await?;
    Ok(output.status.success())
}

/// The commits `branch` holds over the lead's checkout, oldest first, as full
/// shas: what a worker's result names so the goal's commits can be checked.
pub async fn commits(lead_cwd: &str, branch: &str) -> Result<Vec<String>> {
    if crate::checkout::plain(lead_cwd).await {
        return Ok(Vec::new());
    }
    let range = format!("HEAD..{branch}");
    let listed = git(lead_cwd, &["rev-list", "--reverse", &range]).await?;
    Ok(listed.lines().map(str::trim).filter(|line| !line.is_empty()).map(str::to_owned).collect())
}

pub(crate) async fn git(repo: &str, args: &[&str]) -> Result<String> {
    let ran = output(repo, args).await?;
    if !ran.status.success() {
        let said = String::from_utf8_lossy(&ran.stderr);
        let lines: Vec<&str> = said.lines().map(str::trim).filter(|line| !line.is_empty()).collect();
        let detail = if lines.is_empty() { "it failed".to_owned() } else { lines.join("; ") };
        bail!("git {} failed: {detail}", args.join(" "));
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
    async fn a_goals_tree_is_made_once_and_reused() {
        let base = repo("goal-tree");
        let lead = base.join("textstats");
        let lead_cwd = lead.to_string_lossy().into_owned();
        let made = goal_tree(&lead_cwd, "40").await.expect("a tree");
        assert_eq!(made.0, "goal-40");
        assert_eq!(made.1, base.join("textstats-goal-40"));
        assert!(made.1.is_dir(), "the tree exists");
        assert_eq!(head(&made.1), head(&lead), "branched from main");

        commit(&made.1, "goal.txt", "goal\n");
        let tip = head(&made.1);
        let reused = goal_tree(&lead_cwd, "40").await.expect("the same tree");
        assert_eq!(reused, made);
        assert_eq!(head(&reused.1), tip, "a tree that is there is not reset");

        let goal_path = made.1.to_string_lossy().into_owned();
        assert!(command(&lead, &["worktree", "remove", &goal_path]));
        let readded = goal_tree(&lead_cwd, "40").await.expect("the branch is reused");
        assert_eq!(readded, made);
        assert_eq!(head(&readded.1), tip, "a branch that is there keeps its work");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn a_worker_of_a_goal_tree_lead_branches_from_the_leads_tree() {
        let base = repo("goal-worker");
        let lead = base.join("textstats");
        let (_, goal) = goal_tree(&lead.to_string_lossy(), "40").await.expect("a goal tree");
        commit(&goal, "goal.txt", "goal\n");
        let goal_cwd = goal.to_string_lossy().into_owned();
        let made = make(&goal_cwd, "codex", &[]).await.expect("a worker tree");

        assert_eq!(made.path, base.join("textstats-goal-40-codex").to_string_lossy(), "beside the goal's tree");
        assert_eq!(head(Path::new(&made.path)), head(&goal), "the lead tree's HEAD, not main's");
        assert!(Path::new(&made.path).join("goal.txt").is_file(), "it holds what the lead has");

        commit(Path::new(&made.path), "a.txt", "one\n");
        assert!(!absorbed(&goal_cwd, &made.path, "codex").await.expect("git"), "the lead has none of it");
        assert!(command(&goal, &["merge", "-q", "--squash", "board/codex"]));
        assert!(command(&goal, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "squash"]));
        assert!(absorbed(&goal_cwd, &made.path, "codex").await.expect("git"), "a squash-merge into the goal tree has it");

        remove(&goal_cwd, &made.path, "codex").await.expect("removed");
        assert!(!Path::new(&made.path).exists(), "the tree is gone");
        let _ = std::fs::remove_dir_all(&base);
    }

    /// A folder with one file and no repository, and its parent.
    fn plain(name: &str) -> std::path::PathBuf {
        let base = std::env::temp_dir().join(format!("at-plain-tree-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(base.join("notes")).expect("a plain folder");
        std::fs::write(base.join("notes/idea.md"), "idea\n").expect("a file");
        base
    }

    fn entries(dir: &Path) -> Vec<String> {
        let mut names: Vec<String> = std::fs::read_dir(dir).expect("a folder").map(|entry| entry.expect("an entry").file_name().to_string_lossy().into_owned()).collect();
        names.sort();
        names
    }

    #[tokio::test]
    async fn a_worker_in_a_folder_outside_git_works_in_the_folder_itself() {
        let base = plain("worker");
        let folder = base.join("notes").to_string_lossy().into_owned();
        let first = make(&folder, "codex", &[]).await.expect("no tree of its own");
        assert_eq!(first, Made { profile: "codex".into(), branch: "board/codex".into(), path: folder.clone() });
        let second = make(&folder, "codex", &["codex-2".to_owned()]).await.expect("a second");
        assert_eq!(second.profile, "codex-3", "neither the name just given out nor a live terminal's");
        assert_eq!(second.path, folder);
        assert_eq!(entries(&base), ["notes"], "nothing is made beside it");
        assert_eq!(entries(Path::new(&folder)), ["idea.md"], "nor in it");
        assert_eq!(commits(&folder, &first.branch).await.expect("no commits to read"), Vec::<String>::new());
        assert!(!absorbed(&folder, &folder, &first.profile).await.expect("nothing to absorb"), "so nothing of it is ever removed");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn a_goal_in_a_folder_outside_git_works_in_the_folder_itself() {
        let base = plain("goal");
        let folder = base.join("notes");
        let made = goal_tree(&folder.to_string_lossy(), "40").await.expect("the folder");
        assert_eq!(made, ("goal-40".to_owned(), folder.clone()));
        assert_eq!(entries(&base), ["notes"], "nothing is made beside it");
        assert_eq!(entries(&folder), ["idea.md"]);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn a_folder_that_is_not_there_gets_no_worker() {
        let base = plain("gone");
        let error = make(&base.join("gone").to_string_lossy(), "codex", &[]).await.expect_err("refused").to_string();
        assert!(error.contains("not a git checkout"), "{error}");
        let _ = std::fs::remove_dir_all(&base);
    }

    fn commit(dir: &Path, file: &str, text: &str) {
        std::fs::write(dir.join(file), text).expect("the file");
        assert!(command(dir, &["add", file]));
        assert!(command(dir, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", file]));
    }

    #[tokio::test]
    async fn a_workers_branch_is_absorbed_once_the_lead_squashed_it_in() {
        let base = repo("absorbed");
        let lead = base.join("textstats");
        let lead_cwd = lead.to_string_lossy().into_owned();
        let made = make(&lead_cwd, "codex", &[]).await.expect("a tree");
        let tree = Path::new(&made.path);
        assert!(!absorbed(&lead_cwd, &made.path, "codex").await.expect("git"), "a worker that never committed is not done");
        commit(tree, "a.txt", "one\n");
        commit(tree, "b.txt", "two\n");
        assert!(!absorbed(&lead_cwd, &made.path, "codex").await.expect("git"), "the lead has none of it");

        commit(&lead, "other.txt", "the lead moved on\n");
        assert!(command(&lead, &["merge", "-q", "--squash", "board/codex"]));
        assert!(command(&lead, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "squash"]));
        assert!(absorbed(&lead_cwd, &made.path, "codex").await.expect("git"), "a squash-merge has all of it");

        std::fs::write(tree.join("scratch.txt"), "left behind").expect("the file");
        assert!(!absorbed(&lead_cwd, &made.path, "codex").await.expect("git"), "a dirty tree stays");
        assert!(!clean(&made.path).await.expect("git"), "a dirty tree is not clean");
        std::fs::remove_file(tree.join("scratch.txt")).expect("the file");
        assert!(clean(&made.path).await.expect("git"), "a tree with nothing left over is clean");

        remove(&lead_cwd, &made.path, "codex").await.expect("removed");
        assert!(!tree.exists(), "the tree is gone");
        assert!(!branch_exists(&lead_cwd, "board/codex").await.expect("git"), "the branch is gone");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn only_board_branch_trees_that_no_terminal_works_in_are_leftovers() {
        let porcelain = "worktree /r/app\nHEAD aaa\nbranch refs/heads/main\n\n\
            worktree /r/app-hermes-2\nHEAD bbb\nbranch refs/heads/board/hermes-2\n\n\
            worktree /r/app-hermes-3\nHEAD ccc\nbranch refs/heads/board/hermes-3\n\n\
            worktree /r/app-feat\nHEAD ddd\nbranch refs/heads/feat\n\n\
            worktree /r/app-detached\nHEAD eee\ndetached\n";
        let listed = trees(porcelain);
        assert_eq!(listed.iter().map(|tree| &tree.profile[..]).collect::<Vec<_>>(), ["hermes-2", "hermes-3"]);
        let live = std::collections::BTreeSet::from(["/r/app-hermes-3".to_owned()]);
        assert_eq!(leftovers(listed, &live), vec![Tree { path: "/r/app-hermes-2".into(), profile: "hermes-2".into(), head: "bbb".into() }]);
    }

    #[tokio::test]
    async fn a_branch_made_now_from_an_old_commit_is_still_booting() {
        let base = repo("old-base");
        let lead = base.join("textstats");
        std::fs::write(lead.join("old.txt"), "old\n").expect("the file");
        assert!(command(&lead, &["add", "old.txt"]));
        let old = std::process::Command::new("git")
            .current_dir(&lead)
            .env("GIT_COMMITTER_DATE", "2020-01-01T00:00:00Z")
            .env("GIT_AUTHOR_DATE", "2020-01-01T00:00:00Z")
            .args(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "old"])
            .status()
            .expect("git");
        assert!(old.success());
        let made = make(&lead.to_string_lossy(), "codex", &[]).await.expect("a tree");
        let tree = Tree { path: made.path.clone(), profile: "codex".into(), head: head(Path::new(&made.path)) };
        assert_eq!(
            verdict(&lead.to_string_lossy(), &tree, BOOT_GRACE).await.expect("git"),
            Verdict::Stays("it was made minutes ago and may be booting"),
            "the branch is dated by when it was made, not by its commit"
        );
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn a_leftover_tree_goes_only_when_clean_and_in_main() {
        let base = repo("leftover");
        let lead = base.join("textstats");
        let lead_cwd = lead.to_string_lossy().into_owned();
        let made = make(&lead_cwd, "codex", &[]).await.expect("a tree");
        let tree = Tree { path: made.path.clone(), profile: "codex".into(), head: head(Path::new(&made.path)) };
        assert_eq!(verdict(&lead_cwd, &tree, BOOT_GRACE).await.expect("git"), Verdict::Stays("it was made minutes ago and may be booting"));

        let grown = Duration::ZERO;
        assert_eq!(verdict(&lead_cwd, &tree, grown).await.expect("git"), Verdict::Remove, "a branch that never moved is reachable from main");

        std::fs::write(Path::new(&made.path).join("scratch.txt"), "x").expect("file");
        assert_eq!(verdict(&lead_cwd, &tree, grown).await.expect("git"), Verdict::Stays("it has unsaved changes"));
        std::fs::remove_file(Path::new(&made.path).join("scratch.txt")).expect("file");

        commit(Path::new(&made.path), "a.txt", "one\n");
        let moved = Tree { head: head(Path::new(&made.path)), ..tree };
        assert_eq!(verdict(&lead_cwd, &moved, grown).await.expect("git"), Verdict::Stays("its work is not in main"));

        commit(&lead, "other.txt", "the lead moved on\n");
        assert!(command(&lead, &["merge", "-q", "--squash", "board/codex"]));
        assert!(command(&lead, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "squash"]));
        assert_eq!(verdict(&lead_cwd, &moved, grown).await.expect("git"), Verdict::Remove, "a squash-merge has all of it");

        let (main, listed) = listed(&made.path).await.expect("listed");
        assert_eq!(Path::new(&main), lead);
        assert_eq!(listed.len(), 1);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn a_branch_with_a_change_the_lead_lacks_is_not_absorbed() {
        let base = repo("partial");
        let lead = base.join("textstats");
        let lead_cwd = lead.to_string_lossy().into_owned();
        let made = make(&lead_cwd, "codex", &[]).await.expect("a tree");
        let tree = Path::new(&made.path);
        commit(tree, "a.txt", "one\n");
        commit(tree, "b.txt", "two\n");
        let first = String::from_utf8_lossy(
            &std::process::Command::new("git").arg("-C").arg(tree).args(["rev-parse", "HEAD~1"]).output().expect("git").stdout,
        )
        .trim()
        .to_owned();
        assert!(command(&lead, &["-c", "user.name=t", "-c", "user.email=t@t", "cherry-pick", &first]));
        assert!(!absorbed(&lead_cwd, &made.path, "codex").await.expect("git"), "b.txt is only on the branch");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn a_repo_with_a_board_branch_still_makes_and_retires_worker_trees() {
        let base = repo("board-branch");
        let lead = base.join("textstats");
        let lead_cwd = lead.to_string_lossy().into_owned();
        assert!(command(&lead, &["branch", "board"]));

        let made = make(&lead_cwd, "codex", &[]).await.expect("a worker tree despite a branch named board");
        assert_eq!(made.profile, "codex");
        assert_ne!(made.branch, "board/codex");
        let tree = Path::new(&made.path);
        assert!(tree.is_dir(), "the tree exists");

        commit(tree, "a.txt", "one\n");
        let (_, found) = listed(&lead_cwd).await.expect("listed");
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].profile, "codex");
        assert_eq!(verdict(&lead_cwd, &found[0], Duration::ZERO).await.expect("git"), Verdict::Stays("its work is not in main"));

        assert!(!absorbed(&lead_cwd, &made.path, "codex").await.expect("git"));
        assert!(command(&lead, &["merge", "-q", "--squash", &made.branch]));
        assert!(command(&lead, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "squash"]));
        assert!(absorbed(&lead_cwd, &made.path, "codex").await.expect("git"));
        assert_eq!(verdict(&lead_cwd, &found[0], Duration::ZERO).await.expect("git"), Verdict::Remove);

        remove(&lead_cwd, &made.path, "codex").await.expect("removed");
        assert!(!tree.exists(), "the tree is gone");
        assert!(!branch_exists(&lead_cwd, &made.branch).await.expect("git"), "the branch is gone");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn git_error_keeps_the_fatal_line_after_progress_output() {
        let base = repo("git-stderr");
        let lead = base.join("textstats");
        let lead_cwd = lead.to_string_lossy().into_owned();
        assert!(command(&lead, &["branch", "board"]));

        let target = base.join("textstats-codex");
        let error = git(&lead_cwd, &["worktree", "add", "-b", "board/codex", &target.to_string_lossy(), "HEAD"])
            .await
            .expect_err("git refuses refs/heads/board/* when refs/heads/board exists")
            .to_string();
        assert!(error.contains("fatal:"), "stderr must not stop at 'Preparing worktree': {error}");
        let _ = std::fs::remove_dir_all(&base);
    }
}
