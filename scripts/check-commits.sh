#!/usr/bin/env bash
# The commit rule of AGENTS.md, "Verifying work".
#   check-commits.sh [RANGE] [--title TEXT]   non-merge commits of RANGE (origin/main..HEAD), and a PR title
#   check-commits.sh --message FILE           the message being committed (scripts/githooks/commit-msg)
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 -I - "$@" <<'PY'
import argparse
import os
import pathlib
import re
import subprocess
import sys

TYPES = "feat|fix|docs|refactor|perf|test|build|ci|chore|revert|style"
LIMIT = 72
SUBJECT = re.compile(rf"(?:{TYPES})\([a-z0-9._/-]+\): (?P<message>\S.*)")
PR_NUMBER = re.compile(r" \(#\d+\)\Z")


def git(*args, stdin=None):
    done = subprocess.run(["git", *args], input=stdin, capture_output=True, encoding="utf-8", errors="replace")
    if done.returncode:
        sys.exit(f"check-commits: git {' '.join(args)} failed: {done.stderr.strip()}")
    return done.stdout


def faults(text):
    lines = text.rstrip("\n").split("\n")
    subject = PR_NUMBER.sub("", lines[0])
    found = []
    shape = SUBJECT.fullmatch(subject)
    if not shape:
        found.append(f"not `<type>(<scope>): <message>` (type {TYPES}; scope [a-z0-9._/-]+)")
    if subject != subject.lower():
        found.append("not all lowercase")
    if subject.endswith("."):
        found.append("trailing period")
    if subject != subject.rstrip():
        found.append("trailing whitespace")
    if len(subject) > LIMIT:
        found.append(f"{len(subject)} characters, at most {LIMIT}")
    if len(lines) > 1:
        found.append("has a body; the why goes in the PR description")
    return found


def written(path):
    """The message as git will record it, which is what the hook has to judge."""
    text = pathlib.Path(path).read_text(encoding="utf-8", errors="replace")
    # git sets GIT_EDITOR=: when no editor opens, and then keeps lines starting with the comment character.
    if os.environ.get("GIT_EDITOR") == ":":
        return git("stripspace", stdin=text)
    scissors = re.search(r"^\S+ -+ >8 -+$", text, flags=re.M)
    return git("stripspace", "--strip-comments", stdin=text[: scissors.start()] if scissors else text)


args = argparse.ArgumentParser(prog="check-commits.sh")
args.add_argument("range", nargs="?", default="origin/main..HEAD")
args.add_argument("--title")
args.add_argument("--message", metavar="FILE")
args = args.parse_args()
problems = []


def check(name, text):
    found = faults(text)
    if found:
        subject = text.split("\n", 1)[0]
        problems.append(f"{name}: {subject}\n" + "\n".join(f"    {why}" for why in found))


if args.message:
    # A merge being committed is exempt.
    if not pathlib.Path(git("rev-parse", "--git-path", "MERGE_HEAD").strip()).exists():
        check("commit message", written(args.message))
else:
    log = git("log", "--no-merges", "-z", "--format=%h%n%B", args.range, "--")
    for entry in filter(None, log.split("\0")):
        sha, _, text = entry.partition("\n")
        check(sha, text)
    if args.title is not None:
        check("PR title", args.title)

if problems:
    print("\n".join(problems), file=sys.stderr)
    print('The rule is AGENTS.md, "Verifying work".', file=sys.stderr)
    sys.exit(1)
if not args.message:
    print("check-commits: ok")
PY
