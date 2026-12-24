#!/usr/bin/env bash
# Shared adapter contract across all six coding-agent adapters.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/lib.sh

new_fixture adapter-contract
ADAPTERS=$ROOT/adapters

run_rc() {  # <expected> <description> <command...>
  local expected=$1 description=$2 rc=0
  shift 2
  "$@" >/dev/null 2>&1 || rc=$?
  assert_eq "$expected" "$rc" "$description"
}

mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

is_sha256() {
  [[ "$1" =~ ^[a-f0-9]{64}$ ]]
}

adapter_for() {  # <dir> <exe>
  printf '%s/%s/lockedin-%s\n' "$ADAPTERS" "$1" "$2"
}

fire_active() {  # <dir> <exe> <task> <cwd>
  local dir=$1 exe=$2 task=$3 cwd=$4 a
  a=$(adapter_for "$dir" "$exe")
  case "$dir" in
    claude-code)
      printf '{"session_id":"%s","cwd":"%s","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"pwd"}}' "$task" "$cwd" | "$a" hook PreToolUse >/dev/null
      ;;
    codex)
      printf '{"session_id":"%s","cwd":"%s","hook_event_name":"PreToolUse","tool_name":"Bash"}' "$task" "$cwd" | "$a" hook PreToolUse >/dev/null
      ;;
    pi)
      "$a" hook input "$task" "$cwd" "smoke prompt" >/dev/null
      ;;
    opencode)
      "$a" hook prompt "$task" "$cwd" "smoke prompt" >/dev/null
      ;;
    gemini)
      printf '{"session_id":"%s","cwd":"%s","hook_event_name":"BeforeTool","tool_name":"run_shell_command"}' "$task" "$cwd" | "$a" hook BeforeTool >/dev/null
      ;;
    cursor)
      printf '{"conversation_id":"%s","workspace_roots":["%s"],"hook_event_name":"preToolUse","tool_name":"Shell"}' "$task" "$cwd" | "$a" hook preToolUse >/dev/null
      ;;
  esac
}

fire_idle() {  # <dir> <exe> <task> <cwd>
  local dir=$1 exe=$2 task=$3 cwd=$4 a
  a=$(adapter_for "$dir" "$exe")
  case "$dir" in
    claude-code)
      printf '{"session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$task" "$cwd" | "$a" hook Stop >/dev/null
      ;;
    codex)
      printf '{"session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$task" "$cwd" | "$a" hook Stop >/dev/null
      ;;
    pi)
      "$a" hook agent_settled "$task" "$cwd" >/dev/null
      ;;
    opencode)
      "$a" hook session.idle "$task" "$cwd" >/dev/null
      ;;
    gemini)
      printf '{"session_id":"%s","cwd":"%s","hook_event_name":"AfterAgent"}' "$task" "$cwd" | "$a" hook AfterAgent >/dev/null
      ;;
    cursor)
      printf '{"conversation_id":"%s","workspace_roots":["%s"],"hook_event_name":"stop"}' "$task" "$cwd" | "$a" hook stop >/dev/null
      ;;
  esac
}

drain_pending() {  # <dir> <exe> <task> <cwd> <key>; prints native drain output
  local dir=$1 exe=$2 task=$3 cwd=$4 key=$5 a out
  a=$(adapter_for "$dir" "$exe")
  case "$dir" in
    claude-code)
      printf '{"session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$task" "$cwd" | "$a" hook Stop
      ;;
    codex)
      printf '{"session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$task" "$cwd" | "$a" hook Stop
      ;;
    gemini)
      printf '{"session_id":"%s","cwd":"%s","hook_event_name":"AfterAgent"}' "$task" "$cwd" | "$a" hook AfterAgent
      ;;
    cursor)
      printf '{"conversation_id":"%s","workspace_roots":["%s"],"hook_event_name":"stop"}' "$task" "$cwd" | "$a" hook stop
      ;;
    pi|opencode)
      out=$("$a" pending-claim "$task") || fail "$dir pending-claim failed"
      assert_contains "$out" "$key" "$dir pending-claim did not return the notification key"
      local claim_key
      claim_key=${out%%$'\t'*}
      "$a" pending-ack "$task" "$claim_key" "test-$dir" || fail "$dir pending-ack failed"
      ;;
  esac
}

for spec in claude-code:claude codex:codex pi:pi opencode:opencode gemini:gemini cursor:cursor; do
  dir=${spec%%:*}
  exe=${spec#*:}
  a=$(adapter_for "$dir" "$exe")
  task="$dir-task"
  cwd="$FIXTURE/$dir-repo"
  mkdir -p "$cwd"
  key="lockedin-review:test-$dir"
  payload="lockedin review due: task=$task priority=2 - inspect current native activity and task evidence before continuing authorized work"

  [ -x "$a" ] || fail "$dir adapter is not executable"
  run_rc 3 "$dir show of an unknown task must exit 3" "$a" show "$dir-missing"
  run_rc 2 "$dir show without an id must exit 2" "$a" show

  # Positive activity evidence from a real native hook/extension event.
  fire_active "$dir" "$exe" "$task" "$cwd"
  run_rc 0 "$dir active must exit 0 on hook evidence" "$a" active "$task"
  out=$("$a" show "$task") || fail "$dir show failed for a tracked session"
  assert_contains "$out" "id: $task" "$dir show id missing"
  assert_contains "$out" "state: in_flight" "$dir show did not map active to in_flight"
  assert_contains "$out" "active: yes" "$dir show did not report active"
  assert_contains "$out" "repo: $cwd" "$dir show did not use hook cwd as repo"
  assert_contains "$out" 'body: "Owner: ' "$dir show did not synthesize a body with Owner"

  # Owner-only private state.
  assert_eq 600 "$(mode_of "$LOCKEDIN_HOME/adapters/$dir/tasks/$task/state")" "$dir state file must be 0600"
  assert_eq 700 "$(mode_of "$LOCKEDIN_HOME/adapters/$dir/tasks/$task")" "$dir task dir must be 0700"

  # Repeated active events do not churn the structural snapshot.
  snap_active=$("$a" snapshot) || fail "$dir snapshot failed"
  fire_active "$dir" "$exe" "$task" "$cwd"
  assert_eq "$snap_active" "$("$a" snapshot)" "$dir snapshot changed without a structural state change"

  # A stale marker is not proof of activity.
  set_time $((FM_TEST_EPOCH + 901))
  run_rc 1 "$dir activity older than the TTL must not count" "$a" active "$task"
  fire_active "$dir" "$exe" "$task" "$cwd"
  run_rc 0 "$dir fresh hook evidence must count again" "$a" active "$task"

  # Idle transition clears positive activity and changes the snapshot.
  fire_idle "$dir" "$exe" "$task" "$cwd"
  run_rc 1 "$dir idle session must not be active" "$a" active "$task"
  out=$("$a" show "$task") || fail "$dir show failed after idle"
  assert_contains "$out" "state: queued" "$dir show did not map idle to queued"
  assert_eq 0 "$([ "$snap_active" != "$("$a" snapshot)" ] && printf 0 || printf 1)" "$dir snapshot did not change on idle transition"

  # notify queues without claiming delivery; the native hook/plugin drains it.
  last_before=$FM_TEST_EPOCH
  assert_eq "-" "$("$a" delivery "$task" "$last_before")" "$dir delivery must be empty before delivery"
  set_time $((FM_TEST_EPOCH + 1))
  printf '%s\n' "$payload" | LOCKEDIN_NOTIFICATION_KEY="$key" LOCKEDIN_NOTIFICATION_EPOCH="$FM_TEST_EPOCH" "$a" notify || fail "$dir notify failed"
  "$a" pending-tasks | grep -Fxq -- "$task" || fail "$dir pending-tasks did not list the queued notification"
  out=$(drain_pending "$dir" "$exe" "$task" "$cwd" "$key") || fail "$dir drain failed"
  case "$dir" in
    claude-code)
      assert_contains "$out" '"hookEventName":"Stop"' "$dir Stop did not return hookSpecificOutput"
      assert_contains "$out" "$payload" "$dir Stop did not inject the payload"
      ;;
    codex)
      assert_contains "$out" '"decision":"block"' "$dir Stop did not request continuation"
      assert_contains "$out" "\"reason\":\"$payload\"" "$dir Stop did not pass the payload as reason"
      ;;
    gemini)
      assert_contains "$out" '"decision":"deny"' "$dir AfterAgent did not retry with feedback"
      assert_contains "$out" "\"reason\":\"$payload\"" "$dir AfterAgent did not pass the payload as reason"
      ;;
    cursor)
      assert_contains "$out" "\"followup_message\":\"$payload\"" "$dir stop did not schedule a followup message"
      ;;
  esac
  [ -z "$("$a" pending-tasks)" ] || fail "$dir pending notification was not consumed"
  delivery=$("$a" delivery "$task" "$last_before") || fail "$dir delivery probe failed"
  is_sha256 "$delivery" || fail "$dir delivery probe did not print a sha256 digest (got [$delivery])"
  assert_eq "-" "$("$a" delivery "$task" 9999999999)" "$dir delivery probe did not filter by last-reminder epoch"
  ! grep -Fq -- "$payload" "$LOCKEDIN_HOME/adapters/$dir/deliveries.log" || fail "$dir delivery log leaked payload text"

  # Done transition retires the task when there is no declaration override.
  case "$dir" in
    claude-code) printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionEnd"}' "$task" "$cwd" | "$a" hook SessionEnd >/dev/null ;;
    codex) printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionEnd"}' "$task" "$cwd" | "$a" hook SessionEnd >/dev/null ;;
    gemini) printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionEnd"}' "$task" "$cwd" | "$a" hook SessionEnd >/dev/null ;;
    cursor) printf '{"conversation_id":"%s","workspace_roots":["%s"],"hook_event_name":"sessionEnd"}' "$task" "$cwd" | "$a" hook sessionEnd >/dev/null ;;
    pi) "$a" hook session_shutdown "$task" "$cwd" >/dev/null ;;
    opencode) "$a" hook session.deleted "$task" "$cwd" >/dev/null ;;
  esac
  out=$("$a" show "$task") || fail "$dir show failed after session end"
  assert_contains "$out" "state: done" "$dir show did not map session end to done"
done

# Task declarations overlay native state without losing the body's escapes.
CLAUDE=$ADAPTERS/claude-code/lockedin-claude
printf 'id: decl-task\nstate: held\nheld: no\nblocked: no\npriority: 2\ncreated: 2026-01-02\nblocked_by: none\nrepo: /tmp/declared-repo\nactive: no\nbody: "Owner: Decl\\nFinish line: Ship it\\nNext action: Run the tests"\n' > "$LOCKEDIN_HOME/tasks/decl-task.task"
printf '{"session_id":"decl-task","cwd":"/tmp/hook-cwd","hook_event_name":"PreToolUse"}' | "$CLAUDE" hook PreToolUse >/dev/null
out=$("$CLAUDE" show decl-task)
assert_contains "$out" "state: held" "declared state must win over native mapping"
assert_contains "$out" "priority: 2" "declared priority was lost"
assert_contains "$out" "created: 2026-01-02" "declared created date was lost"
assert_contains "$out" "repo: /tmp/declared-repo" "declared repo was lost"
assert_contains "$out" 'body: "Owner: Decl\nFinish line: Ship it\nNext action: Run the tests"' "declared body escaped newlines were altered"

# LOCKEDIN_TASK_ID binds a native session to a different commitment id.
printf '{"session_id":"native-session-9","cwd":"/tmp/bound-cwd","hook_event_name":"UserPromptSubmit","prompt":"hello"}' | LOCKEDIN_TASK_ID=bound-task "$CLAUDE" hook UserPromptSubmit >/dev/null
out=$("$CLAUDE" show bound-task)
assert_contains "$out" "id: bound-task" "bound task id missing"
assert_contains "$out" "spawn: native-session-9" "bound session spawn missing"
assert_contains "$out" "repo: /tmp/bound-cwd" "bound cwd missing"
assert_eq "native-session-9" "$("$CLAUDE" session bound-task)" "session lookup did not return the native session id"

# Pending notification claim/release keeps a failed delivery retryable.
printf '%s\n' 'lockedin review due: task=bound-task priority=- - retry me' | LOCKEDIN_NOTIFICATION_KEY=lockedin-review:retry LOCKEDIN_NOTIFICATION_EPOCH=77 "$CLAUDE" notify
claimed=$("$CLAUDE" pending-claim bound-task)
assert_contains "$claimed" "lockedin-review:retry" "claim did not include the key"
"$CLAUDE" pending-release bound-task lockedin-review:retry || fail 'pending-release failed'
"$CLAUDE" pending-tasks | grep -Fxq bound-task || fail 'released notification disappeared'

# Symlinks in state paths are refused; nothing is written through them.
mkdir -p "$LOCKEDIN_HOME/adapters/claude-code/tasks/sym-task"
chmod 700 "$LOCKEDIN_HOME/adapters/claude-code/tasks/sym-task"
outside=$FIXTURE/outside-state
ln -s "$outside" "$LOCKEDIN_HOME/adapters/claude-code/tasks/sym-task/state"
run_rc 1 "$CLAUDE symlink state must never make a task active" "$CLAUDE" active sym-task
assert_eq "" "$(cat "$outside" 2>/dev/null || true)" "symlink target was touched"
mkdir -p "$LOCKEDIN_HOME/adapters/claude-code/pending"
ln -s "$FIXTURE/outside-pending" "$LOCKEDIN_HOME/adapters/claude-code/pending/sym-task"
run_rc 1 "notify must refuse a symlinked pending directory" bash -c 'printf "%s\n" "lockedin review due: task=sym-task priority=- - x" | LOCKEDIN_NOTIFICATION_KEY=k "$0" notify' "$CLAUDE"
[ ! -e "$FIXTURE/outside-pending" ] || fail 'notify wrote through a symlinked pending directory'

pass 'shared coding-agent adapter contract'
