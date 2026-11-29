//! The hard-line question, host side (goal #3726; decisions BX, BY).
//!
//! An agent that the guard stopped at a hard line blocks its task with its
//! question and labels it `hardline=<kind>`. That task is the goal's one
//! question. The host parks it until the goal's check-back time while the
//! goal's other tasks carry on, and asks right away when the goal says so, when
//! every open task of the goal is blocked (nothing is left to carry on), or
//! when the check-back time has come. The person answers with a Deny, an Allow
//! once or a Widen; the host writes the grant where the guard reads it, then
//! unblocks the task.

use std::collections::{BTreeMap, BTreeSet};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context as _, Result};
use at_harness::guard::{AllowOnce, Grants, HardLine, Widen};
use at_proto::{AskWhen, GoalTerms, HardLineAnswer, HardLineAsk, TaskId};

use crate::board::channels::finished;
use crate::board::client::{Message, TaskThread};
use crate::board::goals::is_goal;
use crate::board::log::Held;
use crate::guard::spent_mark;

/// The task label an agent sets with `vb label <task> hardline=<kind>`.
pub const LABEL: &str = "hardline";

/// The line a task is held on, when it is held on one.
pub fn line_of(message: &Message) -> Option<HardLine> {
    message.task.as_ref()?.blocked.as_ref()?;
    HardLine::from_kind(message.labels.get(LABEL)?)
}

/// The goal's question among its `members`, or the goal's own `root` when its
/// lead stopped at a hard line itself (a lead's task is the goal), and whether
/// it is parked. Only the members say whether anything else still runs: the
/// root is claimed by its lead for as long as the goal is open.
///
/// `asked` is the board's history of each held task; it says when the hold was
/// recorded, so the question can stand where it was asked in the log.
pub fn ask_of(
    root: Option<&Message>,
    members: &[&Message],
    terms: Option<&GoalTerms>,
    asked: &BTreeMap<String, Held>,
    now: i64,
) -> Option<Box<HardLineAsk>> {
    let open: Vec<&&Message> = members.iter().filter(|member| member.task.as_ref().is_some_and(|task| !finished(&task.state))).collect();
    let (held, line) = open
        .iter()
        .map(|member| **member)
        .chain(root)
        .find_map(|message| line_of(message).map(|line| (message, line)))?;
    let words = held.task.as_ref()?.blocked.as_ref()?.reason.clone();
    let nothing_else_runs = open.iter().all(|member| member.task.as_ref().is_some_and(|task| task.blocked.is_some()));
    let back = terms.and_then(|terms| terms.back);
    let asks_now = terms.is_none_or(|terms| terms.ask == AskWhen::RightAway) || nothing_else_runs || back.is_some_and(|back| now >= back);
    let at = asked.get(&held.id).and_then(|held| held.at).unwrap_or_default();
    Some(Box::new(HardLineAsk { task: TaskId(held.id.clone()), kind: line.kind().to_owned(), words, parked: !asks_now, until: back.filter(|_| !asks_now), at }))
}

/// The tasks of a channel whose hard-line question is parked at `now`: they
/// are on hold, yet nothing may ask the person about them before the
/// check-back (no notification, not in Next, not counted on hold). `goal_of`
/// says which goal a task belongs to, as the log reads it.
pub fn parked(tasks: &[TaskThread], goal_of: impl Fn(&Message) -> Option<String>, now: i64) -> BTreeSet<String> {
    tasks
        .iter()
        .map(|thread| &thread.message)
        .filter(|root| is_goal(root) && root.task.as_ref().is_some_and(|task| !finished(&task.state)))
        .filter_map(|root| {
            let members: Vec<&Message> =
                tasks.iter().map(|thread| &thread.message).filter(|member| goal_of(member).as_deref() == Some(root.id.as_str())).collect();
            let ask = ask_of(Some(root), &members, crate::board::terms::from_labels(&root.labels).as_ref(), &BTreeMap::new(), now)?;
            ask.parked.then_some(ask.task.0)
        })
        .collect()
}

/// What the host posts in the task's thread so the agent that wakes reads the answer.
pub fn reply(answer: HardLineAnswer, line: HardLine, words: &str) -> String {
    let words = words.trim();
    match answer {
        HardLineAnswer::Deny if words.is_empty() => "denied".to_owned(),
        HardLineAnswer::Deny => format!("denied: {words}"),
        HardLineAnswer::AllowOnce => format!("allowed once: {}. Run it again; it is allowed one time.", line.kind()),
        HardLineAnswer::Widen => format!("widened for this goal: {}. Carry on.", line.kind()),
    }
}

/// The grants file of each goal, in a folder of the host's state. The guard
/// reads it through `AT_GUARD_GRANTS`; the host is its only writer.
#[derive(Debug, Default)]
pub struct Store {
    dir: Option<PathBuf>,
    writing: Mutex<()>,
}

impl Store {
    pub fn none() -> Self {
        Self::default()
    }

    pub fn at(dir: PathBuf) -> Self {
        Self { dir: Some(dir), writing: Mutex::new(()) }
    }

    /// `$XDG_STATE_HOME/redil/guard`.
    pub fn default_path() -> Result<PathBuf> {
        crate::board::state_file("guard")
    }

    pub fn path(&self, goal: &str) -> Option<PathBuf> {
        self.dir.as_deref().map(|dir| grants_file(dir, goal))
    }

    /// A single-use grant for `line` on `task`.
    pub fn allow_once(&self, goal: &str, line: HardLine, task: &str) -> Result<()> {
        self.change(goal, |grants| {
            let id = format!("{task}-{}", grants.allow_once.len() + 1);
            grants.allow_once.push(AllowOnce { id, line, task: Some(task.to_owned()), command: None });
        })
    }

    /// `line` lifted for every command of the goal, until it ends.
    pub fn widen(&self, goal: &str, line: HardLine) -> Result<()> {
        self.change(goal, |grants| {
            if !grants.widen.iter().any(|widen| widen.line == line && widen.matching.is_none()) {
                grants.widen.push(Widen { line, matching: None });
            }
        })
    }

    /// The hard lines the goal went past: a widened line, and a line an
    /// allow-once the guard spent. A grant nobody used is no such thing.
    pub fn past(&self, goal: &str) -> Vec<String> {
        let Some(path) = self.path(goal) else { return Vec::new() };
        let Ok(grants) = read(&path) else { return Vec::new() };
        let spent = grants.allow_once.iter().filter(|once| spent_mark(&path, &once.id).exists()).map(|once| once.line);
        let mut kinds: Vec<String> = Vec::new();
        for line in grants.widen.iter().map(|widen| widen.line).chain(spent) {
            if !kinds.iter().any(|kind| kind == line.kind()) {
                kinds.push(line.kind().to_owned());
            }
        }
        kinds
    }

    /// The goal ended: its grants end with it.
    pub fn forget(&self, goal: &str) {
        let Some(path) = self.path(goal) else { return };
        if let Ok(grants) = read(&path) {
            for once in &grants.allow_once {
                let _ = std::fs::remove_file(spent_mark(&path, &once.id));
            }
        }
        let _ = std::fs::remove_file(&path);
    }

    fn change(&self, goal: &str, edit: impl FnOnce(&mut Grants)) -> Result<()> {
        let path = self.path(goal).context("this host keeps no folder for grants")?;
        let _one_writer = self.writing.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut grants = read(&path)?;
        edit(&mut grants);
        write(&path, &grants)
    }
}

/// A goal's grants file in the host's guard folder: the one place both the
/// launch (which hands it to the guard) and the answers (which write it) name.
pub fn grants_file(dir: &Path, goal: &str) -> PathBuf {
    let safe: String = goal.chars().map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' }).collect();
    dir.join(format!("{safe}.json"))
}

fn read(path: &Path) -> Result<Grants> {
    match std::fs::read_to_string(path) {
        Ok(text) => serde_json::from_str(&text).with_context(|| format!("{} is not valid grants", path.display())),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Grants::default()),
        Err(error) => Err(error).with_context(|| format!("reading {}", path.display())),
    }
}

/// Written whole beside the file and renamed over it, so the guard never reads half of it.
fn write(path: &Path, grants: &Grants) -> Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).with_context(|| format!("making {}", dir.display()))?;
    }
    let mut partial = path.as_os_str().to_owned();
    partial.push(".partial");
    let partial = PathBuf::from(partial);
    let mut file = crate::board::private_file().truncate(true).open(&partial).with_context(|| format!("writing {}", partial.display()))?;
    file.write_all(&serde_json::to_vec_pretty(grants)?).with_context(|| format!("writing {}", partial.display()))?;
    std::fs::rename(&partial, path).with_context(|| format!("keeping {}", path.display()))
}

#[cfg(test)]
mod tests {
    use at_harness::guard::{decide, Call, Context, Policy, Verdict};
    use at_proto::{Access, DoneMeans};

    use super::*;

    fn member(id: &str, state: &str, hardline: Option<&str>) -> Message {
        let labels = hardline.map(|kind| format!(r#","labels":{{"hardline":"{kind}"}}"#)).unwrap_or_default();
        let blocked = if state == "blocked" { r#","blocked":{"reason":"may I force-push?"}"# } else { "" };
        serde_json::from_str(&format!(r#"{{"id":"{id}","channel":"c","text":"t"{labels},"task":{{"state":"{state}"{blocked}}}}}"#)).expect("a message")
    }

    fn terms(ask: AskWhen, back: Option<i64>) -> GoalTerms {
        GoalTerms { done: DoneMeans::Pr, access: Access::Full, back, ask }
    }

    fn ask(members: &[Message], terms: Option<&GoalTerms>, now: i64) -> Option<Box<HardLineAsk>> {
        ask_of(None, &members.iter().collect::<Vec<_>>(), terms, &BTreeMap::new(), now)
    }

    #[test]
    fn a_question_is_parked_until_the_check_back_while_other_tasks_carry_on() {
        let tasks = [member("5", "blocked", Some("force-push")), member("6", "working", None)];
        let parked = ask(&tasks, Some(&terms(AskWhen::AtBack, Some(2_000))), 1_000).expect("a question");
        assert_eq!(*parked, HardLineAsk { task: TaskId("5".into()), kind: "force-push".into(), words: "may I force-push?".into(), parked: true, until: Some(2_000), at: 0 });
    }

    #[test]
    fn a_question_carries_the_time_its_task_was_blocked() {
        let tasks = [member("5", "blocked", Some("force-push")), member("6", "blocked", Some("delete-data"))];
        let members: Vec<&Message> = tasks.iter().collect();
        let held = |at| Held { by: at_proto::Author::You, text: "may I force-push?".into(), at };
        let asked = BTreeMap::from([("5".to_owned(), held(Some(1_500))), ("6".to_owned(), held(Some(1_800)))]);
        assert_eq!(ask_of(None, &members, None, &asked, 1_000).expect("a question").at, 1_500);
        let unknown = BTreeMap::from([("5".to_owned(), held(None))]);
        assert_eq!(ask_of(None, &members, None, &unknown, 1_000).expect("a question").at, 0, "no history: no time, so the app keeps its old place");
        assert_eq!(ask_of(None, &members, None, &BTreeMap::new(), 1_000).expect("a question").at, 0);
    }

    #[test]
    fn a_goal_that_asks_right_away_asks_at_once() {
        let tasks = [member("5", "blocked", Some("delete-data")), member("6", "working", None)];
        let now = ask(&tasks, Some(&terms(AskWhen::RightAway, Some(2_000))), 1_000).expect("a question");
        assert!(!now.parked && now.until.is_none());
    }

    #[test]
    fn a_question_is_asked_once_every_open_task_of_the_goal_is_blocked() {
        let tasks = [member("5", "blocked", Some("off-branch")), member("6", "blocked", None), member("7", "completed", None)];
        assert!(!ask(&tasks, Some(&terms(AskWhen::AtBack, Some(2_000))), 1_000).expect("a question").parked);
        let alone = [member("5", "blocked", Some("off-branch"))];
        assert!(!ask(&alone, Some(&terms(AskWhen::AtBack, None)), 1_000).expect("a question").parked, "nothing else can carry on");
    }

    #[test]
    fn a_parked_question_is_asked_when_the_check_back_time_comes() {
        let tasks = [member("5", "blocked", Some("merge-to-main")), member("6", "working", None)];
        let at_back = terms(AskWhen::AtBack, Some(2_000));
        assert!(ask(&tasks, Some(&at_back), 1_999).expect("a question").parked);
        assert!(!ask(&tasks, Some(&at_back), 2_000).expect("a question").parked);
        let no_rush = ask(&tasks, Some(&terms(AskWhen::AtBack, None)), 9_999).expect("a question");
        assert!(no_rush.parked && no_rush.until.is_none(), "no check-back time: parked until nothing else runs");
    }

    fn thread(json: &str) -> TaskThread {
        serde_json::from_str(&format!(r#"{{"message":{json},"replies":0,"last":null}}"#)).expect("a task thread")
    }

    #[test]
    fn a_channels_parked_tasks_are_the_held_questions_of_its_open_goals_until_their_check_back() {
        let goal = |id: &str, state: &str| {
            let labels: Vec<String> = crate::board::terms::labels(&terms(AskWhen::AtBack, Some(2_000)))
                .into_iter()
                .chain([("goal".to_owned(), id.to_owned())])
                .map(|(key, value)| format!(r#""{key}":"{value}""#))
                .collect();
            thread(&format!(r#"{{"id":"{id}","channel":"c","text":"g","labels":{{{}}},"task":{{"state":"{state}"}}}}"#, labels.join(",")))
        };
        let held = |id: &str, goal: &str| {
            thread(&format!(
                r#"{{"id":"{id}","channel":"c","text":"t","labels":{{"goal":"{goal}","hardline":"force-push"}},"task":{{"state":"blocked","blocked":{{"reason":"may I?"}}}}}}"#
            ))
        };
        // task 3 carries no goal label: its maker (a worker of goal 2) says whose it is
        let working = thread(r#"{"id":"3","channel":"c","text":"t","task":{"state":"claimed","by":"local:user:ada+hermes-1"}}"#);
        let tasks = [goal("2", "claimed"), held("5", "2"), working, goal("8", "completed"), held("9", "8")];
        let goal_of = |message: &Message| crate::board::goals::goal_by_maker(message, |actor| (actor == "local:user:ada+hermes-1").then(|| "2".to_owned()));
        assert_eq!(parked(&tasks, goal_of, 1_000), BTreeSet::from(["5".to_owned()]), "a finished goal parks nothing");
        assert_eq!(parked(&tasks, goal_of, 2_000), BTreeSet::new(), "the check-back unparks it");
        let alone = [goal("2", "claimed"), held("5", "2")];
        assert_eq!(parked(&alone, goal_of, 1_000), BTreeSet::new(), "with nothing else working it asks at once");
    }

    #[test]
    fn a_lead_stopped_at_a_hard_line_is_the_goals_question_on_the_goal_itself() {
        let root = member("2", "blocked", Some("merge-to-main"));
        let working = [member("5", "claimed", None)];
        let parked = ask_of(Some(&root), &working.iter().collect::<Vec<_>>(), Some(&terms(AskWhen::AtBack, Some(2_000))), &BTreeMap::new(), 1_000).expect("the lead's question");
        assert_eq!((parked.task.0.as_str(), parked.kind.as_str(), parked.parked), ("2", "merge-to-main", true), "a worker still runs, so it waits");
        let alone = ask_of(Some(&root), &[], Some(&terms(AskWhen::AtBack, Some(2_000))), &BTreeMap::new(), 1_000).expect("the lead's question");
        assert!(!alone.parked, "nothing else runs: it asks now");
        let claimed = member("2", "claimed", None);
        let held = [member("5", "blocked", Some("force-push"))];
        let worker = ask_of(Some(&claimed), &held.iter().collect::<Vec<_>>(), Some(&terms(AskWhen::AtBack, Some(2_000))), &BTreeMap::new(), 1_000).expect("the worker's question");
        assert!(!worker.parked, "the lead's own claim is not something else running");
    }

    #[test]
    fn a_goal_sent_before_terms_asks_at_once() {
        let tasks = [member("5", "blocked", Some("force-push")), member("6", "working", None)];
        assert!(!ask(&tasks, None, 1_000).expect("a question").parked);
    }

    #[test]
    fn an_ordinary_hold_or_an_unknown_kind_or_a_finished_task_is_no_question() {
        assert_eq!(ask(&[member("5", "blocked", None)], None, 0), None);
        assert_eq!(ask(&[member("5", "blocked", Some("spending-money"))], None, 0), None);
        assert_eq!(ask(&[member("5", "completed", Some("force-push"))], None, 0), None);
        assert_eq!(ask(&[member("5", "working", Some("force-push"))], None, 0), None, "only a blocked task asks");
    }

    #[test]
    fn each_answer_is_worded_for_the_agent_that_wakes() {
        assert_eq!(reply(HardLineAnswer::Deny, HardLine::ForcePush, "use a new branch"), "denied: use a new branch");
        assert_eq!(reply(HardLineAnswer::Deny, HardLine::ForcePush, "  "), "denied");
        assert!(reply(HardLineAnswer::AllowOnce, HardLine::DeleteData, "").starts_with("allowed once: delete-data"));
        assert!(reply(HardLineAnswer::Widen, HardLine::OffBranch, "").starts_with("widened for this goal: off-branch"));
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-hardline-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    fn guard_context(task: &str) -> Context {
        Context {
            goal: "3726".into(),
            task: Some(task.into()),
            access: Access::Full,
            done: DoneMeans::Pr,
            branch: "goal-3726".into(),
            worktree: "/w/goal".into(),
        }
    }

    fn run(store: &Store, task: &str, command: &str) -> Verdict {
        let path = store.path("3726").expect("a grants path");
        let grants = read(&path).expect("the grants read");
        let call = Call { command: command.into(), cwd: None, head: None, branches: Vec::new() };
        decide(&call, &guard_context(task), &Policy::default(), &grants)
    }

    #[test]
    fn an_allow_once_the_host_wrote_is_one_the_guard_reads_for_that_task_only() {
        let dir = scratch("once");
        let store = Store::at(dir.clone());
        store.allow_once("3726", HardLine::ForcePush, "5").expect("the grant is kept");
        assert_eq!(run(&store, "5", "git push -f origin x"), Verdict::Allow { spent: vec![0] });
        assert_eq!(run(&store, "6", "git push -f origin x"), Verdict::Refuse(HardLine::ForcePush));
        assert_eq!(run(&store, "5", "rm -rf /tmp/x"), Verdict::Refuse(HardLine::DeleteData), "another line stays held");
        std::fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn a_widened_line_lasts_for_the_goal_and_is_written_once() {
        let dir = scratch("widen");
        let store = Store::at(dir.clone());
        store.widen("3726", HardLine::DeleteData).expect("the grant is kept");
        store.widen("3726", HardLine::DeleteData).expect("again");
        assert_eq!(read(&store.path("3726").expect("a path")).expect("it reads").widen.len(), 1);
        assert_eq!(run(&store, "5", "rm -rf /tmp/a"), Verdict::Allow { spent: Vec::new() });
        assert_eq!(run(&store, "9", "rm -rf /tmp/b"), Verdict::Allow { spent: Vec::new() });
        std::fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn a_goal_went_past_a_line_only_by_a_grant_that_was_used() {
        let dir = scratch("past");
        let store = Store::at(dir.clone());
        assert!(store.past("3726").is_empty());
        store.allow_once("3726", HardLine::ForcePush, "5").expect("the grant is kept");
        assert!(store.past("3726").is_empty(), "allowed, never used");
        let path = store.path("3726").expect("a path");
        std::fs::File::create(spent_mark(&path, "5-1")).expect("the guard spends it");
        store.widen("3726", HardLine::DeleteData).expect("the grant is kept");
        assert_eq!(store.past("3726"), ["delete-data", "force-push"]);
        store.forget("3726");
        assert!(store.past("3726").is_empty() && !path.exists() && !spent_mark(&path, "5-1").exists());
        std::fs::remove_dir_all(dir).expect("the scratch folder goes");
    }

    #[test]
    fn a_host_with_no_folder_keeps_no_grants() {
        assert!(Store::none().allow_once("3726", HardLine::ForcePush, "5").is_err());
        assert!(Store::none().past("3726").is_empty());
    }
}
