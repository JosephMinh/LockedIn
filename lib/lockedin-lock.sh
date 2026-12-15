# Directory locks for LockedIn state and ledger mutations.
# shellcheck shell=bash
# A lock is a real directory holding the owner pid. Stale locks (dead pid) are
# reclaimed, so an interrupted agent cannot wedge the tool forever.

LK_LOCK_STALE_SECS=${LK_LOCK_STALE_SECS:-300}

lk_pid_alive() {  # <pid>
  local pid=$1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null
}

lk_lock_acquire() {  # <lockdir> [timeout-seconds]
  local lockdir=$1 timeout=${2:-60} limit waited=0 pid age mtime now
  case "$timeout" in ''|*[!0-9]*) timeout=60 ;; esac
  limit=$((timeout * 10))  # loop iterations are tenths of a second
  while ! mkdir "$lockdir" 2>/dev/null; do
    pid=$(cat "$lockdir/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && ! lk_pid_alive "$pid"; then
      now=$(date +%s 2>/dev/null || printf 0)
      mtime=$(lk_mtime "$lockdir" 2>/dev/null || printf 0)
      age=$((now - mtime))
      [ "$age" -ge "$LK_LOCK_STALE_SECS" ] || [ "$waited" -ge "$limit" ] || {
        sleep 0.1; waited=$((waited + 1)); continue;
      }
      # Re-check the recorded owner right before reclaiming.
      [ "$(cat "$lockdir/pid" 2>/dev/null || true)" = "$pid" ] || continue
      rm -rf -- "$lockdir" 2>/dev/null || true
      continue
    fi
    [ "$waited" -lt "$limit" ] || return 1
    sleep 0.1
    waited=$((waited + 1))
  done
  printf '%s\n' "$$" > "$lockdir/pid" || { rmdir "$lockdir" 2>/dev/null || true; return 1; }
}

lk_lock_release() {  # <lockdir>
  local lockdir=$1 pid
  [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 0
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$pid" = "$$" ] || return 0
  rm -f -- "$lockdir/pid" 2>/dev/null || true
  rmdir "$lockdir" 2>/dev/null || true
}
