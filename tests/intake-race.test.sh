#!/usr/bin/env bash
# Enrollment race recovery: when the task stops being eligible right after the
# enrollment append, the compensating cancel goes through the same locked,
# atomic ledger append and leaves a parseable ledger.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/lib.sh

new_fixture intake-race
counter=$FIXTURE/shows
cat > "$FIXTURE/bin/source" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = show ] || exit 2
n=$(cat "$LOCKEDIN_TEST_COUNTER" 2>/dev/null || printf 0)
n=$((n + 1))
printf '%s\n' "$n" > "$LOCKEDIN_TEST_COUNTER"
if [ "$n" -le 2 ]; then state=queued; else state=held; fi
printf 'id: %s\nstate: %s\nheld: no\nblocked: no\npriority: -\n' "${2:-race}" "$state"
printf 'created: 2026-01-01\nblocked_by: none\nrepo: -\nactive: no\n'
printf 'body: "Owner: Test\\nFinish line: Deliver\\nNext action: Continue"\n'
SH
chmod +x "$FIXTURE/bin/source"
export LOCKEDIN_TEST_COUNTER=$counter
printf 'task_source=command:%s\n' "$FIXTURE/bin/source" > "$LOCKEDIN_CONFIG"
chmod 600 "$LOCKEDIN_CONFIG"

request=99999999-9999-9999-9999-999999999999
digest=$(printf '%064d' 0)
"$LOCKEDIN" accept race "$request" "$digest" >/dev/null || fail 'accept failed'
status=0
"$LOCKEDIN" enroll race "$request" "$digest" >/dev/null 2>&1 || status=$?
[ "$status" -eq 3 ] || fail "enroll did not report the post-append refusal (status $status)"
grep -Fq '<!-- lockedin-enroll:v1' "$LEDGER" || fail 'enrollment record missing'
grep -Fq '<!-- lockedin-cancel:v1' "$LEDGER" || fail 'compensating cancel missing'
[ "$(stat -c %a "$LEDGER")" = 600 ] || fail 'ledger is not private'
"$LOCKEDIN" enrollments > "$FIXTURE/active" || fail 'ledger no longer parses after race recovery'
[ ! -s "$FIXTURE/active" ] || fail 'race-recovered enrollment is still active'
"$LOCKEDIN" enrollments --all | grep -Fxq race || fail 'historical enrollment lost'
[ ! -e "$LOCKEDIN_DATA/.commitments.lock" ] || fail 'ledger lock was not released'

pass 'enrollment race recovery uses the atomic ledger append'
