#!/usr/bin/env bash
# Regenerates crates/hermes/tests/fixtures/tui/clarify-corpus.jsonl: random
# clarify asks drawn by the installed Hermes's own ClarifyPrompt, so the
# reader is tested against the renderer itself rather than a copy of its rules.
#
#   scripts/hermes-clarify-corpus.sh [seed] [count] [out]
#
# A larger count with another seed is a deeper local fuzz run:
#   scripts/hermes-clarify-corpus.sh 7 20000 "$TMPDIR/clarify-fuzz.jsonl"
#   CLARIFY_CORPUS="$TMPDIR/clarify-fuzz.jsonl" cargo test -p at-hermes --test clarify_corpus
set -euo pipefail

seed=${1:-1}
count=${2:-400}
root=$(cd "$(dirname "$0")/.." && pwd)
out=${3:-$root/crates/hermes/tests/fixtures/tui/clarify-corpus.jsonl}
hermes=${HERMES_AGENT_DIR:-$HOME/.hermes/hermes-agent}
build=$(mktemp -d "${TMPDIR:-/tmp}/clarify-corpus.XXXXXX")
trap 'rm -rf "$build"' EXIT

# The bundle sits next to Hermes's node_modules so its packages resolve, and
# @hermes/ink comes from source because the install ships it unbuilt.
ln -s "$hermes/node_modules" "$build/node_modules"
echo '{"type":"module"}' > "$build/package.json"
"$hermes/node_modules/.bin/esbuild" "$root/scripts/hermes-clarify-corpus/render.tsx" \
  --bundle --platform=node --format=esm --packages=external --log-level=warning \
  --tsconfig="$hermes/ui-tui/tsconfig.json" \
  --alias:@hermes/ink="$hermes/ui-tui/packages/hermes-ink/src/entry-exports.ts" \
  --alias:hermes-ui="$hermes/ui-tui/src" \
  --outfile="$build/render.mjs"

version=$(git -C "$hermes" rev-parse --short HEAD 2>/dev/null || echo unknown)
{
  printf '{"hermes":"%s","seed":%s,"count":%s}\n' "$version" "$seed" "$count"
  node "$build/render.mjs" "$seed" "$count"
} > "$out"
echo "wrote $count cases (hermes $version, seed $seed) to $out"
