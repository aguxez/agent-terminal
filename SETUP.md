# Setting up Redil

This guide is written for a coding agent setting Redil up for someone. Each step
says what it is for, the commands to run, how to check it worked, and when to
stop and ask the person. Run the steps in order. Do not skip a check.

If you are a person reading this: hand this file to your agent and say "set up
Redil for me". It will ask you for the few things only you can do, such as
signing in to an account or scanning a code with your phone.

## What gets built

```text
phone                                   host (an always-on computer)
┌───────────────┐   private network    ┌───────────────────────────────────┐
│ Redil app     │◄────(Tailscale)─────►│ osewa   encrypted link, :7322     │
│ Tailscale app │                      │ redil   the gateway, 127.0.0.1    │
└───────────────┘                      │ herdr-core  the agents' terminals │
                                       └───────────────────────────────────┘
```

| Piece | What it does | Why it is needed |
| --- | --- | --- |
| **herdr-core** (`hc`) | Keeps the terminals the coding agents (Claude Code, Codex, Hermes, Antigravity) run in alive in the background, with no window open. Comes with herdr. | Redil shows and drives the agents running in it. No herdr-core, nothing to show. |
| **osewa** | An encrypted link between the phone and the host, with device enrollment. | It is how the phone reaches the host. Only enrolled phones get in. |
| **Tailscale** | A private network between the person's own devices. | The host is never put on the public internet. The phone reaches it only over this network. |
| **redil** (`redil serve`) | The gateway. Reads herdr, answers the app, pairs new phones. | This repository's host program. It listens on `127.0.0.1` only. |
| **Redil app** | The phone (or Mac) app. | What the person uses. |

## Before you start: ask the person

Ask these and write the answers down; later steps use them.

1. **Which computer is the host?** It must stay on and awake while the person
   wants to reach their agents. Linux is what Redil is run on day to day. macOS
   works for the host too, with the one extra setting noted in step 6.
2. **Do they already use Tailscale?** If yes, which account. If no, they will
   need to create a free account in step 1.
3. **Which agents do they use?** Any of Claude Code, Codex, Hermes, Antigravity.
   They should already be installed and signed in on the host; Redil does not
   install them.
4. **Which phone?** Android, iPhone, or a Mac. Step 8 depends on it.

Run every command below **on the host**, as the person's own user, never as root
unless the step says `sudo`.

## 1. Tailscale on the host and the phone

Why: the phone talks to the host only over Tailscale, so both must be on the
same private network ("tailnet").

On the host, install and sign in:

```bash
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up
```

`tailscale up` prints a sign-in link. **Stop and ask the person** to open it and
sign in. On macOS, install the Tailscale app from https://tailscale.com/download
instead and ask the person to sign in there.

Ask the person to also:

- Install the Tailscale app on their phone and sign in to **the same account**.
- In the Tailscale admin console (https://login.tailscale.com/admin/dns), turn on
  **MagicDNS** and **HTTPS Certificates**. Pairing needs an HTTPS address, and
  these two settings give the host one.

Check, and record two values:

```bash
tailscale ip -4                                            # TS_IP, e.g. 100.64.0.1
tailscale status --json | python3 -c 'import sys,json; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))'
                                                           # TS_NAME, e.g. mybox.tail1234.ts.net
```

Both must print a value. If `TS_NAME` is empty, MagicDNS is off: go back to the
person.

## 2. herdr and herdr-core

Why: herdr-core is where the agents run. Redil reads one herdr-core **session**
(a named set of terminals; Redil's default is `default`). herdr's installer
puts both `herdr` and herdr-core's command, `hc`, on the computer.

```bash
curl -fsSL https://herdr.dev/install.sh | sh     # or: brew install herdr
herdr --version
hc --version
```

Install herdr's integration for each agent the person uses, so herdr can tell
when an agent is working, done, or waiting on them:

```bash
herdr integration install claude     # Claude Code
herdr integration install codex      # Codex
herdr integration install hermes     # Hermes
herdr integration install antigravity-cli   # Antigravity
```

Run only the lines for agents they use. Without one, Redil still follows the
agent by reading its screen; Antigravity needs its integration. If a name is
refused, run `herdr integration --help` for the current names; herdr's own
guide is https://herdr.dev/agent-guide.md.

Start the session. Always name it: `hc` reads the session from `HC_SESSION`,
and every `hc` command below needs the same one.

```bash
HC_SESSION=default hc server start
HC_SESSION=default hc server status      # running
```

Agents can then be started from the phone, or on the host with
`HC_SESSION=default hc run claude` (or `codex`, `hermes`, `agy`).

## 3. osewa

Why: osewa is the encrypted link the phone uses. It must listen on the
Tailscale address, so only the person's own devices can reach it.

```bash
curl -fsSL https://osewa.dev/install.sh | sh                  # installs into ~/.local/bin
~/.local/bin/osewa service install --listen TS_IP:7322        # TS_IP from step 1
```

`service install` runs osewa as a background service that starts with the
computer. Check it is listening:

```bash
ss -ltn | grep 7322          # Linux; on macOS: lsof -iTCP:7322 -sTCP:LISTEN
```

Do not pass `--no-forward`: the app reaches Redil through osewa's port
forwarding. Do not run `osewa enroll` yourself; Redil does that when the phone
pairs.

## 4. Build and install redil

Why: `redil` is the host program from this repository.

It needs Rust. If `cargo --version` fails, install it from https://rustup.rs
(`curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh`, then open a
new shell).

From the root of this repository:

```bash
cargo build --release --package redil
mkdir -p ~/.local/bin
install -m 755 target/release/redil ~/.local/bin/redil
~/.local/bin/redil --help
```

If `~/.local/bin` is not on the person's `PATH`, use the full path in every
command below.

## 5. Publish the pairing address

Why: when the phone pairs, it sends its key to the host once, over HTTPS. Redil
serves that on `127.0.0.1:7462` only; Tailscale gives it an HTTPS address on the
tailnet. Nothing is exposed to the internet.

```bash
tailscale serve --bg --https=8455 http://127.0.0.1:7462
tailscale serve status
```

The status must show `https://TS_NAME:8455` proxying to
`http://127.0.0.1:7462`. Port 8455 is a choice; any free port works, as long as
`pair_url` in step 6 uses the same one. If `serve` says HTTPS is not enabled,
the person has not turned on HTTPS Certificates (step 1).

## 6. Settings: usually none

Why: there is normally nothing to configure. Redil reads the herdr-core session
`default`, names itself after the computer, and works out the two addresses the
pairing code needs when `redil pair` runs: the Tailscale IP from `tailscale ip
-4` with osewa's port, and the HTTPS address step 5 published for its pairing
port. `redil pair` also finds the running host by itself.

Write a config only to change something. `redil init` writes
`~/.config/redil/config.toml` with every setting commented out; uncomment the
ones needed:

- `session`, if the herdr-core session from step 2 is not called `default`.
- `host_name`, to show a nicer name than the computer's in the app.
- On macOS, `mint_socket = "~/.local/state/redil/pair.sock"` and `socket` set
  to herdr-core's socket for the session (`HC_SESSION=default hc server status`
  shows it): macOS has no `XDG_RUNTIME_DIR`, which is where Redil looks for
  both otherwise.

Every setting, what it is for and its flag are in
[Settings reference](#settings-reference) below.

## 7. Run redil as a service

Why: the gateway has to keep running after the terminal closes and come back
after a restart. The unit also starts the herdr-core session first, so a reboot
brings both back. `HC_SESSION` must match `session` in the config.

On Linux, with systemd:

```bash
mkdir -p ~/.config/systemd/user
cat > ~/.config/systemd/user/redil.service <<'EOF'
[Unit]
Description=Redil host
After=network-online.target

[Service]
Environment=PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin
Environment=HC_SESSION=default
ExecStartPre=-/usr/bin/env hc server start
ExecStart=%h/.local/bin/redil serve
Restart=on-failure

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable --now redil.service
sudo loginctl enable-linger "$USER"     # keep it running when the person is logged out
```

Check:

```bash
systemctl --user status redil.service      # active (running)
journalctl --user -u redil.service -n 30   # no errors
ss -ltn | grep -E '7461|7462'              # both on 127.0.0.1
```

On macOS, run `redil serve` in a terminal for now, or ask the person whether
they want a launchd agent written for it.

## 8. Get the app and pair the phone

Why: pairing enrolls the phone's own key with osewa, so only that phone can
connect.

Getting the app:

- **Android:** the APK is attached to this repository's Releases page
  (`redil-<version>-arm64.apk`). Ask the person to download it on the phone and
  install it (Android will ask them to allow installs from that source).
- **Mac:** build it with `scripts/build-macos.sh dmg` on the Mac
  (see [docs/workloop/MACOS.md](docs/workloop/MACOS.md)).
- **iPhone:** see [docs/workloop/IOS.md](docs/workloop/IOS.md).

Then, on the host:

```bash
redil pair
```

It prints a QR code and a link. **Ask the person** to make sure the Tailscale
app is connected on the phone, open Redil, and scan the code from the Connect
screen (or open the link on the phone). The code expires after two minutes;
run `redil pair` again for a fresh one.

Check: the app shows the host's name and the herdr session's workspaces. Ask
the person to start an agent in herdr on the host; it should appear on the
phone within a few seconds.

Setup is done here. Everything below is optional.

## Optional: pair over SSH instead of osewa

If the host already runs an SSH server the phone can reach over Tailscale, the
app can use SSH instead of osewa (post-quantum key exchange). Step 3 can then
be skipped, but steps 5 and 6 still apply, because pairing still goes through
`pair_url`.

```bash
redil pair --ssh                     # options: --ssh-port, --ssh-user, --ssh-host-key
```

Redil adds the phone's key to `~/.ssh/authorized_keys` when it pairs. A paired
host uses one link at a time, osewa or SSH, never both.

## Optional: phone notifications

What it gives: a notification when an agent is waiting on the person (an
approval, a question, a password), even with the app closed, answerable from
the notification.

What it needs: Android notifications go through Google's Firebase Cloud
Messaging (FCM), iPhone notifications through Apple's (APNs). The host sends
them with a **Firebase service account**, a JSON key file that must belong to
the **same Firebase project the app was built with**. Google and Apple only
ever carry encrypted text; the host seals each note to a key only the phone
holds.

What this means for a person setting up their own host:

- **With the released app**, they cannot make that key themselves: it belongs
  to the project that built the app. Skip this section unless the app's
  publisher gave them the file. Everything else works without it.
- **With their own build of the app**, they create a Firebase project, build the
  app with its `FIREBASE_*` values, and download a service account key from the
  Firebase console (Project settings → Service accounts → Generate new private
  key). Then add `--fcm-service-account /path/to/key.json` to `ExecStart` in
  step 7. Keep the file readable by the person only (`chmod 600`), and never
  commit it or paste it anywhere.

The Mac app needs none of this: its notes come over the app's own connection
while it is open.

## Optional: choose which harness and model new agents start on

`agents_config` points at a TOML file naming the harness and model each role
starts on, and the models to offer when a harness lists none:

```toml
[worker]
harness = "hermes"
model = { provider = "anthropic", id = "claude-sonnet-5-5" }

[harness.hermes]
models = [{ provider = "anthropic", id = "claude-opus-5-5" }]
```

Without it, agents start with each harness's own defaults.

## Optional: the herdr app instead of herdr-core

If the person already works in the herdr app and wants the phone to show that
session, set `runtime = "tui"` and `session` to the herdr session's name. The
session must be running (`herdr`, or `herdr --session NAME server` in the
background). herdr-core is the default because its terminals live on without
a window and the phone can size them.

## Advanced: a board and headless workers

`board_url` binds Redil to a local Board, where channels of workers take tasks
from leads. This is a developer setup, not a first install; read
`docs/architecture/ARCHITECTURE.md` before using it.

## Settings reference

Settings are read in this order, first one set wins: command-line flag,
environment variable, `~/.config/redil/config.toml`, built-in default. Use
`--config PATH` (or `REDIL_CONFIG`) to read another file. Paths may start
with `~/`. An unknown name in the file is an error, so a typo is caught at
start.

**In the config file:**

| Setting | Default | What it is for | Flag / env |
| --- | --- | --- | --- |
| `session` | `default` | The herdr-core session (or herdr session, with `runtime = "tui"`) to show on the phone. | `--session` / `REDIL_SESSION` |
| `host_name` | the computer's hostname | The name the app shows for this host. | `--host-name` / `REDIL_HOST_NAME` |
| `addr` | detected: Tailscale IP and `7322` (the SSH port with `--ssh`) | The address the phone connects to. Goes into the pairing code. Set it only if osewa listens on another port. | `--addr` / `REDIL_ADDR` |
| `pair_url` | detected: the `tailscale serve` address of `pair_port` | The HTTPS address the phone sends its key to when it pairs (step 5), ending in `/pair`. Goes into the pairing code. Set it only if pairing is published some other way. | `--pair-url` / `REDIL_PAIR_URL` |
| `runtime` | `core` | `core` reads herdr-core; `tui` reads the herdr app instead. | `--runtime` |
| `gateway_port` | `7461` | Local port the app's connection arrives on, through osewa. Change only if 7461 is taken. | `--gateway-port` |
| `pair_port` | `7462` | Local port pairing is served on; step 5 publishes it. | `--pair-port` |
| `socket` | from the session name | herdr-core's (or herdr's) socket. Set it on macOS, or if it lives somewhere unusual. | `--socket` / `HC_SOCKET` |
| `mint_socket` | `$XDG_RUNTIME_DIR/redil/pair.sock` | Where the host listens for `redil pair`. `redil pair` finds a running host without it; with several running, it lists them. Set it on macOS. | `--mint-socket` |
| `osewa_bin` | `~/.local/bin/osewa`, else `osewa` on `PATH` | The osewa program used to enroll phones. | `--osewa-bin` / `REDIL_OSEWA_BIN` |
| `board_url` | none | A local Board to bind agents to (advanced). | `--board-url` / `BOARD_URL` |
| `board_cli` | `vb` | The Board's command-line tool (advanced). | `--board-cli` / `AT_BOARD_CLI` |
| `agents_config` | none | The agents TOML above. | `--agents-config` |
| `a2a_socket` | `$XDG_RUNTIME_DIR/redil/a2a.sock` | Where leads reach the host with `redil a2a` (advanced, board only). | `--a2a-socket` |

**Flags only** (put them on `ExecStart` in step 7):

| Flag | What it is for |
| --- | --- |
| `--fcm-service-account PATH` (`AT_FCM_SERVICE_ACCOUNT`) | Phone notifications; see above. |
| `--push-outbox DIR` (`AT_PUSH_OUTBOX`) | Writes each sealed notification to a folder instead of sending it. For testing. |
| `--device-name-prefix PREFIX` (`AT_DEVICE_NAME_PREFIX`) | Prefixes every enrolled phone's name, to mark a test host. |
| `--server-key KEY` | osewa's public key, instead of reading it from osewa's own files. Rarely needed. |
| `--hermes-home DIR`, `--hermes-gateway-lock-dir DIR` | Give Hermes agents their own home (herdr-core only). |
| `--driver-workers BOOL`, `--driver-kinds LIST` (`AT_DRIVER_WORKERS`, `AT_DRIVER_KINDS`) | Headless workers with a Board (advanced). |

## When something is wrong

| Symptom | Likely cause | Check |
| --- | --- | --- |
| `redil pair` says no Redil host is running | `redil serve` is not running | `systemctl --user status redil.service`; on macOS, the same `mint_socket` in the config both read |
| `redil pair` says pairing is not published | Step 5 not done, or published for another port | `tailscale serve status` shows `http://127.0.0.1:7462` (or your `pair_port`) |
| `redil pair` cannot find the Tailscale address | Tailscale is off or signed out on the host | `tailscale ip -4` prints an address |
| Phone says it cannot reach the pairing address | Tailscale off on the phone, or step 5 not published, or `pair_url` wrong | `tailscale serve status`; open `pair_url` in the phone's browser (a "not found" or "method" error there means it is reachable) |
| Paired, but the phone never connects | osewa not listening on `TS_IP:7322`, or `addr` wrong | `ss -ltn \| grep 7322`; compare with `addr` |
| `auth: device not enrolled` | The phone's enrollment was removed from `~/.config/osewa/devices` | Pair again with `redil pair` |
| Connected, but no agents | Wrong `session`, or herdr-core not running | `HC_SESSION=default hc ls` lists the agents; `session` matches it |
| `redil serve` exits at start | A typo in the config, or a port already taken | `journalctl --user -u redil.service -n 50` names the line or the port |
