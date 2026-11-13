#!/usr/bin/env python3
"""Regenerate crates/claude/tests/fixtures/ask-corpus.jsonl from a live Claude Code.

Claude Code is an Ink app compiled into one binary: there is no renderer a test
can call, so the corpus is captured from the harness itself. This script starts
`claude` in a tmux window whose width it sets by hand (herdr has no way to size
a pane to an arbitrary width, and `stty cols` on a running TUI only confuses
it), raises each ask shape with a prompt, resizes the window across a
phone-to-desktop range, and records what the screen showed at every width.

It drives a real Claude with whatever login `claude` has in this environment,
and bills its model calls to it (one per scene, with `--model haiku`; an API
login shows "Claude API" in the banner and is pay-per-use), so it refuses to
run without `--spend`. It takes a couple of minutes. Run it only when the ask panel's shape changed: a Claude upgrade, a
new option row, a new footer.

    scripts/claude-ask-corpus.py --spend          # rewrite the fixture
    scripts/claude-ask-corpus.py --spend --keep   # also keep the raw captures

The `expect` block of each case is what a reader must recover from that screen.
It is written down once per scene, from the wide captures, and never derived
from the narrow ones.

The script cleans up after itself: the scratch folder's entry in
~/.claude.json, the session logs, the history lines, the shell-snapshot
caches Claude writes for it, and its tmux server.
"""

import argparse
import json
import os
import pathlib
import shlex
import shutil
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXTURE = ROOT / "crates/claude/tests/fixtures/ask-corpus.jsonl"
SCRATCH = pathlib.Path(os.environ.get("TMPDIR", "/tmp")) / "claude-ask-corpus"
PROJECT = SCRATCH / "proj"
SOCKET = "at-claude-corpus"
CLAUDE_HOME = pathlib.Path.home() / ".claude"

WIDTHS = [24, 28, 30, 34, 38, 40, 44, 48, 52, 56, 60, 64, 68, 72, 80, 88, 96, 108, 120, 132, 140]
BASE = 120

SCENES = [
    {
        "name": "trust",
        "start": True,
        "expect": {
            "kind": "choose",
            "options": ["No, exit", "Yes, I trust this folder"],
            "cursor": 0,
            "text_contains": [
                "Accessing workspace:",
                "Quick safety check: Is this a project you created or one you trust?",
                "Claude Code'll be able to read, edit, and execute files here.",
            ],
        },
    },
    {
        "name": "ask-single",
        "prompt": (
            "Use the AskUserQuestion tool once, with header 'Storage', to ask exactly this question and "
            "nothing else: 'Which database should the checkout service use for the new orders table in "
            "staging, given the 40 ms p99 budget?' The four option labels are 'PostgreSQL 16 with pgbouncer "
            "and a read replica', 'MySQL 8.0 with asynchronous replicas', 'SQLite on a single writer node' and "
            "'CockroachDB across three regions'. Then stop; do not act on the answer."
        ),
        "expect": {
            "kind": "choose",
            "text": "Which database should the checkout service use for the new orders table in staging, given "
                    "the 40 ms p99 budget?",
            "options": [
                "PostgreSQL 16 with pgbouncer and a read replica",
                "MySQL 8.0 with asynchronous replicas",
                "SQLite on a single writer node",
                "CockroachDB across three regions",
                "Type something.",
            ],
            "cursor": 0,
        },
    },
    {
        "name": "ask-spanish",
        "prompt": (
            "Use the AskUserQuestion tool once, header 'Entrega', question exactly: '¿Qué opción prefieres "
            "para el despliegue «rápido» del servicio, con un presupuesto de 1.200 € al mes y soporte en "
            "castellano?' Options: 'Servidor propio en Madrid', 'Nube europea con réplica en Lisboa', "
            "'Servicio gestionado en Fráncfort'. Then stop; do not act on the answer."
        ),
        "expect": {
            "kind": "choose",
            "text": "¿Qué opción prefieres para el despliegue «rápido» del servicio, con un presupuesto de "
                    "1.200 € al mes y soporte en castellano?",
            "options": [
                "Servidor propio en Madrid",
                "Nube europea con réplica en Lisboa",
                "Servicio gestionado en Fráncfort",
                "Type something.",
            ],
            "cursor": 0,
        },
    },
    {
        "name": "ask-multi",
        "prompt": (
            "Use the AskUserQuestion tool once, header 'Checks', question exactly: 'Which checks should run "
            "before the release is tagged?' with multiSelect true. Options: 'Lint and type check', "
            "'Integration tests against staging', 'Smoke test on a canary'. Then stop; do not act on the "
            "answer."
        ),
        "expect": {
            "kind": "choose",
            "text": "Which checks should run before the release is tagged?",
            "options": ["Lint and type check", "Integration tests against staging", "Smoke test on a canary", "Type something."],
            "cursor": 0,
            "multi": True,
        },
    },
    {
        "name": "ask-marker-labels",
        "prompt": (
            "Use the AskUserQuestion tool once, header 'Markers', question exactly: 'Which marker-looking "
            "label should the reader keep as an option? 1. This question counts rows by itself.' Options, "
            "verbatim: '1. Continue from here', '❯ keep this row', '> redirect the output', '· a dotted "
            "option'. Then stop; do not act on the answer."
        ),
        "expect": {
            "kind": "choose",
            "text": "Which marker-looking label should the reader keep as an option? 1. This question counts "
                    "rows by itself.",
            "options": ["1. Continue from here", "❯ keep this row", "> redirect the output", "· a dotted option", "Type something."],
            "cursor": 0,
        },
    },
    {
        "name": "approval-bash",
        "prompt": "Run this bash command in the foreground: printf 'entry\\n' > marker.txt && sort marker.txt",
        "expect": {
            "kind": "choose",
            "options_contains": ["Yes", "No"],
            "text_contains": ["Bash command", "printf 'entry", "Do you want to proceed?"],
        },
    },
    {
        "name": "approval-long",
        "prompt": (
            "Run this bash command in the foreground, exactly as written, over several lines:\n"
            "for name in one two three; do\n"
            "  printf 'entry %s\\n' \"$name\" >> entries.txt\n"
            "done\n"
            "sort entries.txt"
        ),
        "expect": {
            "kind": "choose",
            "text_contains": ["Bash command", "for name in one two three; do", "Do you want to proceed?"],
        },
    },
    {
        "name": "approval-edit",
        "prompt": "Create the file hello.txt with the single line 'hello' and nothing else.",
        "expect": {
            "kind": "choose",
            "text_contains": ["Create file", "hello.txt", "Do you want to create hello.txt?"],
            "options_contains": ["Yes", "No"],
        },
    },
    {
        "name": "ask-batch",
        "prompt": (
            "Use the AskUserQuestion tool once with two questions in the same call. First, header 'Branch', "
            "question exactly: 'Which branch should the release come from?' with options 'main' and "
            "'release/next'. Second, header 'Checks', question exactly: 'Which checks should run first?' with "
            "options 'Lint' and 'Tests'. Then stop; do not act on the answers."
        ),
        "expect": {
            "kind": "choose",
            "text": "Which branch should the release come from?",
            "options": ["main", "release/next", "Type something."],
            "cursor": 0,
        },
    },
]


def tmux(*args):
    return subprocess.run(["tmux", "-L", SOCKET, *map(str, args)], check=False, capture_output=True, text=True)


def screen():
    return tmux("capture-pane", "-p", "-t", "c").stdout


def resize(cols):
    tmux("resize-window", "-t", "c", "-x", cols, "-y", "40")
    time.sleep(0.9)


def stable_screen():
    """The window once it stopped reflowing: a resize takes a beat to settle."""
    previous = screen()
    for _ in range(8):
        time.sleep(0.35)
        current = screen()
        if current == previous:
            return current
        previous = current
    return previous


def wait_for(fragment, present=True, timeout=90.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if (fragment in screen()) == present:
            return True
        time.sleep(0.4)
    return False


def send(text):
    """Type a prompt into the composer and submit it, line breaks as one paste."""
    tmux("set-buffer", "--", text)
    tmux("paste-buffer", "-d", "-t", "c")
    time.sleep(0.5)
    tmux("send-keys", "-t", "c", "Enter")


def key(name):
    tmux("send-keys", "-t", "c", name)


def forget(directory):
    """Drop a folder's entry from ~/.claude.json: the trust answer and the per-folder state."""
    path = pathlib.Path.home() / ".claude.json"
    config = json.loads(path.read_text())
    projects = config.get("projects", {})
    if projects.pop(str(directory), None) is None:
        return
    temporary = path.with_suffix(".json.at-claude-corpus")
    temporary.write_text(json.dumps(config, indent=2))
    temporary.chmod(path.stat().st_mode & 0o777)
    temporary.replace(path)


def start():
    tmux("kill-server")
    deadline = time.time() + 10
    while time.time() < deadline and tmux("list-sessions").returncode == 0:
        time.sleep(0.2)
    PROJECT.mkdir(parents=True, exist_ok=True)
    # The tmux server copies this process's environment, so claude takes
    # whatever login it has here; nothing is written to disk for it.
    forget(PROJECT)
    # Hooks off: the user's PermissionRequest hook (a smart-approval bridge)
    # answers tool prompts itself, and those screens are what this capture needs.
    settings = shlex.quote(json.dumps({"disableAllHooks": True}))
    command = (f"cd {PROJECT} && exec claude --permission-mode manual --model haiku "
               f"--settings {settings}")
    subprocess.run(
        ["tmux", "-L", SOCKET, "-f", "/dev/null", "new-session", "-d", "-s", "c", "-x", str(BASE), "-y", "40",
         "--", "bash", "-c", command],
        check=True)
    for option, value in [("window-size", "manual"), ("status", "off"), ("history-limit", "500")]:
        tmux("set", "-g", option, value)
    if not wait_for("Esc to cancel", timeout=60):
        raise SystemExit(f"claude drew no trust prompt: {screen()[-1200:]}")
    if "Not logged in" in screen():
        raise SystemExit(f"claude is not logged in: {screen()[-1200:]}")


def capture(scene, out):
    cases = []
    resize(BASE)
    if not wait_for("Esc to cancel", timeout=60):
        raise SystemExit(f"{scene['name']}: no ask on screen: {screen()[-1200:]}")
    for cols in WIDTHS:
        resize(cols)
        rows = [row.rstrip() for row in stable_screen().split("\n")]
        while rows and not rows[-1]:
            rows.pop()
        (out / f"{scene['name']}-{cols}.txt").write_text("\n".join(rows) + "\n")
        cases.append({"scene": scene["name"], "cols": cols, "screen": "\n".join(rows), "expect": scene["expect"]})
    resize(BASE)
    return cases


def cleanup():
    slug = str(PROJECT).replace("/", "-").replace(".", "-")
    shutil.rmtree(CLAUDE_HOME / "projects" / slug, ignore_errors=True)
    for entry in (CLAUDE_HOME / "session-env").glob("*"):
        try:
            if (entry / "cwd").read_text().strip() == str(PROJECT):
                shutil.rmtree(entry, ignore_errors=True)
        except OSError:
            continue
    history = CLAUDE_HOME / "history.jsonl"
    if history.exists():
        kept = [line for line in history.read_text().splitlines() if json.loads(line).get("project") != str(PROJECT)]
        temporary = history.with_suffix(".jsonl.at-claude-corpus")
        temporary.write_text("\n".join(kept) + "\n")
        temporary.chmod(history.stat().st_mode & 0o777)
        temporary.replace(history)
    forget(PROJECT)
    shutil.rmtree(pathlib.Path(os.environ.get("TMPDIR", "/tmp")) / "claude-1000" / slug, ignore_errors=True)
    tmux("kill-server")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--keep", action="store_true", help="keep the raw captures under $TMPDIR/claude-ask-corpus")
    parser.add_argument("--spend", action="store_true", help="confirm the run may bill model calls to this login")
    args = parser.parse_args()
    if not args.spend:
        raise SystemExit("this drives a live claude and bills its model calls; rerun with --spend to go ahead")
    raw = SCRATCH / "captures"
    shutil.rmtree(raw, ignore_errors=True)
    raw.mkdir(parents=True)

    start()
    print(f"claude up in {PROJECT}; watch it with: tmux -L {SOCKET} attach -t c", file=sys.stderr)
    cases = capture(SCENES[0], raw)
    key("Down")
    time.sleep(0.4)
    key("Enter")  # harmless: a scratch folder, and the capture is already saved
    time.sleep(3)

    for scene in SCENES[1:]:
        print(f"scene {scene['name']}…", file=sys.stderr)
        send(scene["prompt"])
        cases += capture(scene, raw)
        key("Escape")
        time.sleep(1.2)
        wait_for("Esc to cancel", present=False, timeout=30)

    lines = []
    for scene in SCENES:
        for case in (case for case in cases if case["scene"] == scene["name"]):
            lines.append(json.dumps({"name": f"{case['scene']}-{case['cols']}", "scene": case["scene"],
                                     "cols": case["cols"], "screen": case["screen"], "expect": case["expect"]},
                                    ensure_ascii=False))
    FIXTURE.write_text("\n".join(lines) + "\n")
    print(f"{len(lines)} cases -> {FIXTURE.relative_to(ROOT)}")
    if not args.keep:
        shutil.rmtree(raw, ignore_errors=True)
    cleanup()


if __name__ == "__main__":
    main()
