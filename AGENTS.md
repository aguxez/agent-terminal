# redil: rules for agents

A phone client for herdr. Read `docs/architecture/ARCHITECTURE.md` first, then `docs/architecture/DECISIONS.md`.

## Layout

| Path | Owner | What |
| --- | --- | --- |
| `crates/a2a` (`at-a2a`) | orchestrator | The A2A shapes (`TaskId`, `TaskState`, `Message`, `Question`) and the line-delimited JSON wire a headless worker driver and the host speak over a unix socket (`ToDriver`, `FromDriver`). |
| `crates/proto` (`at-proto`) | orchestrator | The gateway contract. Change it only through the orchestrator; both ends compile against it. |
| `crates/harness` (`at-harness`) | orchestrator | The adapter contract: `Adapter`, `PaneView`, `KeyAction`, and the shared shapes every adapter reads into (`approval::Approval`, `list::CursorList`). Every harness action the host performs is a method here; `docs/architecture/HARNESSES.md` records what each harness draws for it. |
| `crates/hermes` (`at-hermes`) | hermes adapter work | Pure Hermes adapter (`Hermes: Adapter`), classic CLI and TUI. New screen shapes come with a captured fixture. |
| `crates/host` | host work | `redil`: `serve`, `pair`, `mirror`. |
| `app/` | flutter app work | The Flutter app (Android first). |
| `packages/at_native/` | native work | `dart:ffi` bindings to `libosewa.so` and `libghostty-vt.so`, the terminal painter, and the scripts that build `libghostty-vt.so` for Android. |
| `scripts/build-osewa.sh` | orchestrator | Builds `target/osewa/{android/<abi>,linux-x86_64}/libosewa.so` and `target/osewa/osewa.h` from `vendor/osewa` at v0.1.2. |

## Build environment

`. scripts/env.sh` sets JDK 17, the Android SDK/NDK, zig 0.15.2 (for libghostty-vt) and Flutter (`~/.local/share/agent-terminal-toolchains/flutter`). Emulators: create your own AVD named `at-<wp>`, run it headless, always `adb -s <serial>`, never touch other emulators (e.g. `savry-sample`), delete your AVD when done.

## Harness parity

A change made for one harness is made for every harness that has the same thing, in the same change: if Hermes's approvals gain a way to answer, so do Claude Code's and Codex's. Put the shape in `at-harness` (a type every adapter reads into, like `approval::Approval`), have each adapter only say what its own screen means, and test each adapter against its captured fixtures and corpus. A harness that truly has no such thing is named in `docs/architecture/HARNESSES.md` with why. Don't ask whether the others should follow: they should.

## Antigravity and Google accounts

Redil may spawn the unmodified `agy acp` (or `agy -p`) as a headless worker, on
the CLI's own cached sign-in. Google's [terms][agy-terms] §6 and [FAQ][agy-faq]
allow that use (checked 2026-12-01). The limits:

- Never read, copy or use Antigravity's OAuth tokens or credentials outside the
  `agy` process (§6a). Redil never touches its sign-in files.
- Never use `agy` as a raw model proxy for another agent loop (§6b). It runs as
  the worker, with its own loop.
- Never share or pool one person's entitlement across users (§6c).

Before changing how Redil interacts with Antigravity, check the current terms
and FAQ for that use. `agy` is a driver kind that opts in with `--driver-kinds`,
like `claude`; the default stays `hermes,codex`. Google's [Remote
Control][agy-remote] reaches an interactive Antigravity from a phone, and
[Hermes with a Gemini API key][hermes-gemini] is the other route to Gemini in a
worker.

[agy-terms]: https://antigravity.google/terms
[agy-faq]: https://antigravity.google/docs/faq
[agy-remote]: https://antigravity.google/docs/remote-control
[hermes-gemini]: https://hermes-agent.nousresearch.com/docs/guides/google-gemini

## Zen and goal parity

A goal's conversation and box behave as zen's in every interaction, transition and gesture (Open Design decision BI, read for the goal since CH). A change to how zen scrolls, sends, draws your message or an agent's text, or what its foot holds is made in the goal's conversation in the same change, and the reverse; what the workspace's box shares with them follows too. Build them from the shared pieces (`app/lib/screens/conversation.dart`, `composer.dart`, `box_attach.dart`, `pending_post.dart`) rather than copying into one screen, and test both screens. What zen has and a goal truly does not (the raw view, Stop, the working line) is named in decision BI with why. Don't ask whether the goal should follow: it should.

## Optimistic UI

Every tap that asks the host for something shows its effect at the tap, never after the host's round trip (`docs/architecture/DECISIONS.md` 74, 75 and 97). What the phone asked and the host's state does not show yet is a `Mutation` in `AppState.mutations` (`app/lib/state/mutations.dart`, `optimistic.dart`, `canvas_acts.dart`): it draws exactly what the host's own answer will look like, leaves when the host's state shows it (`settledBy`), and rolls back by being dropped, on a refusal, a dropped link or a patience running out. The reducer only ever writes what the host said, and a screen never sets a "sent" flag of its own. A new action that asks the host comes with its mutation and tests (apply, settle, roll back) in the same change. Away from devbox, what is safe to send late waits on the phone (`sends when back`, decision 86); what is not says it could not go. Only an action whose result the host makes (an id, a pane, a worktree) or that cannot be taken back once drawn may wait for the host instead, drawing its progress as the design does; it is named in decision 97 with why. Local settings are written to the screen first and to disk after. Don't ask whether a new action should be optimistic: it should.

## Code style

- Strict types, enforced: `[workspace.lints]` in `Cargo.toml` with `clippy.toml` (unwrap, expect, unsafe; a new `#[allow]` says why), each `analysis_options.yaml` (strict Dart), and `scripts/check-source.sh` (`dynamic`, TODOs, commented-out code and the rest it names).
- Comments only for a non-obvious why. No phase-narrating comments.
- Name the data shape first; keep business logic pure and I/O at the edges.
- `cargo clippy --all-targets -- -D warnings` and `cargo test` pass for every crate you touch; `flutter analyze` and `flutter test` for Dart. `.forgejo/workflows/checks.yml` runs them and `scripts/check-docs.sh` on every pull request.
- A change to what a log's rows go through (`conversation.dart`, the goal and zen logs, the workspace's list, `markdown_view.dart`) follows `docs/workloop/PERFORMANCE.md`: lazy rows, no parsing in `build`, no whole-log rebuilds, and `test/long_log_guard_test.dart` plus `scripts/perf.sh` run before it is called done.
- Commit early: at least after every verified step, so a cut-off run loses nothing. Keep your notes in `PROGRESS-<wp>.md` in your worktree root (gitignored, scratch).

## Safety on devbox

- herdr session `pi` is Miguel's live work. **Never send input, keys, prompts, create, close or focus anything in session `pi`.** Read-only calls (`snapshot`, `pane.read`, `agent.list`, `events.subscribe`) are fine. Every write test runs in a herdr session you start yourself, e.g. `herdr --session at-test server` (stop it when done).
- herdr-core session `at-phone` is the phone's live session, served by `redil-core.service`. The same rule holds there: read-only `hc` calls only, and every `hc` call is prefixed with `HC_SESSION=<your scratch session>` (a bare `hc` can start a stray core). Write tests run on a core session you start yourself and stop when done.
- Never bind `0.0.0.0` or the tailnet IP. The host binds `127.0.0.1` only. Publishing uses `devbox-expose` (slot 8456 is the real host's pairing).
- Don't restart `osewa.service`, `herdr.service`, `herdr-core.service`, `redil-core.service`, `redil-board.service`, `redil-voice.service` or `open-design.service`.
- Every host on devbox shares `~/.config/osewa/devices`, and `osewa enroll` replaces the line that holds the same name, whoever's key it has (`docs/architecture/DECISIONS.md` 12). Any host you start for a test runs with `--device-name-prefix at-dev-` (or `AT_DEVICE_NAME_PREFIX=at-dev-`), so its enrollments read `at-dev-<label> · <key fingerprint>`. When done, remove only your own `at-dev-*` lines. Never delete or rewrite another device's line, and never restore the whole file from a copy: either can lock Miguel's phone out (`auth: device not enrolled`).
- Never run `redil setup` on devbox without `--dry-run`: the hosts there are the infra role's, and setup would install its own `redil.service`, start a herdr-core session and publish a tailnet slot.
- Never pair anything against the real host (`127.0.0.1:27491`/`27492`, mint socket `/run/user/1000/redil-core/pair.sock`). The old TUI host on `7461`/`7462` is retired (decision 105); a test host still must not take those ports for granted, since anyone may run one there.
- No secrets in the repo, logs or commits.

## Verifying work

1. **Every commit is one line, `<type>(<scope>): <message>`, with no body**, e.g. `feat(voice): add model data`.
   - `type` is `feat`, `fix`, `docs`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`, `revert` or `style`.
   - `scope` is required, lowercase `[a-z0-9._/-]+`, e.g. `app`, `host`, `hermes`, `harness`, `proto`, `a2a`, `voice`, `docs`, `ci`, `scripts`.
   - The whole line is lowercase. `message` is imperative and has no trailing period. It is at most 72 characters.
   - Merge commits are exempt. A PR title has the same shape, since it becomes the squash commit; the ` (#N)` Forgejo appends does not count. Squash-merge with an empty commit message.

   `scripts/check-commits.sh` enforces it on every pull request's commits and title (run it before pushing; it reads `origin/main..HEAD`). Turn on the hook once per clone: `git config core.hooksPath scripts/githooks`.

## Git

- **A worktree before the first edit.** Reading, searching, planning, reviewing and answering need no worktree; the first change to a file under `crates/`, `app/`, `packages/`, `scripts/`, `fixtures/` or `docs/` does. That change goes in your own worktree and branch (`git worktree add ../redil-<wp> -b <wp>`) and never in the main checkout, which stays on `main`. Commit in small verified units. Do not push to `main` and do not merge; the orchestrator reviews and merges.
- Commit messages follow rule 1 of "Verifying work"; the why goes in the PR description, not the commit.
- **Leave nothing behind.** The change that merges a PR also removes what the work made: `git worktree remove ../redil-<wp>`, `git branch -D <wp>` (a squash merge never marks the branch merged, so `-d` refuses), its scratch files (`$TMPDIR/<wp>-*`, `PROGRESS-<wp>.md`, capture scripts, logs), and the herdr sessions, `devbox-expose` slots, emulators, `systemd-run` units and `at-dev-*` device lines it started. Keep one only while a later step still needs it (an APK worktree, a branch waiting on Miguel to review) and say which and why in the reply. `git worktree list` goes back to the checkouts that were already there before you started.

## Design

Visual and copy requirements come from the Open Design project (read-only, never write there):
`/home/aguxez/src/open-design/.od/projects/agent-terminal/` — `design-system/DESIGN.md`, `design-system/tokens.css`, `specs/flow.md`, `specs/concept.md`, screens `app/sheet.html`, `app/terminal.html`, `app/connect.html`, `app/settings.html`.

No change to what the app shows ships without Open Design, including copy the host sends into the chat (notes, failures). That covers new copy, a new element or a new state. The design change goes into the project (the screen's `?demo=`, `specs/flow.md`, `design-system/DESIGN.md`), is sent to Miguel for review, and is recorded there as a decision. Only the orchestrator writes to the project. Any other agent stops and reports the design change instead of building it.
