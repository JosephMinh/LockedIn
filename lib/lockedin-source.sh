# Task source adapter.
# shellcheck shell=bash
#
# A task source answers one question: "what does task <id> look like right now?"
# Two forms are built in:
#   file:<dir>       one <id>.task file per task (default <home>/tasks)
#   command:<cmd>    <cmd> show <id>, with the same record format on stdout
# Anything that can print the record format can drive LockedIn; see
# docs/interface.md. Exit 3 from a command source means "not found".
#
# Record format v1 (line oriented):
#   id: <stable-task-id>
#   state: queued|in_flight|done|held
#   held: yes|no
#   blocked: yes|no
#   priority: 0..4|-
#   created: YYYY-MM-DD|-
#   blocked_by: <id>[,<id>...]|none
#   repo: /absolute/path|-
#   active: yes|no
#   body: "<escaped body: \\n for newline, \\\\ for backslash>"
# Unknown fields are ignored. Missing structural fields take conservative
# defaults (queued, not held, not blocked, no priority).

lk_source_setting() {
  lk_setting task_source "file:$LOCKEDIN_TASKS"
}

lk_task_show() {  # <id>; fills LK_TASK_* and LK_TASK_BODY
  local id=$1 source kind target out status=0 file
  LK_TASK_ID=$id LK_TASK_STATE='' LK_TASK_HELD='' LK_TASK_BLOCKED='' LK_TASK_PRIORITY=''
  LK_TASK_CREATED='' LK_TASK_BLOCKED_BY='' LK_TASK_REPO='' LK_TASK_ACTIVE='' LK_TASK_SPAWN=''
  LK_TASK_BODY=
  source=$(lk_source_setting)
  kind=${source%%:*}
  target=${source#*:}
  [ "$target" != "$source" ] || target=$LOCKEDIN_TASKS
  case "$kind" in
    file)
      file=$target/$id.task
      [ -f "$file" ] && [ ! -L "$file" ] || return 3
      out=$(cat "$file") || return 2
      ;;
    command)
      out=$("$target" show "$id" 2>&1) || status=$?
      if [ "$status" -ne 0 ]; then
        [ "$status" -eq 3 ] && return 3
        [ -n "$out" ] && printf '%s\n' "$out" >&2
        return 2
      fi
      ;;
    *)
      printf 'lockedin: unknown task_source: %s\n' "$source" >&2
      return 2
      ;;
  esac
  lk_parse_record "$id" "$out" || return 2
}

lk_parse_record() {  # <id> <record-text>
  local id=$1 text=$2 line key value body=''
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
      *': '*) ;;
      *) continue ;;
    esac
    key=${line%%:*}
    value=${line#*: }
    case "$key" in
      id) LK_TASK_ID=$value ;;
      state) LK_TASK_STATE=$value ;;
      held) LK_TASK_HELD=$value ;;
      blocked) LK_TASK_BLOCKED=$value ;;
      priority) LK_TASK_PRIORITY=$value ;;
      created) LK_TASK_CREATED=$value ;;
      blocked_by) LK_TASK_BLOCKED_BY=$value ;;
      repo) LK_TASK_REPO=$value ;;
      active) LK_TASK_ACTIVE=$value ;;
      spawn) LK_TASK_SPAWN=$value ;;
      body) body=$value ;;
    esac
  done <<< "$text"
  # Strip one pair of quotes, then unescape \n and \\.
  case "$body" in
    \"*\") body=${body#\"}; body=${body%\"} ;;
  esac
  body=${body//\\n/$'\n'}
  body=${body//\\\\/\\}
  LK_TASK_ID=${LK_TASK_ID:-$id}
  LK_TASK_STATE=${LK_TASK_STATE:-queued}
  LK_TASK_HELD=${LK_TASK_HELD:-no}
  LK_TASK_BLOCKED=${LK_TASK_BLOCKED:-no}
  LK_TASK_PRIORITY=${LK_TASK_PRIORITY:--}
  LK_TASK_CREATED=${LK_TASK_CREATED:--}
  LK_TASK_BLOCKED_BY=${LK_TASK_BLOCKED_BY:-none}
  LK_TASK_REPO=${LK_TASK_REPO:--}
  LK_TASK_ACTIVE=${LK_TASK_ACTIVE:-no}
  LK_TASK_BODY=$body
  case "$LK_TASK_STATE" in queued|in_flight|done|held) ;; *) return 2 ;; esac
  case "$LK_TASK_HELD" in yes|no) ;; *) return 2 ;; esac
  case "$LK_TASK_BLOCKED" in yes|no) ;; *) return 2 ;; esac
  case "$LK_TASK_PRIORITY" in [0-4]|-) ;; *) return 2 ;; esac
}

lk_task_active() {  # <id>: 0 only on positive evidence the agent is working
  local probe id=$1
  probe=$(lk_setting activity_probe '')
  if [ -n "$probe" ]; then
    local -a parts
    case "$probe" in command:*) probe=${probe#command:} ;; esac
    read -r -a parts <<< "$probe"
    "${parts[@]}" active "$id" >/dev/null 2>&1
    return $?
  fi
  [ "$LK_TASK_ACTIVE" = yes ]
}

lk_task_eligible() {
  case "$LK_TASK_STATE" in queued|in_flight) ;; *) return 1 ;; esac
  [ "$LK_TASK_HELD" = no ] && [ "$LK_TASK_BLOCKED" = no ]
}

lk_task_deadline() {  # prints epoch or 9999999999
  local deadline due
  deadline=$(printf '%s\n' "$LK_TASK_BODY" | sed -nE 's/^Deadline: ([0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}(:[0-9]{2})?Z)?)$/\1/p' | head -1)
  [ -n "$deadline" ] || { printf '9999999999\n'; return 0; }
  case "$deadline" in
    ????-??-??)
      due=$(date -u -d "$deadline" +%s 2>/dev/null || printf 9999999999)
      [ "$(date -u -d "$deadline" +%Y-%m-%d 2>/dev/null || true)" = "$deadline" ] || due=9999999999
      ;;
    *) due=$(lk_utc_iso_to_epoch "$deadline" 2>/dev/null || printf 9999999999) ;;
  esac
  printf '%s\n' "$due"
}

lk_task_fields() {  # Owner, Finish line, Next action from the body
  local field
  for field in Owner 'Finish line' 'Next action'; do
    printf '%s\n' "$LK_TASK_BODY" | grep -Eq "^$field: [^[:space:]].*" || return 3
    printf '%s\n' "$LK_TASK_BODY" | grep -m1 -E "^$field: "
  done
}

lk_repo_dir_is_git() {
  [ -n "$1" ] && [ -d "$1" ] && git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1
}

lk_resolve_task_repo() {  # <id> <repo-field> <body>
  local id=$1 repo=$2 body=$3 meta=$LK_STATE/$1.meta value line candidate search
  if [ -f "$meta" ] && [ ! -L "$meta" ]; then
    for key in worktree project repo; do
      value=$(sed -n "s/^$key=//p" "$meta" | tail -1 || true)
      if lk_repo_dir_is_git "$value"; then printf '%s\n' "$value"; return 0; fi
    done
  fi
  while IFS= read -r line; do
    case "$line" in
      Repo:*|Repository:*|Worktree:*|Project:*) ;;
      *) continue ;;
    esac
    value=$(lk_trim "${line#*:}")
    if lk_repo_dir_is_git "$value"; then printf '%s\n' "$value"; return 0; fi
  done <<< "$body"
  if [ -n "$repo" ] && [ "$repo" != - ]; then
    search=$(lk_setting repo_search_paths "$LOCKEDIN_HOME")
    local IFS=:
    for candidate in "$repo" $search; do
      # A search root is joined with the repo field; the field itself is tried as-is.
      for value in "$candidate" "$candidate/$repo"; do
        if lk_repo_dir_is_git "$value"; then printf '%s\n' "$value"; return 0; fi
      done
    done
  fi
  printf '\n'
}

lk_task_repo_head() {  # <id> <repo-field> <body>
  local dir head
  dir=$(lk_resolve_task_repo "$1" "$2" "$3")
  [ -n "$dir" ] || { printf -- '-\n'; return 0; }
  head=$(git -C "$dir" rev-parse HEAD 2>/dev/null | tr -d '\r\n' || true)
  printf '%s\n' "${head:--}"
}

lk_artifact_paths() {  # <id> <body>
  local body=$2 meta=$LK_STATE/$1.meta line value path
  local -a parts
  while IFS= read -r line; do
    case "$line" in
      Artifact:*|Artifacts:*|"Artifact path":*|"Artifact paths":*|"Declared artifact":*|"Declared artifacts":*)
        value=${line#*:}
        IFS=',;' read -r -a parts <<< "$value"
        for path in "${parts[@]}"; do
          path=$(lk_trim "$path"); path=${path#\"}; path=${path%\"}; path=${path#\`}; path=${path%\`}
          [ -n "$path" ] && printf '%s\n' "$path"
        done
        ;;
      artifact=*|artifacts=*)
        value=${line#*=}
        IFS=',;' read -r -a parts <<< "$value"
        for path in "${parts[@]}"; do
          path=$(lk_trim "$path")
          [ -n "$path" ] && printf '%s\n' "$path"
        done
        ;;
    esac
  done <<< "$body"
  if [ -f "$meta" ] && [ ! -L "$meta" ]; then
    while IFS= read -r line; do
      case "$line" in
        artifact=*|artifacts=*)
          value=${line#*=}
          IFS=',;' read -r -a parts <<< "$value"
          for path in "${parts[@]}"; do
            path=$(lk_trim "$path")
            [ -n "$path" ] && printf '%s\n' "$path"
          done
          ;;
      esac
    done < "$meta"
  fi
}

lk_artifact_snapshot() {  # <id> <body> <base-dir>
  local id=$1 body=$2 base=$3 path resolved hash lines=''
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "$path" in
      /*) resolved=$path ;;
      *) if [ -n "$base" ]; then resolved=$base/$path; else resolved=$LOCKEDIN_HOME/$path; fi ;;
    esac
    hash=$(lk_file_sha256 "$resolved")
    lines="${lines}${path}=${hash}"$'\n'
  done <<< "$(lk_artifact_paths "$id" "$body")"
  if [ -z "$lines" ]; then printf -- '-\n'; return 0; fi
  lk_hash_sha256 "$(printf '%s' "$lines" | sort -u)" || printf 'unavailable\n'
}

lk_message_names_task() {  # <file> <task-id>
  awk -v id="$2" '
    function has_token(s, token,   pos, p, before, after, n) {
      n = length(token); pos = 1
      while ((p = index(substr(s, pos), token)) > 0) {
        p = pos + p - 1
        before = (p > 1) ? substr(s, p - 1, 1) : ""
        after = substr(s, p + n, 1)
        if (before !~ /[A-Za-z0-9._-]/ && after !~ /[A-Za-z0-9._-]/) return 1
        pos = p + 1
      }
      return 0
    }
    /^schema=/ || /^at=/ || /^delivery=/ { next }
    { if (has_token($0, id)) { found = 1; exit } }
    END { exit !found }
  ' "$1"
}

lk_action_snapshot() {  # <id> <last-reminder-epoch>
  local id=$1 last=$2 f at at_epoch sig lines='' digest probe
  local -a parts
  probe=$(lk_setting delivery_probe '')
  if [ -n "$probe" ]; then
    case "$probe" in command:*) probe=${probe#command:} ;; esac
    read -r -a parts <<< "$probe"
    "${parts[@]}" delivery "$id" "$last" 2>/dev/null || printf -- '-\n'
    return 0
  fi
  for f in "$LK_STATE"/outbox/*.msg "$LK_STATE"/outbox/handled/*.msg; do
    [ -e "$f" ] || continue
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    at=$(sed -n 's/^at=//p' "$f" | head -1 || true)
    [ -n "$at" ] || continue
    at_epoch=$(lk_utc_iso_to_epoch "$at" 2>/dev/null || true)
    [ -n "$at_epoch" ] || continue
    [ "$at_epoch" -gt "$last" ] || continue
    lk_message_names_task "$f" "$id" || continue
    sig="${f#"$LK_STATE"/}|$at_epoch|$(lk_file_sha256 "$f")"
    lines="${lines}${sig}"$'\n'
  done
  if [ -z "$lines" ]; then printf -- '-\n'; return 0; fi
  digest=$(lk_hash_sha256 "$(printf '%s' "$lines" | sort -u)") || { printf 'unavailable\n'; return 0; }
  printf '%s\n' "$digest"
}

lk_spawn_snapshot() {  # <id>
  local meta=$LK_STATE/$1.meta value
  [ -n "$LK_TASK_SPAWN" ] && { printf '%s\n' "$LK_TASK_SPAWN"; return 0; }
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then printf -- '-\n'; return 0; fi
  value=$(sed -n 's/^spawn_gen=//p' "$meta" | tail -1 || true)
  [ -n "$value" ] || value=$(sed -n 's/^window=//p' "$meta" | tail -1 || true)
  [ -n "$value" ] || value=$(sed -n 's/^generation=//p' "$meta" | tail -1 || true)
  [ -n "$value" ] || value=present
  printf '%s\n' "$value"
}

# Structural digest of the task source, used only to skip a scan whose inputs
# have not changed. A source that cannot prove its structure returns
# "<digest>:untracked", which disables the skip.
lk_source_snapshot() {  # <ids>
  local ids=$1 source kind target digest lines='' id meta_struct f untracked=''
  source=$(lk_source_setting)
  kind=${source%%:*}
  target=${source#*:}
  [ "$target" != "$source" ] || target=$LOCKEDIN_TASKS
  case "$kind" in
    file)
      for f in "$target"/*.task; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        lines="${lines}${f##*/}:$(grep -Ev '^(body|  )' "$f" 2>/dev/null || true)"$'\n'
      done
      ;;
    command)
      if lines=$("$target" snapshot 2>/dev/null); then
        :
      else
        # No structural snapshot: ids alone cannot prove that a task did not
        # just flip live, so callers must not trust this hash for a skip.
        lines=$ids
        untracked=':untracked'
      fi
      ;;
    *) lines=$ids; untracked=':untracked' ;;
  esac
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if [ -f "$LK_STATE/$id.meta" ] && [ ! -L "$LK_STATE/$id.meta" ]; then
      meta_struct=$(grep -E '^(spawn_gen|window|session|generation)=' "$LK_STATE/$id.meta" 2>/dev/null || true)
      lines="${lines}meta:$id:$meta_struct"$'\n'
    fi
  done <<< "$ids"
  digest=$(lk_hash_sha256 "$lines") || return 1
  printf '%s%s\n' "$digest" "$untracked"
}
