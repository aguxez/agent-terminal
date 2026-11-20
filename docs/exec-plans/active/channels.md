# Workspaces as channels, over a runtime that only owns ptys

Last verified: 2026-11-20

Status: drafting
Owner: unassigned
Final outcome:

## Objective

- Task: stop treating herdr's session model as the host's model. Run the host
  on herdr-core as the pty/multiplexer, and keep everything that is about
  agents — who exists, what it is doing, who talks to whom — in the host.
  Workspaces then become communication channels: a named conversation with
  members and an ordered message log, in the shape Miguel described as
  "like Slack", so the communication primitive that is coming has something
  to route messages inside.
- Why:
  - Herdr's effort is in herdr-core (`docs/exec-plans/active/herdr-core.md`,
    DECISIONS 40). Core deliberately has no workspaces, tabs or panes: it
    moves bytes and reports what a program says about itself. That is exactly
    the layer we do not want to own, and exactly the layer we cannot keep
    borrowing from a preview binary for the parts that are ours.
  - The adapters are screen readers because nothing better was available.
    Decisions 14, 18, 47 and 49 each end with "what would change it: a
    machine-readable channel". A message log per channel is that channel.
  - Workspaces are already half-invented by us: on core the host fabricates
    them (`crates/host/src/hc.rs:450`, `:469`). Making them channels is
    finishing a move that already started, not a new concept.
- Non-goals: forking herdr-core (option c below, not recommended); switching
  the live host now (decision 40's switch conditions still stand); a public
  Hermes 7501 PR (declined 15 Nov 2026); any change to what the app shows
  without Open Design first.

## What the runtime owns today (measured 2026-11-20)

The whole herdr-core surface the host touches is ten RPCs
(`grep -rn -o -E '"(terminal|events|doc|file|machine|templates|server)\.[a-z_.]+"' crates/host/src/hc.rs`):

| RPC | What it is | Host caller |
| --- | --- | --- |
| `terminal.run` | spawn a pty + program, with labels | `Runtime::create_tab`, `create_workspace`, `start_agent` |
| `terminal.attach` | raw byte stream, framed channels for DATA | `mirror::run_core` |
| `terminal.send` | paste; refuses a blocked program, waits for quiet | `Runtime::prompt`, `start_agent` |
| `terminal.keys` | named keys | `Runtime::press` |
| `terminal.read` | screen as plain text | adapters, derived status |
| `terminal.list`, `terminal.get` | terminals and their state | `Core::snapshot`, `pane` |
| `terminal.label` | our `workspace` / `agent` / `name` labels | `Runtime::start_agent` |
| `terminal.kill` | end a terminal | `close_pane`, `close_tab`, `close_workspace` |
| `events.subscribe` | snapshot then ordered events, 15 s heartbeat | `Runtime::subscribe` |

Nothing else: `doc.*`, `file.*`, `machine.*` and `templates.list` are unused.

What the host already owns on top, and must keep owning: the fleet projection
(`fleet.rs:136`), agent identity and status (OSC 7501 plus the derived
fallback for Hermes), every adapter, pairing/osewa, the mirror, the session
list, zen, voice. `Runtime` (`crates/host/src/runtime.rs:21`) is an enum —
`Tui(herdr::Client) | Core(Core)` — with 18 methods, and its data types are
still herdr's, re-exported at `runtime.rs:18` (`Snapshot`, `PaneInfo`,
`AgentInfo`, `WorkspaceInfo`). So today the seam isolates the calls, not the
model: a third backend is a third enum arm, not an `impl`.

Facts that decide the shape of this plan:

- **Core has no workspaces.** The host invents them: `hc::workspace_of` is
  "the label the host gave it, else the cwd" (`hc.rs:450`) and
  `hc::snapshot_of` groups terminals into them (`hc.rs:469`, "Core has no
  workspaces of its own").
- **The phone's `Workspace` is a place.** `crates/proto/src/lib.rs:96` nests
  `panes` inside it and carries `repo`, `linked_worktree` and `path`; a
  worktree *is* a workspace (DECISIONS 31), `CloseWorkspace` kills every pane
  in it (`runtime.rs:243`), and Home counts, Next order and the drawer all
  read through that nesting.
- **A pane belongs to exactly one workspace.** Channels are many-to-many and
  are a conversation, not a folder. Overloading `Workspace` breaks nesting,
  close semantics and worktree identity at once.
- **`hc` is not installed on devbox** (`which hc` is empty; herdr 0.9.5 is the
  TUI). The core path was verified against a scratch core from the release
  tarball, so nothing here is blocked, but phase 0 installs it.

## The boundary rule

herdr-core may lose every RPC except those ten and this host does not care.
If a proposed feature needs an eleventh — a channel call, a query, a status
channel — that is the fork/own-runtime decision point, and it is taken then
with evidence, not pre-emptively.

## The model: place, member, channel

Three separate axes. Today two of them are fused into `Workspace`.

- **Place** — where a process runs: cwd, repo, worktree. Today's `Workspace`
  minus `panes`. Stays as it is.
- **Member** — an agent or a shell, with an id that outlives any channel and
  any place. Today's `Pane`, lifted out of its workspace.
- **Channel** — a named conversation: `{ id, name, topic?, members, log }`.
  Many-to-many with members. A channel has no cwd and owns no process.

The primitive a channel carries is a **message**:
`{ id, channel, author (Miguel | member | system), kind, body, ts }`, appended
to a per-channel log the host writes, ordered by a host-wide monotonic `seq`
(the role `Revision` plays for the fleet). A prompt sent to an agent is a
message that also travels to its pty; an agent's turn, question or completion
is a message when its adapter or 7501 says so. Screen reads stop being the
only source of truth for agents and become the fallback for harnesses that
report nothing (Hermes today).

What this buys: orchestration becomes "who is in this channel, what is the
last thing each of them said, who is blocked" from the log, instead of a poll
of every pane's screen.

## Options

a. **Channels in the host, core stays the multiplexer.** Channels, membership
   and the log are host state; herdr-core (or the TUI) keeps doing ptys.
   Works on both runtimes on day one, no fork, no new binary to pin.
   Cost: the conversation log is ours while the ptys are herdr's, so a core
   restart keeps the ptys (`--keep`) and the log separately.
b. **Our own runtime** (`crates/runtime-local`, ptys + a VT crate in-process),
   implementing the same seam. Full control of registry and transport, no
   preview binary in the path. Cost: rebuild status, attach framing, history,
   lifecycle and the mirror's assumptions — the largest of the three.
c. **Fork herdr-core** and add channel/registry RPCs. Most power against a
   "preview" schema that only promises not to break clients, and we would own
   its ghostty submodule and release process.

**Recommendation: (a), with the seam made a trait first (phase 1) so (b) is
a later `impl` and not a rewrite.** Take (c) only on the trigger the herdr-core
plan already sets: the TUI unmaintained and core stalling on what we need.

## Phases

Each phase is its own PR with `cargo clippy --all-targets -- -D warnings` and
`cargo test` green, and leaves the host shippable on the TUI.

### Phase 0: see a core host on Miguel's phone (no code)

The point is for Miguel to look at the existing `--runtime core` host on his
own phone before anything is built on it. Everything below already exists;
the work is running it as a scratch stack.

1. Install `hc` at user level from the release tarball, never `install.sh`
   (it restarts a core): read `https://releases.herdr.dev/core/latest.json`,
   take `targets.linux-x86_64.{url,sha256}`, check the sha, put the binary in
   `~/.local/bin`. Pin it later in pi-remote-infra if we migrate.
2. Start a scratch core with its own session name (`HC_SESSION=at-phone`);
   it gets `$XDG_RUNTIME_DIR/herdr-core/at-phone.sock` and state under
   `~/.local/state/herdr-core/at-phone`.
3. Run a test host beside the live one — own ports, own mint socket, real
   osewa, `--device-name-prefix at-dev-`:

       agent-terminal-host serve --runtime core --session at-phone \
         --host-name "devbox core" --gateway-port <free> --pair-port <free> \
         --mint-socket $TMPDIR/at-core-phone/pair.sock \
         --device-name-prefix at-dev- --osewa-bin <osewa>

   The pair code carries the test gateway port, so the phone's forward reaches
   it (`app/lib/app_controller.dart:154` forwards to `pairing.gatewayPort`).
   `devbox-expose` the pair port and pass the printed URL as `--pair-url`.
4. `agent-terminal-host pair --mint-socket … --pair-url …`, then Miguel scans
   the QR with his phone. The enrollment reads `at-dev-… · <fingerprint>`.
5. From the phone: new workspace, start Hermes and (when logged in) Claude,
   a send, a clarify answer, the raw view, Stop. Screenshot what is wrong; the
   phase D list in `docs/exec-plans/active/herdr-core.md` is the checklist.
6. Clean up: kill the terminals, `hc server stop`, remove that core's state
   dir, stop the test host, `devbox-expose --remove <slot>`, and delete only
   the `at-dev-*` line this enrollment added.

Done when Miguel has looked at a core host on his phone and said whether to
work toward it.

To confirm at the start of the run, not assumed here: the exact `hc`
subcommand that starts a core server, and that a scratch core is reachable over
the existing osewa server on `100.89.161.105:7322`. The phase D recipe in the
`agent-terminal-dev` skill's `herdr-runtime-landscape` reference worked with a
real osewa and a `devbox-expose`d pair port; this plan does not re-derive it.

### Phase 1: the seam becomes a trait (pure move)

Finish what phase A of the herdr-core plan started.

1. `trait Runtime` with the 18 methods, and host-owned data:
   `RuntimeFleet`, `RuntimePane`, `RuntimeAgent`, `Episode(u64)` in place of
   herdr's `Snapshot`/`PaneInfo`/`AgentInfo`. `fleet.rs` reads the host's
   types; proto never sees a backend type.
2. `TuiRuntime` (today's `herdr::Client`), `CoreRuntime` (today's `Core`) and
   `FakeRuntime` implement it. No behaviour change.
3. Done when `grep -rn "herdr::" crates/host/src` lists only `tui_runtime.rs`,
   its tests and `main.rs`, and every existing test passes unchanged in
   meaning.

### Phase 2: `Channel` in proto (additive)

1. Add `Channel { id, name, topic?, members: Vec<PaneId> }`, `ChannelId`, and
   `Pane.channels` (`skip_serializing_if` empty). `Workspace` keeps `panes`.
2. `ServerMsg::Channels(Vec<Channel>)` as a whole new message, safe to ship
   before the app knows it; a channel message kind needs the APK in the same
   release (`references/proto-contract.md`).
3. No app behaviour in this phase: the app receives and ignores, so the proto
   lands while the design is still being drawn.

### Phase 3: the channel store and the message log

1. Host-side store: channels, membership, and an append-only log per channel
   with a host-wide `seq`; one writer, so ordering is total.
2. Producers: `Runtime::prompt` and `Runtime::start_agent` append Miguel's
   message; adapters and 7501 append agent turns, questions and finishes
   keyed by member; the host appends its own events (started, closed,
   blocked, failure).
3. Read side: the log answers "last message per member" and "who is blocked"
   without touching a screen, which is what orchestration and the voice
   conductor's `fleet()` need.
4. Persistence: decide open question 3 before writing code.

### Phase 4: status and orchestration on top of the log

1. Pick the status source per harness: our own registry for panes we spawned,
   7501 where the harness reports it, screen reads only where neither exists.
2. Demote the adapter's screen paths to the fallback they become, one harness
   per PR, parity kept (`references/harness-parity.md`).
3. The orchestration surface (ask, wait, fan out, who needs a human) reads the
   log and the registry, not the fleet snapshot.

## Open questions

1. Does a channel outlive its agents? (Recommended: yes — the log is the
   record of the conversation, the members are just who is currently in it.)
2. Is one agent in several channels at once, or exactly one? (Recommended:
   several; that is what makes them channels rather than tabs.)
3. Does the log survive a host restart and a core restart, and where does it
   live — a host file, or core's `doc` so Moshi and the Herdr app see it?
4. Is channel membership also the routing rule (a message to a channel is
   queued to its members' ptys), or only visibility for now?
5. Does the phone need per-channel unread state and paging? That is a design
   question for Open Design, answered there before any phase 2 UI work.

## Acceptance

- The host serves core with no herdr-specific type in its own code (phase 1).
- A channel exists in proto and in the host store, and a message to an agent
  and back appears in the log with a total order (phases 2-3).
- Orchestration reads membership and the log, and answers "who is blocked and
  what did they say" without a screen read for at least the harnesses that
  report 7501 (phase 4).
- No feature in any phase adds an eleventh herdr-core RPC.

## Progress

- 2026-11-20: drafted from a conversation with Miguel (agreed: separate from
  herdr, keep core as the pty/multiplexer, build the agent layer on top,
  channels as a new axis). Nothing built; nothing measured beyond the pointers
  below.

## Decision Log

- 2026-11-20: channels are a new axis, not a redefinition of `Workspace`.
  `Workspace` stays the place (cwd/repo/worktree); `Channel` is the
  conversation. Overloading `Workspace` breaks pane nesting, `CloseWorkspace`
  and worktree identity.
- 2026-11-20: herdr-core stays a dumb multiplexer; the registry, orchestration
  and the message log are host-side. The tenth-RPC rule above is the tripwire
  for ever forking it.
- 2026-11-20: phase 1 first, because it turns the seam from an enum into a
  trait and makes "our own runtime" (option b) an `impl` later instead of a
  rewrite.
