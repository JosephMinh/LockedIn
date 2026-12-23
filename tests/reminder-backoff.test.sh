#!/usr/bin/env bash
# Evidence-driven reminder back-off, weak-activity immunity, action/strong
# resets, and the 24-hour cap with one Discord notice per UTC day.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/lib.sh

new_fixture backoff

# --- active work stays silent ------------------------------------------------
add_task active yes
add_task stall
enroll active
enroll stall
set_time "$FM_TEST_EPOCH"; settle
[ -z "$(decision_for active)" ] || fail 'provably active work produced a reminder decision'
! grep -q 'due: task=active ' "$FIXTURE/scan" || fail 'provably active work was surfaced'
expect_decision stall 'tier=none evidence=baseline previous=300 next=300 fired=1 cap=0' 'baseline reminder missing'
decision_for stall | grep -Eq '^ts=[0-9]+ iso=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z id=stall tier=[a-z]+ evidence=[^ ]+ previous=[0-9]+ next=[0-9]+ fired=[01] cap=[01]$' \
  || fail 'decision log lacks timestamp, tier, evidence, previous and next interval'

# A quiet scan before the cycle elapses writes nothing.
before=$(grep -c ' id=stall ' "$DECISIONS" || true)
set_time $((FM_TEST_EPOCH + 180)); scan
[ "$(grep -c ' id=stall ' "$DECISIONS" || true)" -eq "$before" ] || fail 'quiet scan wrote a decision'

# --- silent back-off triples to the cap -------------------------------------
t=$((FM_TEST_EPOCH + 300)); wait_s=300
for next in 900 2700 8100 24300 72900 86400; do
  set_time "$t"; settle
  expect_decision stall "previous=$wait_s next=$next fired=1 cap=0" "stalled reminder did not triple to $next"
  wait_s=$next; t=$((t + wait_s))
done
set_time "$t"; settle
expect_decision stall 'previous=86400 next=86400 fired=1 cap=1' 'cap reminder was not marked'
[ "$(notices_for stall)" -eq 1 ] || fail 'cap reminder did not send exactly one Discord notice'
day=$(/usr/bin/date -u -d "@$t" +%Y%m%d)
digest=$(printf '%s' stall | sha256sum); digest=${digest:0:16}
grep -F "key=lockedin-cap-$digest-$day " "$DISCORD_LOG" >/dev/null || fail 'cap notice key is not stable per commitment and UTC day'
grep -F 'message=Commitment stall has been still for 54 hours' "$DISCORD_LOG" >/dev/null || fail 'cap notice does not name stillness'
set_time $((t + 200)); settle
[ "$(notices_for stall)" -eq 1 ] || fail 'same-day rescan resent the cap notice'

# Next day: delivery fails once, is recorded, and is not retried that day.
t=$((t + 86400)); LOCKEDIN_TEST_DISCORD_FAIL=1; export LOCKEDIN_TEST_DISCORD_FAIL
set_time "$t"; settle
unset LOCKEDIN_TEST_DISCORD_FAIL
expect_decision stall 'previous=86400 next=86400 fired=1 cap=1' 'second cap day was not marked'
[ "$(notices_for stall)" -eq 1 ] || fail 'a failed cap delivery counted as sent'
grep -F 'kind=discord_failed id=stall' "$FAILURES" >/dev/null || fail 'failed cap delivery was not recorded'
set_time $((t + 200)); settle
[ "$(notices_for stall)" -eq 1 ] || fail 'a failed cap delivery was retried the same day'
t=$((t + 86400)); set_time "$t"; settle
[ "$(notices_for stall)" -eq 2 ] || fail 'the following day did not send its own cap notice'
grep -Eo 'next=[0-9]+' <(grep -F ' id=stall ' "$DECISIONS") | awk -F= '$2 > 86400 { bad = 1 } END { exit bad }' \
  || fail 'cadence exceeded the 24-hour cap'

# --- weak-only activity never counts ---------------------------------------
mkdir -p "$LOCKEDIN_HOME/notes"; printf 'same\n' > "$LOCKEDIN_HOME/notes/quiet.txt"
add_task quiet no $'Owner: Test\nFinish line: Deliver with evidence\nNext action: Continue authorized work\nArtifact: notes/quiet.txt'
enroll quiet
q0=$((FM_TEST_EPOCH + 370000))
set_time "$q0"; settle
expect_decision quiet 'tier=none evidence=baseline previous=300 next=300 fired=1 cap=0' 'quiet baseline missing'
t=$q0
for step in $(seq 1 25); do
  t=$((t + 10800)); set_time "$t"
  printf 'working: busy %s\n' "$step" >> "$LOCKEDIN_STATE/quiet.status"
  touch "$LOCKEDIN_STATE/quiet.progress" "$LOCKEDIN_STATE/.last-heartbeat" "$LOCKEDIN_STATE/quiet.turn-ended" "$LOCKEDIN_HOME/notes/quiet.txt"
  printf 'same\n' > "$LOCKEDIN_HOME/notes/quiet.txt"
  add_task quiet no $'Owner: Test\nFinish line: Deliver with evidence\nNext action: Continue authorized work, revision '"$step"$'\nArtifact: notes/quiet.txt'
  settle
done
[ -z "$(grep -F ' id=quiet ' "$DECISIONS" | grep -E 'tier=(strong|action)' || true)" ] \
  || fail 'status, progress, heartbeat, mtime, or body churn counted as evidence'
[ "$(grep -F ' id=quiet ' "$DECISIONS" | grep -c ' cap=1' || true)" -eq 1 ] || fail 'weak-only commitment did not reach the cap exactly once'
[ "$(notices_for quiet)" -eq 1 ] || fail 'weak-only commitment did not send exactly one cap notice'

# --- action evidence resets to the floor ------------------------------------
add_task act yes
add_task spawned
printf 'spawn_gen=g1\n' > "$LOCKEDIN_STATE/spawned.meta"
# Drop active so both climb, then restore act's activity for the reset check.
add_task act no
enroll act
enroll spawned
climb_many() {  # <start> <ids...>
  local at=$1 wait_s=300 next id
  shift
  set_time "$at"; settle
  for id in "$@"; do expect_decision "$id" 'tier=none evidence=baseline previous=300 next=300 fired=1' "$id baseline missing"; done
  for next in 900 2700 8100; do
    at=$((at + wait_s)); set_time "$at"; settle
    for id in "$@"; do expect_decision "$id" "previous=$wait_s next=$next fired=1" "$id did not back off to $next"; done
    wait_s=$next
  done
  climb_last=$at
}
climb_many $((FM_TEST_EPOCH + 630000)) act spawned
steer_at=$((climb_last + 5000))
mkdir -p "$LOCKEDIN_STATE/outbox"
printf 'schema=lockedin-outbox.v1\nat=%s\n\ndelivery names act for continuation\n' \
  "$(/usr/bin/date -u -d "@$steer_at" +%Y-%m-%dT%H:%M:%SZ)" > "$LOCKEDIN_STATE/outbox/001.msg"
printf 'spawn_gen=g2\n' > "$LOCKEDIN_STATE/spawned.meta"
set_time "$steer_at"; settle
expect_decision act 'tier=action evidence=outbound_delivery previous=8100 next=300 fired=0' 'outbound delivery was not action evidence'
expect_decision spawned 'tier=action evidence=worker_spawn previous=8100 next=300 fired=0' 'worker spawn was not action evidence'
set_time $((steer_at + 300)); settle
expect_decision act 'previous=300 next=900 fired=1' 'action reset did not bring the next reminder to 300s'
expect_decision spawned 'previous=300 next=900 fired=1' 'spawn reset did not bring the next reminder to 300s'

# --- strong evidence: artifact content and repo HEAD ------------------------
mkdir -p "$FIXTURE/repo"
git -C "$FIXTURE/repo" init -q
git -C "$FIXTURE/repo" config user.email test@example.invalid
git -C "$FIXTURE/repo" config user.name Test
printf 'one\n' > "$FIXTURE/repo/artifact.txt"
git -C "$FIXTURE/repo" add artifact.txt
git -C "$FIXTURE/repo" commit -q -m one
add_task strong no $'Owner: Test\nFinish line: Deliver with evidence\nNext action: Continue authorized work\nArtifact: artifact.txt'
printf 'worktree=%s\n' "$FIXTURE/repo" > "$LOCKEDIN_STATE/strong.meta"
add_task struct
enroll strong
enroll struct
climb_many $((FM_TEST_EPOCH + 650000)) strong struct
L=$climb_last
set_time $((L + 2000)); printf 'two\n' > "$FIXTURE/repo/artifact.txt"
sed -i 's/^priority: -/priority: 1/' "$TASKS/struct.task"
settle
expect_decision strong 'tier=strong evidence=artifact_sha256 previous=8100 next=300 fired=0' 'artifact content change was not strong evidence'
expect_decision struct 'tier=action evidence=native:priority previous=8100 next=300 fired=0' 'native priority change did not reset'
set_time $((L + 2200)); touch -d "@$((L - 9000))" "$FIXTURE/repo/artifact.txt"; settle
expect_decision strong 'tier=strong evidence=artifact_sha256 previous=8100 next=300 fired=0' 'artifact mtime change overwrote the strong decision'
set_time $((L + 2500)); settle
expect_decision strong 'previous=300 next=900 fired=1' 'unchanged artifact did not keep the 300s cadence'
set_time $((L + 2800))
git -C "$FIXTURE/repo" commit -q --allow-empty -m two
settle
expect_decision strong 'tier=strong evidence=repo_head previous=900 next=300 fired=0' 'repo HEAD change was not strong evidence'

# --- a deadline crossing the 24-hour boundary is wall-clock, not evidence ---
# The urgency bit used to be hashed into the reminder key, so the key changed
# with no native edit and the pending-row refresh re-fired and tripled the
# cycle. Only the deadline's proximity to the clock changes here.
deadline_at=$(( (FM_TEST_EPOCH + 1000000) / 86400 * 86400 ))
deadline_text=$(/usr/bin/date -u -d "@$deadline_at" +%Y-%m-%dT%H:%M:%SZ)
add_task deadline no "$(printf 'Owner: Test\nFinish line: Deliver with evidence\nNext action: Continue authorized work\nDeadline: %s' "$deadline_text")"
enroll deadline
d=$((deadline_at - 86400 - 100))
set_time "$d"; scan
deadline_key=$(awk -F '\t' '$3 == "reminder" && $5 ~ /^lockedin review due: task=deadline / { print $4 }' "$QUEUE")
[ -n "$deadline_key" ] || fail 'deadline baseline did not queue a reminder'
grep -Fxq 'cycle_interval=300' "$REMINDERS/deadline.state" || fail 'deadline baseline did not start at 300 seconds'
rm -f "$MARKER"
set_time $((d + 101)); scan
[ "$(awk -F '\t' '$3 == "reminder" && $5 ~ /^lockedin review due: task=deadline / { print $4 }' "$QUEUE")" = "$deadline_key" ] \
  || fail 'crossing the 24-hour deadline boundary changed the reminder key'
grep -Fxq 'cycle_interval=300' "$REMINDERS/deadline.state" || fail 'crossing the 24-hour deadline boundary tripled the cycle'
! grep -q '^actionable: .*task=deadline ' "$FIXTURE/scan" || fail 'crossing the 24-hour deadline boundary re-fired the reminder'

pass 'evidence-driven reminder back-off, weak-activity immunity, cap notice'
