//! How a harness starts under a goal's access preset (goal #3726, decision 76):
//! the arguments and environment of its launch line, and the files that line
//! points at. The adapter only says what its own harness takes; the host
//! writes the files ([`Launch::files`]) and types the line.
//!
//! Every file depends on the preset and the harness, never on the goal: what
//! names the goal is the environment ([`Context::env`]), which the guard
//! reads. So one folder per preset serves every goal, and writing it twice
//! changes nothing. The one thing that gathers there is which start folders
//! are trusted ([`Merge::Trusting`]).

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use at_proto::Access;

use crate::guard::Context;

/// Everything an adapter may name in a launch, decided by the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Guard {
    /// The host's own executable: `redil guard --harness <kind>` is the hook.
    pub program: PathBuf,
    /// Where this harness's files for this preset live, outside every repo.
    pub dir: PathBuf,
    /// The folder the harness's own home is under (`~/.codex`).
    pub user_home: PathBuf,
    /// The Hermes home a preset home is made from: the board's own when the
    /// host has one, else Miguel's.
    pub hermes_base: PathBuf,
    /// The folder the agent starts in. A harness that only reads a hook from
    /// the project writes it there ([`Launch::in_tree`]).
    pub tree: PathBuf,
    /// The repository's git folder when `tree` is a linked worktree, whose
    /// `.git` is only a file pointing at it. A harness whose sandbox shows
    /// nothing but its own folders has to be shown it, or git finds no
    /// repository.
    pub git_dir: Option<PathBuf>,
    /// What [`Adapter::settings_file`](crate::Adapter::settings_file) holds
    /// now; None when the harness names none or it does not read.
    pub saved_settings: Option<String>,
}

impl Guard {
    /// The hook's command line for `kind`, quoted for a shell.
    pub fn hook(&self, kind: &str) -> String {
        format!("{} guard --harness {kind}", shell_word(&self.program.to_string_lossy()))
    }
}

/// What a launch under a preset adds to the harness's fixed line.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Launch {
    /// The harness's arguments, replacing [`Adapter::launch_args`](crate::Adapter::launch_args).
    pub args: Vec<String>,
    /// The harness's own environment; the guard's ([`Context::env`]) is the host's to add.
    pub env: Vec<(String, String)>,
    /// Files outside the repo, written before the line is typed.
    pub files: Vec<File>,
    /// Files the harness only reads from the project: written into the folder
    /// it starts in and kept out of git (`.git/info/exclude`), never committed.
    pub in_tree: Vec<TreeFile>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct File {
    pub path: PathBuf,
    pub body: Body,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Body {
    /// An empty folder.
    Folder,
    Text(String),
    /// What the harness's own file says now, with the preset's part put in.
    /// A base that does not exist reads as empty.
    Derived { base: PathBuf, merge: Merge },
    /// `path` is a folder holding a link to each entry of `base` that `names`
    /// allows, so the harness finds its login, skills and history where it
    /// looks and the preset only replaces what it must.
    Links { base: PathBuf, names: Names },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Names {
    Only(Vec<String>),
    Except(Vec<String>),
}

impl Names {
    pub fn allows(&self, name: &str) -> bool {
        match self {
            Self::Only(names) => names.iter().any(|only| only == name),
            Self::Except(names) => !names.iter().any(|except| except == name),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Merge {
    /// The base, then these lines. TOML tables are unique by name, so a table
    /// added at the end never clashes with the person's own.
    Append(String),
    /// The base with these edits to a YAML file's blocks.
    Yaml(Vec<YamlEdit>),
    /// A TOML config that keeps folder trust as `[projects."<folder>"]`, as
    /// Codex's does: the base, then `append`, then each of `folders` marked
    /// trusted, unless the file already says something about that folder.
    Trusting { append: String, folders: BTreeSet<PathBuf> },
}

impl Merge {
    pub fn apply(&self, base: &str) -> String {
        match self {
            Self::Append(text) => {
                let mut out = base.to_owned();
                if !out.is_empty() && !out.ends_with('\n') {
                    out.push('\n');
                }
                if !out.is_empty() {
                    out.push('\n');
                }
                out.push_str(text);
                out
            }
            Self::Yaml(edits) => edits.iter().fold(base.to_owned(), |text, edit| edit.apply(&text)),
            Self::Trusting { append, folders } => folders.iter().fold(Self::Append(append.clone()).apply(base), |text, folder| trust(text, folder)),
        }
    }

    /// This merge, also keeping the folders an earlier one trusted in the file
    /// as it is `now`, those `exists` still finds. The file is written again
    /// for every agent of the preset, and one just started must still find its
    /// folder in it. Only what follows `append` is ours to keep: what comes
    /// before it is the person's, read afresh, so trust they withdraw goes.
    pub fn keeping(&self, now: &str, exists: impl Fn(&Path) -> bool) -> Self {
        let mut merge = self.clone();
        if let Self::Trusting { append, folders } = &mut merge {
            let ours = now.split_once(append.as_str()).map_or("", |(_, ours)| ours);
            folders.extend(trusted_folders(ours).into_iter().filter(|folder| exists(folder)));
        }
        merge
    }
}

fn trusted_folders(config: &str) -> Vec<PathBuf> {
    let Ok(table) = config.parse::<toml::Table>() else { return Vec::new() };
    let Some(projects) = table.get("projects").and_then(toml::Value::as_table) else { return Vec::new() };
    projects
        .iter()
        .filter(|(_, project)| project.get("trust_level").and_then(toml::Value::as_str) == Some("trusted"))
        .map(|(folder, _)| PathBuf::from(folder))
        .collect()
}

/// `config` with `folder` trusted. A config that already defines the folder,
/// in any form, is left as it is: a second table would not parse, and what
/// the person said about it stands.
fn trust(config: String, folder: &Path) -> String {
    let key = toml::Value::String(folder.to_string_lossy().into_owned()).to_string();
    let with = Merge::Append(format!("[projects.{key}]\ntrust_level = \"trusted\"\n")).apply(&config);
    if with.parse::<toml::Table>().is_ok() {
        with
    } else {
        config
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TreeFile {
    /// Relative to the folder the agent starts in.
    pub rel: PathBuf,
    pub text: String,
}

/// One edit to a block of a YAML file whose blocks indent by two spaces, as
/// Hermes's `config.yaml` does.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct YamlEdit {
    /// The top-level key: `approvals`.
    pub top: String,
    /// The key under it: `mode`.
    pub key: String,
    /// The lines that go under `top`, written at two spaces (`  mode: manual`),
    /// or under `key` at four when `replace` is false.
    pub lines: Vec<String>,
    /// Replace what `key` holds (and its nested lines), rather than adding
    /// `lines` to the list it already has.
    pub replace: bool,
}

impl YamlEdit {
    pub fn apply(&self, base: &str) -> String {
        let mut lines: Vec<String> = base.lines().map(str::to_owned).collect();
        let header = format!("{}:", self.top);
        let at = lines.iter().position(|line| line.strip_prefix(header.as_str()).is_some_and(|rest| rest.is_empty() || rest.starts_with(' ')));
        let Some(at) = at else {
            let mut out = base.to_owned();
            if !out.is_empty() && !out.ends_with('\n') {
                out.push('\n');
            }
            out.push_str(&header);
            out.push('\n');
            if !self.replace {
                out.push_str(&format!("  {}:\n", self.key));
            }
            for line in &self.lines {
                out.push_str(line);
                out.push('\n');
            }
            return out;
        };
        // `approvals: {}` and the like: the inline value goes, the block is ours.
        lines[at] = header;
        let end = lines[at + 1..]
            .iter()
            .position(|line| !line.is_empty() && !line.starts_with(' ') && !line.starts_with('#'))
            .map_or(lines.len(), |offset| at + 1 + offset);
        let key_line = format!("  {}:", self.key);
        let found = lines[at + 1..end].iter().position(|line| line.starts_with(&key_line) && is_key_end(line, &key_line)).map(|p| at + 1 + p);
        if self.replace {
            let mut at_insert = at + 1;
            if let Some(found) = found {
                let nested_end = lines[found + 1..end].iter().position(|line| !line.is_empty() && !line.starts_with("   ")).map_or(end, |p| found + 1 + p);
                lines.drain(found..nested_end);
                at_insert = found;
            }
            lines.splice(at_insert..at_insert, self.lines.clone());
        } else if let Some(found) = found {
            lines[found] = key_line;
            lines.splice(found + 1..found + 1, self.lines.clone());
        } else {
            let mut added = vec![key_line];
            added.extend(self.lines.clone());
            lines.splice(at + 1..at + 1, added);
        }
        let mut out = lines.join("\n");
        out.push('\n');
        out
    }
}

/// `  mode: x` matches key `  mode:`; `  model: x` does not match `  mod:`.
fn is_key_end(line: &str, key_line: &str) -> bool {
    line.len() == key_line.len() || line[key_line.len()..].starts_with([' ', '#'])
}


pub fn access_word(access: Access) -> &'static str {
    match access {
        Access::Ask => "ask",
        Access::Branch => "branch",
        Access::Full => "full",
    }
}

impl Context {
    /// The environment the guard reads this context back from.
    pub fn env(&self) -> Vec<(String, String)> {
        use crate::guard::{ENV_ACCESS, ENV_BRANCH, ENV_DONE, ENV_GOAL, ENV_TASK, ENV_WORKTREE};
        let mut env = vec![
            (ENV_GOAL.to_owned(), self.goal.clone()),
            (ENV_ACCESS.to_owned(), access_word(self.access).to_owned()),
            (ENV_DONE.to_owned(), done_word(self.done).to_owned()),
            (ENV_BRANCH.to_owned(), self.branch.clone()),
            (ENV_WORKTREE.to_owned(), self.worktree.to_string_lossy().into_owned()),
        ];
        if let Some(task) = &self.task {
            env.push((ENV_TASK.to_owned(), task.clone()));
        }
        env
    }
}

fn done_word(done: at_proto::DoneMeans) -> &'static str {
    match done {
        at_proto::DoneMeans::Merge => "merge",
        at_proto::DoneMeans::Pr => "pr",
        at_proto::DoneMeans::Draft => "draft",
        at_proto::DoneMeans::Report => "report",
    }
}

/// A word a POSIX shell reads back as itself.
pub fn shell_word(word: &str) -> String {
    let plain = !word.is_empty() && word.chars().all(|c| c.is_ascii_alphanumeric() || "-_./:=@%+,".contains(c));
    if plain {
        word.to_owned()
    } else {
        format!("'{}'", word.replace('\'', "'\\''"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn edit(top: &str, key: &str, lines: &[&str], replace: bool) -> YamlEdit {
        YamlEdit { top: top.into(), key: key.into(), lines: lines.iter().map(|l| (*l).to_owned()).collect(), replace }
    }

    #[test]
    fn a_missing_block_is_added_at_the_end() {
        let out = edit("approvals", "mode", &["  mode: manual"], true).apply("model:\n  default: x\n");
        assert_eq!(out, "model:\n  default: x\napprovals:\n  mode: manual\n");
    }

    #[test]
    fn a_key_in_the_block_is_replaced_and_its_siblings_stay() {
        let base = "approvals:\n  destructive_slash_confirm: false\n  mode: smart\n  deny:\n    - a\n  other: 1\nhooks:\n  x: 1\n";
        let out = edit("approvals", "mode", &["  mode: manual"], true).apply(base);
        assert_eq!(out, "approvals:\n  destructive_slash_confirm: false\n  mode: manual\n  deny:\n    - a\n  other: 1\nhooks:\n  x: 1\n");
        let out = edit("approvals", "deny", &["  deny:", "    - 'git push*'"], true).apply(base);
        assert_eq!(out, "approvals:\n  destructive_slash_confirm: false\n  mode: smart\n  deny:\n    - 'git push*'\n  other: 1\nhooks:\n  x: 1\n");
    }

    #[test]
    fn a_key_that_only_starts_with_ours_is_left_alone() {
        let out = edit("approvals", "mod", &["  mod: 1"], true).apply("approvals:\n  mode: smart\n");
        assert_eq!(out, "approvals:\n  mod: 1\n  mode: smart\n");
    }

    #[test]
    fn list_items_join_the_ones_the_person_has() {
        let base = "hooks:\n  pre_tool_call:\n    - command: mine\n  subagent_stop:\n    - command: log\nmodel: x\n";
        let out = edit("hooks", "pre_tool_call", &["    - command: ours"], false).apply(base);
        assert_eq!(out, "hooks:\n  pre_tool_call:\n    - command: ours\n    - command: mine\n  subagent_stop:\n    - command: log\nmodel: x\n");
        let none = edit("hooks", "pre_tool_call", &["    - command: ours"], false).apply("hooks:\n  subagent_stop:\n    - command: log\n");
        assert_eq!(none, "hooks:\n  pre_tool_call:\n    - command: ours\n  subagent_stop:\n    - command: log\n");
    }

    #[test]
    fn an_inline_value_gives_way_to_the_block() {
        let out = edit("hooks", "pre_tool_call", &["    - command: ours"], false).apply("hooks: {}\nmodel: x\n");
        assert_eq!(out, "hooks:\n  pre_tool_call:\n    - command: ours\nmodel: x\n");
    }

    #[test]
    fn applying_an_edit_twice_changes_nothing_more() {
        let once = edit("approvals", "deny", &["  deny:", "    - 'a'"], true).apply("approvals:\n  mode: smart\n");
        assert_eq!(edit("approvals", "deny", &["  deny:", "    - 'a'"], true).apply(&once), once);
    }

    #[test]
    fn appended_text_follows_a_blank_line() {
        assert_eq!(Merge::Append("[x]\n".into()).apply("a = 1\n"), "a = 1\n\n[x]\n");
        assert_eq!(Merge::Append("[x]\n".into()).apply(""), "[x]\n");
    }

    fn trusting(folders: &[&str]) -> Merge {
        Merge::Trusting { append: "[x]\n".into(), folders: folders.iter().map(PathBuf::from).collect() }
    }

    #[test]
    fn a_trusted_folder_gets_a_projects_table_of_its_own() {
        let out = trusting(&["/src/a.b \"c\""]).apply("model = \"m\"\n");
        let table: toml::Table = out.parse().expect("toml");
        assert_eq!(table["projects"]["/src/a.b \"c\""]["trust_level"].as_str(), Some("trusted"), "{out}");
        assert!(out.starts_with("model = \"m\"\n\n[x]\n"), "{out}");
    }

    #[test]
    fn a_folder_the_person_already_decided_on_is_left_as_they_said() {
        for base in ["[projects.\"/src/a\"]\ntrust_level = \"untrusted\"\n", "projects = { \"/src/a\" = { trust_level = \"untrusted\" } }\n"] {
            let out = trusting(&["/src/a"]).apply(base);
            assert_eq!(out, Merge::Append("[x]\n".into()).apply(base), "{base}");
        }
        let kept = trusting(&["/src/b"]).apply("[projects.\"/src/a\"]\ntrust_level = \"trusted\"\n");
        let table: toml::Table = kept.parse().expect("toml");
        assert_eq!(table["projects"].as_table().map(toml::Table::len), Some(2), "{kept}");
    }

    #[test]
    fn a_rewrite_keeps_the_folders_still_there_and_changes_nothing_the_second_time() {
        let first = trusting(&["/src/a"]).apply("");
        let gone = trusting(&["/src/gone"]).keeping(&first, |_| true).apply("");
        let next = trusting(&["/src/b"]).keeping(&gone, |folder| folder != Path::new("/src/gone")).apply("");
        assert_eq!(trusted_folders(&next), [PathBuf::from("/src/a"), PathBuf::from("/src/b")]);
        assert_eq!(trusting(&["/src/a"]).keeping(&next, |_| true).apply(""), next);
    }

    #[test]
    fn trust_the_person_withdraws_from_their_file_is_not_kept() {
        let before = trusting(&["/src/b"]).apply("[projects.\"/src/theirs\"]\ntrust_level = \"trusted\"\n");
        assert_eq!(trusting(&["/src/b"]).keeping(&before, |_| true).apply(""), trusting(&["/src/b"]).apply(""));
    }

    #[test]
    fn names_filter_what_is_linked() {
        assert!(Names::Only(vec!["auth.json".into()]).allows("auth.json"));
        assert!(!Names::Only(vec!["auth.json".into()]).allows("state.db"));
        assert!(!Names::Except(vec!["config.toml".into()]).allows("config.toml"));
        assert!(Names::Except(vec!["config.toml".into()]).allows("sessions"));
    }

    #[test]
    fn a_contexts_environment_reads_back_as_the_same_context() {
        let ctx = Context {
            goal: "3726".into(),
            task: Some("3740".into()),
            access: Access::Branch,
            done: at_proto::DoneMeans::Pr,
            branch: "goal-3726".into(),
            worktree: "/src/x-goal-3726".into(),
        };
        let env = ctx.env();
        let get = |name: &str| env.iter().find(|(key, _)| key == name).map(|(_, value)| value.clone());
        assert_eq!(Context::from_env(get), Ok(Some(ctx.clone())));
        let lead = Context { task: None, ..ctx };
        let env = lead.env();
        let get = |name: &str| env.iter().find(|(key, _)| key == name).map(|(_, value)| value.clone());
        assert_eq!(Context::from_env(get), Ok(Some(lead)));
    }

    #[test]
    fn the_hook_line_quotes_a_program_path() {
        let guard = Guard { program: "/opt/my tools/redil".into(), dir: "/d".into(), user_home: "/h".into(), hermes_base: "/h/.hermes".into(), tree: "/t".into(), git_dir: None, saved_settings: None };
        assert_eq!(guard.hook("codex"), "'/opt/my tools/redil' guard --harness codex");
    }
}
