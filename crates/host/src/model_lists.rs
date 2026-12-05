//! The models each harness lists, read at the edge: a file, a command or an
//! SDK session, each with a timeout, in the user's home. Codex and
//! Antigravity take seconds to answer, so a list is kept and served from
//! memory; a stale one is served while a task reads it again, and only the
//! first read of a harness ever waits (`docs/architecture/HARNESSES.md`, Models).

use std::collections::HashMap;
use std::path::Path;
use std::process::Stdio;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use at_harness::models::{Catalog, ModelsError, ModelsRead, ParseAnswer};
use at_harness::Adapter;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;

/// How long a list that was read is served before it is read again.
const FRESH: Duration = Duration::from_secs(10 * 60);
/// A read that failed is tried again sooner: the harness may only have been
/// signed out.
const FRESH_AFTER_FAILURE: Duration = Duration::from_secs(60);

type Listed = Result<Catalog, ModelsError>;

struct Entry {
    read_at: Instant,
    listed: Listed,
    reading: bool,
}

impl Entry {
    fn fresh(&self) -> bool {
        let keep = if self.listed.is_ok() { FRESH } else { FRESH_AFTER_FAILURE };
        self.read_at.elapsed() < keep
    }
}

/// One list per harness, shared by every session this host serves.
#[derive(Default)]
pub struct ModelLists {
    entries: Mutex<HashMap<&'static str, Entry>>,
}

impl ModelLists {
    /// Lists that are already read, for a test that must not run a harness.
    #[cfg(test)]
    pub(crate) fn seeded(lists: Vec<(&'static str, Listed)>) -> Arc<Self> {
        let entries = lists.into_iter().map(|(agent, listed)| (agent, Entry { read_at: Instant::now(), listed, reading: false })).collect();
        Arc::new(Self { entries: Mutex::new(entries) })
    }

    /// The harness's models: the kept list while it is fresh, the stale one
    /// while a task reads it again, else a read the caller waits for.
    pub async fn listed(self: &Arc<Self>, adapter: &'static dyn Adapter, home: &Path) -> Listed {
        let agent = adapter.agent();
        let stale = {
            let mut entries = self.entries.lock().unwrap_or_else(PoisonError::into_inner);
            match entries.get_mut(agent) {
                Some(entry) if entry.fresh() => return entry.listed.clone(),
                Some(entry) if entry.reading => return entry.listed.clone(),
                Some(entry) => {
                    entry.reading = true;
                    Some(entry.listed.clone())
                }
                None => None,
            }
        };
        match stale {
            Some(stale) => {
                let lists = self.clone();
                let home = home.to_path_buf();
                tokio::spawn(async move {
                    drop(lists.read(adapter, &home).await);
                });
                stale
            }
            None => self.read(adapter, home).await,
        }
    }

    async fn read(&self, adapter: &dyn Adapter, home: &Path) -> Listed {
        let listed = read(adapter.models_read(), home).await;
        self.entries
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(adapter.agent(), Entry { read_at: Instant::now(), listed: listed.clone(), reading: false });
        listed
    }
}

/// How long a harness has to answer.
const TIMEOUT: Duration = Duration::from_secs(30);

/// One harness's models, read from where its adapter says they are.
pub async fn read(source: ModelsRead, home: &Path) -> Listed {
    match source {
        ModelsRead::NotListed(why) => Err(ModelsError::NotListed(why)),
        ModelsRead::File { path, parse } => {
            let file = home.join(path);
            let text = tokio::fs::read_to_string(&file)
                .await
                .map_err(|error| ModelsError::Unreadable(format!("reading {}: {error}", file.display())))?;
            parse(&text).map_err(|why| ModelsError::Unreadable(format!("{}: {why}", file.display())))
        }
        ModelsRead::Command { argv, parse } => {
            let (program, args) = argv.split_first().ok_or_else(|| ModelsError::Unreadable("no command to run".to_owned()))?;
            let mut command = Command::new(program);
            command.args(args).current_dir(home);
            let out = crate::commands::output(&mut command, TIMEOUT)
                .await
                .map_err(|error| ModelsError::Unreadable(format!("`{}`: {error:#}", argv.join(" "))))?;
            parse(&out).map_err(|why| ModelsError::Unreadable(format!("`{}`: {why}", argv.join(" "))))
        }
        ModelsRead::Session { argv, request, parse } => {
            let named = argv.join(" ");
            session(argv, request, parse, home).await.map_err(|why| ModelsError::Unreadable(format!("`{named}`: {why}")))
        }
    }
}

/// `request` on the stdin of `argv`, and the answer `parse` finds on its
/// stdout; the process is killed once it answered.
async fn session(
    argv: &[&str],
    request: &str,
    parse: ParseAnswer,
    home: &Path,
) -> Result<Catalog, String> {
    let (program, args) = argv.split_first().ok_or("no command to run")?;
    let mut command = Command::new(program);
    command.args(args).current_dir(home);
    command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).kill_on_drop(true);
    let mut child = command.spawn().map_err(|error| format!("starting {program}: {error}"))?;
    let mut stdin = child.stdin.take().ok_or("no stdin")?;
    stdin.write_all(format!("{request}\n").as_bytes()).await.map_err(|error| format!("asking {program}: {error}"))?;
    let stdout = child.stdout.take().ok_or("no stdout")?;
    let read = async {
        let mut lines = BufReader::new(stdout).lines();
        while let Some(line) = lines.next_line().await.map_err(|error| error.to_string())? {
            if let Some(answer) = parse(&line) {
                return answer;
            }
        }
        Err(format!("{program} ended without answering"))
    };
    let answer = tokio::time::timeout(TIMEOUT, read).await.unwrap_or_else(|_| Err(format!("timed out after {}s", TIMEOUT.as_secs())));
    drop(stdin);
    if let Err(error) = child.kill().await {
        eprintln!("stopping the {program} models read failed: {error}");
    }
    answer
}

#[cfg(test)]
mod tests {
    use at_harness::models::Model;

    use super::*;

    fn parse(text: &str) -> Result<Catalog, String> {
        let ids: Vec<Model> = text.split_whitespace().map(|id| Model { provider: None, id: id.to_owned() }).collect();
        if ids.is_empty() { Err("nothing".to_owned()) } else { Ok(Catalog::models_only(ids)) }
    }

    fn model(id: &str) -> Model {
        Model { provider: None, id: id.into() }
    }

    fn catalog(ids: &[&str]) -> Catalog {
        Catalog::models_only(ids.iter().map(|id| model(id)).collect())
    }

    fn scratch(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("at-model-lists-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a folder");
        dir
    }

    #[tokio::test]
    async fn a_file_under_the_home_is_read_and_a_missing_one_names_itself() {
        let home = scratch("file");
        std::fs::write(home.join("models.txt"), "a b").expect("the file");
        let read_it = |path| read(ModelsRead::File { path, parse }, &home);
        assert_eq!(read_it("models.txt").await, Ok(catalog(&["a", "b"])));
        match read_it("nope.txt").await {
            Err(ModelsError::Unreadable(why)) => assert!(why.contains("nope.txt"), "{why}"),
            other => panic!("expected an unreadable file, got {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn a_command_runs_in_the_home_and_its_failure_is_unreadable() {
        let home = scratch("command");
        let listed = read(ModelsRead::Command { argv: &["sh", "-c", "echo m1 m2; pwd >&2"], parse }, &home).await;
        assert_eq!(listed, Ok(catalog(&["m1", "m2"])));
        for argv in [&["sh", "-c", "exit 3"][..], &["no-such-harness-binary"][..], &["sh", "-c", "true"][..]] {
            match read(ModelsRead::Command { argv, parse }, &home).await {
                Err(ModelsError::Unreadable(why)) => assert!(why.contains(argv[0]), "{why}"),
                other => panic!("expected an unreadable command, got {other:?}"),
            }
        }
        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn a_session_is_asked_on_stdin_and_answers_on_stdout() {
        fn answer(line: &str) -> Option<Result<Catalog, String>> {
            line.strip_prefix("models ").map(parse)
        }
        let home = scratch("session");
        let source = ModelsRead::Session { argv: &["sh", "-c", "read request; echo noise; echo models $request"], request: "x1", parse: answer };
        assert_eq!(read(source, &home).await, Ok(catalog(&["x1"])));
        let silent = ModelsRead::Session { argv: &["sh", "-c", "read request; echo noise"], request: "x", parse: answer };
        match read(silent, &home).await {
            Err(ModelsError::Unreadable(why)) => assert!(why.contains("ended without answering"), "{why}"),
            other => panic!("expected an unreadable session, got {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn a_harness_that_lists_nothing_says_why() {
        assert_eq!(read(ModelsRead::NotListed("no list"), Path::new("/")).await, Err(ModelsError::NotListed("no list")));
    }

    #[tokio::test]
    async fn a_kept_list_is_served_without_reading_again() {
        let kept = ModelLists::seeded(vec![("codex", Ok(catalog(&["kept"])))]);
        let codex = crate::adapters::by_agent("codex").expect("codex");
        assert_eq!(kept.listed(codex, Path::new("/nonexistent")).await, Ok(catalog(&["kept"])));
    }
}
