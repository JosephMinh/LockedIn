# Weekly audit: summarize the last window of reminder decisions, prune old
# shellcheck shell=bash
# logs, and file findings only for anomalies (never-left-none stalls, repeated
# scan failures, undelivered cap notices, a scan that is failing right now).

lk_file_finding() {  # <suffix> <title> <body> <now>
  local suffix=$1 title=$2 body=$3 now=$4 day id dir marker tmp
  day=$(lk_epoch_day "$now")
  id="lockedin-audit-$day-$suffix"
  id=$(printf '%s' "$id" | tr -c 'A-Za-z0-9._-' '-')
  dir=$LK_DATA/audit-findings
  marker=$dir/.filed-$id
  lk_ensure_private_dir "$dir" || return 1
  if [ -e "$marker" ]; then
    printf 'filed: %s (existing)\n' "$id"
    return 0
  fi
  if [ -n "$(lk_setting finding_command '')" ]; then
    local -a parts
    read -r -a parts <<< "$(lk_setting finding_command '')"
    if ! printf '%s\n' "$body" | "${parts[@]}" "$id" "$title" >/dev/null 2>&1; then
      printf 'audit: could not file finding %s\n' "$id" >&2
      return 1
    fi
  else
    tmp=$(umask 077; mktemp "$dir/.finding.XXXXXX") || return 1
    if ! { printf '# %s\n\n' "$title"; printf '%s\n' "$body"; } > "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$dir/$id.md"; then
      rm -f "$tmp"
      printf 'audit: could not file finding %s\n' "$id" >&2
      return 1
    fi
  fi
  : > "$marker"
  chmod 600 "$marker" 2>/dev/null || true
  printf 'filed: %s\n' "$id"
}

lk_run_audit() {
  local now start a b c finding audit_dir tmp line status=0 scan_failures=0 discord_failures=0
  local decisions=0 commitments=0 reminders=0 tiers_strong=0 tiers_action=0 tiers_none=0
  local cap_hits=0 summary='' report='' anomalies='' week_from week_to failure_since failure_status
  now=$(date +%s 2>/dev/null || true)
  [[ "$now" =~ ^[0-9]+$ ]] || { printf 'audit: clock unavailable\n' >&2; return 2; }
  start=$((now - $(lk_num_setting audit_window_secs 604800 3600 31536000)))
  week_from=$(lk_epoch_iso "$start")
  week_to=$(lk_epoch_iso "$now")
  lk_ensure_reminder_dir || return 1
  lk_prune_reminder_logs "$now" || status=1
  if [ -f "$LK_DECISION_LOG" ] && [ ! -L "$LK_DECISION_LOG" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      case "$line" in
        SUMMARY\ *) read -r _ decisions commitments reminders tiers_strong tiers_action tiers_none cap_hits <<< "$line" ;;
        REMINDER\ *)
          read -r _ a b <<< "$line"
          report="${report}reminders task=${a#id=} fired=${b#fired=}"$'\n' ;;
        NONEONLY\ *)
          read -r _ a b c <<< "$line"
          a=${a#id=}; b=${b#decisions=}; c=${c#none=}
          finding=$(lk_file_finding "none-$a" "LockedIn audit: $a never left the none tier" \
            "$(printf 'Finish line: Explain why commitment %s showed no observable progress all week, then resolve or close it.\nNext action: Inspect task=%s and its task source; decide whether the work is stalled, miswired, or waiting on a decision.\nEvidence: decisions=%s none=%s window=%s..%s log=%s' \
              "$a" "$a" "$b" "$c" "$week_from" "$week_to" "$LK_DECISION_LOG")" "$now") || status=1
          anomalies="${anomalies}anomaly task=$a type=never_left_none decisions=$b none=$c; ${finding}"$'\n' ;;
      esac
    done < <(awk -v start="$start" -v now="$now" '
      function field(line, name,   i, n, a) {
        n = split(line, a, " ")
        for (i = 1; i <= n; i++) if (index(a[i], name "=") == 1) return substr(a[i], length(name) + 2)
        return ""
      }
      {
        ts = field($0, "ts") + 0
        if (ts < start || ts > now) next
        id = field($0, "id")
        if (id == "") next
        tier = field($0, "tier")
        evidence = field($0, "evidence")
        fired = field($0, "fired") + 0
        cap = field($0, "cap") + 0
        total++
        ids[id] = 1
        if (tier == "strong") strong++
        else if (tier == "action") action++
        else none++
        if (fired == 1) { reminders++; fired_by[id]++ }
        if (cap == 1) cap_hits++
        if (evidence != "baseline") {
          seen[id]++
          if (tier == "none") none_seen[id]++
          if (!(id in fst) || ts < fst[id]) fst[id] = ts
          if (ts > lst[id]) lst[id] = ts
        }
      }
      END {
        nids = 0
        for (id in ids) arr[++nids] = id
        for (i = 2; i <= nids; i++) {
          v = arr[i]; j = i - 1
          while (j >= 1 && arr[j] > v) { arr[j + 1] = arr[j]; j-- }
          arr[j + 1] = v
        }
        printf "SUMMARY %d %d %d %d %d %d %d\n", total, nids, reminders, strong, action, none, cap_hits
        for (i = 1; i <= nids; i++) {
          id = arr[i]
          if (fired_by[id] > 0) printf "REMINDER id=%s fired=%d\n", id, fired_by[id]
          if (seen[id] >= 2 && none_seen[id] == seen[id] && lst[id] - fst[id] >= 86400)
            printf "NONEONLY id=%s decisions=%d none=%d\n", id, seen[id], none_seen[id]
        }
      }
    ' "$LK_DECISION_LOG")
  fi
  if [ -f "$LK_FAILURE_LOG" ] && [ ! -L "$LK_FAILURE_LOG" ]; then
    read -r scan_failures discord_failures <<< "$(awk -v start="$start" -v now="$now" '
      function field(line, name,   i, n, a) {
        n = split(line, a, " ")
        for (i = 1; i <= n; i++) if (index(a[i], name "=") == 1) return substr(a[i], length(name) + 2)
        return ""
      }
      {
        ts = field($0, "ts") + 0
        if (ts < start || ts > now) next
        if (field($0, "kind") == "scan_failed") scans++
        if (field($0, "kind") == "discord_failed") sends++
      }
      END { print scans + 0, sends + 0 }
    ' "$LK_FAILURE_LOG")"
  fi
  if [ -f "$LK_FAILURE_MARKER" ] && [ ! -L "$LK_FAILURE_MARKER" ]; then
    failure_since=$(lk_mtime "$LK_FAILURE_MARKER" 2>/dev/null || printf 0)
    failure_status=$(head -1 "$LK_FAILURE_MARKER" 2>/dev/null || true)
    finding=$(lk_file_finding "scan-failing" "LockedIn audit: the review scan is failing now" \
      "$(printf 'Finish line: Restore a successful scan, which clears the failure marker.\nNext action: Inspect the task source and enrollment ledger; no reminder is delivered while the scan fails.\nEvidence: %s (status %s, failing since %s)' "$LK_FAILURE_MARKER" "$failure_status" "$(lk_epoch_iso "$failure_since")")" \
      "$now") || status=1
    anomalies="${anomalies}anomaly type=scan_failing status=$failure_status since=$(lk_epoch_iso "$failure_since"); ${finding}"$'\n'
  fi
  if [ "$decisions" -eq 0 ] && [ "$scan_failures" -eq 0 ] && [ "$discord_failures" -eq 0 ] && [ -z "$anomalies" ]; then
    return "$status"
  fi
  if [ "$scan_failures" -ge 2 ]; then
    finding=$(lk_file_finding "scan-failures" "LockedIn audit: repeated scan failures" \
      "$(printf 'Finish line: Restore healthy scanning and confirm no failure episode is still live.\nNext action: Inspect the task source and enrollment ledger; repeated failures silence every reminder.\nEvidence: scan_failures=%s window=%s..%s log=%s' "$scan_failures" "$week_from" "$week_to" "$LK_FAILURE_LOG")" "$now") || status=1
    anomalies="${anomalies}anomaly type=repeated_scan_failures count=$scan_failures; ${finding}"$'\n'
  fi
  if [ "$discord_failures" -ge 1 ]; then
    finding=$(lk_file_finding "discord-notices" "LockedIn audit: cap notice was not delivered" \
      "$(printf 'Finish line: Restore cap notice delivery and tell the affected commitment owner another way.\nNext action: Inspect the delivery failure log; a failed cap notice is not retried for that commitment and day.\nEvidence: discord_failures=%s window=%s..%s log=%s' "$discord_failures" "$week_from" "$week_to" "$LK_FAILURE_LOG")" "$now") || status=1
    anomalies="${anomalies}anomaly type=discord_failed count=$discord_failures; ${finding}"$'\n'
  fi
  summary="lockedin audit week=$week_from..$week_to decisions=$decisions commitments=$commitments reminders=$reminders tiers=strong:$tiers_strong,action:$tiers_action,none:$tiers_none cap_hits=$cap_hits scan_failures=$scan_failures discord_failures=$discord_failures log=$LK_DECISION_LOG"
  audit_dir=$LK_DATA/commitment-audit
  if [ ! -L "$audit_dir" ] && { [ ! -e "$audit_dir" ] || [ -d "$audit_dir" ]; }; then
    (umask 077; mkdir -p "$audit_dir") 2>/dev/null || true
  fi
  if [ -d "$audit_dir" ] && [ ! -L "$audit_dir" ]; then
    tmp=$(umask 077; mktemp "$audit_dir/.audit.XXXXXX" 2>/dev/null) || tmp=
    if [ -n "$tmp" ]; then
      if printf '%s\n%s%s' "$summary" "$report" "$anomalies" > "$tmp" && chmod 600 "$tmp" &&
          mv -f "$tmp" "$audit_dir/$(date -u -d "@$now" +%Y-%m-%d).md"; then
        :
      else
        rm -f "$tmp"
      fi
    fi
  fi
  printf '%s' "$anomalies"
  return "$status"
}
