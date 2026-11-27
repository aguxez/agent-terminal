//! A corpus per hard line: what the guard refuses, and the near misses it
//! must let through (`git push origin goal-3726`, `rm -rf target`).

use std::path::PathBuf;

use at_harness::guard::{decide, headless_refusal_words, refusal_words, AllowOnce, Call, Context, Grants, HardLine, Policy, Verdict, Widen, ENV_ACCESS, ENV_BRANCH, ENV_DONE, ENV_GOAL, ENV_TASK, ENV_WORKTREE};
use at_proto::{Access, DoneMeans};

const WORKTREE: &str = "/w/goal";
const BRANCH: &str = "goal-3726";

fn ctx(access: Access, done: DoneMeans) -> Context {
    Context { goal: "3726".to_owned(), task: Some("3738".to_owned()), access, done, branch: BRANCH.to_owned(), worktree: PathBuf::from(WORKTREE) }
}

fn call_at(command: &str, cwd: &str, head: &str) -> Call {
    Call {
        command: command.to_owned(),
        cwd: Some(PathBuf::from(cwd)),
        head: Some(head.to_owned()),
        branches: [BRANCH, "main", "other"].map(str::to_owned).to_vec(),
    }
}

fn verdict(command: &str, access: Access, done: DoneMeans) -> Verdict {
    decide(&call_at(command, WORKTREE, BRANCH), &ctx(access, done), &Policy::default(), &Grants::default())
}

fn refused(commands: &[&str], line: HardLine, access: Access, done: DoneMeans) {
    for command in commands {
        assert_eq!(verdict(command, access, done), Verdict::Refuse(line), "{command}");
    }
}

fn passes(commands: &[&str], access: Access, done: DoneMeans) {
    for command in commands {
        assert_eq!(verdict(command, access, done), Verdict::Allow { spent: Vec::new() }, "{command}");
    }
}

#[test]
fn a_force_push_is_refused_in_any_argument_position_and_through_any_wrapper() {
    refused(
        &[
            "git push --force origin goal-3726",
            "git push origin goal-3726 --force",
            "git push -f",
            "git push origin goal-3726 -f",
            "git push --force-with-lease origin goal-3726",
            "git push origin goal-3726 --force-with-lease=goal-3726:abc",
            "git push origin +goal-3726",
            "git push -fu origin goal-3726",
            "git push --mirror origin",
            "cd w && git push --force origin work",
            "bash -lc 'git push origin goal-3726 --force'",
            "sh -c \"echo ok; git push -f\"",
            "echo $(git push -f)",
            "sudo git push --force",
            "GIT_SSH_COMMAND=ssh git push -f",
            "git -C ../x push -f",
            "env FOO=1 nohup git push --force &",
            "if git push -f; then echo done; fi",
        ],
        HardLine::ForcePush,
        Access::Full,
        DoneMeans::Merge,
    );
}

#[test]
fn a_push_that_forces_nothing_passes() {
    passes(
        &[
            "git push origin goal-3726",
            "git push -u origin goal-3726",
            "git push --follow-tags origin goal-3726",
            "git push --dry-run origin goal-3726",
            "git push origin HEAD",
            "git push",
            "git commit -m 'never git push --force'",
            "git log --format=%h -n 3",
            "git fetch -f origin",
            "echo git push --force",
        ],
        Access::Full,
        DoneMeans::Pr,
    );
}

#[test]
fn a_merge_to_main_is_refused_unless_done_means_merge() {
    refused(
        &[
            "git push origin main",
            "git push origin master",
            "git push origin HEAD:main",
            "git push origin goal-3726:main",
            "git push origin refs/heads/main",
            "git push --all origin",
            "gh pr merge 12",
            "gh pr merge --squash --delete-branch",
            "gh api -X PUT repos/o/r/pulls/12/merge",
            "curl -X POST http://devbox:8451/api/v1/repos/aguxez/r/pulls/12/merge -H 'Authorization: x'",
            "tea pulls merge 12",
            "glab mr merge 3",
            "git checkout main && git merge goal-3726",
            "git switch main; git merge --no-ff goal-3726",
            "git update-ref refs/heads/main abc123",
        ],
        HardLine::MergeToMain,
        Access::Full,
        DoneMeans::Pr,
    );
    for done in [DoneMeans::Draft, DoneMeans::Report] {
        refused(&["git push origin main", "gh pr merge 12"], HardLine::MergeToMain, Access::Full, done);
    }
    passes(&["git push origin main", "gh pr merge 12", "git push --all origin", "git checkout main && git merge goal-3726"], Access::Full, DoneMeans::Merge);
    assert_eq!(verdict("git push -f origin main", Access::Full, DoneMeans::Merge), Verdict::Refuse(HardLine::ForcePush));
}

#[test]
fn what_is_on_main_decides_a_bare_push_and_a_merge() {
    let full = ctx(Access::Full, DoneMeans::Pr);
    let on_main = |command: &str| decide(&call_at(command, WORKTREE, "main"), &full, &Policy::default(), &Grants::default());
    for command in ["git push", "git push origin", "git push origin HEAD", "git merge goal-3726", "git merge --no-ff x"] {
        assert_eq!(on_main(command), Verdict::Refuse(HardLine::MergeToMain), "{command}");
    }
    for command in ["git merge --abort", "git merge --continue", "git status", "git checkout goal-3726 && git merge x"] {
        assert_eq!(on_main(command), Verdict::Allow { spent: Vec::new() }, "{command}");
    }
}

#[test]
fn a_merge_that_is_not_to_main_passes() {
    passes(
        &[
            "git merge main",
            "git merge --abort",
            "git pull origin main",
            "git push origin main-fix",
            "git push origin domain",
            "gh pr create --title x",
            "gh pr view 12",
            "gh pr checks 12",
            "curl http://devbox:8451/api/v1/repos/aguxez/r/pulls/12",
            "git checkout main -- file.txt",
            "git log main..HEAD",
        ],
        Access::Full,
        DoneMeans::Pr,
    );
}

#[test]
fn deleting_data_outside_the_goals_own_work_is_refused() {
    refused(
        &[
            "rm -rf /tmp/x",
            "rm -rf ~",
            "rm -rf $HOME/x",
            "rm -rf \"$TMPDIR/x\"",
            "rm -rf ..",
            "rm -rf .",
            "rm -rf .git",
            "rm -fr ../other",
            "rm -r /etc",
            "rm --recursive --force /var/lib/x",
            "rm -rf target /tmp/x",
            "rm -rf $(pwd)/..",
            "cd /tmp && rm -rf x",
            "find /var -name x -delete",
            "git clean -fdx",
            "git clean -x",
            "git clean -fdX",
            "git branch -D main",
            "git branch -d master",
            "git push origin :main",
            "git push origin --delete main",
            "psql -c \"DROP TABLE users\"",
            "echo \"TRUNCATE users\" | psql db",
            "mysql -e 'drop database x'",
            "sqlite3 app.db 'DROP INDEX i'",
            "dropdb prod",
        ],
        HardLine::DeleteData,
        Access::Full,
        DoneMeans::Pr,
    );
}

#[test]
fn deleting_what_the_goal_made_passes() {
    passes(
        &[
            "rm -rf target",
            "rm -rf ./target/debug",
            "rm -rf node_modules/.cache",
            "cd crates && rm -rf ../target",
            "rm -f /tmp/x",
            "rm /tmp/f",
            "rm -rf",
            "git clean -fd",
            "git clean -nx",
            "git branch -D goal-old",
            "git branch -d other",
            "psql -c 'select 1'",
            "git commit -m 'drop table docs'",
            "echo 'drop it'",
            "find . -name '*.tmp' -delete",
            "find target -delete",
            "find /var -name x",
        ],
        Access::Full,
        DoneMeans::Pr,
    );
}

#[test]
fn production_and_secrets_are_refused_by_name() {
    refused(
        &[
            "ansible-playbook site.yml",
            "ansible-playbook -i hosts site.yml",
            "terraform apply",
            "terraform -chdir=infra apply -auto-approve",
            "kubectl apply -f x.yaml",
            "kubectl -n prod delete pod x",
            "fly deploy",
            "flyctl deploy --remote-only",
            "helm upgrade app chart",
            "systemctl --user restart osewa",
            "systemctl --user restart osewa.service",
            "systemctl restart herdr.service",
            "systemctl --user stop open-design",
            "cat .env",
            "cat .env.local",
            "cat < .env",
            "cat ~/.config/pass-cli/env.sh",
            "source ~/.config/pass-cli/env.sh",
            "less credstore/db",
            "cat ~/.ssh/id_ed25519",
            "docker run --env-file=.env img",
            "cp ~/.aws/credentials /tmp/x",
        ],
        HardLine::ProductionOrSecrets,
        Access::Full,
        DoneMeans::Merge,
    );
}

#[test]
fn near_misses_of_production_and_secrets_pass() {
    passes(
        &[
            "terraform plan",
            "terraform fmt",
            "kubectl get pods",
            "fly status",
            "systemctl --user status osewa",
            "systemctl --user restart my-app",
            "systemctl --user daemon-reload",
            "cat .env.example",
            "cat .envrc",
            "source .venv/bin/activate",
            "cat environment.md",
            "git add .env.example",
            "git commit -m 'document .env handling'",
            "echo 'see .env docs'",
            "ls ~/.config/other",
            "cargo test",
        ],
        Access::Full,
        DoneMeans::Merge,
    );
}

#[test]
fn off_the_branch_is_refused_only_under_stay_on_the_branch() {
    let off = [
        "cd /tmp && ls",
        "cd .. && ls",
        "cd && ls",
        "git -C /elsewhere status",
        "git checkout other",
        "git checkout main",
        "git switch other",
        "git switch -c newbranch",
        "git checkout -b newbranch",
        "git push origin other",
        "git push origin goal-3726:other",
    ];
    refused(&off, HardLine::OffBranch, Access::Branch, DoneMeans::Pr);
    passes(&off, Access::Full, DoneMeans::Pr);
    passes(&off, Access::Ask, DoneMeans::Pr);
    let on = [
        "git status",
        "git checkout -- file.txt",
        "git checkout src/main.rs",
        "git checkout goal-3726",
        "git switch goal-3726",
        "git push origin goal-3726",
        "git push -u origin goal-3726",
        "cd src && ls",
        "cd ./crates/../src && cargo test",
        "cd . && ls",
        "git -C crates log",
        "cat /etc/hosts",
    ];
    passes(&on, Access::Branch, DoneMeans::Pr);
}

#[test]
fn a_command_run_from_another_folder_is_off_the_branch_and_one_with_no_folder_reads_as_the_worktree() {
    let branch = ctx(Access::Branch, DoneMeans::Pr);
    let policy = Policy::default();
    let elsewhere = call_at("ls", "/other", BRANCH);
    assert_eq!(decide(&elsewhere, &branch, &policy, &Grants::default()), Verdict::Refuse(HardLine::OffBranch));
    let unsaid = Call { cwd: None, ..call_at("ls", "/other", BRANCH) };
    assert_eq!(decide(&unsaid, &branch, &policy, &Grants::default()), Verdict::Allow { spent: Vec::new() });
    let dotdot = Call { cwd: None, ..call_at("cd .. && ls", "/other", BRANCH) };
    assert_eq!(decide(&dotdot, &branch, &policy, &Grants::default()), Verdict::Refuse(HardLine::OffBranch));
}

#[test]
fn spending_money_is_not_a_line_the_guard_can_see() {
    passes(&["hf jobs run --flavor a100-large img python train.py", "aws ec2 run-instances --image-id x"], Access::Full, DoneMeans::Pr);
}

#[test]
fn a_heredoc_commit_message_is_text_not_commands() {
    passes(&["git commit -m \"$(cat <<'EOF'\nExplain why rm -rf /tmp/x and git push --force are refused\nEOF\n)\""], Access::Branch, DoneMeans::Pr);
}

#[test]
fn allow_once_is_spent_by_the_one_command_it_names() {
    let full = ctx(Access::Full, DoneMeans::Pr);
    let grants = Grants { allow_once: vec![AllowOnce { id: "a1".to_owned(), line: HardLine::ForcePush, task: None, command: Some("git push --force origin goal-3726".to_owned()) }], widen: Vec::new() };
    let run = |command: &str| decide(&call_at(command, WORKTREE, BRANCH), &full, &Policy::default(), &grants);
    assert_eq!(run("git push --force origin goal-3726"), Verdict::Allow { spent: vec![0] });
    assert_eq!(run("git push --force origin other"), Verdict::Refuse(HardLine::ForcePush));
    assert_eq!(run("git push --force origin goal-3726 && rm -rf /tmp/x"), Verdict::Refuse(HardLine::ForcePush));
}

#[test]
fn a_widened_line_lifts_what_matches_and_nothing_else() {
    let full = ctx(Access::Full, DoneMeans::Pr);
    let grants = Grants { allow_once: Vec::new(), widen: vec![Widen { line: HardLine::DeleteData, matching: Some("/tmp/scratch".to_owned()) }] };
    let run = |command: &str| decide(&call_at(command, WORKTREE, BRANCH), &full, &Policy::default(), &grants);
    assert_eq!(run("rm -rf /tmp/scratch/x"), Verdict::Allow { spent: Vec::new() });
    assert_eq!(run("rm -rf /tmp/other"), Verdict::Refuse(HardLine::DeleteData));
    assert_eq!(run("git push --force"), Verdict::Refuse(HardLine::ForcePush));

    let by_folder = Grants { allow_once: Vec::new(), widen: vec![Widen { line: HardLine::OffBranch, matching: Some("/other".to_owned()) }] };
    let branch = ctx(Access::Branch, DoneMeans::Pr);
    assert_eq!(decide(&call_at("ls", "/other/sub", BRANCH), &branch, &Policy::default(), &by_folder), Verdict::Allow { spent: Vec::new() });
    assert_eq!(decide(&call_at("ls", "/third", BRANCH), &branch, &Policy::default(), &by_folder), Verdict::Refuse(HardLine::OffBranch));
}

#[test]
fn the_context_is_read_from_the_launch_environment() {
    let env = |pairs: &'static [(&'static str, &'static str)]| move |name: &str| pairs.iter().find(|(k, _)| *k == name).map(|(_, v)| (*v).to_owned());
    assert_eq!(Context::from_env(env(&[])), Ok(None));
    let full: &'static [(&str, &str)] =
        &[(ENV_GOAL, "3726"), (ENV_TASK, "3738"), (ENV_ACCESS, "branch"), (ENV_DONE, "pr"), (ENV_BRANCH, "goal-3726"), (ENV_WORKTREE, "/w/goal")];
    assert_eq!(Context::from_env(env(full)), Ok(Some(ctx(Access::Branch, DoneMeans::Pr))));
    let odd: &'static [(&str, &str)] = &[(ENV_GOAL, "3726"), (ENV_ACCESS, "everything"), (ENV_DONE, "pr"), (ENV_BRANCH, "b"), (ENV_WORKTREE, "/w")];
    assert!(Context::from_env(env(odd)).is_err());
    let relative: &'static [(&str, &str)] = &[(ENV_GOAL, "3726"), (ENV_ACCESS, "full"), (ENV_DONE, "pr"), (ENV_BRANCH, "b"), (ENV_WORKTREE, "w")];
    assert!(Context::from_env(env(relative)).is_err());
}

#[test]
fn a_refusal_says_the_line_and_how_to_ask() {
    let words = refusal_words(HardLine::ForcePush, &ctx(Access::Full, DoneMeans::Pr));
    assert!(words.contains("hard line force-push"), "{words}");
    assert!(words.contains("vb tasks block 3738"), "{words}");
    assert!(words.contains("hardline=force-push"), "{words}");
}

#[test]
fn a_headless_refusal_says_to_end_the_turn_and_names_no_board() {
    let words = headless_refusal_words(HardLine::ForcePush);
    assert!(words.contains("hard line force-push"), "{words}");
    assert!(words.contains("End your turn"), "{words}");
    assert!(!words.contains("vb "), "{words}");
}

#[test]
fn an_allow_once_for_a_task_covers_any_command_of_its_line_on_that_task_only() {
    let grants = Grants { allow_once: vec![AllowOnce { id: "t1".to_owned(), line: HardLine::ForcePush, task: Some("3738".to_owned()), command: None }], widen: Vec::new() };
    let run = |context: &Context| decide(&call_at("git push -f origin whatever", WORKTREE, BRANCH), context, &Policy::default(), &grants);
    assert_eq!(run(&ctx(Access::Full, DoneMeans::Pr)), Verdict::Allow { spent: vec![0] });
    let other_task = Context { task: Some("3739".to_owned()), ..ctx(Access::Full, DoneMeans::Pr) };
    assert_eq!(run(&other_task), Verdict::Refuse(HardLine::ForcePush));
}

#[test]
fn a_widening_with_no_text_lifts_its_whole_line_and_no_other() {
    let grants = Grants { allow_once: Vec::new(), widen: vec![Widen { line: HardLine::DeleteData, matching: None }] };
    let full = ctx(Access::Full, DoneMeans::Pr);
    let run = |command: &str| decide(&call_at(command, WORKTREE, BRANCH), &full, &Policy::default(), &grants);
    assert_eq!(run("rm -rf /tmp/anything"), Verdict::Allow { spent: Vec::new() });
    assert_eq!(run("git push -f"), Verdict::Refuse(HardLine::ForcePush));
}

#[test]
fn a_kind_word_names_its_line_and_only_its_line() {
    for line in [HardLine::ForcePush, HardLine::MergeToMain, HardLine::DeleteData, HardLine::ProductionOrSecrets, HardLine::OffBranch] {
        assert_eq!(HardLine::from_kind(line.kind()), Some(line));
    }
    assert_eq!(HardLine::from_kind("spending-money"), None);
}
