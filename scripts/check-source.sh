#!/usr/bin/env bash
# Source rules from AGENTS.md that no compiler or analyzer checks.
set -euo pipefail
cd "$(dirname "$0")/.."

failed=0
# forbid <message> <git grep output>
forbid() {
  [ -z "$2" ] && return
  printf '\n%s\n%s\n' "$1" "$2" >&2
  failed=1
}
# git grep exits 1 on no match; anything above is a broken check, not a pass.
search() {
  git grep -nIP "$@" || [ $? -eq 1 ]
}

code=('*.rs' '*.dart' '*.kt' '*.swift' '*.c' '*.cpp' '*.h' '*.m')
other=('*.py' '*.sh' '*.yml' '*.yaml' '*.toml' '*.kts' '*.gradle')
skip=(':!fixtures' ':!scripts/check-source.sh')

out=$(search '\b(TODO|FIXME|XXX)\b' -- "${code[@]}" "${other[@]}" "${skip[@]}")
forbid "TODO/FIXME comments are not kept in source; do it, or write a plan in docs/exec-plans/active/:" "$out"

# A comment that parses as a statement: a keyword or a call ending in `;`, a
# block opener, an assignment, or a lone closing brace. Doc comments are skipped.
keyword='(pub(\([a-z]+\))?\s+)?(fn|let|use|mod|struct|enum|impl|static|final|var|const|return|await|import)\b.*[;{]'
block='(if|for|while|switch|match)\b.*\{'
call='[A-Za-z_][\w.:!?]*\(.*\)[?!]?;'
assign='[A-Za-z_][\w.]*\s*[-+]?=(?!=)\s*\S.*;'
brace='\}\)?;?'
out=$(search "^\s*//(?![/!])\s*($keyword|$block|$call|$assign|$brace)\s*$" -- "${code[@]}" "${skip[@]}")
forbid "Commented-out code; delete it (git keeps it):" "$out"

dart_lib=('app/lib/*.dart' 'packages/at_native/lib/*.dart')

out=$(search '^(?!\s*//).*\bdynamic\b' -- "${dart_lib[@]}")
forbid "No \`dynamic\` in app code; decode into typed classes at the boundary (Object? where a type is open):" "$out"

# docs/workloop/PERFORMANCE.md rule 2. A pattern built from a value (RegExp.escape) cannot be hoisted.
out=$(search '^(?!\s*//)(?!(static )?final )(?!  static final )(?!.*RegExp\.escape).*\bRegExp\(' -- "${dart_lib[@]}")
forbid "Build a RegExp once, as a top-level or static final, never inside a method:" "$out"

out=$(search '0\.0\.0\.0|Ipv4Addr::UNSPECIFIED' -- 'crates/*.rs')
forbid "The host binds 127.0.0.1 only (AGENTS.md, Safety on devbox):" "$out"

[ "$failed" -eq 0 ] && echo "check-source: ok"
exit "$failed"
