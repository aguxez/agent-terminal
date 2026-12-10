//! Antigravity CLI (`agy`): cursor-list questions and its conversation's JSONL log.

use std::path::{Path, PathBuf};
use std::time::Duration;

use at_harness::launch::{Guard, Launch, TreeFile};
use at_harness::permission::Request;
use at_harness::{guard, Adapter, AnswerError, Attached, Interrupt, KeyAction, PaneView};
use at_proto::{Access, Answer, Busy, Harness, PaneId, Processes, Question, Subagents, Turn};

mod ask;
mod composer;
mod transcript;
mod working;
mod subagents;
mod commands;
mod models;
mod permission;
mod background;

pub use commands::slash_commands;

pub struct Antigravity;

/// The permission rules saved in `agy`'s settings, plus one that reads `dir`.
/// A list passed inline replaces the saved one, so theirs go along.
fn permissions_reading(saved: Option<&str>, dir: &Path) -> serde_json::Value {
    let mut permissions = saved
        .and_then(|text| serde_json::from_str::<serde_json::Value>(text.trim_start_matches('\u{feff}')).ok())
        .and_then(|mut settings| settings.get_mut("permissions").map(serde_json::Value::take))
        .filter(serde_json::Value::is_object)
        .unwrap_or_else(|| serde_json::json!({}));
    let mut allow = permissions["allow"].as_array().cloned().unwrap_or_default();
    allow.push(format!("read_file({})", dir.display()).into());
    permissions["allow"] = allow.into();
    permissions
}

/// The tools of `agy` that write a file, each naming it as `Path`.
const WRITE_TOOLS: [&str; 2] = ["write_file", "edit_file"];

fn write(payload: &str) -> Option<guard::HookWrite> {
    let value = serde_json::from_str::<serde_json::Value>(payload).ok()?;
    let word = |pointer: &str| value.pointer(pointer).and_then(serde_json::Value::as_str);
    if !WRITE_TOOLS.contains(&word("/toolCall/name")?) {
        return None;
    }
    Some(guard::HookWrite {
        paths: word("/toolCall/args/Path").map(PathBuf::from).into_iter().collect(),
        own: word("/artifactDirectoryPath").map(PathBuf::from),
    })
}

impl Adapter for Antigravity {
    fn harness(&self) -> Harness { Harness::Antigravity }
    fn hook_call(&self, payload: &str) -> guard::Hook {
        match write(payload) {
            Some(write) => guard::Hook::Write(write),
            None => guard::read_hook(payload, "/toolCall/name", &["run_command"], "/toolCall/args/CommandLine", Some("/cwd")),
        }
    }

    fn hook_ask(&self) -> guard::HookAnswer {
        guard::HookAnswer::json(serde_json::json!({"decision": "force_ask"}))
    }

    fn hook_deny(&self, reason: &str) -> guard::HookAnswer {
        guard::HookAnswer::json(serde_json::json!({"decision": "deny", "reason": reason}))
    }

    /// agy denies a call whose answer names no `decision`. Under ask it is
    /// `force_ask`, so a cached "Always Allow" does not answer for the person.
    fn hook_allow(&self, access: Option<Access>) -> guard::HookAnswer {
        let decision = match access {
            Some(Access::Ask) => "force_ask",
            Some(Access::Branch | Access::Full) => "allow",
            None => "ask",
        };
        guard::HookAnswer::json(serde_json::json!({"decision": decision}))
    }

    fn permission_request(&self, tool_call: &serde_json::Value) -> Request {
        permission::read(tool_call)
    }

    fn agent(&self) -> &'static str { "agy" }
    fn launch_args(&self) -> &'static [&'static str] { &[] }
    fn skills_dir(&self) -> &'static str { ".agents/skills" }

    /// Ask launches `strict`, so the person answers each tool; stay on the
    /// branch runs `--mode auto` in the sandbox; go full skips permissions.
    /// The sandbox shows only the workspace's folders, so stay on the branch
    /// lets it read a linked worktree's git folder: git reads work inside it,
    /// and a write fails read-only as in any checkout, which `agy` runs again
    /// outside. Leaving `--sandbox` off would not do, since `--mode auto` turns
    /// the sandbox on by itself, nor would `--add-dir`, which also lets the
    /// sandbox write the main checkout's git hooks and config.
    /// Every preset trusts the folder it starts in for that session, since
    /// `agy` asks about each new path, even under a trusted parent, and every
    /// goal tree is one. It goes inline: a settings file in the preset's
    /// folder would be overwritten with the next agent's folder.
    /// Every preset writes the guard's hook into the folder the agent starts in,
    /// kept out of git. Each top-level key of `.agents/hooks.json` is a hook's
    /// name wrapping its events; an event written at the top level is ignored.
    fn launch(&self, access: Access, guard: &Guard) -> Launch {
        let mode: &[&str] = match access {
            Access::Ask => &[],
            Access::Branch => &["--mode", "auto", "--sandbox"],
            Access::Full => &["--dangerously-skip-permissions"],
        };
        let mut settings = serde_json::json!({ "trustedWorkspaces": [guard.tree.to_string_lossy()] });
        if access == Access::Ask {
            settings["toolPermission"] = "strict".into();
        }
        if let Some(git_dir) = guard.git_dir.as_deref().filter(|_| access == Access::Branch) {
            settings["permissions"] = permissions_reading(guard.saved_settings.as_deref(), git_dir);
        }
        let mut args: Vec<String> = mode.iter().map(|arg| (*arg).to_owned()).collect();
        args.extend(["--settings".to_owned(), settings.to_string()]);
        let hooks = serde_json::json!({ "redil-guard": { "PreToolUse": [{ "matcher": format!("run_command|{}", WRITE_TOOLS.join("|")), "hooks": [{ "type": "command", "command": guard.hook("antigravity") }] }] } });
        Launch {
            args,
            env: Vec::new(),
            files: Vec::new(),
            in_tree: vec![TreeFile { rel: ".agents/hooks.json".into(), text: format!("{hooks:#}\n") }],
        }
    }
    fn settings_file(&self) -> Option<&'static str> { Some(".gemini/antigravity-cli/settings.json") }

    fn fresh_command(&self) -> &'static str { "/clear" }

    fn models_read(&self) -> at_harness::models::ModelsRead {
        models::READ
    }

    fn model_args(&self, model: &at_harness::models::Model) -> Vec<String> {
        vec!["--model".to_owned(), model.id.clone()]
    }

    /// None: `agy models` encodes the effort in each model id
    /// (`claude-opus-5-5-high`, `gemini-4-carbon-medium`).
    fn efforts(&self) -> Option<at_harness::models::Efforts> {
        None
    }

    fn effort_args(&self, _level: &str) -> Vec<String> {
        Vec::new()
    }

    fn question(&self, view: &PaneView, episode: u64) -> Option<Question> {
        let asked = ask::read(view.screen)?;
        let kind = asked.kind();
        Some(Question { pane: PaneId(view.pane_id.to_owned()), episode, text: asked.text, kind })
    }

    fn answer(&self, view: &PaneView, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
        ask::answer(&ask::read(view.screen).ok_or(AnswerError::NoQuestion)?, answer)
    }

    fn prompt(&self, text: &str) -> Vec<KeyAction> {
        vec![KeyAction::Paste(text.to_owned()), KeyAction::Wait(Duration::from_millis(300)), KeyAction::Keys(vec!["enter".into()])]
    }

    fn prompt_with_media(&self, text: &str, media: &[Attached]) -> Vec<KeyAction> {
        at_harness::media::paste_then_caption(text, media)
    }

    fn unsent(&self, view: &PaneView, text: &str) -> Option<bool> { composer::unsent(view.screen, text) }
    fn composer_empty(&self, view: &PaneView) -> Option<bool> { composer::empty(view.screen) }
    fn composer_top(&self, view: &PaneView) -> Option<usize> { composer::top(view.screen) }

    fn interrupt(&self) -> Option<Interrupt> {
        Some(Interrupt { keys: vec![KeyAction::Keys(vec!["esc".into()])], label: "Esc" })
    }

    fn working(&self, view: &PaneView) -> Option<Busy> { working::read(view.screen) }
    fn turns(&self, view: &PaneView) -> Option<Vec<Turn>> { transcript::turns(view) }
    fn turns_with_media(&self, view: &PaneView) -> Option<(Vec<Turn>, Vec<at_harness::media::MediaSource>)> {
        transcript::turns_with_media(view)
    }
    fn queued(&self, view: &PaneView) -> usize { composer::queued(view.screen).len() }
    fn subagents(&self, view: &PaneView) -> Subagents { subagents::read(view.screen) }
    fn processes(&self, view: &PaneView) -> Processes { background::read(view.screen) }
    fn session_id(&self, view: &PaneView) -> Option<String> { transcript::session_id(view) }
}
