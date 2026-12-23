#!/usr/bin/env bash
# One live end-to-end scenario with real evidence: the real clock (no date
# stub), real files, a real git work tree, and the real CLI. Short cadence
# settings keep it fast while still exercising delivery, acknowledgement,
# back-off, and a strong-evidence reset from an actual artifact edit.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$PWD
LOCKEDIN=$ROOT/bin/lockedin
LIVE=$(mktemp -d "${TMPDIR:-/tmp}/lockedin-live.XXXXXX")
trap 'rm -rf -- "$LIVE"' EXIT
fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

export LOCKEDIN_HOME=$LIVE/home
export LOCKEDIN_STATE=$LOCKEDIN_HOME/state
export LOCKEDIN_DATA=$LOCKEDIN_HOME/data
export LOCKEDIN_CONFIG=$LOCKEDIN_HOME/config/lockedin.conf
export LOCKEDIN_TASKS=$LOCKEDIN_HOME/tasks
REPO=$LIVE/repo
QUEUE=$LOCKEDIN_STATE/notifications.queue
REMINDERS=$LOCKEDIN_STATE/reminders
DECISIONS=$REMINDERS/decisions.log

mkdir -p "$LOCKEDIN_TASKS" "$LOCKEDIN_HOME/config"
printf 'reminder_min_secs=1\nreminder_max_secs=60\nfollowup_secs=1\n' > "$LOCKEDIN_CONFIG"
chmod 600 "$LOCKEDIN_CONFIG"
"$LOCKEDIN" init >/dev/null

# A real work tree and a real artifact: evidence is content, not a fixture.
mkdir -p "$REPO"
git -C "$REPO" init -q
git -C "$REPO" config user.email live@example.invalid
git -C "$REPO" config user.name Live
printf 'one\n' > "$REPO/artifact.txt"
git -C "$REPO" add artifact.txt
git -C "$REPO" commit -q -m one

deadline=$(date -u -d '+3 days' +%Y-%m-%d)
deadline_display=$(date -u -d "$deadline" +%Y-%m-%dT%H:%M:%SZ)
{
  printf 'id: live\nstate: queued\nheld: no\nblocked: no\npriority: 2\n'
  printf 'created: %s\nblocked_by: none\nrepo: %s\nactive: no\n' "$(date -u +%Y-%m-%d)" "$REPO"
  printf 'body: "Owner: Live test\\nFinish line: Prove real evidence\\nNext action: Continue\\nArtifact: artifact.txt\\nDeadline: %s"\n' "$deadline"
} > "$LOCKEDIN_TASKS/live.task"

request=11111111-1111-1111-1111-111111111111
digest=$(printf 'live request' | sha256sum)
digest=${digest%% *}
"$LOCKEDIN" accept live "$request" "$digest" >/dev/null
"$LOCKEDIN" enroll live "$request" "$digest" >/dev/null

cat > "$LIVE/notify" <<'SH'
#!/usr/bin/env bash
printf '%s\t%s\n' "$LOCKEDIN_NOTIFICATION_KIND" "$LOCKEDIN_NOTIFICATION_KEY" >> "$LIVE_NOTIFY_LOG"
SH
chmod +x "$LIVE/notify"
export LIVE_NOTIFY_LOG=$LIVE/notify.log
printf 'notify_command=%s\n' "$LIVE/notify" >> "$LOCKEDIN_CONFIG"
chmod 600 "$LOCKEDIN_CONFIG"

# Enroll -> first scan -> dispatch delivers and acknowledges the reminder.
"$LOCKEDIN" scan > "$LIVE/scan1"
key=$(awk -F '\t' '$3 == "reminder" { print $4; exit }' "$QUEUE")
[ -n "$key" ] || fail 'live scan queued no reminder'
"$LOCKEDIN" ready > "$LIVE/ready"
grep -F 'task=live priority=2' "$LIVE/ready" >/dev/null || fail 'live ready did not list the task'
grep -F "deadline=$deadline_display" "$LIVE/ready" >/dev/null || fail 'live ready did not render the deadline as UTC time'
"$LOCKEDIN" dispatch >/dev/null || fail 'live dispatch failed'
grep -F "$key" "$LIVE_NOTIFY_LOG" >/dev/null || fail 'live notify_command did not receive the reminder'
[ ! -s "$QUEUE" ] || fail 'live dispatch left the delivered row queued'

# The acknowledged reminder comes due again and backs off, live.
sleep 2
"$LOCKEDIN" scan > "$LIVE/scan2"
grep -F 'tier=none evidence=no_observable_progress' "$DECISIONS" >/dev/null || fail 'live quiet cycle recorded no back-off decision'
grep -Fxq 'cycle_interval=3' "$REMINDERS/live.state" || fail 'live back-off did not triple the cycle'
"$LOCKEDIN" dispatch >/dev/null || fail 'second live dispatch failed'

# A real artifact edit is strong evidence and resets the cadence to the floor.
printf 'two\n' > "$REPO/artifact.txt"
sleep 2
"$LOCKEDIN" scan > "$LIVE/scan3"
last=$(grep -F ' id=live ' "$DECISIONS" | tail -1)
case "$last" in
  *'tier=strong evidence=artifact_sha256'*'next=1 fired=0'*) ;;
  *) fail "live artifact edit was not strong evidence (last decision: $last)" ;;
esac
grep -Fxq 'cycle_interval=1' "$REMINDERS/live.state" || fail 'live strong evidence did not reset the cycle'

"$LOCKEDIN" audit > "$LIVE/audit" || fail 'live audit failed'
[ -f "$LOCKEDIN_DATA/commitment-audit/$(date -u +%Y-%m-%d).md" ] || fail 'live audit wrote no durable summary'

pass 'live end-to-end lifecycle with real clock, files, and artifact evidence'
