# Owner-gated enrollment lifecycle.
# shellcheck shell=bash
#
# A mutation requires the owner token from <state>/owner (or
# LOCKEDIN_OWNER_TOKEN). Enrollment is two step: accept records a one-shot
# acceptance for one task/request/digest tuple, then enroll consumes it and
# appends to the ledger. This mirrors the delivered safety property that a
# session cannot enroll work it did not just review under the owner lock.

lk_require_owner() {
  local token=${LOCKEDIN_OWNER_TOKEN:-}
  if [ -z "$token" ]; then
    token=$(lk_owner_token) || return 3
  fi
  lk_owner_check "$token" || return 3
  LK_OWNER_TOKEN_VALUE=$token
}

lk_intake_id_valid() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }
lk_intake_request_valid() { [[ "$1" =~ ^[a-f0-9-]{36}$ ]]; }
lk_intake_digest_valid() { [[ "$1" =~ ^[a-f0-9]{64}$ ]]; }

lk_intake_task_ready() {  # <id>: eligible and carries the three continuation fields
  lk_task_show "$1" || return $?
  lk_task_eligible || return 3
  lk_task_fields >/dev/null && return 0
  case $? in 3|4) return 3 ;; *) return 2 ;; esac
}

lk_accept() {  # <id> <request> <digest>
  local id=$1 request=$2 digest=$3
  lk_intake_id_valid "$id" && lk_intake_request_valid "$request" && lk_intake_digest_valid "$digest" || return 3
  lk_require_owner || return $?
  lk_intake_task_ready "$id" || return $?
  lk_acceptance_write "$id" "$request" "$digest" || return 2
}

lk_refuse_acceptance() {
  printf 'clarification required: current head acceptance unavailable\n' >&2
  return 3
}

lk_enroll() {  # <id> <request> [supplied-digest]
  local id=$1 request=$2 supplied=${3:-} expected record own status=0
  lk_intake_id_valid "$id" && lk_intake_request_valid "$request" || { lk_refuse_acceptance; return 3; }
  [ -z "$supplied" ] || lk_intake_digest_valid "$supplied" || { lk_refuse_acceptance; return 3; }
  lk_acceptance_read || { lk_refuse_acceptance; return 3; }
  [ "$LK_ACC_ID" = "$id" ] && [ "$LK_ACC_REQUEST" = "$request" ] || { lk_refuse_acceptance; return 3; }
  [ -z "$supplied" ] || [ "$LK_ACC_DIGEST" = "$supplied" ] || { lk_refuse_acceptance; return 3; }
  lk_require_owner || { lk_refuse_acceptance; return 3; }
  [ "$LK_ACC_TOKEN" = "$LK_OWNER_TOKEN_VALUE" ] || { lk_refuse_acceptance; return 3; }
  expected=$(< "$LK_ACCEPTANCE")
  lk_intake_task_ready "$id" || return $?
  own=$(lk_scope_hash) || return 2
  lk_ensure_private_dir "$LK_DATA" || return 2
  lk_ledger_valid || return 2
  lk_lock_acquire "$LK_LEDGER_LOCK" || return 2
  if [ ! -f "$LK_ACCEPTANCE" ] || [ -L "$LK_ACCEPTANCE" ] ||
      [ "$(wc -l < "$LK_ACCEPTANCE")" -ne 1 ] ||
      [ "$(< "$LK_ACCEPTANCE")" != "$expected" ]; then
    lk_lock_release "$LK_LEDGER_LOCK"
    lk_refuse_acceptance || true
    return 3
  fi
  record="<!-- lockedin-enroll:v1 id=$id scope=$own request=$request digest=$LK_ACC_DIGEST -->"
  local last
  last=$(lk_ledger_last_record "$id") || status=2
  if [ "$status" -eq 0 ]; then
    case "$last" in
      "$record") status=4 ;;
      cancel|'') ;;
      *) status=3 ;;
    esac
  fi
  if [ "$status" -eq 0 ]; then
    lk_ledger_append_locked "$record" || status=2
  fi
  if [ "$status" -eq 0 ] || [ "$status" -eq 4 ]; then
    if lk_intake_task_ready "$id"; then
      rm -f "$LK_ACCEPTANCE" || status=2
    else
      local ready_status=$?
      if [ "$status" -eq 0 ]; then
        printf '<!-- lockedin-cancel:v1 id=%s scope=%s -->\n' "$id" "$own" >> "$LK_LEDGER" || ready_status=2
      fi
      status=$ready_status
    fi
  fi
  lk_lock_release "$LK_LEDGER_LOCK"
  [ "$status" -eq 4 ] && return 0
  return "$status"
}

lk_cancel() {  # <id> <request>
  local id=$1 request=$2 own record binding='' status=0
  lk_intake_id_valid "$id" && lk_intake_request_valid "$request" || return 3
  lk_require_owner || return 3
  own=$(lk_scope_hash) || return 2
  lk_ensure_private_dir "$LK_DATA" || return 2
  lk_ledger_valid && [ -f "$LK_LEDGER" ] || return 2
  lk_lock_acquire "$LK_LEDGER_LOCK" || return 2
  binding=$(lk_ledger_last_record "$id") || status=2
  if [ "$status" -eq 0 ]; then
    case "$binding" in
      cancel|'') status=3 ;;
      *" request=$request "*) ;;
      *) printf 'enrollment cancellation refused: binding changed; inspect the current request reference\n' >&2; status=3 ;;
    esac
  fi
  if [ "$status" -eq 0 ]; then
    record="<!-- lockedin-cancel:v1 id=$id scope=$own -->"
    lk_ledger_append_locked "$record" || status=2
  fi
  if [ "$status" -eq 0 ]; then
    lk_lock_acquire "$LK_QUEUE_LOCK" || status=2
    if [ "$status" -eq 0 ]; then
      lk_remove_review_rows_locked "$id" || status=2
      lk_clear_ack "$id" || status=2
      lk_forget_cadence "$id" || status=2
      lk_lock_release "$LK_QUEUE_LOCK"
    fi
  fi
  lk_lock_release "$LK_LEDGER_LOCK"
  return "$status"
}

lk_revoke() {  # reads the exact acceptance tuple from stdin
  local expected
  IFS= read -r expected || return 2
  lk_require_owner || return 3
  lk_acceptance_revoke "$expected"
}
