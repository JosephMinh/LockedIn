#!/usr/bin/env bash
# Owner-gated ledger lifecycle, private state, held/done cadence reset, and the
# notification output interface.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/lib.sh

new_fixture lifecycle

# With nothing enrolled, the cheap scheduler check proves nothing is needed.
if "$LOCKEDIN" needed; then fail 'needed reported supervision with no enrollments'; fi

# --- owner and ledger -------------------------------------------------------
[ "$(stat -c %a "$LOCKEDIN_STATE")" = 700 ] || fail 'state directory is not owner-only'
[ "$(stat -c %a "$LOCKEDIN_STATE/owner")" = 600 ] || fail 'owner token is not private'
add_task one
enroll one
set_time "$FM_TEST_EPOCH"; settle
"$LOCKEDIN" needed || fail 'needed did not ask for supervision while a commitment is live'
[ "$(stat -c %a "$LEDGER")" = 600 ] || fail 'ledger is not private'
[ "$(stat -c %a "$LOCKEDIN_DATA")" = 700 ] || fail 'data directory is not owner-only'
grep -Fq '<!-- lockedin-enroll:v1' "$LEDGER" || fail 'enrollment record missing'
[ ! -e "$LOCKEDIN_DATA/.commitments.lock" ] || fail 'ledger lock was not released'

# A stale or wrong acceptance cannot enroll another task.
add_task two
"$LOCKEDIN" accept two 22222222-2222-2222-2222-222222222222 "$(printf '%064d' 0)" >/dev/null
if "$LOCKEDIN" enroll two 33333333-3333-3333-3333-333333333333 >/dev/null 2>&1; then
  fail 'a mismatched acceptance request was accepted'
fi
"$LOCKEDIN" enroll two 22222222-2222-2222-2222-222222222222 >/dev/null || fail 'matching acceptance was refused'

# Cancellation is bound to the current request reference.
if "$LOCKEDIN" cancel two 44444444-4444-4444-4444-444444444444 >/dev/null 2>&1; then
  fail 'cancellation with a stale binding succeeded'
fi
"$LOCKEDIN" cancel two 22222222-2222-2222-2222-222222222222 >/dev/null || fail 'bound cancellation failed'
"$LOCKEDIN" enrollments | grep -Fxq two && fail 'cancelled enrollment is still active'
"$LOCKEDIN" enrollments --all | grep -Fxq two || fail 'cancelled enrollment left no history'

# --- held and done reset the cadence ---------------------------------------
add_task holdme
enroll holdme 55555555-5555-5555-5555-555555555555
set_time "$FM_TEST_EPOCH"; settle
t=$FM_TEST_EPOCH
t=$((t + 300)); set_time "$t"; settle
expect_decision holdme "next=900 fired=1" 'hold scenario did not climb'
sed -i 's/^state: .*/state: held/' "$TASKS/holdme.task"
t=$((t + 200)); set_time "$t"; settle
[ ! -e "$REMINDERS/holdme.state" ] || fail 'a held commitment kept its cycle state'
held_lines=$(grep -c ' id=holdme ' "$DECISIONS" || true)
t=$((t + 90000)); set_time "$t"; settle
[ "$(grep -c ' id=holdme ' "$DECISIONS" || true)" -eq "$held_lines" ] || fail 'a held commitment wrote a reminder decision'
sed -i 's/^state: .*/state: queued/' "$TASKS/holdme.task"
set_time "$t"; settle
expect_decision holdme 'tier=none evidence=baseline previous=300 next=300 fired=1' 'returned commitment did not restart at the floor'
[ "$(notices_for holdme)" -eq 0 ] || fail 'time spent held produced a cap notice'
sed -i 's/^state: .*/state: done/' "$TASKS/holdme.task"
set_time $((t + 200)); scan
[ ! -e "$REMINDERS/holdme.state" ] || fail 'a completed commitment kept its cycle state'

# --- notification interface ------------------------------------------------
add_task notifyme no $'Owner: Test\nFinish line: Deliver with evidence\nNext action: Continue authorized work\nDeadline: 2026-02-03T04:05:06Z'
enroll notifyme 66666666-6666-6666-6666-666666666666
t=$((t + 400)); set_time "$t"; scan
row=$(awk -F '\t' '$3 == "reminder" { print; exit }' "$QUEUE")
[ -n "$row" ] || fail 'scan did not queue a reminder row'
assert_contains "$("$LOCKEDIN" ready)" 'deadline=2026-02-03T04:05:06Z' 'ready did not render the deadline as readable UTC time'
IFS=$'\t' read -r _ _ kind key payload <<< "$row"
[ "$kind" = reminder ] || fail 'queued row has the wrong kind'
assert_contains "$payload" 'lockedin review due: task=' 'queued payload is not generic'
"$LOCKEDIN" notifications --kind reminder | grep -Fq "$key" || fail 'notifications did not list the row'
json=$("$LOCKEDIN" notifications --json)
assert_contains "$json" '"kind":"reminder"' 'JSON output lacks the kind'
assert_contains "$json" '"key":"'"$key"'"' 'JSON output lacks the key'
cat > "$FIXTURE/bin/notify" <<'SH'
#!/usr/bin/env bash
printf '%s\t%s\n' "$LOCKEDIN_NOTIFICATION_KIND" "$LOCKEDIN_NOTIFICATION_PAYLOAD" >> "$LOCKEDIN_TEST_NOTIFY_LOG"
SH
chmod +x "$FIXTURE/bin/notify"
export LOCKEDIN_TEST_NOTIFY_LOG=$FIXTURE/notify.log
printf 'discord_sender=%s\nnotify_command=%s\n' "$FIXTURE/bin/discord-sender" "$FIXTURE/bin/notify" > "$LOCKEDIN_CONFIG"
chmod 600 "$LOCKEDIN_CONFIG"
"$LOCKEDIN" dispatch || fail 'dispatch failed'
grep -F 'lockedin review due: task=' "$FIXTURE/notify.log" >/dev/null || fail 'notify_command did not receive the payload'
[ ! -s "$QUEUE" ] || fail 'dispatch did not acknowledge delivered rows'
id=$(printf '%s\n' "$payload" | sed -n 's/.*task=\([A-Za-z0-9._-]*\) .*/\1/p')
fp=${key#lockedin-review:}
grep -F "$fp" "$LOCKEDIN_STATE/acks/$id" >/dev/null || fail 'ack did not record the owner receipt'

# --- CLI argument validation and config privacy ----------------------------
if "$LOCKEDIN" audit --bogus >/dev/null 2>&1; then fail 'audit accepted an unknown argument'; fi
if "$LOCKEDIN" audit --scheduled extra >/dev/null 2>&1; then fail 'audit accepted an extra argument'; fi
if "$LOCKEDIN" notifications --bogus >/dev/null 2>&1; then fail 'notifications accepted an unknown argument'; fi
"$LOCKEDIN" notifications --json >/dev/null || fail 'valid notifications flags were rejected'
"$LOCKEDIN" audit --scheduled >/dev/null || fail 'audit --scheduled failed'
cp "$LOCKEDIN_CONFIG" "$FIXTURE/insecure.conf"
chmod 644 "$FIXTURE/insecure.conf"
if LOCKEDIN_CONFIG=$FIXTURE/insecure.conf "$LOCKEDIN" paths >/dev/null 2>&1; then
  fail 'a world-readable config was accepted'
fi

# A fresh home must not wait for the queue lock, and a dead owner is reclaimed.
start=$SECONDS
"$LOCKEDIN" ack no-such-key || fail 'ack on a fresh home failed'
[ $((SECONDS - start)) -le 2 ] || fail 'ack on a fresh home waited for the lock timeout'
mkdir -p "$LOCKEDIN_STATE/notifications.lock"
( exit 0 ) & dead=$!; wait "$dead" || true
printf '%s\n' "$dead" > "$LOCKEDIN_STATE/notifications.lock/pid"
touch -d '10 minutes ago' "$LOCKEDIN_STATE/notifications.lock"
start=$SECONDS
"$LOCKEDIN" ack no-such-key || fail 'ack did not reclaim a dead owner lock'
[ $((SECONDS - start)) -le 2 ] || fail 'dead-owner reclaim waited for the lock timeout'

# Once every enrolled task is done, the marker proves nothing is active.
for f in "$TASKS"/*.task; do sed -i 's/^state: .*/state: done/' "$f"; done
set_time $((t + 1000)); scan
touch -d "@$FM_TEST_EPOCH" "$MARKER"
if "$LOCKEDIN" needed; then fail 'needed kept reporting supervision after every commitment was done'; fi
touch -d "@$((FM_TEST_EPOCH - 1000))" "$MARKER"
"$LOCKEDIN" needed || fail 'a stale marker proved nothing to do'

pass 'owner-gated ledger, cadence reset, and notification dispatch'
