#!/usr/bin/env bash
# End-to-end: a coding-agent adapter drives a real LockedIn commitment through
# enrollment, active-work silence, idle reminder, notify_command, hook delivery,
# and action-tier reset.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/lib.sh

new_fixture adapter-e2e
A=$ROOT/adapters/claude-code/lockedin-claude
mkdir -p "$FIXTURE/repo"
LOCKEDIN_CONFIG=$LOCKEDIN_HOME/config/lockedin.conf
cat > "$LOCKEDIN_CONFIG" <<EOF
task_source=command:$A
activity_probe=command:$A
delivery_probe=command:$A
notify_command=$A notify
EOF
chmod 600 "$LOCKEDIN_CONFIG"

task=e2e-claude
cwd=$FIXTURE/repo
request=22222222-2222-2222-2222-222222222222
digest=$(printf '%064d' 0)

hook() {  # <json>
  printf '%s' "$1" | "$A" hook "$2"
}

hook "{\"session_id\":\"$task\",\"cwd\":\"$cwd\",\"hook_event_name\":\"PreToolUse\"}" PreToolUse >/dev/null
"$LOCKEDIN" accept "$task" "$request" "$digest" || fail 'accept did not read the adapter task source'
"$LOCKEDIN" enroll "$task" "$request" "$digest" || fail 'enroll did not read the adapter task source'

scan
[ -z "$("$LOCKEDIN" notifications)" ] || fail 'an active adapter task must stay silent'

hook "{\"session_id\":\"$task\",\"cwd\":\"$cwd\",\"hook_event_name\":\"Stop\"}" Stop >/dev/null
out=$("$LOCKEDIN" ready) || fail 'ready failed'
assert_contains "$out" "task=$task" 'ready did not list the adapter task'
assert_contains "$out" 'Owner: Claude Code' 'ready did not parse the synthesized Owner declaration'
assert_contains "$out" 'Finish line: Complete the work in the Claude Code session' 'ready did not parse the synthesized Finish line'
assert_contains "$out" 'Next action: Continue the session' 'ready did not parse the synthesized Next action'

scan
"$LOCKEDIN" notifications | grep -Fq "task=$task" || fail 'idle adapter task did not produce a reminder'

"$LOCKEDIN" dispatch || fail 'dispatch through the adapter notify_command failed'
[ -z "$("$LOCKEDIN" notifications)" ] || fail 'dispatch did not acknowledge the delivered row'
"$A" pending-tasks | grep -Fxq "$task" || fail 'notify_command did not queue a pending reminder'

set_time $((FM_TEST_EPOCH + 1))
delivery_out=$(hook "{\"session_id\":\"$task\",\"cwd\":\"$cwd\",\"hook_event_name\":\"Stop\"}" Stop)
assert_contains "$delivery_out" '"hookEventName":"Stop"' 'Stop hook did not inject the queued reminder'
assert_contains "$delivery_out" "task=$task" 'Stop hook did not include the reminder payload'
[ -z "$("$A" pending-tasks)" ] || fail 'Stop hook did not consume the pending reminder'

set_time $((FM_TEST_EPOCH + 401))
scan
expect_decision "$task" 'tier=action evidence=outbound_delivery previous=300 next=300 fired=0' 'hook delivery was not recorded as action evidence'

pass 'adapter integration with LockedIn'
