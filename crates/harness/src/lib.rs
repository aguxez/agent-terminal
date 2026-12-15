//! The contract between the host and a harness adapter.
//!
//! herdr only tells the host which agent runs in a pane and whether it is
//! working, blocked or idle. Everything else (how it asks, how it is answered,
//! how a turn is stopped, what its status bar and subagents look like) is the
//! harness's own screen and keys, and an [`Adapter`] is the one place that
//! knows them. Adapters are pure: the host reads the pane, hands the adapter a
//! [`PaneView`], and sends whatever [`KeyAction`]s come back. `docs/architecture/HARNESSES.md`
//! records what each harness draws for every one of these.

use std::time::Duration;

use at_proto::{Answer, Busy, FileInfo, Harness, MediaKind, Processes, Question, Subagents, Turn};

pub mod approval;
pub mod background;
pub mod choices;
pub mod composer;
pub mod guard;
pub mod launch;
pub mod list;
pub mod media;
pub mod models;
pub mod permission;
pub mod process;
pub mod reply_media;
pub mod screen;
pub mod text;
pub mod tool;
pub mod transcript;

/// A photo, video or file a prompt carries: its path on the host and, for a
/// file, the name and size the phone sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Attached {
    pub path: String,
    pub kind: MediaKind,
    pub file: Option<FileInfo>,
}

/// What the host read about one pane.
pub struct PaneView<'a> {
    /// Where the pane lives: the herdr session name, or the herdr-core socket
    /// path. Pane ids repeat across sessions and cores.
    pub herdr_session: &'a str,
    pub pane_id: &'a str,
    pub cwd: &'a str,
    /// herdr's agent name, e.g. `hermes-93150`.
    pub agent_name: Option<&'a str>,
    /// The harness's own session id when herdr knows it (`agent_session`; Claude Code reports it).
    pub session: Option<&'a str>,
    pub title: &'a str,
    /// `pane.read` of the visible screen, plain text.
    pub screen: &'a str,
}

/// One step of input for herdr: literal text (`pane.send_text`), named keys
/// (`pane.send_keys`), text as one bracketed paste (`pane.send_input`, which a
/// composer may treat as a dropped file), or a pause for the harness to redraw
/// before the next step (a field a key just opened drops text that arrives
/// before it mounts).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KeyAction {
    Text(String),
    Keys(Vec<String>),
    Paste(String),
    Wait(Duration),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AnswerError {
    /// The screen shows no question this adapter can answer.
    NoQuestion,
    /// The answer does not fit the question's kind (e.g. Pick on an Approve).
    Mismatch,
}

/// The keys that interrupt a running turn, and how the stop line names them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Interrupt {
    pub keys: Vec<KeyAction>,
    pub label: &'static str,
}

/// Everything the host does to an agent pane, for one harness.
pub trait Adapter: Sync {
    fn harness(&self) -> Harness;
    /// herdr's agent kind; also the executable the host launches.
    fn agent(&self) -> &'static str;
    fn launch_args(&self) -> &'static [&'static str];
    /// How this harness starts under a goal's access preset: its permission
    /// arguments, the rules and the guard's hook wired in, and the files and
    /// environment they need. A goal without terms never asks for this and
    /// launches by [`Adapter::launch_args`] alone.
    fn launch(&self, access: at_proto::Access, guard: &launch::Guard) -> launch::Launch;
    /// The harness's own settings file, under the user's home, for a preset
    /// whose inline settings would otherwise drop what is saved there. The
    /// host reads it into [`launch::Guard::saved_settings`].
    fn settings_file(&self) -> Option<&'static str> {
        None
    }
    /// The slash command that starts a new conversation in the same program,
    /// typed through the composer like any prompt: a lead starts each goal
    /// clean (channels plan, phase 5).
    fn fresh_command(&self) -> &'static str;
    /// Where this harness discovers user-level skills, relative to the user's
    /// home directory (for Hermes, relative to `$HERMES_HOME` when set, where
    /// its skills live under `skills`).
    fn skills_dir(&self) -> &'static str;
    /// How a prompt names skill `name` for this harness (Codex triggers skills
    /// with `$<name>`; the rest match the bare name).
    fn skill_ref(&self, name: &str) -> String {
        name.to_owned()
    }
    /// Where this harness lists the models it can run, and how that reads
    /// into models; the host does the reading.
    fn models_read(&self) -> models::ModelsRead;
    /// The arguments that start this harness on `model`, after
    /// [`Adapter::launch_args`].
    fn model_args(&self, model: &models::Model) -> Vec<String>;
    /// How a headless driver names `model` to this harness over its protocol.
    fn driver_model(&self, model: &models::Model) -> String {
        model.id.clone()
    }
    /// Whether a model starts only with its provider named, so a model with
    /// none is no choice at all.
    fn model_needs_provider(&self) -> bool {
        false
    }
    /// The reasoning efforts this harness takes beside its model; `None` when
    /// it takes none (its model ids carry the effort). A harness whose
    /// [`Adapter::models_read`] returns `Catalog { efforts: Some(..), .. }`
    /// refines this per model when that read succeeds.
    fn efforts(&self) -> Option<models::Efforts>;
    /// The arguments that start this harness at reasoning effort `level`,
    /// after [`Adapter::model_args`]. Empty for a harness that takes none.
    fn effort_args(&self, level: &str) -> Vec<String>;

    /// The question a waiting pane asks. A masked prompt (a password, a
    /// secret, a code) is `QuestionKind::Secret`, naming what it needs.
    fn question(&self, view: &PaneView, episode: u64) -> Option<Question>;
    /// The keys that give `answer` to the question on screen.
    fn answer(&self, view: &PaneView, answer: &Answer) -> Result<Vec<KeyAction>, AnswerError>;
    /// Composer text sent as a prompt.
    fn prompt(&self, text: &str) -> Vec<KeyAction>;
    /// A prompt with photos, videos and files, each given as its path on the
    /// host. Without an attach of its own, a harness gets the paths as hint lines.
    fn prompt_with_media(&self, text: &str, media: &[Attached]) -> Vec<KeyAction> {
        self.prompt(&with_hints(text, media))
    }
    /// Whether the composer still holds the message just sent as `text` (or,
    /// when it has none, its attachments): the harness never took its Enter.
    /// None when this adapter cannot read its composer.
    fn unsent(&self, _view: &PaneView, _text: &str) -> Option<bool> {
        None
    }
    /// Whether the composer holds nothing the person typed or attached, so a
    /// line the host types would not land on a draft. None when this adapter
    /// cannot read its composer.
    fn composer_empty(&self, _view: &PaneView) -> Option<bool> {
        None
    }
    /// The first of [`screen::lines`] that belongs to the composer or the
    /// chrome drawn with it (its rules, status bar and hint rows), so what
    /// lies above it is the conversation. None when the composer is not found.
    fn composer_top(&self, _view: &PaneView) -> Option<usize> {
        None
    }
    /// None when the host knows no safe interrupt for this harness.
    fn interrupt(&self) -> Option<Interrupt>;

    /// The status bar while a turn runs; None when it shows no running turn.
    fn working(&self, view: &PaneView) -> Option<Busy>;
    /// The zen transcript. None when it could not be read, so a passing lock
    /// is not mistaken for an emptied chat; `Some(Vec::new())` when the pane
    /// names no session of its own, which reads as an empty chat and never as
    /// another pane's conversation from the same folder (DECISIONS 18).
    fn turns(&self, view: &PaneView) -> Option<Vec<Turn>>;
    /// The zen transcript together with where the host can read the bytes of
    /// any media its user turns name (files on disk or embedded bytes), so
    /// previews survive host restarts, upload sweeps and desktop sends.
    fn turns_with_media(&self, view: &PaneView) -> Option<(Vec<Turn>, Vec<media::MediaSource>)> {
        self.turns(view).map(|turns| (turns, Vec::new()))
    }
    /// How many entries at the end of [`Adapter::turns`] are queued prompts.
    fn queued(&self, view: &PaneView) -> usize;
    fn subagents(&self, view: &PaneView) -> Subagents;
    /// Shell commands the agent started in the background and left running.
    fn processes(&self, view: &PaneView) -> Processes;
    /// The last turn on screen when the harness gave up on it and nothing came
    /// after. Its store may keep only a generic notice, or nothing at all.
    fn failure(&self, _view: &PaneView) -> Option<Failure> {
        None
    }
    /// What this harness's `PreToolUse`-style hook says is about to run, read
    /// from the hook's stdin (`redil guard`).
    fn hook_call(&self, payload: &str) -> guard::Hook;
    /// How this harness's hook refuses a call, in the form the spike showed it
    /// honours under every mode (`docs/architecture/HARNESSES.md`, Access presets).
    fn hook_deny(&self, reason: &str) -> guard::HookAnswer;
    /// How it lets a command the guard cleared go, under the goal's `access`
    /// (None: on no goal). Antigravity wants a `decision` on stdout; Claude
    /// Code is told `allow` under branch and full, where its mode would still
    /// ask; the rest say nothing.
    fn hook_allow(&self, _access: Option<at_proto::Access>) -> guard::HookAnswer {
        guard::HookAnswer::allow()
    }
    /// How its hook has the person asked about a [`guard::Hook::Write`] that
    /// leaves the tree. A harness that reads writes and cannot ask refuses.
    fn hook_ask(&self) -> guard::HookAnswer {
        self.hook_deny("Refused: this goal stays on its own branch and worktree. Tell the person what you need to write and why.")
    }
    /// How it lets a call go that the guard does not judge (not a shell
    /// command). A harness whose [`Adapter::hook_allow`] vouches for the call
    /// says here only that it has no objection.
    fn hook_unjudged(&self, access: Option<at_proto::Access>) -> guard::HookAnswer {
        self.hook_allow(access)
    }
    /// What the tool call in a headless harness's permission request is, as its
    /// driver weighs it under a goal's access ([`permission::on_branch`]).
    /// [`permission::Request::Other`] is left to be asked.
    fn permission_request(&self, _tool_call: &serde_json::Value) -> permission::Request {
        permission::Request::Other
    }
    /// The harness session the pane runs, so what the host remembers about a
    /// pane's chat ends with it. None when it cannot tell.
    fn session_id(&self, view: &PaneView) -> Option<String> {
        view.session.map(str::to_owned)
    }
}

/// A turn the harness gave up on, as its screen draws it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    /// The message as the screen echoes it, without its photo tokens.
    pub prompt: String,
    /// How many photos the echo names.
    pub photos: usize,
    /// The harness's reason in its own words, then its closing notice.
    pub text: String,
    /// The closing notice alone: what the store keeps when it keeps the turn.
    pub notice: String,
}

/// The text with one hint line per photo, video or file after it, in the
/// order they were picked (see [`media::hint`]).
pub fn with_hints(text: &str, media: &[Attached]) -> String {
    std::iter::once(text.trim().to_owned())
        .filter(|text| !text.is_empty())
        .chain(media.iter().map(media::hint))
        .collect::<Vec<_>>()
        .join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn photo(path: &str) -> Attached {
        Attached { path: path.to_owned(), kind: MediaKind::Photo, file: None }
    }

    #[test]
    fn hints_follow_the_text() {
        let media = [photo("/u/a.jpg"), Attached { path: "/u/b.mp4".into(), kind: MediaKind::Video, file: None }];
        assert_eq!(with_hints(" look ", &media), "look\n[Image attached at: /u/a.jpg]\n[Video attached at: /u/b.mp4]");
        assert_eq!(with_hints("", &media[..1]), "[Image attached at: /u/a.jpg]");
    }

    #[test]
    fn a_file_hint_names_the_file_and_its_size_in_pick_order() {
        let log = Attached {
            path: format!("/u/{}.log", "cd".repeat(32)),
            kind: MediaKind::File,
            file: Some(FileInfo { name: "crash.log".into(), bytes: 48_213 }),
        };
        let media = [log.clone(), photo("/u/a.jpg")];
        assert_eq!(
            with_hints("see these", &media),
            format!("see these\n[File \"crash.log\" (48213 bytes) attached at: /u/{}.log]\n[Image attached at: /u/a.jpg]", "cd".repeat(32))
        );
        assert_eq!(with_hints("", &media[..1]), format!("[File \"crash.log\" (48213 bytes) attached at: /u/{}.log]", "cd".repeat(32)));
    }
}
