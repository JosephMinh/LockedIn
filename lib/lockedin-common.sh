# Shared helpers for LockedIn: locations, configuration, hashing, private files.
# shellcheck shell=bash
# Sourced by bin/lockedin; no firstmate checkout or home layout is assumed.

LOCKEDIN_HOME=${LOCKEDIN_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/lockedin}
LOCKEDIN_STATE=${LOCKEDIN_STATE:-$LOCKEDIN_HOME/state}
LOCKEDIN_DATA=${LOCKEDIN_DATA:-$LOCKEDIN_HOME/data}
LOCKEDIN_CONFIG=${LOCKEDIN_CONFIG:-$LOCKEDIN_HOME/config/lockedin.conf}
LOCKEDIN_TASKS=${LOCKEDIN_TASKS:-$LOCKEDIN_HOME/tasks}

# shellcheck disable=SC2034 # consumed by the other sourced modules
LK_STATE=$LOCKEDIN_STATE
# shellcheck disable=SC2034 # consumed by the other sourced modules
LK_DATA=$LOCKEDIN_DATA
LK_CONFIG_FILE=$LOCKEDIN_CONFIG

# Config keys accepted from the config file. Anything else is ignored, so a
# config file cannot smuggle shell code or override internal paths.
LK_CONFIG_KEYS='task_source activity_probe delivery_probe notify_command discord_webhook discord_sender finding_command owner_scope repo_search_paths review_secs followup_secs reminder_min_secs reminder_max_secs audit_window_secs log_retention_secs scan_batch'

lk_load_config() {
  local line key value lkname
  [ -e "$LK_CONFIG_FILE" ] || [ -L "$LK_CONFIG_FILE" ] || return 0
  # The config can hold a Discord webhook (a capability URL), so it follows the
  # same owner-only rule as every other state file.
  if ! lk_private_file_path "$LK_CONFIG_FILE"; then
    printf 'lockedin: config must be an owner-only 0600 regular file: %s\n' "$LK_CONFIG_FILE" >&2
    return 2
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    case " $LK_CONFIG_KEYS " in *" $key "*) ;; *) continue ;; esac
    case "$key" in *[!a-z_]*) continue ;; esac
    # Trim one layer of matching quotes and surrounding whitespace.
    value=${value#"${value%%[![:space:]]*}"}
    value=${value%"${value##*[![:space:]]}"}
    case "$value" in
      \"*\") value=${value#\"}; value=${value%\"} ;;
      \'*\') value=${value#\'}; value=${value%\'} ;;
    esac
    lkname=LK_CFG_$key
    printf -v "$lkname" '%s' "$value"
  done < "$LK_CONFIG_FILE"
}

# lk_setting <config-key> <default>: environment LOCKEDIN_<KEY> wins over the
# config file, which wins over the default.
lk_setting() {
  local key=$1 default=$2 envname lkname value
  envname=LOCKEDIN_$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')
  value=${!envname:-}
  if [ -z "$value" ]; then
    lkname=LK_CFG_$key
    value=${!lkname:-}
  fi
  [ -n "$value" ] || value=$default
  printf '%s\n' "$value"
}

lk_num_setting() {  # <key> <default> <minimum> <maximum>
  local value
  value=$(lk_setting "$1" "$2")
  case "$value" in ''|*[!0-9]*) value=$2 ;; esac
  [ "$value" -ge "$3" ] 2>/dev/null || value=$3
  [ "$value" -le "$4" ] 2>/dev/null || value=$4
  printf '%s\n' "$value"
}

lk_hash_sha256() {
  local result digest
  if command -v sha256sum >/dev/null 2>&1; then
    result=$(printf '%s' "$1" | sha256sum) || return 1
  elif command -v shasum >/dev/null 2>&1; then
    result=$(printf '%s' "$1" | shasum -a 256) || return 1
  else
    return 1
  fi
  digest=${result%% *}
  [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
  printf '%s\n' "$digest"
}

lk_file_sha256() {  # <path>
  local path=$1 result digest
  [ -f "$path" ] && [ -r "$path" ] || { printf 'absent\n'; return 0; }
  if command -v sha256sum >/dev/null 2>&1; then
    result=$(sha256sum "$path" 2>/dev/null) || { printf 'unreadable\n'; return 0; }
  elif command -v shasum >/dev/null 2>&1; then
    result=$(shasum -a 256 "$path" 2>/dev/null) || { printf 'unreadable\n'; return 0; }
  else
    printf 'unavailable\n'; return 0
  fi
  digest=${result%% *}
  [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || { printf 'unreadable\n'; return 0; }
  printf '%s\n' "$digest"
}

lk_mode() {  # <path>: GNU stat first, BSD stat second
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || true
}
lk_uid() {
  stat -c %u "$1" 2>/dev/null || stat -f %u "$1" 2>/dev/null || true
}
lk_links() {
  stat -c %h "$1" 2>/dev/null || stat -f %l "$1" 2>/dev/null || true
}
lk_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || true
}

lk_epoch_iso() {  # <epoch>
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '%s' "$1"
}
lk_epoch_day() {  # <epoch> -> YYYYMMDD, or a UTC day number without GNU date
  local day
  day=$(date -u -d "@$1" +%Y%m%d 2>/dev/null || true)
  case "$day" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) printf '%s\n' "$day" ;;
    *) printf '%s\n' "$(( $1 / 86400 ))" ;;
  esac
}

lk_utc_iso_to_epoch() {  # <YYYY-MM-DDTHH:MM[:SS]Z>
  local ts=$1
  case "$ts" in
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]Z) ts="${ts%Z}:00Z" ;;
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z) ;;
    *) return 1 ;;
  esac
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$ts" +%s 2>/dev/null \
    || date -u -d "$ts" +%s 2>/dev/null \
    || return 1
}

lk_dir_valid() {  # <path>: absent is valid; must be a real directory if present
  [ ! -L "$1" ] && { [ ! -e "$1" ] || [ -d "$1" ]; }
}

lk_ensure_private_dir() {  # <path>
  lk_dir_valid "$1" || return 1
  if [ ! -d "$1" ]; then
    (umask 077; mkdir -p "$1") || return 1
  fi
  [ "$(lk_mode "$1")" = 700 ] || chmod 700 "$1" || return 1
  [ "$(lk_uid "$1")" = "$(id -u)" ] || return 1
}

lk_private_file_path() {  # <path>: absent is valid; private regular file if present
  [ ! -L "$1" ] && { [ ! -e "$1" ] || [ -f "$1" ]; } || return 1
  [ ! -e "$1" ] || { [ "$(lk_mode "$1")" = 600 ] && [ "$(lk_uid "$1")" = "$(id -u)" ]; }
}

lk_append_private_line() {  # <path> <line>
  local path=$1 line=$2
  lk_ensure_private_dir "${path%/*}" || return 1
  lk_private_file_path "$path" || return 1
  if [ ! -e "$path" ]; then
    (umask 077; : > "$path") || return 1
    chmod 600 "$path" || return 1
  fi
  printf '%s\n' "$line" >> "$path"
}

lk_atomic_write() {  # <path> <content>: 0600 temp in the same private dir, then rename
  local path=$1 content=$2 dir tmp
  dir=${path%/*}
  lk_ensure_private_dir "$dir" || return 1
  lk_private_file_path "$path" || return 1
  tmp=$(umask 077; mktemp "$dir/.tmp.XXXXXX") || return 1
  if ! printf '%s' "$content" > "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$path"; then
    rm -f "$tmp"
    return 1
  fi
}

lk_atomic_replace() { mv -f -- "$1" "$2"; }

lk_require_bash() {
  [ -n "${BASH_VERSION:-}" ] || { printf 'lockedin: bash is required\n' >&2; exit 2; }
}

lk_trim() {  # <value>
  local value=$1
  value=${value#"${value%%[![:space:]]*}"}
  value=${value%"${value##*[![:space:]]}"}
  printf '%s\n' "$value"
}
