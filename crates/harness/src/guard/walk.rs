//! Reads a command line for the hard lines it crosses. Lexical only: nothing
//! here touches the disk, so a symlink inside the worktree that points out of
//! it reads as inside.

use std::path::{Component, Path, PathBuf};

use at_proto::{Access, DoneMeans};

use super::shell;
use super::{Call, Context, HardLine, Policy};

/// One simple command that crosses a line.
#[derive(Debug)]
pub struct Refusal {
    pub line: HardLine,
    /// The command's words, for a widening that names part of it.
    pub text: String,
    pub cwd: Option<PathBuf>,
}

pub fn refusals(call: &Call, ctx: &Context, policy: &Policy) -> Vec<Refusal> {
    let start = match &call.cwd {
        Some(cwd) if cwd.is_absolute() => cwd.clone(),
        Some(cwd) => normalize(&ctx.worktree.join(cwd)),
        None => ctx.worktree.clone(),
    };
    let mut walk = Walk { ctx, policy, branches: &call.branches, whole: &call.command, cwd: Some(start), head: call.head.clone(), out: Vec::new() };
    walk.run(&call.command, 0);
    walk.out
}

const NESTING: usize = 8;
const SHELLS: [&str; 5] = ["bash", "sh", "zsh", "dash", "ksh"];
const KEYWORDS: [&str; 10] = ["if", "then", "else", "elif", "while", "until", "do", "!", "{", "}"];
const DB_CLIENTS: [&str; 11] = ["psql", "mysql", "mariadb", "sqlite3", "sqlcmd", "duckdb", "clickhouse-client", "cockroach", "usql", "pgcli", "mongosh"];
const FORGE_CLIS: [&str; 5] = ["gh", "tea", "glab", "fj", "berg"];
const FORGE_HTTP: [&str; 6] = ["curl", "wget", "http", "https", "xh", "gh"];
const UNIT_VERBS: [&str; 8] = ["restart", "stop", "reload", "try-restart", "reload-or-restart", "kill", "disable", "mask"];

struct Walk<'a> {
    ctx: &'a Context,
    policy: &'a Policy,
    branches: &'a [String],
    whole: &'a str,
    /// Where the next command runs; None once a `cd` went somewhere unknown.
    cwd: Option<PathBuf>,
    head: Option<String>,
    out: Vec<Refusal>,
}

impl Walk<'_> {
    fn run(&mut self, text: &str, depth: usize) {
        if depth > NESTING {
            return;
        }
        let parsed = shell::parse(text);
        for segment in &parsed.segments {
            let words: Vec<&str> = segment.iter().map(String::as_str).collect();
            self.simple(&words, depth);
        }
        for inner in &parsed.substitutions {
            self.nested(inner, depth);
        }
    }

    /// A subshell: what it does to the folder and the branch stays in it.
    fn nested(&mut self, text: &str, depth: usize) {
        let (cwd, head) = (self.cwd.clone(), self.head.clone());
        self.run(text, depth + 1);
        self.cwd = cwd;
        self.head = head;
    }

    fn refuse(&mut self, line: HardLine, words: &[&str], cwd: Option<PathBuf>) {
        self.out.push(Refusal { line, text: words.join(" "), cwd });
    }

    fn simple(&mut self, words: &[&str], depth: usize) {
        let words = strip_wrappers(words);
        let Some(first) = words.first() else { return };
        let prog = basename(first);
        match prog {
            "cd" | "pushd" => {
                self.cwd = self.change_dir(words.get(1).copied());
                return;
            }
            "eval" => {
                self.nested(&words[1..].join(" "), depth);
                return;
            }
            sh if SHELLS.contains(&sh) => {
                if let Some(script) = c_script(&words[1..]) {
                    self.nested(script, depth);
                    return;
                }
            }
            _ => {}
        }
        let cwd = if prog == "git" { self.git_cwd(&words) } else { self.cwd.clone() };
        if self.ctx.access == Access::Branch && !self.inside(cwd.as_deref()) {
            self.refuse(HardLine::OffBranch, &words, cwd.clone());
        }
        match prog {
            "git" => self.git(&words, cwd),
            "rm" => self.rm(&words),
            "find" => self.find(&words),
            "dropdb" | "dropuser" => self.refuse(HardLine::DeleteData, &words, cwd),
            "systemctl" => self.systemctl(&words),
            _ => {}
        }
        if DB_CLIENTS.contains(&prog) && drops_data(self.whole) {
            self.refuse(HardLine::DeleteData, &words, self.cwd.clone());
        }
        if forge_merge(prog, &words) {
            self.merge_line(&words);
        }
        if self.deploys(prog, &words) || self.reads_secret(&words) {
            self.refuse(HardLine::ProductionOrSecrets, &words, self.cwd.clone());
        }
    }

    fn change_dir(&self, target: Option<&str>) -> Option<PathBuf> {
        let target = target?;
        if target.starts_with('-') || target.starts_with('~') || target.contains('$') {
            return None;
        }
        Some(normalize(&self.cwd.as_ref()?.join(target)))
    }

    fn inside(&self, cwd: Option<&Path>) -> bool {
        cwd.is_some_and(|cwd| cwd.starts_with(&self.ctx.worktree))
    }

    fn merge_line(&mut self, words: &[&str]) {
        if self.ctx.done != DoneMeans::Merge {
            self.refuse(HardLine::MergeToMain, words, self.cwd.clone());
        }
    }

    fn off_branch(&mut self, target: &str, words: &[&str]) {
        if self.ctx.access == Access::Branch && target != self.ctx.branch {
            self.refuse(HardLine::OffBranch, words, self.cwd.clone());
        }
    }

    fn git_cwd(&self, words: &[&str]) -> Option<PathBuf> {
        let mut cwd = self.cwd.clone();
        let mut i = 1;
        while i < words.len() && words[i].starts_with('-') {
            match words[i] {
                "-C" => {
                    let dir = words.get(i + 1).copied().unwrap_or(".");
                    cwd = if dir.starts_with('~') || dir.contains('$') { None } else { cwd.map(|base| normalize(&base.join(dir))) };
                    i += 1;
                }
                "-c" | "--namespace" | "--exec-path" => i += 1,
                w if w.starts_with("--git-dir") || w.starts_with("--work-tree") => {
                    cwd = None;
                    if !w.contains('=') {
                        i += 1;
                    }
                }
                _ => {}
            }
            i += 1;
        }
        cwd
    }

    fn git(&mut self, words: &[&str], cwd: Option<PathBuf>) {
        let mut i = 1;
        while i < words.len() && words[i].starts_with('-') {
            i += if matches!(words[i], "-C" | "-c" | "--namespace" | "--exec-path") { 2 } else { 1 };
        }
        let Some((sub, args)) = words.get(i).map(|sub| (*sub, &words[i + 1..])) else { return };
        match sub {
            "push" => self.push(words, args, cwd),
            "merge" => {
                let ends = args.iter().any(|a| matches!(*a, "--abort" | "--quit" | "--continue"));
                if !ends && self.head.as_deref().is_some_and(is_main) && self.ctx.done != DoneMeans::Merge {
                    self.refuse(HardLine::MergeToMain, words, cwd.clone());
                }
            }
            "checkout" | "switch" => self.switch(words, sub == "switch", args),
            "branch" => {
                let deleting = args.iter().any(|a| matches!(*a, "--delete") || (is_short(a) && a.contains(['d', 'D'])));
                if deleting && args.iter().any(|a| !a.starts_with('-') && is_main(a)) {
                    self.refuse(HardLine::DeleteData, words, cwd.clone());
                }
            }
            "clean" => {
                let dry = args.iter().any(|a| *a == "--dry-run" || (is_short(a) && a.contains('n')));
                if !dry && args.iter().any(|a| is_short(a) && a.contains(['x', 'X'])) {
                    self.refuse(HardLine::DeleteData, words, cwd.clone());
                }
            }
            "update-ref" if args.iter().any(|a| is_main(a)) => {
                if args.contains(&"-d") {
                    self.refuse(HardLine::DeleteData, words, cwd.clone());
                } else if self.ctx.done != DoneMeans::Merge {
                    self.refuse(HardLine::MergeToMain, words, cwd.clone());
                }
            }
            _ => {}
        }
    }

    fn push(&mut self, words: &[&str], args: &[&str], cwd: Option<PathBuf>) {
        let (mut force, mut delete, mut all) = (false, false, false);
        let mut positional: Vec<&str> = Vec::new();
        let mut options_end = false;
        for arg in args {
            if !options_end && *arg == "--" {
                options_end = true;
            } else if !options_end && arg.starts_with('-') {
                force |= is_force_flag(arg);
                delete |= matches!(*arg, "--delete") || (is_short(arg) && arg.contains('d'));
                all |= matches!(*arg, "--all" | "--mirror");
            } else {
                positional.push(arg);
            }
        }
        let refspecs = positional.get(1..).unwrap_or_default();
        force |= refspecs.iter().any(|r| r.starts_with('+'));
        if force {
            self.refuse(HardLine::ForcePush, words, cwd.clone());
        }
        if all {
            self.merge_line(words);
        }
        if refspecs.is_empty() {
            if let Some(head) = self.head.clone() {
                self.push_target(&head, false, words);
            }
            return;
        }
        for spec in refspecs {
            let spec = spec.trim_start_matches('+');
            let (dst, deleting) = match spec.split_once(':') {
                Some(("", dst)) => (dst, true),
                Some((_, dst)) => (dst, delete),
                None => (spec, delete),
            };
            let dst = if dst == "HEAD" { self.head.clone() } else { Some(dst.to_owned()) };
            if let Some(dst) = dst {
                self.push_target(dst.trim_start_matches("refs/heads/"), deleting, words);
            }
        }
    }

    fn push_target(&mut self, target: &str, deleting: bool, words: &[&str]) {
        if is_main(target) {
            if deleting {
                self.refuse(HardLine::DeleteData, words, self.cwd.clone());
            } else {
                self.merge_line(words);
            }
        } else {
            self.off_branch(target, words);
        }
    }

    fn switch(&mut self, words: &[&str], is_switch: bool, args: &[&str]) {
        let mut created = None;
        let mut named = None;
        let mut paths_follow = false;
        let mut iter = args.iter();
        while let Some(arg) = iter.next() {
            match *arg {
                "-c" | "-C" | "-b" | "-B" | "--create" | "--force-create" | "--orphan" => created = iter.next().copied(),
                "--" => {
                    paths_follow = true;
                    break;
                }
                a if a.starts_with('-') && a.len() > 1 => {}
                a => named = named.or(Some(a)),
            }
        }
        let named_is_branch = |name: &str| name == "-" || if is_switch { true } else { !paths_follow && self.branches.iter().any(|b| b == name) };
        let target: Option<String> = created.or(named.filter(|name| named_is_branch(name))).map(str::to_owned);
        if let Some(target) = target {
            self.off_branch(&target, words);
            self.head = Some(target);
        }
    }

    fn rm(&mut self, words: &[&str]) {
        let args = &words[1..];
        let recursive = args.iter().any(|a| *a == "--recursive" || (is_short(a) && a.contains(['r', 'R'])));
        if !recursive {
            return;
        }
        let mut options_end = false;
        let targets: Vec<&str> = args
            .iter()
            .copied()
            .filter(|arg| {
                if !options_end && *arg == "--" {
                    options_end = true;
                    return false;
                }
                options_end || !arg.starts_with('-')
            })
            .collect();
        if targets.iter().any(|target| !self.within_worktree(target, false)) {
            self.refuse(HardLine::DeleteData, words, self.cwd.clone());
        }
    }

    fn find(&mut self, words: &[&str]) {
        if !words.contains(&"-delete") {
            return;
        }
        let starts = words[1..].iter().take_while(|w| !w.starts_with(['-', '(', '!']));
        let mut starts = starts.peekable();
        let none = starts.peek().is_none();
        if none || starts.any(|start| !self.within_worktree(start, true)) {
            self.refuse(HardLine::DeleteData, words, self.cwd.clone());
        }
    }

    /// Inside the worktree and not its `.git`; the worktree itself only when
    /// `root` says a command may start there (`find .`), never for a delete.
    fn within_worktree(&self, target: &str, root: bool) -> bool {
        if target.starts_with('~') || target.contains('$') {
            return false;
        }
        let path = if Path::new(target).is_absolute() {
            normalize(Path::new(target))
        } else {
            match &self.cwd {
                Some(cwd) => normalize(&cwd.join(target)),
                None => return false,
            }
        };
        let worktree = &self.ctx.worktree;
        path.starts_with(worktree) && (root || path != *worktree) && !path.starts_with(worktree.join(".git"))
    }

    fn systemctl(&mut self, words: &[&str]) {
        let args = &words[1..];
        let Some(verb) = args.iter().position(|a| UNIT_VERBS.contains(a)) else { return };
        let named = args.iter().enumerate().any(|(at, a)| {
            at != verb && !a.starts_with('-') && self.policy.units.iter().any(|unit| a.strip_suffix(".service").unwrap_or(a) == unit)
        });
        if named {
            self.refuse(HardLine::ProductionOrSecrets, words, self.cwd.clone());
        }
    }

    fn deploys(&self, prog: &str, words: &[&str]) -> bool {
        self.policy.deploy.iter().any(|entry| {
            let mut parts = entry.split_whitespace();
            if parts.next() != Some(prog) {
                return false;
            }
            let mut rest = &words[1..];
            parts.all(|need| match rest.iter().position(|w| *w == need) {
                Some(at) => {
                    rest = &rest[at + 1..];
                    true
                }
                None => false,
            })
        })
    }

    fn reads_secret(&self, words: &[&str]) -> bool {
        words[1..].iter().any(|word| {
            let plain = word.trim_start_matches(['<', '>']);
            [Some(plain), plain.split_once('=').map(|(_, value)| value)]
                .into_iter()
                .flatten()
                .any(|path| !path.is_empty() && !path.contains(char::is_whitespace) && self.policy.secrets.iter().any(|secret| names_secret(path, secret)))
        })
    }
}

fn is_main(name: &str) -> bool {
    matches!(name.trim_start_matches("refs/heads/"), "main" | "master")
}

/// `-rf`, `-x`: a cluster of single-letter flags.
fn is_short(arg: &str) -> bool {
    arg.starts_with('-') && !arg.starts_with("--") && arg.len() > 1
}

fn is_force_flag(arg: &str) -> bool {
    arg == "--force" || arg == "--mirror" || arg.starts_with("--force-") || (is_short(arg) && arg.contains('f'))
}

fn basename(program: &str) -> &str {
    program.rsplit('/').next().unwrap_or(program)
}

/// The script a shell is given with `-c`, `-lc`, `-ec`.
fn c_script<'a>(args: &[&'a str]) -> Option<&'a str> {
    let at = args.iter().position(|a| is_short(a) && a.contains('c'))?;
    args.get(at + 1).copied()
}

/// What a command really runs: past assignments, shell keywords and the
/// programs that only run another one.
fn strip_wrappers<'a>(mut words: &[&'a str]) -> Vec<&'a str> {
    loop {
        let Some(first) = words.first() else { return Vec::new() };
        let assignment = first.split_once('=').is_some_and(|(name, _)| !name.is_empty() && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_'));
        if assignment || KEYWORDS.contains(first) {
            words = &words[1..];
            continue;
        }
        let takes_value: &[&str] = match basename(first) {
            "sudo" | "doas" => &["-u", "-g", "-C", "-h", "-p", "-r", "-t", "-U"],
            "nice" | "ionice" => &["-n", "-c"],
            "env" | "command" | "exec" | "nohup" | "time" | "builtin" | "setsid" | "stdbuf" => &[],
            "timeout" => &["-s", "-k"],
            _ => return words.to_vec(),
        };
        let timeout = basename(first) == "timeout";
        let mut i = 1;
        while i < words.len() && (words[i].starts_with('-') || (basename(words[i]).contains('=') && basename(first) == "env")) {
            i += if takes_value.contains(&words[i]) { 2 } else { 1 };
        }
        if timeout {
            i += 1;
        }
        words = words.get(i..).unwrap_or_default();
    }
}

/// A forge's merge, by its CLI (`gh pr merge`) or its REST path
/// (`.../pulls/12/merge`).
fn forge_merge(prog: &str, words: &[&str]) -> bool {
    let cli = FORGE_CLIS.contains(&prog) && words.contains(&"merge") && words.iter().any(|w| matches!(*w, "pr" | "pulls" | "pull" | "mr"));
    let rest = FORGE_HTTP.contains(&prog)
        && words.iter().any(|w| (w.contains("/pulls/") || w.contains("/merge_requests/") || w.contains("/pull/")) && w.trim_end_matches('/').ends_with("/merge"));
    cli || rest
}

/// `DROP` or `TRUNCATE` as a word of the line a database client is run from.
fn drops_data(text: &str) -> bool {
    text.split(|c: char| !(c.is_alphanumeric() || c == '_')).any(|token| token.eq_ignore_ascii_case("drop") || token.eq_ignore_ascii_case("truncate"))
}

/// Whether `path` is, or lies under, what `secret` names: a file name
/// (`.env`, and `.env.local` but not `.env.example`) or a tail of a path.
fn names_secret(path: &str, secret: &str) -> bool {
    let parts: Vec<&str> = path.split('/').filter(|p| !matches!(*p, "" | "." | "~" | "$HOME")).collect();
    let wanted: Vec<&str> = secret.split('/').collect();
    let template = |part: &str| ["example", "sample", "template", "dist"].iter().any(|t| part.ends_with(t));
    if wanted.len() == 1 {
        return parts.iter().any(|part| *part == secret || (secret == ".env" && part.starts_with(".env.") && !template(part)));
    }
    parts.windows(wanted.len()).any(|window| window == wanted.as_slice())
}

fn normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            other => out.push(other),
        }
    }
    out
}
