#!/usr/bin/env python3
"""Builds crates/codex/tests/fixtures/ask-corpus.jsonl from captured Codex screens.

`scripts/codex-ask-corpus/drive.py capture` saves one screen per ask shape and
width (`<scene>-<cols>.txt`). This writes each with what a reader must recover
from it, taken from the widest capture of its shape, where nothing wraps.
Building is free; capturing drives a live Codex and bills its model calls.

    scripts/codex-ask-corpus/build.py <captures dir>
"""

import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "crates/codex/tests/fixtures/ask-corpus.jsonl"

CURL = "curl -sI 'https://example.com/a/very/long/path/for/the/corpus?one=1&two=2&three=3' | head -3"
SCRIPT = "for i in 1 2 3; do\necho «línea $i» — coste 3€\ncurl -sI https://example.com/$i\ndone"
MODELS = ["GPT-6.1-Sol (current)", "GPT-6-Astra", "GPT-6.1 Terra", "GPT-6-Sol", "GPT-6-Luna", "GPT-5.6-Sol",
          "GPT-5.6-Terra", "GPT-5.6-Luna"]

# `anchor`: the heading's first words. A capture without them lost the ask's
# top to the pane's height, and must not be answered from the phone.
SCENES = {
    "approval-command": {
        "anchor": "Would you like to run the following command?",
        "options": ["Yes, proceed",
                    "Yes, and don't ask again for commands that start with `curl -sI "
                    "'https://example.com/a/very/long/path/for/the/corpus?one=1&two=2&three=3'`",
                    "No, and tell Codex what to do differently"],
        "text_contains": ["Would you like to run the following command?", "Environment: local",
                          "Reason: Allow this exact curl command network access? The sandbox returned no response headers.",
                          "$ " + CURL],
        "cursor": 0,
    },
    "approval-edit": {
        "anchor": "Would you like to make the following edits?",
        "options": ["Yes, proceed", "Yes, and don't ask again for these files", "No, and tell Codex what to do differently"],
        "text_contains": ["Would you like to make the following edits?", "Description: Apply proposed file edits",
                          "Destination: /opt/codex-ask-corpus/hello.txt"],
        "text_lacks": ["Show details", "hola"],
        "cursor": 0,
    },
    "approval-script": {
        "anchor": "Would you like to run the following command?",
        "approve": SCRIPT,
        "text_contains": ["Would you like to run the following command?",
                          "Reason: ¿Permites ejecutar «este script» fuera del sandbox con acceso a la red?"],
        "cursor": 0,
    },
    "trust": {
        "anchor": "Folder access",
        "options": ["Trust and continue", "Quit"],
        "text_contains": ["Folder access", "/home/aguxez/.hermes/cache/scratch/codex-ask-corpus/trust",
                          "Trust this folder? Codex can read, edit, and run files here"],
        "cursor": 0,
    },
    "update": {
        "anchor": "Update available",
        "options": ["Update now (runs `npm install -g @openai/codex`)", "Skip", "Skip until next version"],
        "text_contains": ["Update available · 0.166.0 → 0.167.2",
                          "Release notes: https://github.com/openai/codex/releases/latest"],
        "cursor": 0,
    },
    "model": {"anchor": "Select Model and Effort", "options": MODELS, "text_contains": ["Select Model and Effort"], "cursor": 0},
    "model-moved": {"anchor": "Select Model and Effort", "options": MODELS, "text_contains": ["Select Model and Effort"], "cursor": 1},
    "permissions": {
        "anchor": "Update Model Permissions",
        "options": ["Ask for approval (current)", "Approve for me", "Full Access", "Read Only"],
        "text_contains": ["Update Model Permissions"],
        "cursor": 0,
    },
}


def squashed(text):
    return re.sub(r"\s+", "", text)


def main():
    captures = pathlib.Path(sys.argv[1])
    cases = []
    for path in sorted(captures.glob("*.txt"), key=lambda p: (p.stem.rsplit("-", 1)[0], -int(p.stem.rsplit("-", 1)[1]))):
        scene, _ = path.stem.rsplit("-", 1)
        expect = dict(SCENES[scene])
        screen = path.read_text().rstrip("\n")
        # The width the screen itself shows; the driver's label can be off.
        cols = max(len(row) for row in screen.split("\n"))
        if squashed(expect["anchor"]) not in squashed(screen):
            expect = {"anchor": expect["anchor"], "unanswerable": True}
        cases.append({"name": path.stem, "scene": scene, "cols": cols, "screen": screen, "expect": expect})
    FIXTURE.write_text("".join(json.dumps(case, ensure_ascii=False) + "\n" for case in cases))
    print(f"{len(cases)} cases -> {FIXTURE.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
