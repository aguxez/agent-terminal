# Voice: talk to the fleet through a conductor on the host

Last verified: 2026-12-05

Status: shipped (phases 0–3: #72, #73, #74, #79, hardened in #84; deployed as `redil-voice.service`)
Owner: orchestrator
Final outcome: Miguel runs the fleet by voice from Redil's Home with the
screen off: `redil-voice` on the host hears him (Parakeet), thinks with Claude
Code headless over the fleet MCP tools, and answers with Piper. Since then the
default brain is Sonnet 5.5 at effort low, with smart-turn-v3.2 end-of-turn
(#259) and Canvas tools (#260). Not done: phase 2's 30-minute battery
measurement was never written here, and the link still carries PCM16 (open
question 1). Where speech is lost is `docs/exec-plans/active/voice-loss.md`.

## Objective

- Task: Miguel turns voice on from Redil's Home and runs the fleet by talking,
  with the phone in his pocket and the screen off. He can start agents, prompt
  them, answer their questions and stop them. A conductor on the host turns what
  he says into the same calls the app makes, and answers in speech. It also
  speaks up when an agent needs him or finishes.
- Why: dictation (decision 32) only fills the zen message box, and only with
  the app open. Driving several agents hands-free needs speech in both
  directions and something on the host that knows the fleet.
- Design: Open Design decisions AS, AT, AU and AV, step 15
  (`app/sheet.html?demo=voice`, `voiceon`, `voicelisten`, `voicework`,
  `voicespeak`, `voiceask`), the voice glyph and band in
  `design-system/DESIGN.md` §6 and §7. A glyph above Home's foot turns voice
  on or off with one edge that crosses Home (AT on, AV off). The band stays
  open while voice is on (`listening…`, `working…` while the host thinks,
  `speaking…`, the level), and its bars hand over between states through the
  glyph (AU). No words of the conversation are drawn.
- Non-goals: a wake word (activation is the glyph), voice inside the terminal
  (dictation stays as it is), iOS in the first cut, and training any model
  before the measured gaps below call for it.

## Measured state (devbox, 2026-11-16)

devbox is a Ryzen 5 2600 (12 threads, 30 GB). Its GTX 1650 Super has no NVIDIA
driver, and installing one needs sudo, so everything below ran on the CPU. Load
average was about 5 during the runs. Benchmarks used a scratch venv with the
`sherpa-onnx` Python wheel.

| Piece | Model | Result |
| --- | --- | --- |
| STT | Parakeet TDT 0.6B v3 int8 (the app's model) | 5.3 s of Spanish in 0.84 s at 4 threads (1.23 s at 2); 3.8 s of English in 0.69 s. Load 3 s. Transcripts correct. |
| TTS | Piper `vits-piper-es_ES-davefx-medium` (79 MB) | 7.1 s of audio in 0.88 s at 2 threads. Not listened to yet. |

- `sherpa-onnx` 2.0.1 (the app's major version) refuses Piper VITS models:
  `phoneme_codepoints is empty, no lexicon, and no frontend available`. 2.0
  removed the bundled espeak-ng and expects phonemes from outside. The host
  pins the Rust crate at 1.13.8, which still bundles it (phase 1).
- tiny-voca (n4ze3m) was considered for TTS and rejected: English only, and
  its phonemizer is a separate Python package.
- End-to-end latency from the end of speech to the first sound back is an
  estimate, 2 to 3.5 s: VAD hangover, STT, the conductor's first sentence, and
  TTS of that sentence. Only STT and TTS are measured.

## Architecture

```
 phone (Redil)                                    devbox
 ┌──────────────────────────────┐   osewa link   ┌──────────────────────────────────────────┐
 │ glyph (AS) → foreground      │                │ redil-voice (new user unit)              │
 │ service, type microphone     │ forward(       │  ├ audio server 127.0.0.1:7463           │
 │  ├ mic 16 kHz → VAD (Silero) │ "localhost",   │  ├ STT: Parakeet int8, per VAD segment   │
 │  ├ speech segments → Opus    ├──7463)────────►│  ├ conductor: LLM turn loop + fleet tools│
 │  ├ playback of the answer    │◄───────────────┤  ├ TTS: Piper, sentence by sentence      │
 │  └ band: level from mic PCM  │                │  └ gateway client ("conductor")          │
 │    or from playback          │                │        │ at-proto, 127.0.0.1:7461        │
 └──────────────────────────────┘                │ agent-terminal-host (unchanged) → herdr  │
                                                  └──────────────────────────────────────────┘
```

- **The conductor never talks to herdr.** It is a gateway client like the
  phone. It sends `Hello { client: "conductor" }` and uses `Fleet`, `Changed`,
  `Asked`, `Turns`, `Start`, `Send`, `Answer`, `Stop`, `Terminate`,
  `CreateWorkspace`, `CreateWorktree` and `CloseWorkspace`. It gets the host's
  guards for free: the answer's episode, the `confirm_sent` retry, safe Stop
  keys per harness, and Esc Esc for Hermes. The host's `Runtime` boundary
  (#68) keeps herdr versus herdr-core below the gateway, so the conductor does
  not change when the backend does.
- **A separate process, not a module in the host.** The models take about
  1 GB. An LLM loop or ONNX crash must not take the phone's gateway down. It
  needs its own `MemoryMax`, pin and Ansible role, next to `agent_terminal`.
- **Audio has its own forward.** `OsewaLink.forward(host, port)` (`packages/at_native/lib/at_native.dart`) already opens
  a loopback port to any server-side port, so 7463 needs no osewa change. Audio
  never rides the JSON gateway, so a burst of audio can't delay fleet messages.
- **Nothing about voice is stored on the phone or shown on screen.** The phone
  draws only the state (decision AS). It computes the band's level locally:
  from mic PCM for `listening…`, the way `app/lib/voice/voice_input.dart:81`
  does for dictation, and from the playback buffer for `speaking…`.

## Contracts

### Audio stream (phone ↔ voice, port 7463)

Length-prefixed frames over one TCP connection. Each frame is one byte of
kind, a big-endian u32 length and the payload (at most 64 KiB). Control frames
with fields carry JSON; audio frames carry one raw Opus packet. Rust shapes
live in `crates/voice/src/audio/frame.rs` (`redil_voice::audio::frame`), and
the Dart side mirrors them in `app/lib/voice/`. Kinds (phone's below 0x80,
host's from 0x80):

- phone → host: 0x01 `hello { proto: 1, device, codec }`, 0x02 `speech_start`,
  0x03 `audio`, 0x04 `speech_end`, 0x05 `barge_in` (you started talking over
  the answer), 0x06 `bye`.
- host → phone: 0x81 `ready`, 0x82 `thinking`, 0x83 `say_start { turn }`,
  0x84 `audio`, 0x85 `say_end { turn }`, 0x86 `error { reason }`, 0x87
  `about { pane }` (what is said now is about that agent; decision AS).
- `codec` in the hello names how `audio` frames are encoded, both ways, and
  absent means Opus: 16 kHz mono from the phone, 24 kHz mono from the host,
  20 ms packets. `codec: "pcm16"` is signed 16-bit little-endian mono at the
  same rates (640 bytes from the phone, 960 from the host per frame).

How the two ends use them (fixed in phase 1, the phone follows in phase 2):

- A connection is a voice session only once it sends `hello` with proto 1,
  within 5 s. Then a newer phone ends the older session; a connection that
  never says hello (an HTTP probe hit the port within seconds of every start)
  gets `error` and is dropped without touching the live one.
- The host sends a sentence's audio as soon as it is made, not paced to real
  time. `say_end` means no more audio for that run, not that playback ended:
  the phone plays from its buffer and draws `speaking…` from it.
- On `barge_in` the phone drops what it has buffered; the host stops making
  audio at once, and the rest of that turn is never spoken. The brain still
  finishes the turn unheard, so a cough never cuts an action in half; what
  Miguel said then arrives as a new utterance and interrupts it if it is still
  running.
- `turn` counts the host's runs of speech in the connection; a template line
  (an agent's question) is a run of its own.

Opus keeps a segment at about 24 kbps. Whether Opus encoding on Android is
worth its cost over 16-bit PCM (256 kbps) is decided in phase 2 with a
measurement, not assumed. Auth: only the paired phone can reach 7463, through
its own osewa link, the same trust as 7461. The port binds 127.0.0.1 only.

### Fleet tools (the conductor's actions)

These are served as an MCP server, so any agent (a Hermes pane, Claude) can
drive the fleet by text with the same tools.

| Tool | Gateway message | Confirmation |
| --- | --- | --- |
| `fleet()`: a short summary per workspace (repo, branch, agents and states) | reads `Fleet`/`Changed` | none |
| `read(pane, last)`: the agent's last reply, shortened | `Watch` → `Turns` → `Unwatch` | none |
| `tell(pane, text)` | `Send` | none |
| `start(workspace, harness)` | `Start` | none |
| `new_workspace(folder)`, `new_worktree(workspace, branch)` | `CreateWorkspace`, `CreateWorktree` | none |
| `answer(pane, choice)` | `Answer` with the episode from the `Asked` it read | allow: once only, and only on "sí, confirmo" to the spoken question that named the command (else a confirmation first); lasting permissions only from the phone; deny, options and text: none |
| `stop(pane)`, `terminate(pane)` | `Stop`, `Terminate` | none when Miguel asked in that turn (decision 44); a spoken yes on a turn nobody spoke in |
| `close_workspace(workspace)` | `CloseWorkspace` | spoken yes that names the workspace |

The conductor never sends `Opened`: only the app marks an agent seen.
Ambiguous names ("the datfit one" with two agents there) get a question
back, never a guess.

## Conductor behaviour

- **Event-driven, not a running loop.** The process stays up with models
  loaded, but the LLM runs only on a trigger:
  1. A VAD segment, after it is transcribed.
  2. A fleet event that passes a fixed filter, not the LLM: blocked speaks now
     (a template with the question's text) for every agent; done gets one LLM
     sentence from the agent's last reply, but only for agents started or
     prompted by voice in this voice session; working stays silent.
- **One turn is bounded.** The loop is LLM → tool → result → LLM, up to about
  5 steps, then text to speech, streamed sentence by sentence. A turn never
  waits on an agent: `tell` ends when the host confirms the send, and the
  agent's finish arrives later as an event.
- **Concurrency.** One turn at a time. Events queue while you speak or while
  a turn runs. `barge_in` cancels the LLM stream and TTS at once, and your
  segment starts a new turn.
- **Memory.** The conversation lives in memory for one voice session, from
  the glyph on to the glyph off (or about 10 minutes idle). Each call gets a
  fresh fleet summary instead of an old one in the history.
- **Language.** It answers in the language you spoke. Parakeet v3 detects
  Spanish and English itself. Technical words inside Spanish (branch names,
  `push`, harness names) are a known TTS weakness (see Later).

## Brain: Claude Code, headless (decided 2026-11-16)

The conductor's LLM is Claude Code run as one long-lived headless process per
voice session, not a hand-written API loop:

```
claude -p --input-format stream-json --output-format stream-json --verbose
       --include-partial-messages --model sonnet --effort low
       --mcp-config <session>/mcp.json --strict-mcp-config --tools ''
       --allowedTools 'mcp__fleet__*' --no-session-persistence
       --settings '{"disableAllHooks":true}' --system-prompt <conductor.md>
```

- Each trigger (a transcript, or an event that passed the filter) is one
  user message on stdin. Partial text streams back on stdout, and the voice
  service cuts it into sentences for TTS as it arrives.
- Its only tools are the fleet MCP server's. Built-in tools (shell, file
  edits, web) are not allowed. No user `CLAUDE.md` is loaded. Hooks are off,
  or `moshi-hook`'s SessionStart fires.
- Barge-in sends an interrupt control request on stdin. Claude answers
  every user message with exactly one `result`, an interrupted one too, so
  the driver counts messages against results and drops what belongs to a turn
  already cut off. Measured live: a barge-in 0.5 s into a turn, and the next
  answer's first sentence 1.3 s after it.
- **Model: Sonnet 5.5, effort low since #259 (Miguel, after the phone trial;
  it was Opus 5.5 medium from the phase 0 eval below).** The model is a flag (`--model
  opus` brings Opus back), so changing it needs no build.
- **Auth:** the Claude Code login on devbox (`claude auth status`:
  `authMethod: claude.ai`, Max plan quota), never a token copied into a
  file. It was logged out on 2026-11-16 until Miguel logged in again.
- **Nothing Miguel says stays on disk:** `--no-session-persistence` keeps
  the session out of `~/.claude/projects/` and `history.jsonl`, and
  `CLAUDE_CODE_DISABLE_CLAUDE_MDS=1` / `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`
  keep user memory out of the prompt. Checked after a live run: no projects
  folder and no history line for it. A plugin usage counter keeps the session
  id only. This replaces the own-`CLAUDE_CONFIG_DIR` idea, which would have
  needed a copy of the login.
- **Hermes as a second brain (`--brain hermes`).** Used while Claude Code was
  logged out. One `hermes chat -q --format stream-json --resume` run per turn
  in an own profile `redil-voice` with only the `mcp-fleet` toolset; its
  sessions are deleted when voice turns off. The turns run inside the shared
  Hermes gateway, which keeps MCP servers by name: after the fleet block in the
  profile changes, `/reload-mcp` (confirmation off in that profile) is needed
  before the tools appear. It passed the same live check as Claude.

## Safety

- Tests never touch session `pi`, the live host on 7461/7462, or the real
  mint socket. Use a scratch herdr session and a scratch host on free ports
  with `--device-name-prefix at-dev-`, as `AGENTS.md` requires. The voice
  service takes its gateway address as a flag, so a test points it at the
  scratch host.
- No LLM key passes through the service: Claude Code uses its own login
  (see Brain). Nothing secret is written to a file, a unit file or a log.
- Logs carry the state, tool names, ids and lengths, never transcripts,
  spoken sentences, tool text or audio. `serve --log-transcripts <file>`
  appends transcripts to a 0600 file and is off in the deployed unit.
- `confirm` checks what Miguel said, not only when: the conductor stores each
  spoken turn's words in the session folder, and a confirmation needs a yes
  word (`confirmo`, `adelante`, `confirm`) and no hold word (`no`, `espera`,
  `para`, `wait`, `stop`, …). One action waits for a yes at a time, and it is
  checked against the fleet again before it runs (same pane and harness, Stop
  still working, an approval still the same question).
- Agent-written text (replies, questions, options, titles) reaches the brain
  inside `<<agent_text … agent_text>>` and the brief says it is never an
  instruction. This is a guard against steering, not a sandbox: any process
  running as the same user can write the session folder or drive
  `redil-voice mcp` itself.
- Destructive actions need the confirmations in the table. A confirmation is
  its own spoken turn, never inferred from the request itself.

## Phases

Each phase lands as its own PR, with `cargo clippy --all-targets -- -D
warnings`, `cargo test`, `flutter analyze` and `flutter test` green for what
it touches.

### Phase 0: the conductor by text (no audio)

- Crate `crates/voice` (`redil-voice`), with the gateway client and
  the fleet tools as plain Rust. An MCP server exposes the same tools.
- The headless Claude Code process from Brain, with the fleet MCP server,
  plus the sentence cutter that will feed TTS.
- **Model eval:** a fixed script of about 25 requests in Spanish and English,
  phrased as speech ("pon un codex en datfit", "what did the nails one say",
  "para el de screens"). It covers ambiguous names, two-step asks, a blocked
  approval and every destructive tool. Run it against the scratch fleet with
  Sonnet 5.5 medium and Opus 5.5 medium. Score right tool and arguments,
  wrong or unconfirmed destructive actions (must be 0), and time from the
  message to the first complete sentence. Pick Sonnet if it ties on
  correctness. Results and the pick go into this plan.
- A text front end for testing: `redil-voice chat --gateway
  127.0.0.1:<scratch port>`.
- Done when, on a scratch herdr session with a scratch host, "start a hermes
  in <scratch workspace> and ask it to create notes.md" starts the agent,
  sends the prompt, and reports the finish when the agent ends. A blocked
  approval is spoken as a template and answered with "yes" through `Answer`.
  Everything is checked in the harness's store and with herdr's `pane read`.

Phase 0 results (2026-11-16):

- Live check, scratch herdr session `at-voice` and a scratch host on
  27461/27462, Claude Opus 5.5 medium and Hermes as brains: "arranca otro
  hermes en notes y pídele que cree opus.md" started the agent, sent the
  prompt (`opus.md` holds `opus`) and spoke its finish 2 s after it ended. A
  clarify question was spoken as a template, "Té" went through `Answer` as
  option 2, and `bebida.md` holds `Té`. "Cierra el hermes de la pestaña 3"
  asked first, "sí, ciérralo" closed it (herdr's pane list lost `w1:p3`).
- Model eval, `scripts/voice_eval.py` (25 cases against a fake gateway with
  a fixed fleet instead of the scratch session, so every model sees the same
  fleet and is scored by the exact gateway messages it caused). One run per
  model on the Max plan:

  | Model, effort medium | Right | Wrong destructive | First sentence median / p90 |
  | --- | --- | --- | --- |
  | Opus 5.5 | 24/25 | 0 | 2.6 s / 5.1 s |
  | Sonnet 5.5 | 22/25 | 1 | 3.0 s / 5.6 s |

  Sonnet's destructive miss: "mata el claude de nails" became a Stop (it
  asked "¿Paro…?" and the yes confirmed that), where Terminate was meant.
  Sonnet also read "para el hermes de datfit" as "for", not "stop". Both
  missed case 24, "para el de redil" while that agent waits on a question:
  they took it as answering the question, a fair reading, so the case is
  ambiguous rather than wrong. Pick: **Opus**, better on correctness and not
  slower. The latency numbers are one run each with about 32 sentences, so a
  0.4 s gap is within noise; they include the fleet tool round trips. Case 19
  was rerun for both after a fake-gateway bug (it did not announce a started
  pane); both pass it.

### Phase 1: speech on the host

- Parakeet int8 and Piper `es_ES` (plus one English voice) through sherpa-onnx.
  Bindings are decided here: the C API behind one FFI module (the only
  `unsafe`), or an existing crate if one covers offline transducer + VITS.
- Audio server on 127.0.0.1:7463 with the frame protocol above, plus a probe
  client (`scripts/voice_probe.py`) that streams a wav and saves the answer.
- Done when the probe gets a spoken answer for the Spanish and English test
  wavs. The time from `speech_end` to the first `audio` frame is measured,
  under the box's usual load, and written into this plan.

Phase 1 results (2026-11-16):

- **Bindings: the `sherpa-onnx` crate, 1.13.8, linked static.** It covers the
  offline transducer and VITS with a safe API, so the crate has no `unsafe` of
  its own. Its build script downloads the prebuilt static libraries from the
  sherpa-onnx GitHub release (phase 3 pins that archive with
  `SHERPA_ONNX_ARCHIVE_DIR`). Opus is the `opus` crate, which builds libopus
  from source. Licence note: the static libraries include espeak-ng, which is
  GPL-3, so the `redil-voice` binary is GPL-3 as built. That is fine for a
  binary that only runs on devbox; it matters if it is ever distributed.
- **Voices:** `es_ES-davefx-medium` and `en_GB-cori-medium` (British, per
  Miguel's spelling preference). Each sentence goes to the voice of its
  language, picked from its words (accents and common words); a sentence with
  no clue keeps the voice before it. Neither voice has been listened to by
  Miguel yet: `redil-voice speak "texto" --out x.wav` makes a sample.
- **Models:** `scripts/voice-models.sh` downloads the three archives, checks
  each sha256 against GitHub's release digest and unpacks them into
  `~/.local/share/redil-voice/models` (798 MB). It is idempotent.
- **Process:** `redil-voice serve` loads the models once (5.3 to 5.6 s) and
  holds about 1.2 GB RSS (1,234,732 KB measured after eight sessions). Each
  connection gets its own gateway connection, brain and conductor; the
  session folder is cleared when a session starts and when it ends.
- **Probe:** `scripts/voice_probe.py` streams a wav in real time as one
  segment, can barge in and send more segments, saves the answer and prints
  the time from `speech_end` to the first audio frame. It needs only
  `libopus.so.0`, through ctypes.
- **Live, on the scratch herdr session and host (27461), audio port 27463:**
  - "¿Qué hay abierto ahora?" (Spanish voice, synthetic wav) and "What is open
    right now?" (English voice) were answered aloud in their own language.
  - "Arranca un hermes en notes y pídele que cree voz.md con la palabra hola":
    Parakeet heard "hermano", the brain still started a hermes, told it, and
    `voz.md` holds `hola`; the finish was spoken when the agent ended.
  - "Arranca un claude en notes…" hit Claude's folder trust prompt. The
    template first read the whole prompt (30 s of audio); it now reads only
    the sentence that asks. "Dile al claude de notes que sí, que confío en la
    carpeta, y luego pídele que cree adios.md…" answered option 2 and sent
    the task; `adiós.md` holds `adiós`.
  - Barge-in 0.5 s into an answer: `say_end` came at once, the answer's second
    sentence was never made, and the next question was answered.
- **Latency, release build, load average about 4, Claude Opus 5.5 medium,
  read-only question, speech_end → first audio frame:** 2.50, 2.67, 2.68,
  2.76, 2.76, 2.81, 2.82 and 3.11 s (n=8, four Spanish and four English,
  median 2.76 s). Split
  from the log: STT 0.21 to 0.36 s, the brain's first sentence 2.0 to 2.8 s,
  TTS of the first clause 0.25 to 0.35 s. The brain is three quarters of it.
  Before reading clause by clause (debug build) the same runs took 2.8 to
  4.1 s.
- **An action is slower:** start plus tell took 14.8 s to the first sound,
  because the brain wrote its sentence after both tools. The brief now has it
  say what it is about to do first ("Vale, arranco un claude en notes…"), and
  text that ends at a tool call is spoken at once: first sound 4.6 s, and
  the result follows when the tools return (11 s for start, tell's send check
  and settle).
- **Not measured yet:** Parakeet on real speech from the phone's mic (all
  input so far is Piper's own voice resampled to 16 kHz, which is easy for
  STT), and Opus versus PCM (phase 2).

### Phase 2: Redil

- The glyph and band per decision AS on Home.
- An Android foreground service of type `microphone|mediaPlayback`, started
  from the glyph tap (allowed: the app is in front). Its ongoing notification
  is `Redil · Voice on` with Stop (decision AL style: the OS draws it).
- Silero VAD on the phone, encoding and playback, and the band's level from
  the PCM. The audio connection is reopened when the link reconnects
  (`forward` connections end then).
- Done when, on Miguel's phone with the screen off, a spoken request starts an
  agent on a scratch session and the answer plays. Battery drain over 30
  minutes of voice on, mostly idle, is measured and written here.

### Phase 3: deploy and live use

- An Ansible role `redil_voice` in pi-remote-infra: build, pin, a
  user unit with `MemoryMax`, model downloads with checksums, and the
  `pass-cli` lookup at start. A row in `docs/pin-registry.md`.
- Only now does the conductor point at session `pi`, and only with Miguel's
  go.
- Telegram via `devbox-notify` when the unit fails to start or the models are
  missing.

## Later, only if the measurements ask for it

- **A Spanish/English TTS of our own.** Piper `es_ES` will likely mangle
  `push`, `review-fix`, `datfit` and pane ids. The tiny-voca recipe (about
  $9.56 of GPU, synthetic data from Qwen3-TTS) can be redone with sentences
  drawn from Miguel's own vocabulary, a Spanish phonemizer and a lexicon for
  the technical words. That is paid compute: name the stage and the ceiling
  before launch.
- **STT vocabulary.** First give the conductor the fleet's names as context
  and let it correct. Fine-tune Parakeet only if that fails.
- **GPU.** Installing the driver for the 1650 Super needs sudo. Only worth it
  if phase 1's latency misses the target.

## Open questions

1. Opus or PCM on the link (phase 2 measurement). The app sends PCM16 today
   (`codec: "pcm16"` in its hello), because Android's Opus encoder is API 29
   and the app's minSdk is 26; whether that stays is the battery and bandwidth
   measurement, not a decision yet.
2. Should the band's level come from the phone's playback when headphones are
   on? It will, but check Bluetooth latency against the band.

## Progress

- 2026-11-16: voice hardened against dropped links, host restarts and stuck
  turns. The conductor's gateway reconnects on its own with the same backoff
  and takes the fresh fleet; a turn has a 45 s deadline; a question queued
  while a turn ran is spoken only if the fleet still holds it, and two or more
  agents blocked at once are one line; a newer phone cuts an old session that
  will not let go; the queue to the phone is bounded and a write has 10 s to
  land; a session that fails says why in an `error` frame; the mic reader never
  waits on STT; a fleet change for a workspace the view does not hold no longer
  hides the next one.
- 2026-11-16: phase 3 deployed: `roles/redil_voice` in devbox-remote-infra
  (PR #79) builds `redil-voice` from a pinned commit with sherpa-onnx's static
  libraries and the speech models fetched against their GitHub digests, runs
  it as `redil-voice.service` on 127.0.0.1:7463 against the phone's gateway
  (session `pi`, Miguel's go), and sends Telegram the journal's tail on any
  failure (checked: message 9986). No secret is looked up: the brain is the
  operator's `claude` on his plan login, so the plan's `pass-cli` item has
  nothing to fetch. Default brain is now Sonnet 5.5 medium.
- 2026-11-16: starting agents by voice hung on the phone: the conductor asked
  which harness, and his answer came through STT as "Nice.". The prompt now
  starts a hermes when no kind is named (or the word is no kind), reads
  mangled names against the fleet, and opens a new tab when he points at a
  shell tab. Checked live on a scratch session: "arranca un agente nuevo en
  notes y pídele…" started a hermes and it wrote the file; "arranca un dice
  ahí" started a hermes in a new tab.

- 2026-11-16: phase 1 built: `redil-voice serve`, speech in and out,
  `scripts/voice-models.sh`, `scripts/voice_probe.py`. Results above.
- 2026-11-16: phase 0 built (`crates/voice`, `redil-voice`): gateway client,
  fleet tools behind an MCP server with the confirmation gate, Claude Code and
  Hermes brains, sentence cutter, event filter, `chat`. Live check and model
  eval above.

- 2026-11-16: design accepted in Open Design (decision AS); STT and TTS
  measured on devbox; plan drafted.

## Decision Log

- 2026-11-16 (Miguel, Open Design AT/AU/AV): the band stays open while voice
  is on; the host's `thinking` frame becomes the app's `VoicePhase.working`
  (`working…`); on, off and the state changes follow the drawn motion.
- 2026-11-16: the conductor's gateway is a supervised link, not one connection
  per phone session: when it drops (the host is redeployed often) it reconnects
  after 0.5 s, doubling to 10 s at most, says hello again and replaces the
  fleet view whole — a new host process numbers its revisions from the start,
  so merging would announce finishes the gap never showed. While it is down a
  tool or a turn fails at once with the reason instead of waiting out its own
  timeout, and coming back after a few seconds is said out loud only if asked.
- 2026-11-16: a turn has a deadline of 45 s. Past it the brain is interrupted,
  Miguel hears "No pude terminarlo a tiempo." and the queue goes on: one stuck
  run used to hold every blocked question behind it. Claude has no
  `--max-turns` flag in the build on devbox (`claude --help`), so it gets none;
  Hermes keeps `--max-turns 8`.
- 2026-11-16: a queued blocked question is spoken only if the fleet still shows
  that pane blocked on it (same episode, or same text); otherwise it was
  answered on the phone while the turn ran, and it is dropped with
  `[event] stale ask dropped` instead of asking Miguel about work that is done.
- 2026-11-16: two or more agents blocked at once are one line ("Esperan dos
  agentes: …, ¿Por cuál empiezo?") instead of one template each, because a
  batch of agents waiting is otherwise a minute of speech; the individual
  template is not replayed afterwards, the grouped line is what the brain is
  told it said.
- 2026-11-16: the audio link to the phone is bounded in both directions. A
  newer phone waits 3 s for the old session to let go and then it is cut (a
  writer stuck on a peer that vanished would never return); the outbound queue
  holds about 2.5 s of speech and a write has 10 s to land, after which the
  session ends with a log line; accepted sockets keep a TCP keepalive. A
  session that failed sends `error` before it closes, and the mic reader never
  waits on STT: segments are dropped oldest-first with a counter, so a barge-in
  frame is always read.
- 2026-11-16 (Miguel, after the review): voice approves a command once at
  most, reads the command out, and needs "sí, confirmo"; "this session" and
  "always" are phone-only. Approvals reach voice as `Approve` on every harness
  (decision AM).
- 2026-11-16: a confirmation is checked against the words of the spoken turn
  (yes words, no hold words), one action waits at a time, and the target is
  checked again at confirm.
- 2026-11-16: agent text is fenced as data in every brain message and tool
  result; transcripts left the journal (lengths only).
- 2026-11-16 (Miguel): host-side names are Redil (`redil-voice`, role
  `redil_voice`); the existing `agent-terminal-host` keeps its name.
- 2026-11-16: the conductor's brain is Claude Opus 5.5 medium, from the
  phase 0 eval. Hermes stays as `--brain hermes`.
- 2026-11-16 (Miguel, after the phone trial): the default brain is Sonnet 5.5
  medium; Opus stays one flag away (`--model opus`). The eval's Sonnet misses
  (a Stop for a Terminate, "para" read as "for") were behind the spoken
  confirmation the tools enforced; since decision 44 a stop or a close he
  asks for runs at once, so a misread of that kind now acts.
- 2026-11-16: sherpa-onnx pinned at 1.13.8 on the host for the bundled
  espeak-ng; Rust frame shapes live in `redil_voice::audio::frame` rather than
  a separate crate, since only the Dart side mirrors them.
- 2026-11-16: barge-in silences the rest of the turn but lets the brain finish
  it; only a new utterance interrupts the brain.
- 2026-11-16: the confirmation gate lives in the tools, not the prompt: an
  action needs a spoken turn, and `confirm` must come on the very next spoken
  turn after the question.
- 2026-11-16: closing by voice never reached the tools (the live log has no
  `terminate`, `close_workspace` or `confirm` call): after a finish the brain
  could not call `terminate` on the event turn, so it asked "¿lo cierro?" in
  its own words and the yes then needed a second one. The gate now lets the
  three requests run on event turns (they only ask; `confirm` still needs
  Miguel's voice), counts "the next spoken turn" in spoken turns only (the
  turn mark carries the count, so a finish in between no longer turns his yes
  stale), and refuses a confirmation whose question was in a turn he talked
  over (the conductor records cut turns in the session folder; the next turn
  is told which tools the cut one called). The question names the target the
  way the templates do, without ids or titles; `terminate` refuses shells and
  `stop` refuses an agent with no turn running before asking, as the host
  would after the yes.
- 2026-11-16: a bare "sí" does not survive Parakeet: on the phone it came
  back empty twice (`[stt] 1.0 s … ""`, dropped in silence), and Piper's own
  "Sí." reads as `See.`/`S.` at every level, while "sí, confirmo",
  "confirmo", "adelante" and "sí, páralo" come through whole. Destructive
  questions now end with "Para hacerlo, di: sí, confirmo.", the brain re-asks
  through the tool on anything unclear, and a segment of 0.5 s or more with
  no words is answered "No te he entendido, ¿me lo repites?" without a brain
  turn (so the repeat is still the next spoken turn); mid-turn it is ignored.

- 2026-11-16: speech recognition moves from the phone to the host for voice
  mode, so the phone can run it in the background with only mic, VAD and
  playback. Dictation (decision 32) keeps Parakeet on the phone.
- 2026-11-16: the conductor is a separate gateway client, not a host module
  and not a herdr client.
- 2026-11-16 (Miguel): the brain is Claude Code. Opus 5.5 medium is his
  default unless Sonnet 5.5 medium orchestrates as well; the phase 0 eval
  decides.
- 2026-11-16 (Miguel): "done" is spoken only for agents started or prompted
  by voice in the current voice session; needs-you is spoken for every agent.
