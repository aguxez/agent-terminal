# Harnesses

What each harness draws and takes for every action the host performs, and which adapter method owns it. herdr only says which agent runs in a pane and whether it is working, blocked or idle; the rest is the harness's own screen and keys. The contract is `at_harness::Adapter` (`crates/harness`); the host looks adapters up in `crates/host/src/adapters.rs` and never names a harness itself, except to read each one's slash list (`commands.rs`), which needs a process per harness. A harness without an adapter shows its herdr status, can be started only if it has one, can be terminated, and opens raw.

Capture before you trust a row here: start the harness in your own herdr session (never `pi`), drive it, and `herdr --session <s> pane read --source visible <pane>` (what the host reads). Captured screens live in each adapter's `tests/fixtures/`: `crates/hermes` (classic CLI, and `tui/` for the TUI), `crates/claude`, `crates/codex`. `cargo run -q -p at-hermes --example zen -- <screen.txt>` prints everything the Hermes adapter reads from one screen.

Shared pieces live in `at-harness`: `screen::lines` (escapes stripped), `list` (the cursor list Claude Code and Codex draw for every ask, answered by walking the cursor), `text` (clocks, wrapped prose, an unreadable ask's tail), `tool` (the verb and title of a tool line), `transcript` (the cached tail of a JSONL log) and `media` (pasting photos as `[Image #N]` placeholders, reading captions and path ids back).

## The contract

| Action | Adapter method | Host use |
| --- | --- | --- |
| Start | `agent`, `launch_args` | Workspace menu launchers, herdr `agent.start` |
| Ask (approval, choice, text, secret) | `question(view, episode)` | `Asked`; also the waiting fallback (DECISIONS 9) |
| Answer | `answer(view, answer)` | Re-reads the screen, so the keys match the front end that asked, and re-reads herdr's episode first, so they never land on a later question |
| Prompt | `prompt(text)`, `prompt_with_media(text, media)` | Composer `Send`, with uploads; typed only into a pane herdr says an agent runs in, and never onto an open question (DECISIONS 27) |
| Interrupt | `interrupt()` | `Stop`, and the stop line's label |
| Working bar | `working(view)` | `Working` |
| Zen transcript, queue | `turns(view)`, `queued(view)` | `Turns` |
| Failed turn | `failure(view)`, `session_id(view)` | Laid into `Turns` from host memory per pane and session (`crates/host/src/failures.rs`, DECISIONS 23) |
| Slash list | none: `crates/host/src/commands.rs` runs each harness's catalog every 5 min | `Commands`, one per harness |
| Subagents | `subagents(view)` | `Pane.subagents` (every agent pane, polled every 3 s: no herdr event announces them) for Home and the sheet; `Subagents` (watched panes) for the zen strip |

A masked prompt (password, secret, one-time code) is `QuestionKind::Secret`: `need` names it for a title (`your sudo password`) and `lines` are the harness's own. In zen the phone takes it in a hidden field and answers with `Answer::Reply`, so it crosses the gateway once; the host types it into the field and never logs, echoes or stores it. In raw it is typed straight into the pane (DECISIONS 17).

## Hermes

Two front ends draw the same asks differently. The host starts `hermes --tui`; panes Miguel starts by hand may run the classic CLI (`hermes`, `hermes -p <profile>`). The adapter reads both and records which one asked (`Front`), because they take different keys.

| | TUI (`hermes --tui`, Ink, `ui-tui/src`) | Classic CLI (prompt_toolkit, `hermes_cli`) |
| --- | --- | --- |
| Approval | Double-ruled box `╔ ⚠ approval required · <reason>`, the command, `▸ 1. Allow once`, `2. Allow this session`, `3. Always allow`, `4. Deny`, hint row inside the box. Digits pick at once; Esc denies. Smart approval answers most flagged commands itself, so a box means the judge escalated. | `╭╮` box titled `⚠️ Dangerous Command`, the command, `❯ 1. Allow once` …, then `↑/↓ to select, Enter to confirm` and a `⚠ ❯` prompt under it. Digits pick at once. |
| Clarify (choices) | No box: `ask N question(s)`, `▸ <question>` (`✓` answered, `·` pending), choices `▸ 1. red (Recommended)` plus `Other (type your answer)` last, footer `0/1 answered · …`. A digit picks a choice; the Other digit does nothing, so the adapter walks `down` to it, presses Enter, and waits for the field to mount before typing (text sent earlier is dropped). A batch is answered one question at a time; the panel moves to the next. Multi-select rows carry `[ ]`/`[x]`: a digit toggles, Enter locks. Ink wraps the question at the prompt's width and, when a word ends on the last column, carries the following space to the next row, so question rows start at the heading's column or one past it; choices, the `>` field and locked answers sit two columns in. `tui.rs` reads by those columns and is checked against `fixtures/tui/clarify-corpus.jsonl`, random asks drawn by Hermes's own `ClarifyPrompt` (`scripts/hermes-clarify-corpus.sh`). | `╭─ title ─╮` box, `▸` question, numbered choices, `Other` last, `? ❯` prompt. The Other digit switches to free text. |
| Clarify (text) | The active question shows a `>` field; type and Enter. | `✎ ❯` prompt, type and Enter. |
| sudo / secret / vault | Masked prompt: `🔐 sudo password required`, `🔑 <prompt>` + `for ENV_VAR`, `🔐 Unlock <manager>`, `🔢 Verification code for <site>`, then a `>` field. Read as `Secret`, its `need` taken from that wording (`masked.rs`): an unknown label falls back to `a password` / `a secret` / `a code` by icon. Answered as text, a pause, Enter. | Prompt symbol becomes `🔐 ❯` / `🔑 ❯`. Read as `Secret` with the icon's fallback `need`. |
| Working bar | `─ <face> <verb>… · 10m 1s │ opus 5.5 │ 223.4k/1M │ [██░░] 22% │ …`; shape changes with width (`references/harness-screens.md` in the agent-terminal-dev skill). | `── ⠦ 💻 <action> · 4m · ↓ 12 tok ──`; not read. |
| Interrupt | Esc Esc. Never Ctrl+C: it exits an idle Hermes and only clears a draft. | Same. |
| Prompt | Text, a 300 ms pause, then Enter: back to back, Enter sometimes landed before a long text and left it unsent. | Same; `send-keys enter` in a raw herdr pane inserts a newline there, which is why the host starts the TUI. |
| Queue | Dock above the input: `Queue · N queued`, `1. text`, `+N more`. | Not read. |
| Subagents | `delegate_task` runs children in the background, so the parent can sit `ready` while they work. A dock above the status rule: `▾ 2 live agents · Ctrl+T expand · Ctrl+R collapse`, then per child `● <goal> 27s` and `↳ <last tool>`; collapsed it is one line `▸ 2 live agents · <activity> · …`. The status rule also shows `⛓ N` (background delegation batches, not children). Glyphs: `●` running, `○` queued, `◐` finalizing. `/agents` (Ctrl+T) opens a full overlay with each child's transcript; not read. The dock vanishes when every child reports, and the report arrives as a `Note` turn. | A different dock (` ● <goal> · Ns · <activity>`); not read. |
| Transcript | The profile's store, `<HERMES_HOME>/state.db` (`~/.hermes/profiles/<name>/state.db` under `hermes -p <name>`), not the screen. The host finds the pane's Hermes in `/proc` by `HERDR_SESSION` + `HERDR_PANE_ID`; the TUI's node child carries the resolved `HERMES_HOME`, `HERMES_CWD` and `HERMES_TUI_ACTIVE_SESSION_FILE` (`{"session_id": …}`, rewritten on every session change, pruned with the scratch dir after a day idle). Session order: that file, the `Session:` banner, the terminal title's session title, the process start, the newest session in the folder (`store.rs`). | Same store; the profile comes from `-p`/`--profile`, a profile `HERMES_HOME`, then `active_profile`. No active-session file. |
| Failed turn | Under the prompt echo `❯ <prompt>` (wrapped lines three columns in): a gutter line `┊  <reason>` in the provider's or resolver's own words (`⚠️ No usable credentials found for provider 'zai'. …`, `⚠️ Something went wrong …`), then the gateway's notice as its own paragraph: `Your request was not processed. …` or `This turn did not complete. …`. The notice is the same for every provider, so it marks the failure (`failure.rs`). A failure before the turn starts (no key, no endpoint) stores nothing; a later one stores your row and the bare notice. A dead endpoint retries for minutes under the working bar instead of failing. Fixtures: `tui/failed-*.txt`. | Bare text between rules with no notice; not read. |

herdr's detection (`roles/user_tools/files/herdr-agent-detection/hermes.toml` in pi-remote-infra) reports blocked from the CLI's prompt state icon; for the TUI it reported `blocked` on the captured approval and sudo prompts.

Known gaps:
- A collapsed dock (`▸`) gives the count only, so the zen strip has no rows to open until the dock is expanded again.
- The classic CLI's subagent dock is not read.

## Claude Code

Captured from Claude Code 2.1.318 (Ink) in a scratch herdr session; screens in `crates/claude/tests/fixtures/`. The host starts plain `claude`: the user's settings decide the permission mode (Miguel's default is auto mode, which answers most tool approvals itself).

| | Claude Code |
| --- | --- |
| Approval | Under a full-width `─` rule: the tool (`Bash command`), a `Tip:` line, its description, the command between dashed `╌` rules, `Do you want to proceed?`, then `❯ 1. Yes`, `2. Yes, and don't ask again for: …`, `3. Yes, and switch to auto mode …`, `4. No`, footer `Esc to cancel · Tab to amend`. Read as `Choose` with the command in the text; a bare `Yes`/`No` list reads as `Approve`. Esc (or `No`) denies and leaves `Interrupted · What should Claude do instead?`. |
| Folder trust | On the first start in a folder: `Accessing workspace:`, the path, `Quick safety check …`, then an unnumbered list `❯ No, exit` / `Yes, I trust this folder`, footer `Enter to confirm · Esc to cancel`. herdr says `blocked`. |
| Clarify (`AskUserQuestion`) | Under a rule: `☐ <header>`, the question, `❯ 1. Red` with an indented description under each choice, `N. Type something.`, then under a second rule `Chat about this`, footer `Enter to select · ↑/↓ to navigate · Esc to cancel`. The phone gets the choices plus `Type something.`; `Chat about this` is left out. A digit does not pick; the adapter walks the cursor with arrows, waits 250 ms, presses Enter. A `Reply` walks to `Type something.`, types there (the row turns into the text) and presses Enter. |
| Keys | Every ask is answered by walking the cursor from where it sits, so a list whose cursor already moved still gets the right row. |
| Working bar | `<spinner> <Verb>… (2s · ↓ 113 tokens · thought for 2s)` just above the composer; spinner glyphs `· ✢ ✳ ✶ ✻ ✽ *`; it shows without brackets for its first moment. It hides while a reply streams in, but the footer keeps `esc to interrupt` for the whole turn, so the bar is then sent without verb or clock. Finished rows (`✻ Cogitated for 5s · done 4:28 PM`) have no `…` and are not read. |
| Interrupt | One Esc. Two open the rewind menu on an idle Claude. A queued prompt starts right after. |
| Prompt | Text, 250 ms, Enter; text with line breaks as one bracketed paste. A prompt sent while a turn runs queues (`❯ <text>` and `ctrl+enter to send now` above the composer). |
| Queue | Read from the log: `queue-operation` `enqueue` (with the text), `dequeue` (oldest starts), `remove` (with the text). Claude's own `<task-notification>` entries queue the same way and are not shown. |
| Transcript | `~/.claude/projects/<cwd with every non-alphanumeric as ->/<session>.jsonl`. herdr reports the session id (`agent_session`), so two Claude panes in one folder keep their own logs; a named session with no log yet is a fresh Claude and shows an empty chat. Without an id, the newest log in the folder. Mapping: `user` text → you (`isMeta`, compact summaries, `<command-name>`/`<local-command-…>`/`<bash-…>` bookkeeping and `[Request interrupted…` dropped; `<task-notification>` → a note with its `<summary>`), `assistant` text → agent, `tool_use` → a tool line (`Agent` → delegated, `AskUserQuestion` → asked, MCP `mcp__<server>__<tool>` by its tool, titled by the server when called without arguments), `system` `compact_boundary` → compacted, `isSidechain` (subagents) left out. Replies are logged whole, so `complete` is always true. |
| Subagents | Background agents (`Agent` with `run_in_background`) draw a dock under the footer while they run, also after the turn that started them: `● main`, then per agent `◯ <type>  <name>` and on the right `11s · ↓ 39.3k tokens`. Read from the dock (name, clock); the activity is the last tool in `<session>/subagents/agent-*.jsonl` whose `.meta.json` `description` is that name (`SubagentHandback` skipped). `meta.finished` is not reliable, so the dock decides who is live. The ask and working readers look above the dock. The footer's `← 1 agent` is always there and is not a subagent. |
| Slash list | `claude -p --settings '{"disableAllHooks":true}' --input-format stream-json --output-format stream-json --verbose` in the host's home, sent an SDK `initialize` control request: the answer's `commands` are what the composer completes (built-ins and skills; skills end in a `(user)`/`(project)`/`(plugin…)` tag, which marks them `Skill` and is dropped). No model call, no session written, and hooks off so the read never fires SessionStart hooks. `__`-prefixed internals are left out. Sent `/context` runs as typed. |
| Photos, videos | A pasted image path becomes `[Image #N]`; each photo is pasted alone with 500 ms between, then the caption. Claude stores the image itself, re-encoded when large (a 2048 px phone photo became 1500x2000), with `[Image #1][Image #2] caption` as the text, so the adapter reads one photo per image block and the host puts back the ids of the uploads it pasted into that pane (`sent_media.rs`, in memory). Videos go as `[Video attached at: <path>]` lines. |
| Secrets | Claude Code draws no masked prompt of its own. |

## Codex

Captured from Codex CLI 0.166.0 (ratatui) in a scratch herdr session; screens in `crates/codex/tests/fixtures/`. The host starts plain `codex`: `~/.codex/config.toml` decides model, sandbox and approval policy.

| | Codex |
| --- | --- |
| Approval | Under the transcript: `Would you like to run the following command?`, `Environment: local`, `Reason: …`, `$ <command>`, then `› 1. Yes, proceed (y)`, `2. Yes, and don't ask again for commands that start with … (p)`, `3. No, and tell Codex what to do differently (esc)`, footer `Press enter to confirm or esc to cancel`. Read as `Choose` (labels without their `(y)` shortcut), or `Approve` when the list is just Yes/No. Here a digit confirms at once. |
| Folder trust | `Folder access`, the path, `Trust this folder? …`, `› 1. Trust and continue` / `2. Quit`, footer `enter continue · esc quit`. Here a digit only moves the cursor. |
| Update prompt | At start when a newer version exists: `Update available · 0.166.0 → 0.167.2`, `› 1. Update now (runs npm install -g @openai/codex)`, `2. Skip`, `3. Skip until next version`, footer `enter continue · esc skip`. herdr says `blocked`. |
| Keys | Because digits confirm in one picker and only move in another, the adapter always walks the cursor with arrows and presses Enter. The ask is the list closed by a footer naming both Enter and Esc; it starts below the last transcript entry at the left edge (`•`, `›`, `■`). |
| Working bar | `• Working (8s • esc to interrupt) · 1 background terminal running · /ps to view · /stop to close`, the model in the footer under the composer (`GPT-6.1-Sol medium · <cwd> · <title>`). Sent as verb, clock, the model, then the notes without their `/` hints. The row hides while a reply streams in, and so does the bar. |
| Interrupt | One Esc; the transcript shows `■ Conversation interrupted`. |
| Prompt | Text, 250 ms, Enter; line breaks as one bracketed paste. Enter during a turn steers it: the text joins the running turn (logged as a second user message), so nothing waits in a queue. |
| Transcript | The thread's rollout JSONL. Codex lists threads in `~/.codex/state_5.sqlite` (`threads`: `cwd`, `name`, `source`, `rollout_path`); its terminal title is `<thread name> \| <folder>`, so the pane maps to the newest interactive (`source = 'cli'`) thread in its folder with that name. A bare folder title means no thread is named yet (a fresh Codex) and shows an empty chat. Mapping from `event_msg` `item_completed`: `UserMessage` → you, `AgentMessage` → agent, `CommandExecution` → ran (the `bash -lc` script), `FileChange` → edited (file names), `McpToolCall` → its tool, `Extension` `web.search` → searched/opened, `clock.sleep` → waited, `ImageView` → read, `ContextCompaction` → compacted. Reasoning and subagent activity are left out. A reply is logged once complete; an interrupted one is not logged at all. |
| Subagents | No list on screen, only transcript lines (`Started /root/alpha`, `Completed /root/alpha`). Read from the parent rollout: `SubAgentActivity` items, `started` then `completed` or `interrupted`, keyed by the child's thread id; the name is the last part of `agent_path`, the clock runs from `started`. A child's activity comes from its own rollout (found by id in `threads`): the command in its last `exec_command` call, which is logged when it starts, or else its last finished tool. |
| Slash list | `/` completes only built-ins (skills go under `$`), and nothing lists them, so `crates/codex/src/commands.txt` is the popup as Codex 0.166.0 drew it, 56 commands in its order. Recapture it after a Codex upgrade: a bare `/` does not reopen the popup after Esc, so type `/m`, delete the `m`, and walk it with Down. Sent `/status` runs as typed. |
| Photos, videos | A pasted image path becomes `[Image #N]`; photos are pasted one by one, then the caption. The rollout's `UserMessage` lists each as `local_image` with its path, so the id is the upload's file name; images pasted from anywhere else have no id the phone knows and are left out. Videos go as path hints. |
| Secrets | Codex draws no masked prompt of its own. |

## Starting an agent

A harness can open on a question before it takes input (a folder trust or update prompt). The host's Start waits until herdr says the agent is ready for input **or** blocked, answers `started`, and the question reaches the phone as an ordinary `Asked`.

## Adding a harness

1. A crate `crates/<name>` implementing `at_harness::Adapter`, pure, with captured screens as fixtures for every row of the table above.
2. A `Harness` variant in `at-proto`, mirrored in `messages.dart` and `hasTurns` (`app_state.dart`). Until then the pane rides as `Harness::Other(<agent>)` with no zen view. Apps from this one on read a name they do not know as `Other`, but older APKs reject the fleet, so the variant still ships with an APK.
3. One entry in `adapters::ALL`.
4. A section here, written from captures, not from memory of the harness's usual format.
5. Before trusting the transcript reader, run it over every real log on devbox (read-only) and count blank tool titles; it should be close to 0.
