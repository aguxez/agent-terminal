#!/usr/bin/env python3
"""Drives a live Codex in its own herdr session and saves every ask it draws.

Raises each ask shape (command, script and edit approvals, folder trust, the
update prompt, the `/permissions` and `/model` pickers, a picker with its
cursor moved), walks the pane through a ladder of widths while each is up, and
saves every redraw as `<shape>-<cols>.txt`. `build.py` turns the captures into
crates/codex/tests/fixtures/ask-corpus.jsonl.

It bills model calls to Codex's login, so it refuses to run without `--spend`.
It answers the update prompt with Skip (never Update: that runs a global npm
install), the folder-trust prompt with Trust, and denies every approval.

    herdr --session at-codex-corpus server &
    python3 scripts/codex-ask-corpus/client.py 160 50 &   # herdr resizes panes only for a client
    scripts/codex-ask-corpus/drive.py --spend --cwd <scratch git repo with AGENTS.md> --out <captures>
    scripts/codex-ask-corpus/build.py <captures>

Afterwards: kill the client, `herdr --session at-codex-corpus server stop`,
`codex delete --force <thread>` for the threads in the scratch folder, and
remove that folder's `[projects."<scratch>"]` block from ~/.codex/config.toml.
"""

import argparse
import fcntl
import json
import os
import re
import struct
import subprocess
import sys
import termios
import time

# A ladder from a wide desktop to a narrow phone, including the widths where
# Codex's drawing changes shape: its ask text is two columns in, its option
# labels start at column five, and both its footer and its option rows wrap.
LADDER = [119, 108, 100, 88, 80, 72, 68, 64, 60, 56, 52, 48, 44, 40, 36, 32, 30, 26, 22]
CURSOR = "›"

# What to type to make Codex ask for each shape.
PROMPTS = {
    "approval-command": (
        "Run exactly: pwd; tail -3 notes.md . Then run exactly: "
        "curl -sI 'https://example.com/a/very/long/path/for/the/corpus?one=1&two=2&three=3' | head -3 "
        "with network access (request escalation if the sandbox blocks it). Reply with only ok."
    ),
    "approval-edit": (
        "Use apply_patch to create /opt/codex-ask-corpus/hello.txt with the single line 'hola'. "
        "Do not use a shell command; use the patch tool, and if the sandbox blocks the write, "
        "ask to retry outside it."
    ),
    "approval-script": (
        "Run this exact shell script, keeping it on multiple lines and unchanged, with network "
        "access (request escalation when the sandbox blocks it):\n\n"
        "for i in 1 2 3; do\n  echo «línea $i» — coste 3€\n  curl -sI https://example.com/$i\ndone\n\n"
        'Write the justification for any approval in Spanish, with «guillemets», a € amount and a '
        'line that starts with "1. ".'
    ),
}


class Herdr:
    def __init__(self, session):
        self.session = session

    def call(self, *args, check=True):
        out = subprocess.run(["herdr", "--session", self.session, *args], capture_output=True, text=True)
        if check and out.returncode != 0:
            raise SystemExit(f"herdr {args}: {out.stderr.strip() or out.stdout.strip()}")
        return out.stdout

    def panes(self):
        return {item["pane_id"]: item["rect"] for item in json.loads(self.call("pane", "layout"))["result"]["layout"]["panes"]}

    def root(self):
        return min(self.panes(), key=lambda pane: self.panes()[pane]["x"])

    def read(self, pane):
        return self.call("pane", "read", pane, "--source", "visible", "--format", "text")

    def send_text(self, pane, text):
        self.call("pane", "send-text", pane, text)

    def send_keys(self, pane, *keys):
        self.call("pane", "send-keys", pane, *keys)

    def run(self, pane, command):
        self.call("pane", "run", pane, command)

    def workspace(self, cwd):
        created = json.loads(self.call("workspace", "create", "--cwd", cwd, check=False) or "{}")
        return created.get("result", {}).get("root_pane", {}).get("pane_id")


def pty_width(session):
    """The columns Codex has, read from the tty of the codex running in `session`.

    Only processes of this herdr session count: other Codex agents on the
    machine are never read.
    """
    found = subprocess.run(["pgrep", "-f", "vendor/x86_64-unknown-linux-musl/bin/codex"], capture_output=True, text=True)
    for pid in found.stdout.split():
        try:
            with open(f"/proc/{pid}/environ", "rb") as handle:
                environment = handle.read().split(b"\0")
            if f"HERDR_SESSION={session}".encode() not in environment:
                continue
            tty = os.readlink(f"/proc/{pid}/fd/0")
            fd = os.open(tty, os.O_RDONLY | os.O_NOCTTY)
        except OSError:
            continue
        try:
            return struct.unpack("HHHH", fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\0" * 8))[1]
        finally:
            os.close(fd)
    return None


def set_width(herdr, width):
    """Resizes the pane so Codex's pty is `width` columns; returns where it landed."""
    pane = herdr.root()
    while True:
        others = [other for other in herdr.panes() if other != pane]
        if not others:
            break
        herdr.call("pane", "close", others[0])
        time.sleep(0.3)
    area = json.loads(herdr.call("pane", "layout"))["result"]["layout"]["area"]["width"]
    want = width + 2
    if want >= area:
        return pty_width(herdr.session)
    herdr.call("pane", "split", pane, "--direction", "right", "--ratio", f"{want / area:.6f}")
    time.sleep(0.5)
    for _ in range(8):
        have = herdr.panes()[pane]["width"]
        if have == want:
            break
        step = f"{abs(want - have) / area:.6f}"
        herdr.call("pane", "resize", "--pane", pane, "--direction", "right" if want > have else "left", "--amount", step)
        time.sleep(0.4)
    time.sleep(0.6)
    return pty_width(herdr.session)


def lines_of(screen):
    return [line.rstrip() for line in screen.split("\n")]


def footer_start(rows):
    """Index of the first line of the last paragraph, and whether it is an ask's footer."""
    last = max((index for index, row in enumerate(rows) if row.strip()), default=None)
    if last is None:
        return None, False
    start = last
    while start > 0 and rows[start - 1].strip():
        start -= 1
    joined = " ".join(row.strip() for row in rows[start : last + 1]).lower()
    return start, ("enter" in joined and "esc" in joined)


def is_ask(screen):
    """A cursor list closed by a footer that names Enter and Esc, as Codex draws every ask."""
    rows = lines_of(screen)
    start, footer = footer_start(rows)
    if not footer:
        return False
    return any(re.match(rf"^[ ]*{CURSOR} ", row) for row in rows[:start])


def wait_for(herdr, pane, predicate, seconds, what):
    deadline = time.time() + seconds
    while time.time() < deadline:
        screen = herdr.read(pane)
        if predicate(screen):
            return screen
        time.sleep(1.0)
    raise SystemExit(f"timed out waiting for {what}; last screen:\n{herdr.read(pane)}")


class Capture:
    def __init__(self, herdr, out):
        self.herdr = herdr
        self.out = out
        os.makedirs(out, exist_ok=True)

    def lane(self, shape, screen):
        self.save(shape, set_width(self.herdr, LADDER[0]), screen)
        for width in LADDER[1:]:
            try:
                cols = set_width(self.herdr, width)
            except SystemExit as error:
                print(f"  {shape}: width {width} skipped ({error})", file=sys.stderr)
                continue
            if not cols:
                continue
            time.sleep(1.2)
            self.save(shape, cols, self.herdr.read(self.herdr.root()))

    def save(self, shape, cols, screen):
        with open(os.path.join(self.out, f"{shape}-{cols}.txt"), "w") as handle:
            handle.write(screen)
        print(f"  {shape} at {cols} cols")


def drive(args):
    herdr = Herdr(args.herdr_session)
    out = Capture(herdr, args.out)
    pane = herdr.workspace(args.cwd) or herdr.root()
    herdr.run(pane, f"cd {args.cwd} && codex")
    try:
        screen = wait_for(herdr, pane, is_ask, 90, "Codex's first screen")
    except SystemExit:
        screen = herdr.read(pane)
    # A newer Codex offers itself first; Skip, never Update (it runs npm install).
    if "Update available" in screen:
        out.lane("update", screen)
        set_width(herdr, 100)
        herdr.send_keys(pane, "down", "enter")
        screen = wait_for(herdr, pane, is_ask, 60, "the folder prompt")
    if "Folder access" in screen:
        out.lane("trust", screen)
        set_width(herdr, 100)
        herdr.send_keys(pane, "enter")
        wait_for(herdr, pane, lambda text: not is_ask(text), 60, "Codex to start")

    for shape in args.only or [*PROMPTS, "permissions", "model", "model-moved"]:
        set_width(herdr, 100)
        asked = None
        if shape in PROMPTS:
            herdr.send_text(pane, PROMPTS[shape])
            time.sleep(1)
            herdr.send_keys(pane, "enter")
            try:
                asked = wait_for(herdr, pane, is_ask, 240, f"the {shape} ask")
            except SystemExit as error:
                print(f"  {shape}: {error}", file=sys.stderr)
        else:
            picker = "model" if shape.startswith("model") else shape
            herdr.send_text(pane, f"/{picker}")
            time.sleep(1)
            herdr.send_keys(pane, "enter")
            try:
                asked = wait_for(herdr, pane, is_ask, 60, f"the {picker} picker")
                if shape == "model-moved":
                    herdr.send_keys(pane, "down")  # a cursor that did not start on the first row
                    time.sleep(0.6)
                    asked = herdr.read(pane)
            except SystemExit as error:
                print(f"  {shape}: {error}", file=sys.stderr)
        if asked:
            out.lane(shape, asked)
        if shape.startswith("model") or shape == "permissions":
            herdr.send_keys(pane, *(["up"] if shape == "model-moved" else []), "esc")
        else:
            herdr.send_keys(pane, "esc")  # deny; never approve anything in a capture
        wait_for(herdr, pane, lambda text: not is_ask(text), 120, "the ask to close")
    print(f"captured into {args.out}; stop the herdr session when you are done with it")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--herdr-session", default="at-codex-corpus")
    parser.add_argument("--cwd", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--only", nargs="*", default=None, help="shapes to raise, e.g. approval-command model")
    parser.add_argument("--spend", action="store_true", help="confirm the run may bill model calls to Codex's login")
    args = parser.parse_args()
    if not args.spend:
        raise SystemExit("this drives a live codex and bills its model calls; rerun with --spend to go ahead")
    if args.herdr_session == "pi":
        raise SystemExit("never drive the live session pi")
    drive(args)


if __name__ == "__main__":
    main()
