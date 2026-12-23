# The review scan: one bounded pass over enrolled tasks that decides whether a
# shellcheck shell=bash
# reminder is due, applies evidence-tiered back-off when one fires, and emits
# the cap notice at most once per commitment and UTC day.

LK_MARKER=$LK_STATE/.review-marker
LK_PROGRESS=$LK_STATE/.review-progress
LK_FAILURE_MARKER=$LK_STATE/.review-failure
LK_REVIEW_SECS=$(lk_num_setting review_secs 180 1 3600)
LK_FOLLOWUP_SECS=$(lk_num_setting followup_secs 300 1 86400)
LK_SCAN_BATCH=$(lk_num_setting scan_batch 16 1 1000)

lk_marker_age() {
  local now mtime
  [ -f "$LK_MARKER" ] && [ ! -L "$LK_MARKER" ] || { printf '999999\n'; return; }
  mtime=$(lk_mtime "$LK_MARKER")
  now=$(date +%s)
  [[ "$mtime" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ && "$now" -ge "$mtime" ]] || { printf '999999\n'; return; }
  printf '%s\n' "$((now - mtime))"
}

lk_write_marker() {  # <snapshot> <observations> <active> <native-failure>
  local snapshot=$1 observations=$2 active=$3 failure=$4 tmp
  [ ! -L "$LK_MARKER" ] && { [ ! -e "$LK_MARKER" ] || [ -f "$LK_MARKER" ]; } || return 1
  lk_ensure_private_dir "$LK_STATE" || return 1
  tmp=$(umask 077; mktemp "$LK_STATE/.review-marker.XXXXXX") || return 1
  if ! { printf 'snapshot_hash=%s\nactive=%s\nnative_failure=%s\n' "$snapshot" "$active" "$failure"
         [ -z "$observations" ] || printf '%s\n' "$observations"; } > "$tmp" \
      || ! chmod 600 "$tmp" || ! lk_atomic_replace "$tmp" "$LK_MARKER"; then
    rm -f "$tmp"
    return 1
  fi
}

lk_marker_matches() {  # <snapshot>
  [ -f "$LK_MARKER" ] && [ ! -L "$LK_MARKER" ] && grep -Fxq "snapshot_hash=$1" "$LK_MARKER"
}

# <eligible>\t<priority>\t<fingerprint>\t<created>\t<due>\t<blocked_by>\t<state>\t<held>\t<blocked>
# Returns 2 when the task source cannot be read, 3 when the native row
# vanished, 4 when the task is done.
lk_review_row() {  # <id>
  local id=$1 state held blocked priority created blocked_by due eligible=0 fingerprint=- status
  lk_task_show "$id" || return $?
  state=$LK_TASK_STATE held=$LK_TASK_HELD blocked=$LK_TASK_BLOCKED priority=$LK_TASK_PRIORITY
  created=$LK_TASK_CREATED blocked_by=$LK_TASK_BLOCKED_BY
  [ "$state" != "done" ] || return 4
  due=$(lk_task_deadline)
  if [ "$state" != held ] && [ "$held" = no ] && [ "$blocked" = no ]; then
    case "$state" in queued|in_flight) eligible=1 ;; esac
  fi
  if [ "$eligible" -eq 1 ]; then
    # The key covers only durable native structure. Urgency is derived from the
    # wall clock and stays a ranking input ($due sorts pending work); it must
    # never change the reminder key on its own.
    fingerprint=$(lk_hash_sha256 "$id|$state|$held|$blocked|$blocked_by|$priority|$created|$due" | cut -c1-32) || return 2
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$eligible" "$priority" "$fingerprint" "$created" "$due" "$blocked_by" "$state" "$held" "$blocked"
}

lk_quick_evidence() {  # <ids>
  local ids=$1 digest
  digest=$(lk_source_snapshot "$ids") || return 1
  printf '%s\n' "$digest"
}

lk_remove_review_rows_locked() {  # <task-id>
  lk_queue_remove_task_locked "$1"
}

lk_retire_review() {  # <task-id>: a done or vanished native row keeps no pending review
  lk_lock_acquire "$LK_QUEUE_LOCK" || return 1
  lk_remove_review_rows_locked "$1" || { lk_lock_release "$LK_QUEUE_LOCK"; return 1; }
  lk_lock_release "$LK_QUEUE_LOCK"
  lk_forget_cadence "$1"
}

lk_set_observation() {  # <id> <receipt>; uses/updates $observations
  local id=$1 receipt=$2 line retained=''
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in "notified=$id:"*) ;; *) retained="${retained:+$retained$'\n'}$line" ;; esac
  done <<< "$observations"
  observations="${retained}${retained:+${receipt:+$'\n'}}$receipt"
}

lk_scan() {
  local ids id row priority fingerprint snapshot key payload observations='' previous='' receipt pending='' rank now scan_ids historical_ids
  local previous_receipt acknowledged_at needs_followup due_scan=0 marker_mtime receipt_id receipt_fingerprint
  local eligible created due blocked_by blocker blockers='' count candidate remaining='' state held blocked marker_age_value due_at active_native=0 native_read_failure=0
  local cursor='' progress_snapshot progress_cursor progress_active progress_failure progress_ids progress_extra progress_tmp ids_digest processed=0 partial=0 skipping=0 row_status=0
  local repo_head artifacts_snapshot action_snapshot spawn_snapshot prev_interval next_interval tier evidence
  local struct_changed anchor_base interval_for_due decision_iso day still_seconds cap_flag fired_flag base_dir row_tmp decision_next
  lk_ensure_private_dir "$LK_STATE" || return 1
  [ ! -L "$LK_PROGRESS" ] && { [ ! -e "$LK_PROGRESS" ] || [ -f "$LK_PROGRESS" ]; } || return 2
  ids=$(lk_enrolled_ids) || return $?
  snapshot=$(lk_quick_evidence "$ids") || return 1
  ids_digest=$(lk_hash_sha256 "$ids") || return 1
  progress_snapshot=$snapshot
  progress_ids=$ids_digest
  scan_ids=$ids
  if [ -f "$LK_PROGRESS" ]; then
    IFS=$'\t' read -r progress_snapshot progress_cursor progress_active progress_failure progress_ids progress_extra < "$LK_PROGRESS" || return 2
    if [[ "$progress_snapshot" =~ ^[a-f0-9]{64}(:untracked)?$ && "$progress_ids" =~ ^[a-f0-9]{64}$ &&
          "$progress_cursor" =~ ^[A-Za-z0-9._-]+$ && "$progress_active" =~ ^[01]$ && "$progress_failure" =~ ^[01]$ ]] &&
        [ -z "$progress_extra" ]; then
      if ! printf '%s\n' "$ids" | grep -Fxq -- "$progress_cursor"; then
        historical_ids=$(lk_enrolled_ids all) || return $?
        if printf '%s\n' "$historical_ids" | grep -Fxq -- "$progress_cursor"; then
          scan_ids=$historical_ids
        fi
      fi
      if printf '%s\n' "$scan_ids" | grep -Fxq -- "$progress_cursor"; then
        cursor=$progress_cursor
        active_native=$progress_active
        native_read_failure=$progress_failure
        skipping=1
      fi
    fi
    if [ "$skipping" -eq 0 ]; then
      progress_snapshot=$snapshot
      progress_ids=$ids_digest
      scan_ids=$ids
    fi
  fi
  if [ -f "$LK_MARKER" ] && [ ! -L "$LK_MARKER" ]; then
    previous=$(grep '^notified=' "$LK_MARKER" || true)
  fi
  observations=$previous
  now=$(date +%s)
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  marker_age_value=$(lk_marker_age)
  if [ "$marker_age_value" -lt "$LK_REVIEW_SECS" ] && lk_marker_matches "$snapshot" && [ ! -f "$LK_PROGRESS" ]; then
    marker_mtime=$(lk_mtime "$LK_MARKER") || return 1
    while IFS= read -r receipt; do
      if [[ "$receipt" =~ ^notified=([A-Za-z0-9._-]+):([a-f0-9]{32}):[0-9]+$ ]]; then
        receipt_id=${BASH_REMATCH[1]}
        receipt_fingerprint=${BASH_REMATCH[2]}
        acknowledged_at=$(lk_ack_epoch "$receipt_id" "$receipt_fingerprint") || return 2
        if [ "$acknowledged_at" -gt 0 ] && [ "$now" -ge "$acknowledged_at" ] &&
            [ "$((now - acknowledged_at))" -ge "$LK_FOLLOWUP_SECS" ] &&
            [ "$((acknowledged_at + LK_FOLLOWUP_SECS))" -gt "$marker_mtime" ]; then
          due_scan=1
          break
        fi
      fi
    done <<< "$previous"
    if [ "$due_scan" -eq 0 ]; then
      [ ! -f "$LK_MARKER" ] || ! grep -Fxq 'native_failure=1' "$LK_MARKER" || return 2
      return 0
    fi
  fi
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if [ "$skipping" -eq 1 ]; then
      [ "$id" != "$cursor" ] || skipping=0
      continue
    fi
    if [ "$scan_ids" != "$ids" ]; then
      case $'\n'"$ids"$'\n' in *$'\n'"$id"$'\n'*) ;; *) continue ;; esac
    fi
    if [ "$processed" -eq "$LK_SCAN_BATCH" ]; then partial=1; break; fi
    processed=$((processed + 1))
    cursor=$id
    row_tmp=$(mktemp "$LK_STATE/.review-row.XXXXXX") || return 1
    row_status=0
    lk_review_row "$id" > "$row_tmp" || row_status=$?
    if [ "$row_status" -eq 0 ]; then
      row=$(cat "$row_tmp")
    fi
    rm -f "$row_tmp"
    if [ "$row_status" -eq 3 ] || [ "$row_status" -eq 4 ]; then
      lk_set_observation "$id" ''
      lk_retire_review "$id" || return 1
      continue
    fi
    if [ "$row_status" -ne 0 ]; then
      active_native=1
      native_read_failure=1
      continue
    fi
    IFS=$'\t' read -r eligible priority fingerprint created due blocked_by state held blocked <<< "$row"
    lk_set_observation "$id" ''
    active_native=1
    if lk_task_active "$id"; then
      continue
    fi
    if [ "$blocked_by" != none ]; then
      for blocker in ${blocked_by//,/ }; do
        [[ "$blocker" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        blockers="${blockers:+$blockers$'\n'}$blocker"
      done
    fi
    if [ "$eligible" != 1 ]; then
      lk_forget_cadence "$id" || return 1
      continue
    fi
    receipt="notified=$id:$fingerprint"
    previous_receipt=$(printf '%s\n' "$previous" | grep -F -- "$receipt" | grep -E '^notified=[A-Za-z0-9._-]+:[a-f0-9]{32}(:[0-9]+)?$' | tail -1 || true)
    [ -z "$previous_receipt" ] || lk_set_observation "$id" "$previous_receipt"
    acknowledged_at=$(lk_ack_epoch "$id" "$fingerprint") || return 2
    lk_load_state "$id"
    prev_interval=$CS_CYCLE_INTERVAL
    [[ "$prev_interval" =~ ^[0-9]+$ ]] || prev_interval=$LK_REMINDER_MIN
    [ "$prev_interval" -ge "$LK_REMINDER_MIN" ] || prev_interval=$LK_REMINDER_MIN
    [ "$prev_interval" -le "$LK_REMINDER_MAX" ] || prev_interval=$LK_REMINDER_MAX
    base_dir=$(lk_resolve_task_repo "$id" "$LK_TASK_REPO" "$LK_TASK_BODY")
    repo_head=$(lk_task_repo_head "$id" "$LK_TASK_REPO" "$LK_TASK_BODY")
    artifacts_snapshot=$(lk_artifact_snapshot "$id" "$LK_TASK_BODY" "$base_dir")
    action_snapshot=$(lk_action_snapshot "$id" "$CS_LAST_REMINDER_AT")
    spawn_snapshot=$(lk_spawn_snapshot "$id")
    if [ "$CS_EXISTS" -eq 0 ]; then
      tier=none
      evidence=baseline
      next_interval=$LK_REMINDER_MIN
      CS_STILL_SINCE=$now
    else
      tier=none
      evidence=no_observable_progress
      next_interval=$prev_interval
      if [ "$repo_head" != "-" ] && [ "$CS_REPO_HEAD" != "$repo_head" ]; then
        tier=strong; evidence=repo_head
      elif [ "$artifacts_snapshot" != "-" ] && [ "$CS_ARTIFACTS" != "$artifacts_snapshot" ]; then
        tier=strong; evidence=artifact_sha256
      elif [ "$action_snapshot" != "-" ] && [ "$CS_ACTION_SEEN" != "$action_snapshot" ]; then
        tier=action; evidence=outbound_delivery
      elif [ "$spawn_snapshot" != "-" ] && [ "$CS_SPAWN_SEEN" != "$spawn_snapshot" ]; then
        tier=action; evidence=worker_spawn
      else
        struct_changed=''
        [ "$CS_STRUCT_STATE" = "$state" ] || struct_changed="${struct_changed:+$struct_changed,}state"
        [ "$CS_STRUCT_HELD" = "$held" ] || struct_changed="${struct_changed:+$struct_changed,}held"
        [ "$CS_STRUCT_BLOCKED" = "$blocked" ] || struct_changed="${struct_changed:+$struct_changed,}blocked"
        [ "$CS_STRUCT_BLOCKERS" = "$blocked_by" ] || struct_changed="${struct_changed:+$struct_changed,}blockers"
        [ "$CS_STRUCT_PRIORITY" = "$priority" ] || struct_changed="${struct_changed:+$struct_changed,}priority"
        if [ -n "$struct_changed" ]; then
          tier=action
          evidence="native:$struct_changed"
        fi
      fi
      case "$tier" in
        strong|action)
          next_interval=$LK_REMINDER_MIN
          CS_ANCHOR_AT=$now
          CS_CYCLE_INTERVAL=$next_interval
          CS_STILL_SINCE=$now ;;
      esac
      [ "$next_interval" -ge "$LK_REMINDER_MIN" ] || next_interval=$LK_REMINDER_MIN
      [ "$next_interval" -le "$LK_REMINDER_MAX" ] || next_interval=$LK_REMINDER_MAX
      CS_INTERVAL=$next_interval
    fi
    if [ "$CS_EXISTS" -eq 0 ]; then
      CS_INTERVAL=$LK_REMINDER_MIN
      CS_CYCLE_INTERVAL=$LK_REMINDER_MIN
      CS_ANCHOR_AT=0
      CS_LAST_REMINDER_AT=0
      CS_STILL_SINCE=$now
      CS_CAP_NOTICE_DAY=-
    fi
    CS_REPO_HEAD=$repo_head
    CS_ARTIFACTS=$artifacts_snapshot
    CS_ACTION_SEEN=$action_snapshot
    CS_SPAWN_SEEN=$spawn_snapshot
    CS_STRUCT_STATE=$state
    CS_STRUCT_HELD=$held
    CS_STRUCT_BLOCKED=$blocked
    CS_STRUCT_BLOCKERS=$blocked_by
    CS_STRUCT_PRIORITY=$priority
    # shellcheck disable=SC2034 # persisted by lk_write_state
    CS_LAST_DECISION_AT=$now
    due_at=immediate
    needs_followup=0
    if [ "$CS_LAST_REMINDER_AT" -eq 0 ] && [ "$acknowledged_at" -eq 0 ]; then
      needs_followup=1
    else
      anchor_base=$CS_ANCHOR_AT
      [ "$CS_LAST_REMINDER_AT" -le "$anchor_base" ] || anchor_base=$CS_LAST_REMINDER_AT
      [ "$acknowledged_at" -le "$anchor_base" ] || anchor_base=$acknowledged_at
      [[ "$anchor_base" =~ ^[0-9]+$ ]] || anchor_base=0
      interval_for_due=$CS_CYCLE_INTERVAL
      due_at=$((anchor_base + interval_for_due))
      [ "$now" -lt "$due_at" ] || needs_followup=1
    fi
    key="lockedin-review:$fingerprint"
    if [ "$needs_followup" -eq 0 ] && [ -f "$LK_QUEUE" ] && [ ! -L "$LK_QUEUE" ] &&
        awk -F '\t' -v id="$id" -v key="$key" '
          $3 == "reminder" && index($4, "lockedin-review:") == 1 &&
          $4 != key && index($5, "lockedin review due: task=" id " priority=") == 1 { found = 1 }
          END { exit !found }
        ' "$LK_QUEUE"; then
      needs_followup=1
      due_at=immediate
    fi
    lk_write_state "$id" || return 1
    if [ "$needs_followup" -eq 1 ]; then
      rank=$priority
      [ "$rank" != - ] || rank=5
      pending="${pending:+$pending$'\n'}$rank"$'\t'"$due"$'\t'"$created"$'\t'"$id"$'\t'"$priority"$'\t'"$key"$'\t'"$receipt:$now"$'\t'"$tier"$'\t'"$evidence"$'\t'"$prev_interval"$'\t'"$next_interval"
    else
      if [ "$tier" != none ] || [ "$evidence" = baseline ]; then
        decision_iso=$(lk_epoch_iso "$now")
        lk_log_decision "$id" "$now" "$decision_iso" "$tier" "$evidence" "$prev_interval" "$next_interval" 0 0 || return 1
      fi
    fi
  done <<< "$scan_ids"
  if [ -n "$pending" ]; then
    while IFS=$'\t' read -r rank due created id priority key receipt tier evidence prev_interval next_interval; do
      count=$(printf '%s\n' "$blockers" | grep -Fxc -- "$id" || true)
      candidate="$rank"$'\t'"$due"$'\t'"$((-count))"$'\t'"$created"$'\t'"$id"$'\t'"$priority"$'\t'"$key"$'\t'"$receipt"$'\t'"$tier"$'\t'"$evidence"$'\t'"$prev_interval"$'\t'"$next_interval"
      remaining="${remaining:+$remaining$'\n'}$candidate"
    done <<< "$pending"
    lk_lock_acquire "$LK_QUEUE_LOCK" || return 1
    ids=$(lk_enrolled_ids) || { lk_lock_release "$LK_QUEUE_LOCK"; return 1; }
    while IFS=$'\t' read -r rank due count created id priority key receipt tier evidence prev_interval next_interval; do
      [ -n "$id" ] || continue
      if ! printf '%s\n' "$ids" | grep -Fxq -- "$id"; then continue; fi
      cap_flag=0
      fired_flag=0
      if lk_queue_keys_locked reminder | grep -Fxq -- "$key"; then
        lk_set_observation "$id" "$receipt"
      else
        lk_remove_review_rows_locked "$id" || { lk_lock_release "$LK_QUEUE_LOCK"; return 1; }
        payload="lockedin review due: task=$id priority=$priority - inspect current native activity and task evidence before continuing authorized work"
        lk_queue_append_locked reminder "$key" "$payload" || { lk_lock_release "$LK_QUEUE_LOCK"; return 1; }
        lk_set_observation "$id" "$receipt"
        printf 'actionable: %s\n' "$payload"
        fired_flag=1
      fi
      lk_load_state "$id"
      decision_next=$next_interval
      if [ "$fired_flag" -eq 1 ]; then
        [ "$next_interval" -lt "$LK_REMINDER_MAX" ] || cap_flag=1
        if [ "$tier" = none ] && [ "$evidence" = no_observable_progress ] && [ "$CS_LAST_REMINDER_AT" -gt 0 ]; then
          decision_next=$((next_interval * 3))
          [ "$decision_next" -le "$LK_REMINDER_MAX" ] || decision_next=$LK_REMINDER_MAX
        fi
        CS_LAST_REMINDER_AT=$now
        CS_CYCLE_INTERVAL=$decision_next
        # shellcheck disable=SC2034 # persisted by lk_write_state
        CS_INTERVAL=$decision_next
        [ "$CS_STILL_SINCE" -gt 0 ] || CS_STILL_SINCE=$now
        if [ "$cap_flag" -eq 1 ]; then
          day=$(lk_epoch_day "$now")
          if [ "$CS_CAP_NOTICE_DAY" != "$day" ]; then
            CS_CAP_NOTICE_DAY=$day
            lk_write_state "$id" || { lk_lock_release "$LK_QUEUE_LOCK"; return 1; }
            still_seconds=$((now - CS_STILL_SINCE))
            [ "$still_seconds" -gt 0 ] || still_seconds=$next_interval
            lk_send_cap_notice "$id" "$still_seconds" "$now" || true
          fi
        fi
      fi
      lk_write_state "$id" || { lk_lock_release "$LK_QUEUE_LOCK"; return 1; }
      if [ "$fired_flag" -eq 1 ] || [ "$tier" != none ]; then
        decision_iso=$(lk_epoch_iso "$now")
        lk_log_decision "$id" "$now" "$decision_iso" "$tier" "$evidence" "$prev_interval" "$decision_next" "$fired_flag" "$cap_flag" \
          || { lk_lock_release "$LK_QUEUE_LOCK"; return 1; }
      fi
    done < <(printf '%s\n' "$remaining" | sort -s -t $'\t' -k1,1n -k2,2n -k3,3n -k4,4)
    lk_lock_release "$LK_QUEUE_LOCK"
  fi
  if [ "$partial" -eq 1 ] || [ -f "$LK_PROGRESS" ] || [ "$due_scan" -eq 1 ] || [ "$observations" != "$previous" ] || ! lk_marker_matches "$snapshot" || [ "$(lk_marker_age)" -ge "$LK_REVIEW_SECS" ]; then
    if [ "$partial" -eq 1 ]; then
      lk_write_marker "$progress_snapshot" "$observations" 1 "$native_read_failure" || return 1
      progress_tmp=$(mktemp "$LK_STATE/.review-progress.XXXXXX") || return 1
      if ! printf '%s\t%s\t%s\t%s\t%s\n' "$progress_snapshot" "$cursor" "$active_native" "$native_read_failure" "$progress_ids" > "$progress_tmp" ||
          ! chmod 600 "$progress_tmp" || ! lk_atomic_replace "$progress_tmp" "$LK_PROGRESS"; then
        rm -f "$progress_tmp"
        return 1
      fi
    else
      if [ "$progress_snapshot" != "$snapshot" ] || [ "$progress_ids" != "$ids_digest" ]; then
        lk_write_marker "$progress_snapshot" "$observations" 1 "$native_read_failure" || return 1
      else
        lk_write_marker "$snapshot" "$observations" "$active_native" "$native_read_failure" || return 1
      fi
      rm -f "$LK_PROGRESS" || return 1
    fi
  fi
  [ "$native_read_failure" -eq 0 ] || return 2
}

lk_needed() {
  local ids snapshot
  ids=$(lk_enrolled_ids) || return 0
  [ -n "$ids" ] || return 1
  snapshot=$(lk_quick_evidence "$ids") || return 0
  if [[ "$snapshot" != *:untracked ]] && [ ! -e "$LK_PROGRESS" ] && [ ! -L "$LK_PROGRESS" ] &&
      [ "$(lk_marker_age)" -lt "$LK_REVIEW_SECS" ] &&
      lk_marker_matches "$snapshot" && grep -Fxq 'active=0' "$LK_MARKER" 2>/dev/null; then
    return 1
  fi
  return 0
}

lk_ready() {
  local ids id row eligible priority fingerprint created due blocked_by blocker blockers='' rank count candidate pending='' fields state uncertain='' row_status=0 deadline_display
  ids=$(lk_enrolled_ids) || return $?
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    row_status=0
    row=$(lk_review_row "$id") || row_status=$?
    if [ "$row_status" -ne 0 ]; then
      # Done (4) and vanished (3) rows are retired, not uncertain: they can
      # never be read again. A genuine read failure (2) stays unknown.
      case "$row_status" in 3|4) continue ;; esac
      uncertain="${uncertain:+$uncertain$'\n'}task=$id native evidence unavailable; investigate without acting"
      continue
    fi
    IFS=$'\t' read -r eligible priority fingerprint created due blocked_by state _ <<< "$row"
    [ "$state" != "done" ] || continue
    lk_task_show "$id" >/dev/null 2>&1 && lk_task_active "$id" && continue
    if [ "$blocked_by" != none ]; then
      for blocker in ${blocked_by//,/ }; do
        [[ "$blocker" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        blockers="${blockers:+$blockers$'\n'}$blocker"
      done
    fi
    [ "$eligible" = 1 ] || continue
    rank=$priority
    [ "$rank" != - ] || rank=5
    pending="${pending:+$pending$'\n'}$rank"$'\t'"$due"$'\t'"$created"$'\t'"$id"$'\t'"$priority"
  done <<< "$ids"
  if [ -n "$pending" ]; then
    printf 'LOCKEDIN NEXT WORK (current task evidence; choose from this order, not notification FIFO; inspect current activity before action):\n'
    while IFS=$'\t' read -r rank due count created id priority; do
      if lk_task_show "$id" && fields=$(lk_task_fields); then
        # The epoch is only the ordering key; people read the UTC deadline.
        deadline_display=none
        [ "$due" = 9999999999 ] || deadline_display=$(lk_epoch_iso "$due")
        printf 'task=%s priority=%s created=%s deadline=%s\n%s\n' "$id" "$priority" "$created" "$deadline_display" "$fields"
      else
        case $? in
          3) printf 'task=%s needs native Owner, Finish line, Next action clarification before continuation\n' "$id" ;;
          4) ;;
          *) uncertain="${uncertain:+$uncertain$'\n'}task=$id native evidence unavailable; investigate without acting" ;;
        esac
      fi
    done < <(while IFS=$'\t' read -r rank due created id priority; do
      count=$(printf '%s\n' "$blockers" | grep -Fxc -- "$id" || true)
      candidate="$rank"$'\t'"$due"$'\t'"$((-count))"$'\t'"$created"$'\t'"$id"$'\t'"$priority"
      printf '%s\n' "$candidate"
    done <<< "$pending" | sort -s -t $'\t' -k1,1n -k2,2n -k3,3n -k4,4)
  fi
  [ -z "$uncertain" ] || printf 'LOCKEDIN TASK READ UNKNOWN:\n%s\n' "$uncertain"
}

lk_report_failure() {  # <scan-exit-status>
  local status=$1 key tmp now
  [[ "$status" =~ ^[0-9]+$ ]] && [ "$status" -ne 0 ] || return 2
  [ ! -L "$LK_FAILURE_MARKER" ] && { [ ! -e "$LK_FAILURE_MARKER" ] || [ -f "$LK_FAILURE_MARKER" ]; } || return 2
  [ ! -f "$LK_FAILURE_MARKER" ] || return 0
  key="lockedin-review:scan-failure:$status"
  if ! lk_queue_keys reminder | grep -Fxq -- "$key"; then
    lk_queue_append failure "$key" "lockedin review unavailable (status $status); inspect the task source and enrollment ledger" || return 1
  fi
  lk_atomic_write "$LK_FAILURE_MARKER" "$status"$'\n' || return 1
  now=$(date +%s 2>/dev/null || printf 0)
  lk_reminder_append "$LK_FAILURE_LOG" "ts=$now kind=scan_failed status=$status" || true
  printf 'failure: lockedin-review unavailable (status %s)\n' "$status"
}

lk_clear_failure() {
  [ ! -L "$LK_FAILURE_MARKER" ] && { [ ! -e "$LK_FAILURE_MARKER" ] || [ -f "$LK_FAILURE_MARKER" ]; } || return 2
  rm -f "$LK_FAILURE_MARKER"
}
