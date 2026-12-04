//! Starting an agent from the phone: which agents the host offers (one per
//! adapter), and the name herdr gets for a new one. herdr refuses a name
//! already used in the session (`agent_name_taken`), so a second hermes
//! becomes `hermes-2`.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;

use at_harness::guard::{Context, ENV_GRANTS, ENV_LOG, ENV_POLICY};
use at_harness::launch::{Body, File, Guard, Launch, TreeFile};
use at_proto::{GoalTerms, Launcher};

use crate::adapters;
use crate::state;

pub fn find(kind: &str) -> Option<Launcher> {
    adapters::launchers().into_iter().find(|launcher| launcher.kind == kind)
}

/// `kind`'s launcher, started on `model` and `effort` when given: the
/// harness's own arguments for the model, then the effort, after the fixed ones.
pub fn on_model(kind: &str, model: Option<&at_harness::models::Model>, effort: Option<&str>) -> Option<Launcher> {
    let mut launcher = find(kind)?;
    if let Some(adapter) = adapters::by_agent(kind) {
        if let Some(model) = model {
            launcher.args.extend(adapter.model_args(model));
        }
        if let Some(effort) = effort {
            launcher.args.extend(adapter.effort_args(effort));
        }
    }
    Some(launcher)
}

/// Where the host keeps what an access preset launches with, and the programs
/// and homes it names. One per host, found once at start.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Roots {
    /// The host's own executable, which every harness's hook calls.
    pub program: PathBuf,
    /// The host's state folder: `launch/` holds each preset's files and
    /// `guard/` the grants, the policy and the refusal log.
    pub state: PathBuf,
    pub user_home: PathBuf,
    /// The Hermes home a preset's own is made from.
    pub hermes_base: PathBuf,
}

impl Roots {
    pub fn discover(hermes_home: Option<&Path>) -> io::Result<Self> {
        let user_home = std::env::var_os("HOME").map(PathBuf::from).ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "HOME is not set"))?;
        let program = std::env::current_exe()?;
        // a binary replaced while this host runs reads back as `<path> (deleted)`
        let program = PathBuf::from(program.to_string_lossy().trim_end_matches(" (deleted)"));
        let hermes_base = hermes_home
            .map(Path::to_path_buf)
            .or_else(|| std::env::var_os("HERMES_HOME").filter(|home| !home.is_empty()).map(PathBuf::from))
            .unwrap_or_else(|| user_home.join(".hermes"));
        Ok(Self { program, state: state::dir()?, user_home, hermes_base })
    }
}

/// What a goal's agent is held to: the goal, the access and what done means
/// from its terms, and the branch and tree it works in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Held {
    pub goal: String,
    pub task: Option<String>,
    pub terms: GoalTerms,
    pub branch: String,
    pub worktree: PathBuf,
}

impl Held {
    fn context(&self) -> Context {
        Context {
            goal: self.goal.clone(),
            task: self.task.clone(),
            access: self.terms.access,
            done: self.terms.done,
            branch: self.branch.clone(),
            worktree: self.worktree.clone(),
        }
    }
}

/// The branch and tree a goal's lead works on: the goal's own, beside the
/// checkout it starts in (`../<repo>-goal-<id>`), which is where the leads of
/// this repo make theirs.
pub fn goal_tree(checkout: &Path, goal: &str) -> Option<(String, PathBuf)> {
    let name = checkout.file_name()?.to_str()?;
    Some((goal_branch(goal), checkout.parent()?.join(format!("{name}-goal-{goal}"))))
}

pub fn goal_branch(goal: &str) -> String {
    format!("goal-{goal}")
}

/// One agent's launch under its goal's terms, decided and not yet written:
/// the launcher with the preset's arguments, the environment for its line,
/// and the files both point at.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Governed {
    pub launcher: Launcher,
    pub env: Vec<(String, String)>,
    files: Vec<File>,
    in_tree: Vec<TreeFile>,
    tree: PathBuf,
    folders: Vec<PathBuf>,
}

/// `kind` started on `model` and `effort` under `held`'s access. None when
/// `kind` is not an agent this host starts.
#[cfg(test)]
pub fn governed(
    kind: &str,
    model: Option<&at_harness::models::Model>,
    effort: Option<&str>,
    held: &Held,
    roots: &Roots,
    tree: &Path,
) -> Option<Governed> {
    governed_as(kind, model, effort, held, roots, tree, None)
}

/// [`governed`], with the preset's files in a folder of `own`'s rather than
/// the one every agent of the preset shares. A Hermes home runs one gateway
/// owner, and every agent on the home runs its turns there with the
/// environment of the agent that started it, guard context and all.
pub fn governed_as(
    kind: &str,
    model: Option<&at_harness::models::Model>,
    effort: Option<&str>,
    held: &Held,
    roots: &Roots,
    tree: &Path,
    own: Option<&str>,
) -> Option<Governed> {
    let adapter = adapters::by_agent(kind)?;
    // A Hermes home's `config.yaml` carries its effort, so a shared home is
    // one per effort: two leads at different efforts never rewrite each other's.
    let folder = match (own, effort) {
        (Some(own), _) => format!("{kind}-{own}"),
        (None, Some(effort)) if kind == "hermes" => format!("{kind}-{effort}"),
        (None, _) => kind.to_owned(),
    };
    let guard = Guard {
        program: roots.program.clone(),
        dir: roots.state.join("launch").join(at_harness::launch::access_word(held.terms.access)).join(folder),
        user_home: roots.user_home.clone(),
        hermes_base: roots.hermes_base.clone(),
        tree: tree.to_path_buf(),
        git_dir: crate::checkout::linked_git_dir(tree),
        saved_settings: adapter.settings_file().and_then(|file| fs::read_to_string(roots.user_home.join(file)).ok()),
    };
    let Launch { mut args, env: harness_env, files, in_tree } = adapter.launch(held.terms.access, &guard);
    if let Some(model) = model {
        args.extend(adapter.model_args(model));
    }
    if let Some(effort) = effort {
        args.extend(adapter.effort_args(effort));
    }
    let guards = roots.state.join("guard");
    let mut env = harness_env;
    env.extend(held.context().env());
    // The very file the host's answers write (`hardline::Store`, whose folder is this `guard/`).
    env.push((ENV_GRANTS.to_owned(), crate::board::hardline::grants_file(&guards, &held.goal).to_string_lossy().into_owned()));
    env.push((ENV_LOG.to_owned(), guards.join("calls.jsonl").to_string_lossy().into_owned()));
    let policy = guards.join("policy.toml");
    if policy.exists() {
        env.push((ENV_POLICY.to_owned(), policy.to_string_lossy().into_owned()));
    }
    let governed = Governed {
        launcher: Launcher { kind: kind.to_owned(), args },
        env,
        files,
        in_tree,
        tree: tree.to_path_buf(),
        folders: vec![guards],
    };
    Some(governed.with_hermes_effort(effort))
}

impl Governed {
    /// Writes `effort` into a Hermes home's own `config.yaml`: `hermes --tui`
    /// refuses `--reasoning`, `hermes acp` drops it, and both read
    /// `agent.reasoning_effort` from their home.
    fn with_hermes_effort(mut self, effort: Option<&str>) -> Self {
        let Some(effort) = effort else { return self };
        for file in &mut self.files {
            if let Body::Derived { merge: at_harness::launch::Merge::Yaml(edits), .. } = &mut file.body {
                if file.path.file_name().and_then(|name| name.to_str()) == Some("config.yaml") {
                    edits.extend(at_hermes::effort_edits(effort));
                }
            }
        }
        self
    }

    /// Writes what the line points at. Writing it again changes nothing.
    pub fn write(&self) -> io::Result<()> {
        for folder in &self.folders {
            state::make_private_dir(folder)?;
        }
        for file in &self.files {
            write_file(file)?;
        }
        for file in &self.in_tree {
            write_in_tree(&self.tree, file)?;
        }
        Ok(())
    }
}

/// A Hermes worker's own home when its goal carries no terms (or it has no
/// goal) yet its role sets `effort`: Hermes reads its reasoning effort from
/// `$HERMES_HOME/config.yaml`, not `--reasoning`, which the TUI refuses.
pub fn hermes_driver_effort(profile: &str, effort: &str, roots: &Roots, tree: &Path) -> Governed {
    let dir = roots.state.join("launch").join("driver").join(format!("hermes-{profile}"));
    let home = dir.join("hermes");
    let locks = dir.join("hermes-locks");
    let linked = ["auth.json", ".env", "SOUL.md", "skills", "memories", "plugins", "hooks", "agent-hooks"]
        .map(str::to_owned)
        .to_vec();
    Governed {
        launcher: Launcher { kind: "hermes".to_owned(), args: Vec::new() },
        env: vec![
            ("HERMES_HOME".to_owned(), home.to_string_lossy().into_owned()),
            ("HERMES_GATEWAY_LOCK_DIR".to_owned(), locks.to_string_lossy().into_owned()),
        ],
        files: vec![
            File { path: locks, body: Body::Folder },
            File { path: home.clone(), body: Body::Links { base: roots.hermes_base.clone(), names: at_harness::launch::Names::Only(linked) } },
            File {
                path: home.join("config.yaml"),
                body: Body::Derived {
                    base: roots.hermes_base.join("config.yaml"),
                    merge: at_harness::launch::Merge::Yaml(at_hermes::effort_edits(effort)),
                },
            },
        ],
        in_tree: Vec::new(),
        tree: tree.to_path_buf(),
        folders: Vec::new(),
    }
}

static DERIVING: Mutex<()> = Mutex::new(());

fn write_file(file: &File) -> io::Result<()> {
    match &file.body {
        Body::Folder => fs::create_dir_all(&file.path),
        Body::Text(text) => put(&file.path, text),
        Body::Derived { base, merge } => {
            let base = match fs::read_to_string(base) {
                Ok(text) => text,
                Err(error) if error.kind() == io::ErrorKind::NotFound => String::new(),
                Err(error) => return Err(io::Error::new(error.kind(), format!("{} does not read: {error}", base.display()))),
            };
            // One at a time: a rewrite reads the folders the last one trusted.
            let _one = DERIVING.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let now = fs::read_to_string(&file.path).unwrap_or_default();
            put(&file.path, &merge.keeping(&now, Path::is_dir).apply(&base))
        }
        Body::Links { base, names } => {
            fs::create_dir_all(&file.path)?;
            let entries = match fs::read_dir(base) {
                Ok(entries) => entries,
                Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
                Err(error) => return Err(error),
            };
            for entry in entries {
                let entry = entry?;
                let name = entry.file_name();
                if name.to_str().is_some_and(|name| names.allows(name)) {
                    link(&entry.path(), &file.path.join(&name))?;
                }
            }
            Ok(())
        }
    }
}

/// The file at `path` says `text`; one that already does is not touched.
fn put(path: &Path, text: &str) -> io::Result<()> {
    if fs::read_to_string(path).is_ok_and(|now| now == text) {
        return Ok(());
    }
    if let Some(folder) = path.parent() {
        fs::create_dir_all(folder)?;
    }
    state::write_atomic(path, text.as_bytes())
}

fn link(target: &Path, at: &Path) -> io::Result<()> {
    match fs::read_link(at) {
        Ok(now) if now == target => return Ok(()),
        Ok(_) => fs::remove_file(at)?,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        // a real file or folder there is not ours to replace
        Err(_) => return Ok(()),
    }
    std::os::unix::fs::symlink(target, at)
}

/// A file the harness reads from the project: written once into the tree,
/// listed in git's `info/exclude` when the tree is a checkout so it is never
/// committed, and never laid over a file somebody else keeps there.
fn write_in_tree(tree: &Path, file: &TreeFile) -> io::Result<()> {
    let path = tree.join(&file.rel);
    match fs::read_to_string(&path) {
        Ok(now) if now == file.text => {}
        Ok(now) if !now.contains(" guard --harness ") => {
            return Err(io::Error::new(io::ErrorKind::AlreadyExists, format!("{} is somebody else's file, and this goal's hook has to go there", path.display())));
        }
        Ok(_) | Err(_) => {
            if let Some(folder) = path.parent() {
                fs::create_dir_all(folder)?;
            }
            fs::write(&path, &file.text)?;
        }
    }
    exclude(tree, &file.rel)
}

fn exclude(tree: &Path, rel: &Path) -> io::Result<()> {
    let out = Command::new("git").arg("-C").arg(tree).args(["rev-parse", "--git-path", "info/exclude"]).output()?;
    if !out.status.success() {
        if tree.is_dir() && !crate::checkout::marked(tree) {
            return Ok(());
        }
        return Err(io::Error::other(format!("{} is not a git checkout: {}", tree.display(), String::from_utf8_lossy(&out.stderr).trim())));
    }
    let listed = String::from_utf8_lossy(&out.stdout).trim().to_owned();
    let list = if Path::new(&listed).is_absolute() { PathBuf::from(listed) } else { tree.join(listed) };
    let line = format!("/{}", rel.display());
    let now = fs::read_to_string(&list).unwrap_or_default();
    if now.lines().any(|existing| existing == line) {
        return Ok(());
    }
    if let Some(folder) = list.parent() {
        fs::create_dir_all(folder)?;
    }
    let mut next = now;
    if !next.is_empty() && !next.ends_with('\n') {
        next.push('\n');
    }
    next.push_str(&line);
    next.push('\n');
    fs::write(&list, next)
}

/// `kind` when it is free, else `kind-N` with the smallest free N from 2.
pub fn free_name<'a>(kind: &str, taken: impl IntoIterator<Item = &'a str>) -> String {
    let taken: Vec<&str> = taken.into_iter().collect();
    if !taken.contains(&kind) {
        return kind.to_owned();
    }
    (2_u32..)
        .map(|n| format!("{kind}-{n}"))
        .find(|name| !taken.contains(&name.as_str()))
        .unwrap_or_else(|| kind.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-hh-launch-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("scratch folder");
        dir
    }

    fn roots(dir: &Path) -> Roots {
        Roots { program: "/opt/redil/redil".into(), state: dir.join("state"), user_home: dir.join("home"), hermes_base: dir.join("hermes-board") }
    }

    fn held(access: at_proto::Access) -> Held {
        Held {
            goal: "3726".into(),
            task: Some("3740".into()),
            terms: GoalTerms { done: at_proto::DoneMeans::Pr, access, back: None, ask: at_proto::AskWhen::AtBack },
            branch: "board/codex-2".into(),
            worktree: "/src/agent-terminal-codex-2".into(),
        }
    }

    fn line(kind: &str, access: at_proto::Access, dir: &Path) -> String {
        let governed = governed(kind, None, None, &held(access), &roots(dir), Path::new("/src/agent-terminal-codex-2")).expect("a known agent");
        crate::runtime::core::hc::agent_line(kind, &governed.launcher.args, None, None, &governed.env)
    }

    /// What every preset's line carries about the goal, whatever the harness.
    const GOAL_ENV: &str = "AT_GUARD_GOAL=3726 AT_GUARD_ACCESS=<access> AT_GUARD_DONE=pr AT_GUARD_BRANCH=board/codex-2 AT_GUARD_WORKTREE=/src/agent-terminal-codex-2 AT_GUARD_TASK=3740";

    fn goal_env(access: &str) -> String {
        GOAL_ENV.replace("<access>", access)
    }

    #[test]
    fn the_launch_line_per_harness_per_preset() {
        use at_proto::Access::{Ask, Branch, Full};
        let dir = scratch("lines");
        let state = |access: &str, kind: &str| format!("{}/state/launch/{access}/{kind}", dir.display());
        let tail = |access: &str| format!("{} AT_GUARD_GRANTS={}/state/guard/3726.json AT_GUARD_LOG={}/state/guard/calls.jsonl", goal_env(access), dir.display(), dir.display());
        let cases = [
            ("claude", Ask, "claude --permission-mode manual --settings", "ask", "claude"),
            ("claude", Branch, "claude --permission-mode acceptEdits --settings", "branch", "claude"),
            ("claude", Full, "claude --permission-mode bypassPermissions --settings", "full", "claude"),
            ("codex", Ask, "codex -a on-request -s workspace-write -c features.hooks=true -c check_for_update_on_startup=false", "ask", "codex"),
            ("codex", Branch, "codex --approve-for-me -c features.hooks=true -c check_for_update_on_startup=false", "branch", "codex"),
            ("codex", Full, "codex -a never -s danger-full-access -c features.hooks=true -c check_for_update_on_startup=false", "full", "codex"),
            ("hermes", Ask, "hermes --tui", "ask", "hermes"),
            ("hermes", Branch, "hermes --tui", "branch", "hermes"),
            ("hermes", Full, "hermes --tui --yolo", "full", "hermes"),
            ("agy", Ask, r#"agy --settings '{"toolPermission":"strict","trustedWorkspaces":["/src/agent-terminal-codex-2"]}'"#, "ask", "agy"),
            ("agy", Branch, r#"agy --mode auto --sandbox --settings '{"trustedWorkspaces":["/src/agent-terminal-codex-2"]}'"#, "branch", "agy"),
            ("agy", Full, r#"agy --dangerously-skip-permissions --settings '{"trustedWorkspaces":["/src/agent-terminal-codex-2"]}'"#, "full", "agy"),
        ];
        for (kind, access, command, word, folder) in cases {
            let own = match kind {
                "codex" => format!("CODEX_HOME={}/codex ", state(word, folder)),
                "hermes" => format!("HERMES_HOME={0}/hermes HERMES_GATEWAY_LOCK_DIR={0}/hermes-locks HERMES_ACCEPT_HOOKS=1 ", state(word, folder)),
                _ => String::new(),
            };
            let settings = match kind {
                "claude" => format!(" {}/claude-settings.json", state(word, folder)),
                _ => String::new(),
            };
            assert_eq!(line(kind, access, &dir), format!("env {own}{} {command}{settings}", tail(word)), "{kind} under {word}");
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_model_and_effort_follow_the_presets_arguments() {
        let dir = scratch("model");
        let model = at_harness::models::Model { provider: Some("anthropic".into()), id: "claude-sonnet-5-5".into() };
        let governed_hermes = governed("hermes", Some(&model), Some("high"), &held(at_proto::Access::Full), &roots(&dir), Path::new("/t")).expect("hermes");
        assert_eq!(
            governed_hermes.launcher.args,
            ["--tui", "--yolo", "--provider", "anthropic", "-m", "claude-sonnet-5-5"],
            "the TUI refuses --reasoning: the effort is in the home's config.yaml"
        );
        governed_hermes.write().expect("written");
        let yaml = fs::read_to_string(dir.join("state/launch/full/hermes-high/hermes/config.yaml")).expect("config");
        assert!(yaml.contains("  reasoning_effort: high\n"), "{yaml}");
        let codex_model = at_harness::models::Model { provider: None, id: "gpt-6.2-sol".into() };
        let governed_codex = governed("codex", Some(&codex_model), Some("xhigh"), &held(at_proto::Access::Branch), &roots(&dir), Path::new("/t")).expect("codex");
        assert_eq!(
            governed_codex.launcher.args,
            ["--approve-for-me", "-c", "features.hooks=true", "-c", "check_for_update_on_startup=false", "--model", "gpt-6.2-sol", "-c", "model_reasoning_effort=\"xhigh\""]
        );
        assert!(governed_none("bash", &dir));
        let _ = fs::remove_dir_all(&dir);
    }

    fn governed_none(kind: &str, dir: &Path) -> bool {
        governed(kind, None, None, &held(at_proto::Access::Ask), &roots(dir), Path::new("/t")).is_none()
    }

    #[test]
    fn a_policy_file_the_host_keeps_is_named_and_one_it_lacks_is_not() {
        let dir = scratch("policy");
        let env_of = |dir: &Path| governed("claude", None, None, &held(at_proto::Access::Ask), &roots(dir), Path::new("/t")).expect("claude").env;
        assert!(!env_of(&dir).iter().any(|(name, _)| name == ENV_POLICY));
        fs::create_dir_all(dir.join("state/guard")).expect("guard folder");
        fs::write(dir.join("state/guard/policy.toml"), "units = []\n").expect("policy");
        assert!(env_of(&dir).iter().any(|(name, value)| name == ENV_POLICY && value.ends_with("/state/guard/policy.toml")));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_goals_lead_works_on_the_goals_branch_beside_its_checkout() {
        assert_eq!(
            goal_tree(Path::new("/home/u/src/agent-terminal"), "3726"),
            Some(("goal-3726".to_owned(), PathBuf::from("/home/u/src/agent-terminal-goal-3726")))
        );
        assert_eq!(goal_tree(Path::new("/"), "3726"), None);
    }

    #[test]
    fn writing_the_files_makes_each_harnesss_home_and_a_second_write_changes_nothing() {
        let dir = scratch("write");
        let home = dir.join("home");
        let board = dir.join("hermes-board");
        fs::create_dir_all(home.join(".codex/sessions")).expect("codex home");
        fs::create_dir_all(home.join(".codex/rules")).expect("rules");
        fs::write(home.join(".codex/auth.json"), "{}").expect("auth");
        fs::write(home.join(".codex/config.toml"), "[features]\nhooks = true\n").expect("config");
        fs::write(home.join(".codex/hooks.json"), "{}").expect("his hooks");
        fs::write(home.join(".codex/rules/default.rules"), "# his\n").expect("his rules");
        fs::create_dir_all(board.join("skills")).expect("skills");
        fs::write(board.join("state.db"), "x").expect("store");
        fs::write(board.join("config.yaml"), "approvals:\n  mode: off\nhooks:\n  subagent_stop:\n    - command: log\n").expect("config");
        let write = |kind: &str| {
            let governed = governed(kind, None, None, &held(at_proto::Access::Branch), &roots(&dir), &dir.join("tree")).expect(kind);
            governed.write().expect("written");
            governed
        };
        write("codex");
        write("hermes");
        let codex = dir.join("state/launch/branch/codex/codex");
        assert_eq!(fs::read_link(codex.join("sessions")).expect("sessions linked"), home.join(".codex/sessions"));
        assert_eq!(fs::read_link(codex.join("auth.json")).expect("login linked"), home.join(".codex/auth.json"));
        assert!(fs::symlink_metadata(codex.join("config.toml")).expect("config").is_file(), "its own copy, not his file");
        let config = fs::read_to_string(codex.join("config.toml")).expect("config");
        assert!(config.starts_with("[features]\nhooks = true\n\n[hooks.state.\""), "{config}");
        assert!(fs::read_to_string(codex.join("hooks.json")).expect("hooks").contains("guard --harness codex"));
        assert_eq!(fs::read_link(codex.join("rules")).expect("his rules linked"), home.join(".codex/rules"));
        assert_eq!(fs::read_to_string(home.join(".codex/hooks.json")).expect("his hooks"), "{}", "his files are not touched");
        let hermes = dir.join("state/launch/branch/hermes/hermes");
        assert_eq!(fs::read_link(hermes.join("skills")).expect("skills linked"), board.join("skills"));
        assert!(!hermes.join("state.db").exists(), "its store is the home's own");
        let yaml = fs::read_to_string(hermes.join("config.yaml")).expect("config");
        assert!(yaml.contains("  mode: smart\n") && yaml.contains("pre_tool_call:") && yaml.contains("subagent_stop:"), "{yaml}");
        assert!(dir.join("state/launch/branch/hermes/hermes-locks").is_dir());
        assert!(dir.join("state/guard").is_dir(), "where the grants and their spent marks go");
        let store = crate::board::hardline::Store::at(dir.join("state/guard"));
        let told = governed("codex", None, None, &held(at_proto::Access::Branch), &roots(&dir), &dir.join("tree")).expect("codex launches").env;
        assert_eq!(
            told.iter().find(|(name, _)| name == ENV_GRANTS).map(|(_, path)| PathBuf::from(path)),
            store.path("3726"),
            "the guard reads the very file the host's answers write"
        );

        let before: Vec<_> = ["hooks.json", "config.toml"].iter().map(|name| fs::metadata(codex.join(name)).and_then(|meta| meta.modified()).expect("mtime")).collect();
        write("codex");
        let after: Vec<_> = ["hooks.json", "config.toml"].iter().map(|name| fs::metadata(codex.join(name)).and_then(|meta| meta.modified()).expect("mtime")).collect();
        assert_eq!(before, after, "the same preset writes the same files once");
        let _ = fs::remove_dir_all(&dir);
    }

    fn git(dir: &Path, args: &[&str]) {
        let ok = Command::new("git").arg("-C").arg(dir).args(args).output().expect("git runs").status.success();
        assert!(ok, "git {args:?}");
    }

    #[test]
    fn a_rewrite_of_codexs_config_keeps_the_trust_of_every_start_folder_still_there() {
        let dir = scratch("codex-trust");
        let base = dir.join("home/.codex");
        fs::create_dir_all(&base).expect("codex home");
        fs::write(base.join("config.toml"), "model = \"m\"\n").expect("config");
        let config = dir.join("state/launch/branch/codex/codex/config.toml");
        let launch = |name: &str| {
            let tree = dir.join(name);
            fs::create_dir_all(&tree).expect("tree");
            governed("codex", None, None, &held(at_proto::Access::Branch), &roots(&dir), &tree).expect("codex").write().expect("written");
            tree
        };
        let trusted = || -> Vec<String> {
            let table: toml::Table = fs::read_to_string(&config).expect("config").parse().expect("toml");
            assert_eq!(table["model"].as_str(), Some("m"), "his config stays");
            table["projects"].as_table().expect("projects").keys().cloned().collect()
        };
        let word = |tree: &Path| tree.to_string_lossy().into_owned();
        let first = launch("goal-1");
        let second = launch("goal-2");
        assert_eq!(trusted(), [word(&first), word(&second)], "an agent just started still finds its folder");
        fs::remove_dir_all(&first).expect("its tree is cleaned up");
        let third = launch("goal-3");
        assert_eq!(trusted(), [word(&second), word(&third)]);
        assert_eq!(fs::read_to_string(base.join("config.toml")).expect("his"), "model = \"m\"\n", "his file is not touched");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn antigravity_on_the_branch_may_read_a_linked_trees_git_folder_beside_its_saved_rules() {
        let dir = scratch("agy-linked");
        let repo = dir.join("repo");
        fs::create_dir_all(&repo).expect("repo");
        git(&repo, &["init", "-q", "-b", "main"]);
        git(&repo, &["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "i"]);
        git(&repo, &["worktree", "add", "-q", "-b", "goal-3726", "../repo-goal-3726"]);
        let tree = dir.join("repo-goal-3726");
        let settings = dir.join("home/.gemini/antigravity-cli/settings.json");
        fs::create_dir_all(settings.parent().expect("folder")).expect("home");
        fs::write(&settings, r#"{"permissions":{"deny":["command(rm)"]}}"#).expect("saved");
        let common = fs::canonicalize(repo.join(".git")).expect("git dir");
        let rules = |access, at: &Path| {
            let args = governed("agy", None, None, &held(access), &roots(&dir), at).expect("agy").launcher.args;
            let inline: serde_json::Value = serde_json::from_str(args.last().expect("settings")).expect("json");
            inline.get("permissions").cloned()
        };
        assert_eq!(
            rules(at_proto::Access::Branch, &tree),
            Some(serde_json::json!({ "allow": [format!("read_file({})", common.display())], "deny": ["command(rm)"] }))
        );
        assert_eq!(rules(at_proto::Access::Branch, &repo), None, "a main checkout holds its own");
        assert_eq!(rules(at_proto::Access::Ask, &tree), None);
        assert_eq!(rules(at_proto::Access::Full, &tree), None);
        assert_eq!(fs::read_to_string(&settings).expect("his"), r#"{"permissions":{"deny":["command(rm)"]}}"#, "his file is only read");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn antigravitys_hook_goes_into_the_tree_and_stays_out_of_git() {
        let dir = scratch("agy");
        let tree = dir.join("tree");
        fs::create_dir_all(&tree).expect("tree");
        git(&tree, &["init", "-q"]);
        let governed = governed("agy", None, None, &held(at_proto::Access::Branch), &roots(&dir), &tree).expect("agy");
        governed.write().expect("written");
        governed.write().expect("written again");
        let hooks = fs::read_to_string(tree.join(".agents/hooks.json")).expect("hook file");
        let value: serde_json::Value = serde_json::from_str(&hooks).expect("json");
        let command = value["redil-guard"]["PreToolUse"][0]["hooks"][0]["command"].as_str();
        assert_eq!(command, Some("/opt/redil/redil guard --harness antigravity"), "{hooks}");
        let exclude = fs::read_to_string(tree.join(".git/info/exclude")).expect("exclude");
        assert_eq!(exclude.lines().filter(|line| *line == "/.agents/hooks.json").count(), 1, "{exclude}");
        let status = Command::new("git").arg("-C").arg(&tree).args(["status", "--porcelain"]).output().expect("git status");
        assert!(String::from_utf8_lossy(&status.stdout).trim().is_empty(), "git sees nothing new: {status:?}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn antigravitys_hook_goes_into_a_folder_outside_git_with_nothing_to_exclude_it_from() {
        let dir = scratch("agy-plain");
        let tree = dir.join("notes");
        fs::create_dir_all(&tree).expect("tree");
        let governed = governed("agy", None, None, &held(at_proto::Access::Branch), &roots(&dir), &tree).expect("agy");
        governed.write().expect("written");
        governed.write().expect("written again");
        assert!(tree.join(".agents/hooks.json").is_file());
        assert!(!tree.join(".git").exists(), "the folder stays outside git");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_hook_file_somebody_else_keeps_is_not_written_over() {
        let dir = scratch("agy-theirs");
        let tree = dir.join("tree");
        fs::create_dir_all(tree.join(".agents")).expect("folder");
        git(&tree, &["init", "-q"]);
        fs::write(tree.join(".agents/hooks.json"), "{\"PreToolUse\": []}\n").expect("theirs");
        let governed = governed("agy", None, None, &held(at_proto::Access::Branch), &roots(&dir), &tree).expect("agy");
        let error = governed.write().expect_err("it is not ours to replace");
        assert!(error.to_string().contains("somebody else's file"), "{error}");
        assert_eq!(fs::read_to_string(tree.join(".agents/hooks.json")).expect("still theirs"), "{\"PreToolUse\": []}\n");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_free_kind_keeps_its_own_name() {
        assert_eq!(free_name("hermes", ["claude"]), "hermes");
    }

    #[test]
    fn a_taken_name_gets_the_lowest_free_number() {
        assert_eq!(free_name("hermes", ["hermes"]), "hermes-2");
        assert_eq!(free_name("hermes", ["hermes", "hermes-2", "hermes-4"]), "hermes-3");
    }

    #[test]
    fn only_registered_kinds_can_start() {
        assert_eq!(find("hermes").map(|launcher| launcher.args), Some(vec!["--tui".to_owned()]));
        assert!(find("bash").is_none());
    }

    #[test]
    fn a_configured_model_and_effort_follow_the_fixed_arguments() {
        let model = at_harness::models::Model { provider: Some("anthropic".into()), id: "claude-sonnet-5-5".into() };
        assert_eq!(
            on_model("hermes", Some(&model), Some("high")).map(|launcher| launcher.args),
            Some(vec!["--tui".into(), "--provider".into(), "anthropic".into(), "-m".into(), "claude-sonnet-5-5".into()]),
            "the TUI refuses --reasoning"
        );
        assert_eq!(
            on_model("claude", None, Some("max")).map(|launcher| launcher.args),
            Some(vec!["--effort".into(), "max".into()])
        );
        assert_eq!(
            on_model("codex", None, Some("medium")).map(|launcher| launcher.args),
            Some(vec!["--approve-for-me".into(), "-c".into(), "model_reasoning_effort=\"medium\"".into()])
        );
        assert_eq!(on_model("hermes", None, None), find("hermes"), "no model or effort, the launcher as it was");
        assert!(on_model("bash", Some(&model), None).is_none());
    }

    #[test]
    fn a_hermes_driver_writes_its_effort_into_its_own_config_yaml() {
        let dir = scratch("driver-effort");
        let board = dir.join("hermes-board");
        fs::create_dir_all(board.join("skills")).expect("skills");
        fs::write(board.join("config.yaml"), "agent:\n  reasoning_effort: low\n  reasoning_overrides:\n    m:\n      effort: max\n").expect("config");
        let ungoverned = hermes_driver_effort("hermes-2", "high", &roots(&dir), &dir.join("tree"));
        ungoverned.write().expect("written");
        let yaml = fs::read_to_string(dir.join("state/launch/driver/hermes-hermes-2/hermes/config.yaml")).expect("config");
        assert_eq!(yaml, "agent:\n  reasoning_effort: high\n  reasoning_overrides: {}\n");

        let governed_driver =
            governed_as("hermes", None, Some("xhigh"), &held(at_proto::Access::Full), &roots(&dir), &dir.join("tree"), Some("hermes-3")).expect("hermes");
        governed_driver.write().expect("written");
        let yaml = fs::read_to_string(dir.join("state/launch/full/hermes-hermes-3/hermes/config.yaml")).expect("config");
        assert!(yaml.contains("  reasoning_effort: xhigh\n") && yaml.contains("  reasoning_overrides: {}\n") && yaml.contains("  mode: smart\n"), "{yaml}");
        let _ = fs::remove_dir_all(&dir);
    }
}
