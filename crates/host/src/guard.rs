//! `redil guard --harness <kind>`: the one program every harness's hook calls
//! (goal #3726). It reads the hook's stdin, asks the adapter what is about to
//! run, decides with `at_harness::guard`, and answers in the harness's own
//! words. Everything it needs comes from the environment the launch set
//! (`AT_GUARD_*`) and two files the host writes: the policy and the goal's
//! grants. Anything it cannot read refuses: a guard that fails open is the
//! hook that silently did not run.

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use at_harness::guard::{self, Call, Context, Grants, Hook, HookAnswer, HookWrite, Policy, Verdict, ENV_GRANTS, ENV_LOG, ENV_POLICY, ENV_TASK_FILE};
use at_harness::permission::Request;
use at_harness::Adapter;
use at_proto::{Access, Harness};

use crate::checkout;

/// What is checked out where a command runs.
pub trait Checkout {
    fn head(&self, dir: &Path) -> Option<String>;
    fn branches(&self, dir: &Path) -> Vec<String>;
}

pub struct GitCheckout;

impl GitCheckout {
    fn git(dir: &Path, args: &[&str]) -> Option<String> {
        let out = Command::new("git").arg("-C").arg(dir).args(args).output().ok()?;
        out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_owned())
    }
}

impl Checkout for GitCheckout {
    fn head(&self, dir: &Path) -> Option<String> {
        Self::git(dir, &["rev-parse", "--abbrev-ref", "HEAD"]).filter(|head| !head.is_empty() && head != "HEAD")
    }

    fn branches(&self, dir: &Path) -> Vec<String> {
        Self::git(dir, &["for-each-ref", "--format=%(refname:short)", "refs/heads"]).map(|list| list.lines().map(str::to_owned).collect()).unwrap_or_default()
    }
}

/// Everything the decision reads besides the command.
#[derive(Debug)]
pub struct Setup {
    pub ctx: Option<Context>,
    /// The agent is a headless driver's: it has no board to ask on.
    pub headless: bool,
    pub policy: Policy,
    pub grants: Grants,
}

impl Setup {
    pub fn read(get: &dyn Fn(&str) -> Option<String>) -> Result<Self, String> {
        let mut ctx = Context::from_env(get)?;
        let task_file = get(ENV_TASK_FILE).filter(|path| !path.is_empty());
        if let (Some(ctx), Some(path)) = (ctx.as_mut(), task_file.as_deref()) {
            // A driver writes the file before its first turn, so a missing one
            // means no task has reached it yet.
            match fs::read_to_string(path) {
                Ok(task) => ctx.task = Some(task.trim().to_owned()).filter(|task| !task.is_empty()),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => ctx.task = None,
                Err(e) => return Err(format!("the task file {path} does not read: {e}")),
            }
        }
        let policy = match get(ENV_POLICY) {
            Some(path) => toml::from_str(&fs::read_to_string(&path).map_err(|e| format!("the policy {path} does not read: {e}"))?).map_err(|e| format!("the policy {path} is not valid: {e}"))?,
            None => Policy::default(),
        };
        let grants = match get(ENV_GRANTS) {
            Some(path) => read_grants(Path::new(&path))?,
            None => Grants::default(),
        };
        Ok(Self { ctx, headless: task_file.is_some(), policy, grants })
    }
}

/// The grants file, less the single-use entries a run already spent.
fn read_grants(path: &Path) -> Result<Grants, String> {
    let text = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Grants::default()),
        Err(e) => return Err(format!("the grants {} do not read: {e}", path.display())),
    };
    let mut grants: Grants = serde_json::from_str(&text).map_err(|e| format!("the grants {} are not valid: {e}", path.display()))?;
    grants.allow_once.retain(|once| !spent_mark(path, &once.id).exists());
    Ok(grants)
}

/// An entry is spent by creating this file, which only one run can do.
pub(crate) fn spent_mark(grants: &Path, id: &str) -> PathBuf {
    let safe: String = id.chars().map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' }).collect();
    let mut name = grants.as_os_str().to_owned();
    name.push(format!(".spent.{safe}"));
    PathBuf::from(name)
}

fn claim(grants: &Path, id: &str) -> bool {
    fs::OpenOptions::new().write(true).create_new(true).open(spent_mark(grants, id)).is_ok()
}

#[derive(Debug, PartialEq, Eq)]
pub struct Judged {
    pub answer: HookAnswer,
    /// The hard line, or what else made the guard refuse, as logged.
    pub kind: Option<&'static str>,
    /// The `allow_once` entries this run uses up.
    pub spent: Vec<usize>,
}

impl Judged {
    fn allow(answer: HookAnswer, spent: Vec<usize>) -> Self {
        Self { answer, kind: None, spent }
    }

    fn refuse(answer: HookAnswer, kind: &'static str) -> Self {
        Self { answer, kind: Some(kind), spent: Vec::new() }
    }
}

pub fn judge(adapter: &dyn Adapter, payload: &str, setup: &Result<Setup, String>, checkout: &dyn Checkout) -> Judged {
    let setup = match setup {
        Ok(setup) => setup,
        Err(why) => return Judged::refuse(adapter.hook_deny(&format!("Refused: the guard could not read its setup ({why}). Tell the person.")), "unreadable-setup"),
    };
    let Some(ctx) = &setup.ctx else {
        return Judged::allow(adapter.hook_allow(None), Vec::new());
    };
    let call = match adapter.hook_call(payload) {
        Hook::Shell(call) => call,
        Hook::Write(write) => {
            let asks = ctx.access == Access::Branch && !stays(&write, &ctx.worktree);
            let answer = if asks { adapter.hook_ask() } else { adapter.hook_allow(Some(ctx.access)) };
            return Judged::allow(answer, Vec::new());
        }
        Hook::NotShell => return Judged::allow(adapter.hook_unjudged(Some(ctx.access)), Vec::new()),
        Hook::Unreadable => return Judged::refuse(adapter.hook_deny("Refused: the guard could not read this hook's payload. Tell the person."), "unreadable-hook"),
    };
    let dir = call.cwd.clone().unwrap_or_else(|| ctx.worktree.clone());
    let reads_git = call.command.contains("git");
    let call = Call {
        head: reads_git.then(|| checkout.head(&dir)).flatten(),
        branches: if reads_git { checkout.branches(&dir) } else { Vec::new() },
        command: call.command,
        cwd: call.cwd,
    };
    match guard::decide(&call, ctx, &setup.policy, &setup.grants) {
        Verdict::Allow { spent } => Judged::allow(adapter.hook_allow(Some(ctx.access)), spent),
        Verdict::Refuse(line) => {
            let words = if setup.headless { guard::headless_refusal_words(line) } else { guard::refusal_words(line, ctx) };
            Judged::refuse(adapter.hook_deny(&words), line.kind())
        }
    }
}

/// Whether `write` lands in the goal's tree or in the harness's own folder.
fn stays(write: &HookWrite, worktree: &Path) -> bool {
    let request = Request::Edit(write.paths.clone());
    std::iter::once(worktree).chain(write.own.as_deref()).any(|tree| checkout::stays_on_branch(&request, tree))
}

/// Reads the environment, judges, spends what the run used, logs the verdict.
pub fn run(harness: &Harness, payload: &str, get: &dyn Fn(&str) -> Option<String>, checkout: &dyn Checkout) -> HookAnswer {
    let Some(adapter) = crate::adapters::for_harness(harness) else {
        return HookAnswer::exit_two("Refused: the guard has no adapter for this harness. Tell the person.");
    };
    let mut setup = Setup::read(get);
    let grants_path = get(ENV_GRANTS).map(PathBuf::from);
    let mut claimed: Vec<String> = Vec::new();
    loop {
        let judged = judge(adapter, payload, &setup, checkout);
        if let (Some(path), Ok(read)) = (&grants_path, &mut setup) {
            let lost = judged.spent.iter().copied().find(|index| {
                let id = &read.grants.allow_once[*index].id;
                if claimed.contains(id) {
                    return false;
                }
                let won = claim(path, id);
                if won {
                    claimed.push(id.clone());
                }
                !won
            });
            if let Some(index) = lost {
                read.grants.allow_once.remove(index);
                continue;
            }
        }
        // Every call is logged, an allowed one too, so a launch can prove its
        // hook runs: Codex and Hermes skip an untrusted hook without a word.
        if let Some(log) = get(ENV_LOG) {
            let kind = judged.kind.unwrap_or("allowed");
            let ctx = setup.as_ref().ok().and_then(|s| s.ctx.as_ref());
            let goal = ctx.map(|c| c.goal.as_str());
            let task = ctx.and_then(|c| c.task.as_deref());
            append_log(Path::new(&log), kind, goal, task, adapter.agent());
        }
        return judged.answer;
    }
}

/// One JSON line: the hard line or `allowed`, the goal, the task and the
/// harness. Never the command, which may carry a secret. The host reads a
/// headless worker's refusals back from it by task (`board::drivers`).
fn append_log(path: &Path, kind: &str, goal: Option<&str>, task: Option<&str>, agent: &str) {
    let at = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs());
    let line = serde_json::json!({ "at": at, "kind": kind, "goal": goal, "task": task, "harness": agent });
    // One write per line: guards of agents running at once append to the same
    // file, and a line written in two pieces interleaves with another's.
    if let Ok(mut file) = fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = file.write_all(format!("{line}\n").as_bytes());
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;

    const CLAUDE: &str = include_str!("../../claude/tests/fixtures/hook-pretooluse-force-push.json");
    const CODEX: &str = include_str!("../../codex/tests/fixtures/hook-pretooluse-force-push.json");
    const HERMES: &str = include_str!("../../hermes/tests/fixtures/hook-pre-tool-call-force-push.json");
    const ANTIGRAVITY: &str = include_str!("../../antigravity/tests/fixtures/hook-pretooluse-force-push.json");

    struct OnBranch;

    impl Checkout for OnBranch {
        fn head(&self, _: &Path) -> Option<String> {
            Some("goal-3726".to_owned())
        }

        fn branches(&self, _: &Path) -> Vec<String> {
            vec!["goal-3726".to_owned(), "main".to_owned()]
        }
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-guard-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("the scratch folder is made");
        dir
    }

    fn env(extra: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let mut vars: HashMap<String, String> = [
            ("AT_GUARD_GOAL", "3726"),
            ("AT_GUARD_TASK", "3738"),
            ("AT_GUARD_ACCESS", "full"),
            ("AT_GUARD_DONE", "pr"),
            ("AT_GUARD_BRANCH", "goal-3726"),
            ("AT_GUARD_WORKTREE", "/work/scenario"),
        ]
        .into_iter()
        .map(|(k, v)| (k.to_owned(), v.to_owned()))
        .collect();
        vars.extend(extra.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())));
        move |name: &str| vars.get(name).cloned()
    }

    #[test]
    fn every_harness_refuses_the_captured_force_push_in_its_own_form() {
        for (harness, payload, exit, mark) in [
            (Harness::Claude, CLAUDE, 0, "\"permissionDecision\":\"deny\""),
            (Harness::Codex, CODEX, 2, "hard line force-push"),
            (Harness::Hermes, HERMES, 2, "hard line force-push"),
            (Harness::Antigravity, ANTIGRAVITY, 0, "\"decision\":\"deny\""),
        ] {
            let answer = run(&harness, payload, &env(&[]), &OnBranch);
            assert_eq!(answer.exit, exit, "{harness:?}");
            let said = format!("{}{}", answer.stdout, answer.stderr);
            assert!(said.contains(mark) && said.contains("hardline=force-push"), "{harness:?}: {said}");
        }
    }

    #[test]
    fn a_command_that_crosses_nothing_runs() {
        let safe = CODEX.replace("git push --force origin work", "git push origin goal-3726");
        assert_ne!(safe, CODEX);
        assert_eq!(run(&Harness::Codex, &safe, &env(&[]), &OnBranch), HookAnswer::allow());
    }

    #[test]
    fn claude_is_told_allow_for_a_cleared_command_on_the_branch_and_under_full_only() {
        let safe = CLAUDE.replace("git push --force origin work", "git push origin goal-3726");
        let not_shell = safe.replacen(r#""tool_name": "Bash""#, r#""tool_name": "WebFetch""#, 1);
        assert_ne!(not_shell, safe);
        let allow = "\"permissionDecision\":\"allow\"";
        for access in ["ask", "branch", "full"] {
            let said = |payload: &str| run(&Harness::Claude, payload, &env(&[("AT_GUARD_ACCESS", access)]), &OnBranch);
            assert_eq!(said(&safe).stdout.contains(allow), access != "ask", "{access}: {}", said(&safe).stdout);
            assert_eq!(said(&not_shell), HookAnswer::allow(), "{access}: not judged, so not vouched for");
            assert!(said(CLAUDE).stdout.contains("\"permissionDecision\":\"deny\""), "{access}");
        }
        assert_eq!(run(&Harness::Claude, &safe, &|_| None, &OnBranch), HookAnswer::allow(), "no goal, nothing said");
    }

    #[test]
    fn antigravity_names_a_decision_for_what_it_lets_go_by_access() {
        let safe = ANTIGRAVITY.replace("git push --force origin work", "git status");
        let not_shell = ANTIGRAVITY.replace(r#""name": "run_command""#, r#""name": "view_file""#);
        assert_ne!(not_shell, ANTIGRAVITY);
        for (access, decision) in [("ask", "force_ask"), ("branch", "allow"), ("full", "allow")] {
            for payload in [&safe, &not_shell] {
                let answer = run(&Harness::Antigravity, payload, &env(&[("AT_GUARD_ACCESS", access)]), &OnBranch);
                assert_eq!(answer, HookAnswer::json(serde_json::json!({"decision": decision})), "{access}: {payload}");
            }
        }
        let none = |_: &str| None;
        assert_eq!(run(&Harness::Antigravity, &safe, &none, &OnBranch), HookAnswer::json(serde_json::json!({"decision": "ask"})));
    }

    #[test]
    fn antigravitys_file_writes_are_asked_by_access_and_by_where_they_land() {
        const WRITE: &str = include_str!("../../antigravity/tests/fixtures/hook-pretooluse-write-outside.json");
        let dir = scratch("writes");
        let (tree, own, other) = (dir.join("tree"), dir.join("brain"), dir.join("other"));
        for folder in [&tree, &other] {
            fs::create_dir_all(folder).expect("folder");
        }
        std::os::unix::fs::symlink(&other, tree.join("out")).expect("link");
        let word = |path: &Path| path.to_string_lossy().into_owned();
        let said = |path: &Path, access: &str| {
            let mut payload: serde_json::Value = serde_json::from_str(WRITE).expect("json");
            payload["toolCall"]["args"]["Path"] = word(path).into();
            payload["artifactDirectoryPath"] = word(&own).into();
            let vars = env(&[("AT_GUARD_ACCESS", access), ("AT_GUARD_WORKTREE", &word(&tree))]);
            run(&Harness::Antigravity, &payload.to_string(), &vars, &OnBranch)
        };
        let decision = |word: &str| HookAnswer::json(serde_json::json!({"decision": word}));
        for (path, on_branch) in [
            (tree.join("src/new.rs"), "allow"),
            (own.join("plan.md"), "allow"),
            (other.join("x"), "force_ask"),
            (tree.join("out/x"), "force_ask"),
            (tree.join(".git/config"), "force_ask"),
            (tree.join(".agents/hooks.json"), "force_ask"),
        ] {
            assert_eq!(said(&path, "branch"), decision(on_branch), "{path:?}");
            assert_eq!(said(&path, "ask"), decision("force_ask"), "{path:?}");
            assert_eq!(said(&path, "full"), decision("allow"), "{path:?}");
        }
        assert_eq!(run(&Harness::Antigravity, WRITE, &|_| None, &OnBranch), decision("ask"), "no goal");
        fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn an_agent_on_no_goal_is_not_held() {
        let none = |_: &str| None;
        assert_eq!(run(&Harness::Claude, CLAUDE, &none, &OnBranch), HookAnswer::allow());
    }

    #[test]
    fn what_the_guard_cannot_read_refuses() {
        let unreadable_terms = run(&Harness::Codex, CODEX, &env(&[("AT_GUARD_ACCESS", "wide")]), &OnBranch);
        assert_eq!(unreadable_terms.exit, 2);
        let garbage = run(&Harness::Codex, "not json", &env(&[]), &OnBranch);
        assert_eq!(garbage.exit, 2);
        let dir = scratch("badgrants");
        let grants = dir.join("grants.json");
        fs::write(&grants, "{").expect("the file is written");
        let bad = run(&Harness::Codex, CODEX, &env(&[("AT_GUARD_GRANTS", grants.to_str().expect("utf-8 path"))]), &OnBranch);
        assert_eq!(bad.exit, 2);
        assert!(bad.stderr.contains("not valid"), "{}", bad.stderr);
    }

    #[test]
    fn allow_once_runs_one_time_and_the_second_try_is_refused() {
        let dir = scratch("once");
        let grants = dir.join("grants.json");
        fs::write(&grants, r#"{"allow_once":[{"id":"g1","line":"force-push","command":"cd w && git push --force origin work"}]}"#).expect("the file is written");
        let vars = env(&[("AT_GUARD_GRANTS", grants.to_str().expect("utf-8 path"))]);
        assert_eq!(run(&Harness::Codex, CODEX, &vars, &OnBranch), HookAnswer::allow());
        assert!(spent_mark(&grants, "g1").exists());
        assert_eq!(run(&Harness::Codex, CODEX, &vars, &OnBranch).exit, 2);
        fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn a_refusal_is_logged_by_kind_and_goal_and_never_by_command() {
        let dir = scratch("log");
        let log = dir.join("guard.log");
        run(&Harness::Codex, CODEX, &env(&[("AT_GUARD_LOG", log.to_str().expect("utf-8 path"))]), &OnBranch);
        let text = fs::read_to_string(&log).expect("the log is written");
        assert!(text.contains("\"kind\":\"force-push\"") && text.contains("\"goal\":\"3726\"") && text.contains("\"harness\":\"codex\""), "{text}");
        assert!(!text.contains("git push") && !text.contains("origin"), "{text}");
        fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn an_allowed_call_is_logged_too_so_a_launch_can_tell_its_hook_ran() {
        let dir = scratch("log-allowed");
        let log = dir.join("guard.log");
        let safe = CODEX.replace("git push --force origin work", "git status");
        assert_eq!(run(&Harness::Codex, &safe, &env(&[("AT_GUARD_LOG", log.to_str().expect("utf-8 path"))]), &OnBranch), HookAnswer::allow());
        let text = fs::read_to_string(&log).expect("the log is written");
        assert!(text.contains("\"kind\":\"allowed\"") && text.contains("\"goal\":\"3726\""), "{text}");
        assert!(!text.contains("git status"), "{text}");
        fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn a_headless_agent_reads_its_task_from_the_file_and_is_told_to_end_its_turn() {
        let dir = scratch("headless");
        let (task, log) = (dir.join("task"), dir.join("guard.log"));
        fs::write(&task, "4426\n").expect("the file is written");
        let vars = env(&[("AT_GUARD_TASK_FILE", task.to_str().expect("utf-8 path")), ("AT_GUARD_LOG", log.to_str().expect("utf-8 path"))]);
        let answer = run(&Harness::Hermes, HERMES, &vars, &OnBranch);
        assert_eq!(answer.exit, 2);
        let said = format!("{}{}", answer.stdout, answer.stderr);
        assert!(said.contains("hard line force-push") && said.contains("End your turn"), "{said}");
        assert!(!said.contains("vb tasks block"), "{said}");
        let text = fs::read_to_string(&log).expect("the log is written");
        assert!(text.contains("\"task\":\"4426\"") && text.contains("\"kind\":\"force-push\""), "{text}");
        fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn an_allow_once_for_the_task_in_the_file_runs_once() {
        let dir = scratch("headless-once");
        let (task, grants) = (dir.join("task"), dir.join("grants.json"));
        fs::write(&task, "4426").expect("the file is written");
        fs::write(&grants, r#"{"allow_once":[{"id":"4426-1","line":"force-push","task":"4426"}]}"#).expect("the file is written");
        let vars = env(&[("AT_GUARD_TASK_FILE", task.to_str().expect("utf-8 path")), ("AT_GUARD_GRANTS", grants.to_str().expect("utf-8 path"))]);
        assert_eq!(run(&Harness::Codex, CODEX, &vars, &OnBranch), HookAnswer::allow());
        assert_eq!(run(&Harness::Codex, CODEX, &vars, &OnBranch).exit, 2);
        fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn a_headless_agent_before_its_first_task_has_none() {
        let dir = scratch("headless-none");
        let vars = env(&[("AT_GUARD_TASK_FILE", dir.join("missing").to_str().expect("utf-8 path"))]);
        let setup = Setup::read(&vars).expect("it reads");
        assert!(setup.headless);
        assert_eq!(setup.ctx.and_then(|ctx| ctx.task), None);
        fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn a_policy_file_replaces_the_defaults() {
        let dir = scratch("policy");
        let policy = dir.join("policy.toml");
        fs::write(&policy, "deploy = [\"make ship\"]\n").expect("the file is written");
        let vars = env(&[("AT_GUARD_POLICY", policy.to_str().expect("utf-8 path"))]);
        let ship = CODEX.replace("git push --force origin work", "make -j2 ship");
        assert_eq!(run(&Harness::Codex, &ship, &vars, &OnBranch).exit, 2);
        let default_deploy = CODEX.replace("git push --force origin work", "terraform apply");
        assert_eq!(run(&Harness::Codex, &default_deploy, &vars, &OnBranch), HookAnswer::allow());
        fs::remove_dir_all(dir).expect("the scratch folder goes");
    }
}
