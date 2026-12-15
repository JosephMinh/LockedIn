# LockedIn notification queue.
# shellcheck shell=bash
#
# The queue is the durable, generic output of the reminder machinery. A row is
#   <epoch>\t<seq>\t<kind>\t<key>\t<payload>
# and stays queued until a consumer acknowledges its key. Any scheduler, agent
# wrapper, or notification bridge can consume it; LockedIn never assumes how the
# message is delivered.

LK_QUEUE=$LK_STATE/notifications.queue
LK_QUEUE_LOCK=$LK_STATE/notifications.lock
LK_QUEUE_SEQ=$LK_STATE/.notifications.seq
LK_QUEUE_KINDS='reminder failure cap'

lk_queue_valid() {
  lk_private_file_path "$LK_QUEUE"
}

lk_queue_clean_field() { LC_ALL=C tr '\t\r\n' '   '; }

lk_queue_append_locked() {  # <kind> <key> <payload>
  local kind=$1 key=$2 payload=$3 clean_key clean_payload epoch seq
  case " $LK_QUEUE_KINDS " in *" $kind "*) ;; *) printf 'lockedin: invalid notification kind: %s\n' "$kind" >&2; return 2 ;; esac
  lk_ensure_private_dir "$LK_STATE" || return 1
  lk_queue_valid || return 1
  clean_key=$(printf '%s' "$key" | lk_queue_clean_field)
  clean_payload=$(printf '%s' "$payload" | lk_queue_clean_field)
  epoch=$(date +%s)
  seq=$(cat "$LK_QUEUE_SEQ" 2>/dev/null || printf 0)
  case "$seq" in ''|*[!0-9]*) seq=0 ;; esac
  seq=$((seq + 1))
  printf '%s\n' "$seq" > "$LK_QUEUE_SEQ" || return 1
  chmod 600 "$LK_QUEUE_SEQ" 2>/dev/null || true
  if [ ! -e "$LK_QUEUE" ]; then
    (umask 077; : > "$LK_QUEUE") || return 1
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$epoch" "$seq" "$kind" "$clean_key" "$clean_payload" >> "$LK_QUEUE" || return 1
  [ "$(lk_mode "$LK_QUEUE")" = 600 ] || chmod 600 "$LK_QUEUE" || return 1
}

lk_queue_append() {  # <kind> <key> <payload>
  local status=0
  lk_ensure_private_dir "$LK_STATE" || return 1
  lk_lock_acquire "$LK_QUEUE_LOCK" || return 1
  lk_queue_append_locked "$@" || status=$?
  lk_lock_release "$LK_QUEUE_LOCK"
  return "$status"
}

lk_queue_keys_locked() {  # <kind>
  local kind=$1
  awk -F '\t' -v kind="$kind" 'NF >= 5 && $3 == kind && !seen[$4]++ { print $4 }' \
    "$LK_QUEUE" 2>/dev/null || true
}

lk_queue_keys() {  # <kind>
  local kind=$1 out
  lk_ensure_private_dir "$LK_STATE" || return 1
  lk_lock_acquire "$LK_QUEUE_LOCK" || return 1
  out=$(lk_queue_keys_locked "$kind")
  lk_lock_release "$LK_QUEUE_LOCK"
  printf '%s\n' "$out"
}

lk_queue_rows() {  # [kind]: all pending rows, oldest first
  local kind=${1:-}
  [ -f "$LK_QUEUE" ] && [ ! -L "$LK_QUEUE" ] || return 0
  if [ -n "$kind" ]; then
    awk -F '\t' -v kind="$kind" 'NF >= 5 && $3 == kind' "$LK_QUEUE"
  else
    awk -F '\t' 'NF >= 5' "$LK_QUEUE"
  fi
}

lk_queue_remove_key_locked() {  # <key>
  local key=$1 tmp
  [ -e "$LK_QUEUE" ] || return 0
  lk_queue_valid || return 2
  tmp=$(umask 077; mktemp "$LK_STATE/.queue.XXXXXX") || return 2
  if ! awk -F '\t' -v key="$key" '!($4 == key)' "$LK_QUEUE" > "$tmp" \
      || ! chmod 600 "$tmp" || ! lk_atomic_replace "$tmp" "$LK_QUEUE"; then
    rm -f "$tmp"
    return 2
  fi
}

lk_queue_remove_task_locked() {  # <task-id>: drop every pending review row for one task
  local id=$1 tmp
  [ -e "$LK_QUEUE" ] || return 0
  lk_queue_valid || return 2
  tmp=$(umask 077; mktemp "$LK_STATE/.queue.XXXXXX") || return 2
  if ! awk -F '\t' -v id="$id" '
      !($3 == "reminder" && index($4, "lockedin-review:") == 1 &&
        index($5, "lockedin review due: task=" id " priority=") == 1) { print }
    ' "$LK_QUEUE" > "$tmp" || ! chmod 600 "$tmp" || ! lk_atomic_replace "$tmp" "$LK_QUEUE"; then
    rm -f "$tmp"
    return 2
  fi
}

lk_ack_epoch() {  # <task-id> <fingerprint>
  local id=$1 fingerprint=$2 file=$LK_STATE/acks/$1 stored epoch extra
  lk_dir_valid "$LK_STATE/acks" || return 2
  lk_private_file_path "$file" || return 2
  [ -e "$file" ] || { printf '0\n'; return 0; }
  IFS=$'\t' read -r stored epoch extra < "$file" || return 2
  [[ "$stored" =~ ^[a-f0-9]{32}$ && "$epoch" =~ ^[0-9]+$ && -z "$extra" ]] || return 2
  if [ "$stored" = "$fingerprint" ]; then printf '%s\n' "$epoch"; else printf '0\n'; fi
}

lk_record_ack() {  # <task-id> <fingerprint>
  local id=$1 fingerprint=$2 epoch file
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ && "$fingerprint" =~ ^[a-f0-9]{32}$ ]] || return 2
  lk_ensure_private_dir "$LK_STATE/acks" || return 2
  file=$LK_STATE/acks/$id
  lk_private_file_path "$file" || return 2
  epoch=$(date +%s)
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 2
  lk_atomic_write "$file" "$fingerprint"$'\t'"$epoch"$'\n'
}

lk_clear_ack() {  # <task-id>
  local file=$LK_STATE/acks/$1
  lk_dir_valid "$LK_STATE/acks" || return 2
  lk_private_file_path "$file" || return 2
  rm -f "$file"
}

# Acknowledge one key: record an owner receipt for review rows, then remove the
# rows. Returns 0 even when the key was already absent (idempotent).
lk_ack_key() {  # <key>
  local key=$1 status=0 kind payload id fp
  lk_ensure_private_dir "$LK_STATE" || return 1
  lk_lock_acquire "$LK_QUEUE_LOCK" || return 1
  while IFS=$'\t' read -r _ _ kind rkey payload; do
    [ "$kind" = reminder ] || continue
    [ "$rkey" = "$key" ] || continue
    case "$key" in lockedin-review:*) fp=${key#lockedin-review:} ;; *) continue ;; esac
    [[ "$fp" =~ ^[a-f0-9]{32}$ ]] || continue
    id=$(printf '%s\n' "$payload" | sed -n 's/^lockedin review due: task=\([A-Za-z0-9._-]*\) .*/\1/p')
    [ -n "$id" ] || continue
    lk_record_ack "$id" "$fp" || status=2
  done <<< "$(lk_queue_rows)"
  lk_queue_remove_key_locked "$key" || status=2
  lk_lock_release "$LK_QUEUE_LOCK"
  return "$status"
}

lk_queue_observations() {  # rows -> marker observation lines
  awk -F '\t' 'NF >= 5 && $3 == "reminder" && index($4, "lockedin-review:") == 1 {
      split($4, a, ":"); split($5, b, " ");
      id = ""; for (i in b) if (index(b[i], "task=") == 1) id = substr(b[i], 6);
      if (id != "" && a[2] ~ /^[a-f0-9]{32}$/) printf "notified=%s:%s:%s\n", id, a[2], $1
    }' | sort -u
}
