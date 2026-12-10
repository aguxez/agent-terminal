//! The Claude Code harness adapter. Claude Code is an Ink app: every ask
//! (tool approval, folder trust, `AskUserQuestion`) is a cursor list under a
//! rule, closed by a footer that says `Esc to cancel`; while a turn runs its
//! footer says `esc to interrupt`. The transcript is the session's JSONL log
//! under `~/.claude/projects/`.

use at_harness::permission;
use at_harness::launch::{Body, File, Guard, Launch};
use at_harness::{guard, Adapter, AnswerError, Attached, Interrupt, KeyAction, PaneView};
use at_proto::{Access, Answer, Busy, Harness, PaneId, Processes, Question, Subagents, Turn};

mod ask;
mod background;
mod commands;
mod composer;
mod models;
mod subagents;
mod transcript;
mod working;

pub use commands::{slash_commands, CATALOG_ARGV, CATALOG_REQUEST};
pub use transcript::{project_dir, turns_from_records};

pub struct Claude;

impl Adapter for Claude {
    fn harness(&self) -> Harness {
        Harness::Claude
    }

    fn hook_call(&self, payload: &str) -> guard::Hook {
        guard::read_hook(payload, "/tool_name", &["Bash"], "/tool_input/command", Some("/cwd"))
    }

    /// A `can_use_tool` request: the file tools name what they write.
    fn permission_request(&self, request: &serde_json::Value) -> permission::Request {
        let key = match request.get("tool_name").and_then(serde_json::Value::as_str) {
            Some("Write" | "Edit" | "MultiEdit") => "file_path",
            Some("NotebookEdit") => "notebook_path",
            _ => return permission::Request::Other,
        };
        let path = request.pointer(&format!("/input/{key}")).and_then(serde_json::Value::as_str);
        permission::Request::Edit(path.map(std::path::PathBuf::from).into_iter().collect())
    }

    fn hook_deny(&self, reason: &str) -> guard::HookAnswer {
        guard::HookAnswer::json(serde_json::json!({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": reason}}))
    }

    /// Under branch and full a command the guard cleared is allowed outright:
    /// `acceptEdits` would still ask for most of what a branch needs (cargo,
    /// `git commit`, a redirect into `$TMPDIR`). Under ask, and on no goal,
    /// saying nothing leaves the call to the mode.
    fn hook_allow(&self, access: Option<Access>) -> guard::HookAnswer {
        match access {
            Some(Access::Branch | Access::Full) => guard::HookAnswer::json(serde_json::json!({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow"}})),
            Some(Access::Ask) | None => guard::HookAnswer::allow(),
        }
    }

    /// The guard judged nothing, so it vouches for nothing.
    fn hook_unjudged(&self, _access: Option<Access>) -> guard::HookAnswer {
        guard::HookAnswer::allow()
    }

    fn agent(&self) -> &'static str {
        "claude"
    }

    /// None: the user's own settings decide the permission mode and model.
    fn launch_args(&self) -> &'static [&'static str] {
        &[]
    }

    fn fresh_command(&self) -> &'static str {
        "/clear"
    }

    fn skills_dir(&self) -> &'static str {
        ".claude/skills"
    }

    /// Every preset rests on the guard's hook, in one `--settings` file that
    /// layers over the person's own: the mode alone lets a push or a delete
    /// through under `acceptEdits` and the bypass modes. No deny rule names a
    /// hard line's command: a deny beats the hook and every grant, so Allow
    /// once and Widen could never let it run (#4226). The reads of secret
    /// files stay denied, since the guard judges shell commands only.
    fn launch(&self, access: Access, guard: &Guard) -> Launch {
        let mode = match access {
            Access::Ask => "manual",
            Access::Branch => "acceptEdits",
            Access::Full => "bypassPermissions",
        };
        let path = guard.dir.join("claude-settings.json");
        let deny = ["Read(./.env)", "Read(~/.config/pass-cli/**)"];
        let settings = serde_json::json!({
            "permissions": { "deny": deny },
            "hooks": { "PreToolUse": [{ "matcher": "Bash", "hooks": [{ "type": "command", "command": guard.hook("claude") }] }] },
        });
        Launch {
            args: vec!["--permission-mode".to_owned(), mode.to_owned(), "--settings".to_owned(), path.to_string_lossy().into_owned()],
            env: Vec::new(),
            files: vec![File { path, body: Body::Text(format!("{settings:#}\n")) }],
            in_tree: Vec::new(),
        }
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
        vec!["--effort".to_owned(), level.to_owned()]
    }

    fn question(&self, view: &PaneView, episode: u64) -> Option<Question> {
        let asked = ask::read(view.screen)?;
        let kind = asked.kind();
        Some(Question { pane: PaneId(view.pane_id.to_owned()), episode, text: asked.text, kind })
    }

    fn answer(&self, view: &PaneView, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
        let asked = ask::read(view.screen).ok_or(AnswerError::NoQuestion)?;
        ask::actions(&asked, answer)
    }

    fn prompt(&self, text: &str) -> Vec<KeyAction> {
        at_harness::approval::prompt(text)
    }

    /// Each photo's path pasted on its own (it becomes an `[Image #N]`
    /// placeholder), then the caption; videos and files ride as path hints.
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

    /// One Esc stops a running turn. Not two: a double Esc on an idle Claude
    /// opens its rewind menu.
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
        let records = transcript::records_for(view)?;
        let (mut turns, sources) = transcript::turns_and_media(&records);
        turns.extend(transcript::queued(&records));
        Some((turns, sources))
    }

    fn queued(&self, view: &PaneView) -> usize {
        transcript::records_for(view).map_or(0, |records| transcript::queued(&records).len())
    }

    /// The dock under the footer, which outlives the turn that started them.
    fn subagents(&self, view: &PaneView) -> Subagents {
        subagents::read(view)
    }

    /// The footer's `N shells`, named from the session log.
    fn processes(&self, view: &PaneView) -> Processes {
        background::read(view)
    }

    fn session_id(&self, view: &PaneView) -> Option<String> {
        transcript::current_session(view)
    }
}
