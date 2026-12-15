//! The Hermes harness adapter. Hermes has two front ends that draw the same
//! asks differently: the classic CLI (`hermes`, prompt_toolkit boxes over a
//! prompt state icon) and the TUI (`hermes --tui`, Ink panels in the prompt
//! zone). The adapter reads both and answers each with its own keys. Pure: the
//! host does all I/O (herdr calls) and hands this crate what it read.

use at_harness::approval::Ask;
use at_harness::launch::{Body, File, Guard, Launch, Merge, Names, YamlEdit};
use at_harness::{guard, Adapter, AnswerError, Attached, Failure, Interrupt, KeyAction, PaneView};
use at_proto::{Access, Answer, Busy, Harness, PaneId, Processes, Question, QuestionKind, Subagents, Turn};

mod answer;
mod background;
mod commands;
mod composer;
mod failure;
mod masked;
mod media;
mod models;
mod panel;
mod process;
mod queue;
pub(crate) use at_harness::screen;
mod store;
mod subagents;
mod tui;
mod turns;
mod working;

pub use commands::{catalog_argv, slash_commands, RUNTIME_MODULE};
pub use models::effort_edits;
pub use store::Store;
pub use turns::StoredMessage;

pub struct Hermes;

/// A question as one front end drew it; the front end decides the keys.
pub(crate) struct Asked {
    pub text: String,
    pub front: Front,
    /// What the panel asks, with the number each choice is drawn with.
    pub ask: Ask,
}

impl Asked {
    pub fn kind(&self) -> QuestionKind {
        self.ask.kind()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Front {
    Cli,
    /// `multi`: a clarify question that takes several choices before Enter.
    Tui { multi: bool },
}

/// A clarify's heading and footer frame it whole, so it goes first: its
/// question text can hold a `🔐` line over its `>` field, which alone reads
/// as a masked prompt.
fn asked(screen_text: &str) -> Option<Asked> {
    let lines = screen::lines(screen_text);
    tui::clarify(&lines)
        .or_else(|| masked::read(&lines))
        .or_else(|| tui::approval(&lines))
        .or_else(|| panel::read(&lines))
}

impl Adapter for Hermes {
    fn harness(&self) -> Harness {
        Harness::Hermes
    }

    fn hook_call(&self, payload: &str) -> guard::Hook {
        guard::read_hook(payload, "/tool_name", &["terminal"], "/tool_input/command", None)
    }

    fn hook_deny(&self, reason: &str) -> guard::HookAnswer {
        guard::HookAnswer::exit_two(reason)
    }

    fn agent(&self) -> &'static str {
        "hermes"
    }

    fn launch_args(&self) -> &'static [&'static str] {
        &["--tui"]
    }

    fn skills_dir(&self) -> &'static str {
        ".hermes/skills"
    }

    /// A home of the preset's own beside the board's (decision 66): Hermes reads
    /// its approvals from the home it starts in. It links the login, skills and
    /// memories of the base home and carries that home's `config.yaml` with
    /// `approvals.mode` and the guard's `pre_tool_call` hook put in, and no
    /// `approvals.deny` for a hard line: a deny beats the hook and every grant,
    /// so Allow once and Widen could never let it run (#4195). A hook in a home that has not accepted it does not run and says
    /// nothing, so `HERMES_ACCEPT_HOOKS=1` goes on the line. Its own gateway
    /// and lock folder come with the home.
    fn launch(&self, access: Access, guard: &Guard) -> Launch {
        let home = guard.dir.join("hermes");
        let locks = guard.dir.join("hermes-locks");
        let mode = match access {
            Access::Ask => "manual",
            Access::Branch | Access::Full => "smart",
        };
        let mut args = vec!["--tui".to_owned()];
        if access == Access::Full {
            args.push("--yolo".to_owned());
        }
        let hook = vec![
            "    - matcher: terminal".to_owned(),
            format!("      command: {}", json_string(&guard.hook("hermes"))),
            "      fail_closed: true".to_owned(),
        ];
        let edits = vec![
            YamlEdit { top: "approvals".into(), key: "mode".into(), lines: vec![format!("  mode: {mode}")], replace: true },
            YamlEdit { top: "hooks".into(), key: "pre_tool_call".into(), lines: hook, replace: false },
        ];
        let linked = ["auth.json", ".env", "SOUL.md", "skills", "memories", "plugins", "hooks", "agent-hooks"].map(str::to_owned).to_vec();
        Launch {
            args,
            env: vec![
                ("HERMES_HOME".to_owned(), home.to_string_lossy().into_owned()),
                ("HERMES_GATEWAY_LOCK_DIR".to_owned(), locks.to_string_lossy().into_owned()),
                ("HERMES_ACCEPT_HOOKS".to_owned(), "1".to_owned()),
            ],
            files: vec![
                File { path: locks, body: Body::Folder },
                File { path: home.clone(), body: Body::Links { base: guard.hermes_base.clone(), names: Names::Only(linked) } },
                File { path: home.join("config.yaml"), body: Body::Derived { base: guard.hermes_base.join("config.yaml"), merge: Merge::Yaml(edits) } },
            ],
            in_tree: Vec::new(),
        }
    }

    fn fresh_command(&self) -> &'static str {
        "/new"
    }

    fn models_read(&self) -> at_harness::models::ModelsRead {
        models::READ
    }

    fn model_args(&self, model: &at_harness::models::Model) -> Vec<String> {
        models::args(model)
    }

    fn driver_model(&self, model: &at_harness::models::Model) -> String {
        models::acp_id(model)
    }

    fn model_needs_provider(&self) -> bool {
        true
    }

    fn efforts(&self) -> Option<at_harness::models::Efforts> {
        Some(models::efforts())
    }

    fn effort_args(&self, level: &str) -> Vec<String> {
        models::effort_args(level)
    }

    fn question(&self, view: &PaneView, episode: u64) -> Option<Question> {
        let asked = asked(view.screen)?;
        let kind = asked.kind();
        Some(Question { pane: PaneId(view.pane_id.to_owned()), episode, text: asked.text, kind })
    }

    fn answer(&self, view: &PaneView, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError> {
        let asked = asked(view.screen).ok_or(AnswerError::NoQuestion)?;
        answer::actions(&asked, answer)
    }

    fn prompt(&self, text: &str) -> Vec<KeyAction> {
        answer::prompt(text)
    }

    fn prompt_with_media(&self, text: &str, media: &[Attached]) -> Vec<KeyAction> {
        media::prompt(text, media)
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

    /// Not Ctrl+C: on an idle Hermes that exits the TUI, and with a draft in
    /// its composer it only clears the draft. A double Esc interrupts a running
    /// turn and does nothing when none runs.
    fn interrupt(&self) -> Option<Interrupt> {
        Some(Interrupt {
            keys: vec![KeyAction::Keys(vec!["esc".to_owned(), "esc".to_owned()])],
            label: "Esc Esc",
        })
    }

    fn working(&self, view: &PaneView) -> Option<Busy> {
        working::read(view.screen)
    }

    /// Your messages, agent replies, tool titles, then whatever Hermes has
    /// queued for its next turns.
    fn turns(&self, view: &PaneView) -> Option<Vec<Turn>> {
        self.turns_with_media(view).map(|(turns, _)| turns)
    }

    fn turns_with_media(&self, view: &PaneView) -> Option<(Vec<Turn>, Vec<at_harness::media::MediaSource>)> {
        let (mut turns, sources) = Store::for_pane(view)?.turns_with_media_for(view)?;
        turns.extend(queue::turns(view.screen));
        Some((turns, sources))
    }

    fn queued(&self, view: &PaneView) -> usize {
        queue::turns(view.screen).len()
    }

    fn subagents(&self, view: &PaneView) -> Subagents {
        subagents::read(view.screen)
    }

    fn processes(&self, view: &PaneView) -> Processes {
        background::read(view)
    }

    fn failure(&self, view: &PaneView) -> Option<Failure> {
        failure::read(view.screen)
    }

    fn session_id(&self, view: &PaneView) -> Option<String> {
        Store::for_pane(view)?.session_id(view)
    }
}

/// The zen view of a stored transcript, without I/O.
pub fn turns_from_messages(messages: &[StoredMessage]) -> Vec<Turn> {
    turns::from_messages(messages)
}

fn json_string(text: &str) -> String {
    serde_json::Value::String(text.to_owned()).to_string()
}
