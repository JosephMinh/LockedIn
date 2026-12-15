#!/usr/bin/env bash
# Shell syntax for every tracked script, plus shellcheck when it is installed.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
files=$(find bin lib adapters tests -type f \( -name '*.sh' -o -name 'lockedin' -o -name 'lockedin-*' \) 2>/dev/null | sort)
[ -n "$files" ] || fail 'no shell files found'
while IFS= read -r file; do
  [ -n "$file" ] || continue
  bash -n "$file" || fail "syntax error in $file"
done <<< "$files"
if command -v shellcheck >/dev/null 2>&1; then
  # Style-only advisories are not gated; errors and warnings are.
  shellcheck --severity=warning -x $files || fail 'shellcheck reported errors or warnings'
fi
printf 'ok - shell syntax%s\n' "$(command -v shellcheck >/dev/null 2>&1 && printf ' and shellcheck' || true)"
