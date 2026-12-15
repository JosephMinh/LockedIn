# Per-commitment reminder cadence state, decision logs, cap notices.
# shellcheck shell=bash
#
# Evidence tiers:
#   strong  repo HEAD or a declared artifact sha256 changed
#   action  an outbound delivery naming the task, a worker spawn, or a native
#           task structure change (state/held/blocked/blockers/priority)
#   none    nothing observable changed
# Status lines, progress/heartbeat/turn markers, mtimes, and free-text bodies
# are never evidence. Back-off happens only when a reminder fires.

LK_REMINDER_DIR=$LK_STATE/reminders
LK_DECISION_LOG=$LK_REMINDER_DIR/decisions.log
LK_FAILURE_LOG=$LK_REMINDER_DIR/scan-failures.log
LK_REMINDER_MIN=$(lk_num_setting reminder_min_secs 300 1 86400)
# shellcheck disable=SC2034 # read by the scan module
LK_REMINDER_MAX=$(lk_num_setting reminder_max_secs 86400 "$LK_REMINDER_MIN" 604800)

lk_reminder_file() { printf '%s/%s.state\n' "$LK_REMINDER_DIR" "$1"; }
lk_reminder_task_log() { printf '%s/%s.log\n' "$LK_REMINDER_DIR" "$1"; }

lk_ensure_reminder_dir() {
  lk_ensure_private_dir "$LK_REMINDER_DIR"
}

lk_reminder_private_file() {  # <path>
  lk_private_file_path "$1"
}

lk_reminder_append() {  # <file> <line>
  lk_append_private_line "$1" "$2"
}

lk_state_get() {  # <file> <key> <default>
  local file=$1 key=$2 default=$3 value
  [ -f "$file" ] && [ ! -L "$file" ] || { printf '%s\n' "$default"; return 0; }
  value=$(sed -n "s/^$key=//p" "$file" | tail -1 || true)
  [ -n "$value" ] || value=$default
  printf '%s\n' "$value"
}

lk_load_state() {  # <task-id>
  local file
  CS_EXISTS=0 CS_INTERVAL=$LK_REMINDER_MIN CS_CYCLE_INTERVAL=$LK_REMINDER_MIN
  CS_ANCHOR_AT=0 CS_LAST_REMINDER_AT=0 CS_STILL_SINCE=0 CS_LAST_DECISION_AT=0
  CS_REPO_HEAD=- CS_ARTIFACTS=- CS_ACTION_SEEN=- CS_SPAWN_SEEN=- CS_CAP_NOTICE_DAY=-
  CS_STRUCT_STATE='' CS_STRUCT_HELD='' CS_STRUCT_BLOCKED='' CS_STRUCT_BLOCKERS='' CS_STRUCT_PRIORITY=''
  file=$(lk_reminder_file "$1")
  [ -f "$file" ] && [ ! -L "$file" ] || return 0
  # shellcheck disable=SC2034 # read by the scan module
  CS_EXISTS=1
  CS_INTERVAL=$(lk_state_get "$file" interval "$LK_REMINDER_MIN")
  CS_CYCLE_INTERVAL=$(lk_state_get "$file" cycle_interval "$CS_INTERVAL")
  CS_ANCHOR_AT=$(lk_state_get "$file" anchor_at 0)
  CS_LAST_REMINDER_AT=$(lk_state_get "$file" last_reminder_at 0)
  CS_STILL_SINCE=$(lk_state_get "$file" still_since 0)
  CS_LAST_DECISION_AT=$(lk_state_get "$file" last_decision_at 0)
  CS_REPO_HEAD=$(lk_state_get "$file" repo_head -)
  CS_ARTIFACTS=$(lk_state_get "$file" artifacts -)
  CS_ACTION_SEEN=$(lk_state_get "$file" action_seen -)
  CS_SPAWN_SEEN=$(lk_state_get "$file" spawn_seen -)
  CS_CAP_NOTICE_DAY=$(lk_state_get "$file" cap_notice_day -)
  CS_STRUCT_STATE=$(lk_state_get "$file" struct_state '')
  CS_STRUCT_HELD=$(lk_state_get "$file" struct_held '')
  CS_STRUCT_BLOCKED=$(lk_state_get "$file" struct_blocked '')
  CS_STRUCT_BLOCKERS=$(lk_state_get "$file" struct_blockers '')
  CS_STRUCT_PRIORITY=$(lk_state_get "$file" struct_priority '')
}

lk_write_state() {  # <task-id>
  local id=$1 file
  file=$(lk_reminder_file "$id")
  lk_ensure_reminder_dir || return 1
  lk_atomic_write "$file" "$(printf '%s\n' \
    'version=1' \
    "interval=$CS_INTERVAL" \
    "cycle_interval=$CS_CYCLE_INTERVAL" \
    "anchor_at=$CS_ANCHOR_AT" \
    "last_reminder_at=$CS_LAST_REMINDER_AT" \
    "still_since=$CS_STILL_SINCE" \
    "last_decision_at=$CS_LAST_DECISION_AT" \
    "repo_head=$CS_REPO_HEAD" \
    "artifacts=$CS_ARTIFACTS" \
    "action_seen=$CS_ACTION_SEEN" \
    "spawn_seen=$CS_SPAWN_SEEN" \
    "cap_notice_day=$CS_CAP_NOTICE_DAY" \
    "struct_state=$CS_STRUCT_STATE" \
    "struct_held=$CS_STRUCT_HELD" \
    "struct_blocked=$CS_STRUCT_BLOCKED" \
    "struct_blockers=$CS_STRUCT_BLOCKERS" \
    "struct_priority=$CS_STRUCT_PRIORITY")"
}

lk_forget_cadence() {  # <task-id>
  local file
  lk_dir_valid "$LK_REMINDER_DIR" || return 1
  file=$(lk_reminder_file "$1")
  [ -e "$file" ] || [ -L "$file" ] || return 0
  rm -f -- "$file"
}

lk_log_decision() {  # <id> <ts> <iso> <tier> <evidence> <previous> <next> <fired> <cap>
  local line
  line=$(printf 'ts=%s iso=%s id=%s tier=%s evidence=%s previous=%s next=%s fired=%s cap=%s' \
    "$2" "$3" "$1" "$4" "$5" "$6" "$7" "$8" "$9")
  lk_reminder_append "$LK_DECISION_LOG" "$line" || return 1
  lk_reminder_append "$(lk_reminder_task_log "$1")" "$line" || return 1
}

lk_json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | awk 'BEGIN{ORS=""} {gsub(/\r/,""); if (NR>1) printf "\\n"; printf "%s", $0}'
}

lk_discord_send() {  # <key> <message>
  local key=$1 message=$2 sender webhook
  sender=$(lk_setting discord_sender '')
  webhook=$(lk_setting discord_webhook '')
  if [ -n "$sender" ]; then
    [ -x "$sender" ] || return 1
    printf '%s\n' "$message" | "$sender" send --kind blocker --key "$key"
    return $?
  fi
  if [ -n "$webhook" ]; then
    command -v curl >/dev/null 2>&1 || return 1
    curl -fsS --max-time 10 -H 'Content-Type: application/json' \
      -d "{\"content\":\"$(lk_json_escape "$message")\"}" "$webhook" >/dev/null 2>&1
    return $?
  fi
  return 1
}

lk_send_cap_notice() {  # <id> <still-seconds> <now>
  local id=$1 still=$2 now=$3 day digest key hours message
  day=$(lk_epoch_day "$now")
  digest=$(lk_hash_sha256 "$id") || return 1
  key="lockedin-cap-${digest:0:16}-${day}"
  hours=$((still / 3600))
  [ "$hours" -ge 1 ] || hours=0
  message="Commitment ${id} has been still for ${hours} hours with no observable progress and may need unblocking."
  if lk_discord_send "$key" "$message" >/dev/null 2>&1; then
    return 0
  fi
  lk_reminder_append "$LK_FAILURE_LOG" "ts=$now kind=discord_failed id=$id key=$key" || true
  return 1
}

lk_prune_reminder_logs() {  # <now>
  local cutoff=$(( $1 - $(lk_num_setting log_retention_secs 2592000 86400 31536000) )) file tmp
  lk_dir_valid "$LK_REMINDER_DIR" || return 1
  [ -d "$LK_REMINDER_DIR" ] || return 0
  for file in "$LK_REMINDER_DIR"/*.log; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    lk_reminder_private_file "$file" || return 1
    tmp=$(umask 077; mktemp "$LK_REMINDER_DIR/.prune.XXXXXX") || return 1
    if awk -v cutoff="$cutoff" '
        {
          ts = ""
          n = split($0, parts, " ")
          for (i = 1; i <= n; i++) if (index(parts[i], "ts=") == 1) { ts = substr(parts[i], 4); break }
        }
        ts == "" || ts + 0 >= cutoff { print }
      ' "$file" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$file"; then
      :
    else
      rm -f "$tmp"
      return 1
    fi
  done
}
