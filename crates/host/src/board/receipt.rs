//! A finished goal's receipt (decision BY): only what the host finds out from
//! git itself, never the lead's own words. The forge's API wants a signed-in
//! user, and the host holds no credential of its own for it, so a pull
//! request is known only once it was squash-merged as `… (#N)` and whether
//! checks passed is not known yet (decision 76).

use std::collections::BTreeMap;

use at_proto::{DiffSize, PullRequest, PullState, Receipt};

/// On a finished goal's root: its receipt as JSON, found once.
pub const RECEIPT_LABEL: &str = "goal.receipt";

pub fn from_labels(labels: &BTreeMap<String, String>) -> Option<Receipt> {
    serde_json::from_str(labels.get(RECEIPT_LABEL)?).ok()
}

pub fn label(receipt: &Receipt) -> Option<BTreeMap<String, String>> {
    let json = serde_json::to_string(receipt).ok()?;
    Some(BTreeMap::from([(RECEIPT_LABEL.to_owned(), json)]))
}

/// `git show --shortstat` of a commit: ` 6 files changed, 184 insertions(+), 21 deletions(-)`.
pub fn diff_of(shortstat: &str) -> Option<DiffSize> {
    let line = shortstat.lines().map(str::trim).find(|line| line.contains("changed"))?;
    let mut diff = DiffSize { files: 0, added: 0, removed: 0 };
    for part in line.split(',').map(str::trim) {
        let (count, what) = part.split_once(' ')?;
        let count: u32 = count.parse().ok()?;
        if what.starts_with("file") {
            diff.files = count;
        } else if what.starts_with("insertion") {
            diff.added = count;
        } else if what.starts_with("deletion") {
            diff.removed = count;
        }
    }
    Some(diff)
}

/// The pull request a squash merge's subject names, `Fix it (#173)`, on the
/// forge `remote` points at.
pub fn merged_pr(subject: &str, remote: &str) -> Option<PullRequest> {
    let number: u32 = subject.trim_end().strip_suffix(')')?.rsplit_once("(#")?.1.parse().ok()?;
    let web = web_of(remote)?;
    Some(PullRequest { number, url: format!("{web}/pulls/{number}"), state: PullState::Merged })
}

/// A remote's web address, without any credential or `.git`; an ssh remote
/// has none the host can be sure of.
fn web_of(remote: &str) -> Option<String> {
    let (scheme, rest) = remote.trim().split_once("://")?;
    if scheme != "https" && scheme != "http" {
        return None;
    }
    let rest = rest.rsplit_once('@').map_or(rest, |(_, host)| host);
    let rest = rest.strip_suffix(".git").unwrap_or(rest).trim_end_matches('/');
    Some(format!("{scheme}://{rest}"))
}

/// What git in `repo` says of a finished goal: from the commit it landed
/// as in main when there is one, else from its branch against main. A folder
/// outside git says nothing.
pub async fn found(repo: &str, goal: &str, commit: Option<&str>) -> Receipt {
    use crate::board::worktree::git;
    let mut receipt = Receipt { pr: None, tests: None, diff: None, commit: commit.map(str::to_owned), past: Vec::new() };
    if crate::checkout::plain(repo).await {
        return receipt;
    }
    match commit {
        Some(commit) => {
            if let Ok(stat) = git(repo, &["show", "--shortstat", "--format=", commit]).await {
                receipt.diff = diff_of(&stat);
            }
            if let (Ok(subject), Ok(remote)) =
                (git(repo, &["show", "-s", "--format=%s", commit]).await, git(repo, &["remote", "get-url", "origin"]).await)
            {
                receipt.pr = merged_pr(&subject, &remote);
            }
        }
        None => {
            let range = format!("main...goal-{goal}");
            if let Ok(stat) = git(repo, &["diff", "--shortstat", &range]).await {
                receipt.diff = diff_of(&stat);
            }
        }
    }
    receipt
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_shortstat_reads_as_the_change_size() {
        assert_eq!(diff_of(" 6 files changed, 184 insertions(+), 21 deletions(-)\n"), Some(DiffSize { files: 6, added: 184, removed: 21 }));
        assert_eq!(diff_of("\n 1 file changed, 2 insertions(+)\n"), Some(DiffSize { files: 1, added: 2, removed: 0 }));
        assert_eq!(diff_of(""), None);
    }

    #[test]
    fn a_squash_subject_names_its_pull_request_on_the_remotes_forge() {
        let pr = merged_pr("Optimistic UI (goal #3410) (#173)", "https://user:tok@devbox.example:8451/aguxez/agent-terminal.git");
        assert_eq!(pr, Some(PullRequest { number: 173, url: "https://devbox.example:8451/aguxez/agent-terminal/pulls/173".into(), state: PullState::Merged }));
        assert_eq!(merged_pr("Fix the thing", "https://forge/a/b"), None);
        assert_eq!(merged_pr("Fix (#2)", "git@forge:a/b.git"), None, "an ssh remote has no web address the host is sure of");
    }

    #[test]
    fn a_receipt_round_trips_through_its_label() {
        let receipt = Receipt { pr: None, tests: None, diff: Some(DiffSize { files: 1, added: 2, removed: 3 }), commit: Some("9f2c1aa".into()), past: vec!["force-push".into()] };
        assert_eq!(label(&receipt).as_ref().and_then(from_labels), Some(receipt));
    }
}
