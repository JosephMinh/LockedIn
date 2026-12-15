#!/usr/bin/env bash
# Shared helpers for LockedIn's shell test suite.
set -eu

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LOCKEDIN=$ROOT/bin/lockedin

fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

assert_eq() {  # <expected> <actual> <message>
  [ "$1" = "$2" ] || fail "$3 (expected [$1], got [$2])"
}
assert_contains() {  # <haystack> <needle> <message>
  case "$1" in *"$2"*) ;; *) fail "$3 (missing [$2] in [$1])" ;; esac
}
assert_not_contains() {
  case "$1" in *"$2"*) fail "$3 (unexpected [$2] in [$1])" ;; *) ;; esac
}

# new_fixture <name>: isolated home + fake clock + Discord stub.
new_fixture() {
  FIXTURE=$(mktemp -d "$ROOT/.test-$1.XXXXXX")
  trap 'rm -rf -- "$FIXTURE"' EXIT
  export LOCKEDIN_HOME=$FIXTURE/home
  export LOCKEDIN_STATE=$LOCKEDIN_HOME/state
  export LOCKEDIN_DATA=$LOCKEDIN_HOME/data
  export LOCKEDIN_CONFIG=$LOCKEDIN_HOME/config/lockedin.conf
  mkdir -p "$LOCKEDIN_HOME/tasks" "$LOCKEDIN_STATE" "$LOCKEDIN_DATA" "$LOCKEDIN_HOME/config" "$FIXTURE/bin"
  export TASKS=$LOCKEDIN_HOME/tasks
  export LEDGER=$LOCKEDIN_DATA/commitments.md
  export QUEUE=$LOCKEDIN_STATE/notifications.queue
  export MARKER=$LOCKEDIN_STATE/.review-marker
  export REMINDERS=$LOCKEDIN_STATE/reminders
  export DECISIONS=$REMINDERS/decisions.log
  export FAILURES=$REMINDERS/scan-failures.log
  export DISCORD_LOG=$FIXTURE/discord.log
  export FM_TEST_EPOCH=$(( $(/usr/bin/date +%s) - 20 ))
  cat > "$FIXTURE/bin/date" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = +%s ]; then printf '%s\n' "$FM_TEST_EPOCH"; else exec /usr/bin/date "$@"; fi
SH
  cat > "$FIXTURE/bin/discord-sender" <<'SH'
#!/usr/bin/env bash
key=
while [ "$#" -gt 0 ]; do
  case "$1" in --key) key=${2:-}; shift 2 ;; *) shift ;; esac
done
message=$(cat)
[ -z "${LOCKEDIN_TEST_DISCORD_FAIL:-}" ] || exit 1
printf 'key=%s message=%s\n' "$key" "$message" >> "$LOCKEDIN_TEST_DISCORD_LOG"
SH
  chmod +x "$FIXTURE/bin/date" "$FIXTURE/bin/discord-sender"
  export LOCKEDIN_TEST_DISCORD_LOG=$DISCORD_LOG
  export PATH=$FIXTURE/bin:$PATH
  printf 'discord_sender=%s\n' "$FIXTURE/bin/discord-sender" > "$LOCKEDIN_CONFIG"
  chmod 600 "$LOCKEDIN_CONFIG"
  "$LOCKEDIN" owner init >/dev/null
  NEXT_REQUEST=11111111-1111-1111-1111-111111111111
}

set_time() { FM_TEST_EPOCH=$1; export FM_TEST_EPOCH; }

# add_task <id> [active] [body] [state]
add_task() {
  local id=$1 active=${2:-no} body=${3:-$'Owner: Test\nFinish line: Deliver with evidence\nNext action: Continue authorized work'} state=${4:-queued}
  local escaped
  escaped=${body//\\/\\\\}
  escaped=${escaped//$'\n'/\\n}
  {
    printf 'id: %s\n' "$id"
    printf 'state: %s\n' "$state"
    printf 'held: no\nblocked: no\npriority: -\ncreated: 2026-01-01\n'
    printf 'blocked_by: none\nrepo: -\nactive: %s\n' "$active"
    printf 'body: "%s"\n' "$escaped"
  } > "$TASKS/$id.task"
}

# enroll <id>: run the real owner-gated accept + enroll lifecycle.
enroll() {
  local id=$1 request=${2:-$NEXT_REQUEST} digest
  digest=$(printf '%064d' 0)
  "$LOCKEDIN" accept "$id" "$request" "$digest" >/dev/null || fail "accept $id"
  "$LOCKEDIN" enroll "$id" "$request" "$digest" >/dev/null || fail "enroll $id"
}

scan() {
  "$LOCKEDIN" scan > "$FIXTURE/scan" 2>&1 || fail "scan at $FM_TEST_EPOCH ($(cat "$FIXTURE/scan"))"
}

# settle: scan, acknowledge everything it queued, then mark the marker fresh.
settle() {
  local key
  scan
  while IFS=$'\t' read -r _ _ _ key _; do
    [ -n "$key" ] || continue
    "$LOCKEDIN" ack "$key" >/dev/null || fail "ack $key"
  done < <(awk -F '\t' '$3 == "reminder"' "$QUEUE" 2>/dev/null || true)
  touch -d "@$FM_TEST_EPOCH" "$MARKER" || fail 'stamp marker'
}

decision_for() { grep -F " id=$1 " "$DECISIONS" 2>/dev/null | tail -1 || true; }
expect_decision() {  # <id> <fragment> <message>
  decision_for "$1" | grep -F -- "$2" >/dev/null || fail "$3 (last decision: $(decision_for "$1"))"
}
notices_for() {  # <id>
  local n
  n=$(grep -Fc "message=Commitment $1 " "$DISCORD_LOG" 2>/dev/null) || n=0
  printf '%s\n' "$n"
}
