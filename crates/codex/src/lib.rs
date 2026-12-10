//! The Codex harness adapter. Codex's TUI (ratatui) draws every ask as a
//! cursor list (`›`) closed by a footer naming Esc (`Press enter to confirm or
//! esc to cancel`, `enter continue · esc quit`); while a turn runs it shows
//! `• Working (8s • esc to interrupt)` above the composer, except while a reply
//! streams in. The transcript is the thread's rollout JSONL, found through
//! Codex's thread index `~/.codex/state_5.sqlite`.

use at_harness::launch::{Body, File, Guard, Launch, Merge, Names};
use at_harness::{guard, Adapter, AnswerError, Attached, Interrupt, KeyAction, PaneView};
use at_proto::{Access, Answer, Busy, Harness, PaneId, Processes, Question, Subagents, Turn};

mod ask;
mod background;
mod commands;
mod models;
mod composer;
mod rollout;
mod subagents;
mod working;

pub use commands::slash_commands;
pub use rollout::turns_from_records;

pub struct Codex;

impl Adapter for Codex {
    fn harness(&self) -> Harness {
        Harness::Codex
    }

    fn hook_call(&self, payload: &str) -> guard::Hook {
        guard::read_hook(payload, "/tool_name", &["Bash"], "/tool_input/command", Some("/cwd"))
    }

    fn hook_deny(&self, reason: &str) -> guard::HookAnswer {
        guard::HookAnswer::exit_two(reason)
    }

    fn agent(&self) -> &'static str {
        "codex"
    }

    fn launch_args(&self) -> &'static [&'static str] {
        &["--approve-for-me"]
    }

    /// Codex's own home is made again in the preset's folder: everything of
    /// Miguel's linked in (login, sessions, history, skills) but `config.toml`
    /// (his, plus the guard's hook marked trusted: an untrusted hook does not
    /// run and says nothing; and the start folder trusted, which rebuilding the
    /// file would otherwise lose), with the update picker turned off since its
    /// default runs an install, `hooks.json` (the guard's alone) and `rules/`
    /// (his, plus a `forbidden` rule for force-push). The mode alone does not
    /// hold: `--approve-for-me` let all three stand-ins through in the run.
    fn launch(&self, access: Access, guard: &Guard) -> Launch {
        let mut args: Vec<String> = match access {
            Access::Ask => vec!["-a", "on-request", "-s", "workspace-write"],
            Access::Branch => vec!["--approve-for-me"],
            Access::Full => vec!["-a", "never", "-s", "danger-full-access"],
        }
        .into_iter()
        .map(str::to_owned)
        .collect();
        args.extend(["-c", "features.hooks=true", "-c", "check_for_update_on_startup=false"].map(str::to_owned));
        let home = guard.dir.join("codex");
        let base = guard.user_home.join(".codex");
        let hook = guard.hook("codex");
        let entry = hook_entry("pre_tool_use", Some("Bash"), &hook);
        let hooks = serde_json::json!({ "hooks": { "PreToolUse": [{ "matcher": "Bash", "hooks": [{ "type": "command", "command": hook, "timeout": HOOK_TIMEOUT }] }] } });
        let trust = format!(
            "[hooks.state.{key}]\ntrusted_hash = \"sha256:{hash}\"\n",
            key = json_string(&format!("{}:pre_tool_use:0:0", home.join("hooks.json").display())),
            hash = sha256_hex(entry.as_bytes()),
        );
        Launch {
            args,
            env: vec![("CODEX_HOME".to_owned(), home.to_string_lossy().into_owned())],
            files: vec![
                File { path: home.clone(), body: Body::Links { base: base.clone(), names: Names::Except(vec!["config.toml".into(), "hooks.json".into()]) } },
                File { path: home.join("config.toml"), body: Body::Derived { base: base.join("config.toml"), merge: Merge::Trusting { append: trust, folders: [guard.tree.clone()].into() } } },
                File { path: home.join("hooks.json"), body: Body::Text(format!("{hooks:#}\n")) },
            ],
            in_tree: Vec::new(),
        }
    }

    /// `/clear`, not `/new`: in a git checkout `/new` first asks where the
    /// conversation should run, and a line typed then lands in that picker.
    fn fresh_command(&self) -> &'static str {
        "/clear"
    }

    fn skills_dir(&self) -> &'static str {
        ".codex/skills"
    }

    fn skill_ref(&self, name: &str) -> String {
        format!("${name}")
    }

    fn models_read(&self) -> at_harness::models::ModelsRead {
        models::READ
    }

    fn model_args(&self, model: &at_harness::models::Model) -> Vec<String> {
        vec!["--model".to_owned(), model.id.clone()]
    }

    fn efforts(&self) -> Option<at_harness::models::Efforts> {
        Some(models::efforts())
    }

    fn effort_args(&self, level: &str) -> Vec<String> {
        models::effort_args(level)
    }

    fn question(&self, view: &PaneView, episode: u64) -> Option<Question> {
        let asked = ask::read(view.screen)?;
        let kind = asked.kind();
        Some(Question { pane: PaneId(view.pane_id.to_owned()), episode, text: asked.text, kind })
    }

    fn answer(&self, view: &PaneView, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
        ask::read(view.screen).ok_or(AnswerError::NoQuestion)?.answer(answer)
    }

    fn prompt(&self, text: &str) -> Vec<KeyAction> {
        at_harness::approval::prompt(text)
    }

    /// Each photo's path pasted on its own (it becomes an `[Image #N]`
    /// placeholder and is logged with its path), then the caption; videos and
    /// files ride as path hints.
    fn prompt_with_media(&self, text: &str, media: &[Attached]) -> Vec<KeyAction> {
        at_harness::media::paste_then_caption(text, media)
    }

    fn unsent(&self, view: &PaneView, text: &str) -> Option<bool> {
        composer::unsent(view.screen, text)
    }

    fn composer_empty(&self, view: &PaneView) -> Option<bool> {
        composer::empty(view.screen)
    }

    fn composer_top(&self, view: &PaneView) -> Option<usize> {
        composer::top(view.screen)
    }

    fn interrupt(&self) -> Option<Interrupt> {
        Some(Interrupt { keys: vec![KeyAction::Keys(vec!["esc".to_owned()])], label: "Esc" })
    }

    fn working(&self, view: &PaneView) -> Option<Busy> {
        working::read(view.screen)
    }

    fn turns(&self, view: &PaneView) -> Option<Vec<Turn>> {
        self.turns_with_media(view).map(|(turns, _)| turns)
    }

    fn turns_with_media(&self, view: &PaneView) -> Option<(Vec<Turn>, Vec<at_harness::media::MediaSource>)> {
        Some(rollout::turns_and_media(&rollout::records_for(view)?))
    }

    /// Enter during a turn steers it (the text joins the running turn), so
    /// prompts sent from the phone never wait in a queue.
    fn queued(&self, _view: &PaneView) -> usize {
        0
    }

    /// Children the parent's rollout started and has not heard finish; Codex
    /// draws no list of them.
    fn subagents(&self, view: &PaneView) -> Subagents {
        let (Some(records), Some(db)) = (rollout::records_for(view), rollout::threads_db()) else {
            return Subagents::default();
        };
        subagents::subagents(&records, subagents::now(), |thread| {
            rollout::rollout_of(&db, thread).and_then(|path| subagents::last_tool(&path))
        })
    }

    /// The `N background terminals running` note, named from the rollout.
    fn processes(&self, view: &PaneView) -> Processes {
        background::read(view)
    }
}

/// Codex runs a hook only once its hash is in `config.toml`; this is the
/// timeout the entry carries in `hooks.json` and in that hash.
const HOOK_TIMEOUT: u32 = 600;

/// The entry as Codex hashes it: compact JSON with sorted keys (the recipe in
/// `docs/architecture/HARNESSES.md`).
fn hook_entry(event: &str, matcher: Option<&str>, command: &str) -> String {
    let matcher = matcher.map(|matcher| format!(",\"matcher\":{}", json_string(matcher))).unwrap_or_default();
    format!(
        "{{\"event_name\":{},\"hooks\":[{{\"async\":false,\"command\":{},\"timeout\":{HOOK_TIMEOUT},\"type\":\"command\"}}]{matcher}}}",
        json_string(event),
        json_string(command)
    )
}

fn json_string(text: &str) -> String {
    serde_json::Value::String(text.to_owned()).to_string()
}

fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    Sha256::digest(bytes).iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod launch_tests {
    use super::*;

    #[test]
    fn the_hash_recipe_reproduces_what_codex_stored_for_its_own_hooks() {
        let entry = hook_entry("permission_request", None, "'/home/aguxez/.local/bin/moshi-hook' codex-hook");
        assert_eq!(sha256_hex(entry.as_bytes()), "ace9d068cc74569267604e2fe8477df54f834409cc53e1d9e92f5cec18715c4c");
        let entry = hook_entry("session_start", None, "'/home/aguxez/.local/bin/moshi-hook' codex-hook");
        assert_eq!(sha256_hex(entry.as_bytes()), "976999548cc84cba261a598a39004b885705ce3de29edf2311336ae2977a6f41");
    }
}
