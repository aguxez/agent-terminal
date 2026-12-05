#!/usr/bin/env bash
# The shape of docs/ and the paths the docs name.
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 -I - <<'PY'
import pathlib
import re
import subprocess
import sys

FOLDERS = ("docs/architecture/", "docs/workloop/", "docs/exec-plans/active/")
PLANS = "docs/exec-plans/active/"
FINISHED = ("shipped", "completed", "done", "abandoned", "dropped", "superseded")
BINARY = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".pdf", ".mp4", ".webm", ".zip", ".apk")
# A backticked token is read as a path of this repo when it starts at one of its
# top folders, or is a Rust or Dart file named from further down (`state/derive.dart`).
ROOTS = ("crates/", "app/", "packages/", "scripts/", "docs/", "fixtures/", "deploy/", "vendor/", "target/", ".forgejo/")
SOURCES = (".rs", ".dart")
# `app/sheet.html?demo=…` and `app/shared/group.js` are the Open Design project's, not this repo's.
ELSEWHERE = re.compile(r"\.html(\?.*)?$|^app/shared/")
PLACEHOLDER = re.compile(r"[<>*{}$~…]|\.\.\.|NNN")


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


files = [f for f in git("ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0")
         if f and pathlib.Path(f).exists()]
dirs = {str(p) for f in files for p in pathlib.PurePosixPath(f).parents}
known = set(files) | dirs
problems = []


def ignored(path):
    # A folder pattern (`vendor/osewa/`) matches a folder that is not there only when asked as one.
    forms = (path, path.rstrip("/") + "/")
    return any(subprocess.run(["git", "check-ignore", "-q", "--", f]).returncode == 0 for f in forms)


def exists(token):
    path = token.rstrip("/")
    if path in known:
        return True
    if token.startswith(ROOTS) and ignored(token):
        return True
    return token.endswith(SOURCES) and any(f.endswith("/" + path) for f in files)


def named_paths(text):
    fenced = False
    for number, line in enumerate(text.split("\n"), 1):
        if line.lstrip().startswith("```"):
            fenced = not fenced
            continue
        if fenced:
            continue
        for span in re.findall(r"`([^`]+)`", line):
            token = re.sub(r"(:\d+(-\d+)?|#[\w-]+)$", "", span)
            if " " in token or "/" not in token or PLACEHOLDER.search(token):
                continue
            if token.startswith(("/", "http")) or ELSEWHERE.search(token):
                continue
            if token.startswith(ROOTS) or token.endswith(SOURCES):
                yield number, token


for f in files:
    if not f.startswith("docs/"):
        continue
    if f != "docs/exec-plans/README.md" and not f.startswith(FOLDERS):
        problems.append(f"{f}: docs/ holds only architecture/, workloop/ and exec-plans/ (README.md and active/)")
    if f.lower().endswith(BINARY) or b"\0" in pathlib.Path(f).read_bytes():
        problems.append(f"{f}: no screenshots or other binaries under docs/")
    if f.startswith(PLANS) and f.endswith(".md"):
        head = re.split(r"^## ", pathlib.Path(f).read_text(), maxsplit=1, flags=re.M)[0]
        status = re.search(r"^Status:[ \t]*(\S+)", head, flags=re.M)
        if not status:
            problems.append(f"{f}: no `Status:` line before the first `##` heading")
        elif status[1].lower().strip(".,;:") in FINISHED:
            problems.append(f"{f}: a {status[1]} plan is deleted, its lasting decisions moved to DECISIONS.md")

for f in files:
    if f == "AGENTS.md" or (f.startswith("docs/") and f.endswith(".md")):
        for number, token in named_paths(pathlib.Path(f).read_text()):
            if not exists(token):
                problems.append(f"{f}:{number}: `{token}` is not in the repo")

if problems:
    print("\n".join(problems), file=sys.stderr)
    sys.exit(1)
print("check-docs: ok")
PY
