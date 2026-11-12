# Harnesses

What each harness draws and takes for every action the host performs, and which adapter method owns it. herdr only says which agent runs in a pane and whether it is working, blocked or idle; the rest is the harness's own screen and keys. The contract is `at_harness::Adapter` (`crates/harness`); the host looks adapters up in `crates/host/src/adapters.rs` and never names a harness itself (the slash list in `commands.rs` is the one Hermes-only read left). A harness without an adapter shows its herdr status, can be started only if it has one, can be terminated, and opens raw.

Capture before you trust a row here: start the harness in your own herdr session (never `pi`), drive it, and `herdr --session <s> pane read <pane>`; captured screens live in `crates/hermes/tests/fixtures/` (classic CLI) and `fixtures/tui/` (TUI). `cargo run -q -p at-hermes --example zen -- <screen.txt>` prints everything the Hermes adapter reads from one screen.

## The contract

| Action | Adapter method | Host use |
| --- | --- | --- |
| Start | `agent`, `launch_args` | Workspace menu launchers, herdr `agent.start` |
| Ask (approval, choice, text, secret) | `question(view, episode)` | `Asked`; also the waiting fallback (DECISIONS 9) |
| Answer | `answer(view, answer)` | Re-reads the screen, so the keys match the front end that asked |
| Prompt | `prompt(text)` | Composer `Send` |
| Interrupt | `interrupt()` | `Stop`, and the stop line's label |
| Working bar | `working(view)` | `Working` |
| Zen transcript, queue | `turns(view)`, `queued(view)` | `Turns` |
| Subagents | `subagents(view)` | `Pane.subagents` (every agent pane, polled every 3 s: no herdr event announces them) for Home and the sheet; `Subagents` (watched panes) for the zen strip |

A masked prompt (password, secret, one-time code) is `QuestionKind::Secret`: `need` names it for a title (`your sudo password`) and `lines` are the harness's own. In zen the phone takes it in a hidden field and answers with `Answer::Reply`, so it crosses the gateway once; the host types it into the field and never logs, echoes or stores it. In raw it is typed straight into the pane (DECISIONS 17).

## Hermes

Two front ends draw the same asks differently. The host starts `hermes --tui`; panes Miguel starts by hand may run the classic CLI (`hermes`, `hermes -p <profile>`). The adapter reads both and records which one asked (`Front`), because they take different keys.

| | TUI (`hermes --tui`, Ink, `ui-tui/src`) | Classic CLI (prompt_toolkit, `hermes_cli`) |
| --- | --- | --- |
| Approval | Double-ruled box `╔ ⚠ approval required · <reason>`, the command, `▸ 1. Allow once`, `2. Allow this session`, `3. Always allow`, `4. Deny`, hint row inside the box. Digits pick at once; Esc denies. Smart approval answers most flagged commands itself, so a box means the judge escalated. | `╭╮` box titled `⚠️ Dangerous Command`, the command, `❯ 1. Allow once` …, then `↑/↓ to select, Enter to confirm` and a `⚠ ❯` prompt under it. Digits pick at once. |
| Clarify (choices) | No box: `ask N question(s)`, `▸ <question>` (`✓` answered, `·` pending), choices `▸ 1. red (Recommended)` plus `Other (type your answer)` last, footer `0/1 answered · …`. A digit picks a choice; the Other digit does nothing, so the adapter walks `down` to it, presses Enter, and waits for the field to mount before typing (text sent earlier is dropped). A batch is answered one question at a time; the panel moves to the next. Multi-select rows carry `[ ]`/`[x]`: a digit toggles, Enter locks. | `╭─ title ─╮` box, `▸` question, numbered choices, `Other` last, `? ❯` prompt. The Other digit switches to free text. |
| Clarify (text) | The active question shows a `>` field; type and Enter. | `✎ ❯` prompt, type and Enter. |
| sudo / secret / vault | Masked prompt: `🔐 sudo password required`, `🔑 <prompt>` + `for ENV_VAR`, `🔐 Unlock <manager>`, `🔢 Verification code for <site>`, then a `>` field. Read as `Secret`, its `need` taken from that wording (`masked.rs`): an unknown label falls back to `a password` / `a secret` / `a code` by icon. Answered as text, a pause, Enter. | Prompt symbol becomes `🔐 ❯` / `🔑 ❯`. Read as `Secret` with the icon's fallback `need`. |
| Working bar | `─ <face> <verb>… · 10m 1s │ opus 5.5 │ 223.4k/1M │ [██░░] 22% │ …`; shape changes with width (`references/harness-screens.md` in the agent-terminal-dev skill). | `── ⠦ 💻 <action> · 4m · ↓ 12 tok ──`; not read. |
| Interrupt | Esc Esc. Never Ctrl+C: it exits an idle Hermes and only clears a draft. | Same. |
| Prompt | Text, a 300 ms pause, then Enter: back to back, Enter sometimes landed before a long text and left it unsent. | Same; `send-keys enter` in a raw herdr pane inserts a newline there, which is why the host starts the TUI. |
| Queue | Dock above the input: `Queue · N queued`, `1. text`, `+N more`. | Not read. |
| Subagents | `delegate_task` runs children in the background, so the parent can sit `ready` while they work. A dock above the status rule: `▾ 2 live agents · Ctrl+T expand · Ctrl+R collapse`, then per child `● <goal> 27s` and `↳ <last tool>`; collapsed it is one line `▸ 2 live agents · <activity> · …`. The status rule also shows `⛓ N` (background delegation batches, not children). Glyphs: `●` running, `○` queued, `◐` finalizing. `/agents` (Ctrl+T) opens a full overlay with each child's transcript; not read. The dock vanishes when every child reports, and the report arrives as a `Note` turn. | A different dock (` ● <goal> · Ns · <activity>`); not read. |
| Transcript | `~/.hermes/state.db` (the store), not the screen. | Same store. |

herdr's detection (`roles/user_tools/files/herdr-agent-detection/hermes.toml` in pi-remote-infra) reports blocked from the CLI's prompt state icon; for the TUI it reported `blocked` on the captured approval and sudo prompts.

Known gaps:
- A collapsed dock (`▸`) gives the count only, so the zen strip has no rows to open until the dock is expanded again.
- The classic CLI's subagent dock is not read.

## Adding a harness

1. A crate `crates/<name>` implementing `at_harness::Adapter`, pure, with captured screens as fixtures for every row of the table above.
2. A `Harness` variant in `at-proto`. Until then the pane rides as `Harness::Other(<agent>)`, which the app treats as having no zen view (`hasTurns` in `app_state.dart`), so the variant ships with an APK.
3. One entry in `adapters::ALL`.
4. A section here, written from captures, not from memory of the harness's usual format.
