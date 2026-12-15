#!/usr/bin/env bash
# Run every tests/*.test.sh in order. Each test prints its own ok/not ok line.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
status=0
count=0
for test in tests/*.test.sh; do
  [ -f "$test" ] || continue
  count=$((count + 1))
  printf '== %s\n' "$test"
  bash "$test" || status=1
done
[ "$count" -gt 0 ] || { printf 'no tests found\n' >&2; exit 1; }
[ "$status" -eq 0 ] && printf 'all %d test files passed\n' "$count" || printf 'test failures\n' >&2
exit "$status"
