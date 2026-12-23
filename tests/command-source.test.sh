#!/usr/bin/env bash
# The command task-source and activity-probe protocol, with no file backend.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/lib.sh

new_fixture command
export LOCKEDIN_TEST_STATE=$FIXTURE/task-state
printf 'in_flight\n' > "$LOCKEDIN_TEST_STATE"
cat > "$FIXTURE/bin/source" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = show ] || exit 2
case "${2:-}" in
  cmd-1|cmd-2)
    state=$(cat "$LOCKEDIN_TEST_STATE" 2>/dev/null || printf in_flight)
    printf 'id: %s\nstate: %s\nheld: no\nblocked: no\npriority: 2\n' "$2" "$state"
    printf 'created: 2026-01-02\nblocked_by: none\nrepo: -\nactive: no\n'
    printf 'body: "Owner: Test\\nFinish line: Deliver\\nNext action: Continue"\n'
    ;;
  *) exit 3 ;;
esac
SH
cat > "$FIXTURE/bin/active" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = active ] && [ "${2:-}" = cmd-1 ]
SH
chmod +x "$FIXTURE/bin/source" "$FIXTURE/bin/active"
printf 'task_source=command:%s\nactivity_probe=command:%s\n' "$FIXTURE/bin/source" "$FIXTURE/bin/active" > "$LOCKEDIN_CONFIG"
chmod 600 "$LOCKEDIN_CONFIG"

enroll cmd-1 77777777-7777-7777-7777-777777777777
enroll cmd-2 88888888-8888-8888-8888-888888888888
set_time "$FM_TEST_EPOCH"; scan
[ -z "$(decision_for cmd-1)" ] || fail 'activity probe did not keep active work silent'
grep -F 'task=cmd-2 ' "$QUEUE" >/dev/null || fail 'command source did not produce a reminder for the stalled task'
expect_decision cmd-2 'tier=none evidence=baseline previous=300 next=300 fired=1' 'command source baseline missing'
"$LOCKEDIN" ready | grep -Fq 'task=cmd-2 priority=2' || fail 'ready did not read the command source'

# A large ledger is reviewed in bounded batches and resumes from a cursor.
printf 'scan_batch=1\n' >> "$LOCKEDIN_CONFIG"
set_time $((FM_TEST_EPOCH + 1000)); scan
[ -f "$LOCKEDIN_STATE/.review-progress" ] || fail 'a batched scan did not save its cursor'
scan
[ ! -e "$LOCKEDIN_STATE/.review-progress" ] || fail 'the resumed scan did not finish and clear its cursor'
printf 'scan_batch=16\n' >> "$LOCKEDIN_CONFIG"

# A snapshot-less command source can never prove that a task did not just flip
# live, and a stale marker is not proof either.
printf 'done\n' > "$LOCKEDIN_TEST_STATE"
set_time $((FM_TEST_EPOCH + 2000)); scan
grep -Fxq 'active=0' "$MARKER" || fail 'all-done scan did not prove nothing active'
touch -d "@$FM_TEST_EPOCH" "$MARKER"
printf 'in_flight\n' > "$LOCKEDIN_TEST_STATE"
"$LOCKEDIN" needed || fail 'needed stalled after a task flipped live with a snapshot-less source'
touch -d "@$((FM_TEST_EPOCH - 1000))" "$MARKER"
"$LOCKEDIN" needed || fail 'a stale marker proved nothing to do'

# A vanished native row is retired in both scan and ready; only a genuine
# read failure (driven below) stays a failure.
export LOCKEDIN_TEST_GONE=$FIXTURE/gone
cat > "$FIXTURE/bin/source" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = show ] || exit 2
case "${2:-}" in
  cmd-1|cmd-2)
    state=$(cat "$LOCKEDIN_TEST_STATE" 2>/dev/null || printf in_flight)
    printf 'id: %s\nstate: %s\nheld: no\nblocked: no\npriority: 2\n' "$2" "$state"
    printf 'created: 2026-01-02\nblocked_by: none\nrepo: -\nactive: no\n'
    printf 'body: "Owner: Test\\nFinish line: Deliver\\nNext action: Continue"\n'
    ;;
  gone)
    [ ! -e "$LOCKEDIN_TEST_GONE" ] || exit 3
    printf 'id: gone\nstate: queued\nheld: no\nblocked: no\npriority: 1\n'
    printf 'created: 2026-01-03\nblocked_by: none\nrepo: -\nactive: no\n'
    printf 'body: "Owner: Test\\nFinish line: Deliver\\nNext action: Continue"\n'
    ;;
  *) exit 3 ;;
esac
SH
chmod +x "$FIXTURE/bin/source"
enroll gone 99999999-9999-9999-9999-999999999999
set_time $((FM_TEST_EPOCH + 3000)); scan
grep -F 'task=gone ' "$QUEUE" >/dev/null || fail 'vanished scenario did not queue a baseline reminder'
[ -f "$REMINDERS/gone.state" ] || fail 'vanished scenario did not write cadence state'
: > "$LOCKEDIN_TEST_GONE"
rm -f "$MARKER"
scan
grep -Fxq 'native_failure=0' "$MARKER" || fail 'a vanished row was recorded as a native read failure'
! awk -F '\t' '$3 == "reminder" && index($5, "task=gone ") == 1' "$QUEUE" | grep -q . || fail 'a vanished row kept its pending reminder'
[ ! -e "$REMINDERS/gone.state" ] || fail 'a vanished row kept its cadence state'
! "$LOCKEDIN" ready | grep -F 'task=gone ' >/dev/null || fail 'ready reported a vanished row'

# A source that cannot answer is a hard read failure, not a silent retirement.
cat > "$FIXTURE/bin/source" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = show ] || exit 2
exit 1
SH
chmod +x "$FIXTURE/bin/source"
if "$LOCKEDIN" scan > "$FIXTURE/failing-scan" 2>&1; then
  fail 'unreadable command source reported success'
fi
[ -f "$LOCKEDIN_STATE/.review-marker" ] || fail 'failed scan wrote no marker'
grep -Fq 'native_failure=1' "$LOCKEDIN_STATE/.review-marker" || fail 'failed scan did not record a native failure'
[ "$(cat "$LOCKEDIN_STATE/.review-failure" 2>/dev/null)" = 2 ] || fail 'failed scan did not record the failure episode'
grep -F 'kind=scan_failed status=2' "$FAILURES" >/dev/null || fail 'failed scan did not log the failure'
grep -F 'lockedin-review:scan-failure:2' "$QUEUE" >/dev/null || fail 'failed scan did not queue a failure notice'
"$LOCKEDIN" needed || fail 'needed under-reported during a source outage'
out=$("$LOCKEDIN" audit) || fail 'audit failed on a live scan failure'
assert_contains "$out" 'type=scan_failing' 'audit did not surface the live scan failure'

pass 'command task source and activity probe protocol'
