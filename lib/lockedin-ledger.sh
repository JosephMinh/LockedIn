# Enrollment ledger, owner identity, and intake acceptance.
# shellcheck shell=bash
#
# The ledger is an append-only, owner-private markdown file. Two comment records
# are understood:
#   <!-- lockedin-enroll:v1 id=<id> scope=<32hex> request=<uuid> digest=<64hex> -->
#   <!-- lockedin-cancel:v1 id=<id> scope=<32hex> -->
# Replaying it in order gives the active enrollments for one owner scope. A
# record is never rewritten, so a crash can only leave a complete prefix.

LK_LEDGER=$LK_DATA/commitments.md
LK_LEDGER_LOCK=$LK_DATA/.commitments.lock
LK_ACCEPTANCE=$LK_STATE/.intake-acceptance
LK_OWNER=$LK_STATE/owner

lk_scope_hash() {
  local digest scope
  scope=$(lk_setting owner_scope "$LOCKEDIN_HOME")
  digest=$(lk_hash_sha256 "$scope") || return 1
  printf '%s\n' "${digest:0:32}"
}

lk_ledger_valid() {
  lk_private_file_path "$LK_LEDGER"
}

lk_enrolled_ids() {  # [all]
  local include_inactive=${1:-} own
  lk_ledger_valid || return 2
  [ -e "$LK_LEDGER" ] || return 0
  own=$(lk_scope_hash) || return 1
  awk -v own="$own" -v include_inactive="$include_inactive" '
    /lockedin-enroll:|lockedin-cancel:/ {
      if ($0 ~ /^<!-- lockedin-enroll:v1 id=[A-Za-z0-9._-]+ scope=[a-f0-9]+ request=[a-f0-9-]+ digest=[a-f0-9]+ -->$/) {
        split($0, f, " ")
        if (length(f[4]) != 38 || length(f[5]) != 44 || length(f[6]) != 71) { invalid = 1; exit 2 }
        id = substr(f[3], 4); scope = substr(f[4], 7)
        if (scope == own) {
          if (!(id in seen)) { seen[id] = 1; order[++count] = id }
          active[id] = 1
        }
      } else if ($0 ~ /^<!-- lockedin-cancel:v1 id=[A-Za-z0-9._-]+ scope=[a-f0-9]+ -->$/) {
        split($0, f, " ")
        if (length(f[4]) != 38) { invalid = 1; exit 2 }
        id = substr(f[3], 4)
        scope = substr(f[4], 7)
        if (scope == own) active[id] = 0
      } else { invalid = 1; exit 2 }
    }
    END {
      if (invalid) exit 2
      for (i = 1; i <= count; i++) {
        id = order[i]
        if (include_inactive == "all" || active[id]) print id
      }
    }
  ' "$LK_LEDGER"
}

lk_ledger_last_record() {  # <id>: prints the last enroll line or "cancel" or empty
  local id=$1 own
  own=$(lk_scope_hash) || return 1
  [ -f "$LK_LEDGER" ] || return 0
  awk -v id="$id" -v own="$own" '
    /lockedin-enroll:v1/ {
      split($0, f, " ")
      if (substr(f[3], 4) == id && substr(f[4], 7) == own) last = $0
    }
    /lockedin-cancel:v1/ {
      split($0, f, " ")
      if (substr(f[3], 4) == id && substr(f[4], 7) == own) last = "cancel"
    }
    END { if (last != "") print last }
  ' "$LK_LEDGER"
}

lk_ledger_has_record() {  # <exact-record>
  [ -f "$LK_LEDGER" ] && grep -Fxq -- "$1" "$LK_LEDGER"
}

lk_ledger_append_locked() {  # <record>
  local record=$1 tmp
  lk_ensure_private_dir "$LK_DATA" || return 1
  lk_ledger_valid || return 2
  tmp=$(umask 077; mktemp "$LK_DATA/.commitments.XXXXXX") || return 2
  if [ -f "$LK_LEDGER" ]; then
    cp "$LK_LEDGER" "$tmp" || { rm -f "$tmp"; return 2; }
  else
    printf '# LockedIn enrollment ledger\n\n' > "$tmp" || { rm -f "$tmp"; return 2; }
  fi
  [ ! -s "$tmp" ] || [ "$(tail -c 1 "$tmp" | od -An -tu1 | tr -d '[:space:]')" = 10 ] || printf '\n' >> "$tmp"
  printf '%s\n' "$record" >> "$tmp" || { rm -f "$tmp"; return 2; }
  chmod 600 "$tmp" || { rm -f "$tmp"; return 2; }
  mv -f "$tmp" "$LK_LEDGER" || { rm -f "$tmp"; return 2; }
}

lk_owner_init() {
  local token
  lk_ensure_private_dir "$LK_STATE" || return 1
  lk_private_file_path "$LK_OWNER" || return 1
  if [ -f "$LK_OWNER" ]; then
    printf '%s\n' "$LK_OWNER"
    return 0
  fi
  token=$( (od -An -N24 -tx1 /dev/urandom 2>/dev/null || printf '%s.%s' "$$" "$(date +%s)") | tr -d ' \n')
  lk_atomic_write "$LK_OWNER" "$token"$'\n' || return 1
  printf '%s\n' "$LK_OWNER"
}

lk_owner_token() {
  [ -f "$LK_OWNER" ] && [ ! -L "$LK_OWNER" ] && lk_private_file_path "$LK_OWNER" || return 1
  head -1 "$LK_OWNER"
}

lk_owner_check() {  # <token>
  local expected
  [ -n "${1:-}" ] || return 1
  expected=$(lk_owner_token) || return 1
  [ "$1" = "$expected" ]
}

lk_acceptance_write() {  # <id> <request> <digest>
  local id=$1 request=$2 digest=$3 token generation
  token=$(lk_owner_token) || return 1
  generation=$(date +%s).$$
  lk_atomic_write "$LK_ACCEPTANCE" "v1"$'\t'"$id"$'\t'"$request"$'\t'"$digest"$'\t'"$token"$'\t'"$generation"$'\n'
}

lk_acceptance_read() {  # sets LK_ACC_VERSION, _ID, _REQUEST, _DIGEST, _TOKEN, _GENERATION
  local version id request digest token generation extra
  LK_ACC_VERSION='' LK_ACC_ID='' LK_ACC_REQUEST='' LK_ACC_DIGEST='' LK_ACC_TOKEN='' LK_ACC_GENERATION=''
  [ -f "$LK_ACCEPTANCE" ] && [ ! -L "$LK_ACCEPTANCE" ] && [ -r "$LK_ACCEPTANCE" ] || return 1
  [ "$(wc -l < "$LK_ACCEPTANCE")" -eq 1 ] || return 1
  IFS=$'\t' read -r version id request digest token generation extra < "$LK_ACCEPTANCE" || return 1
  [ "$version" = v1 ] && [ -z "$extra" ] || return 1
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ && "$request" =~ ^[a-f0-9-]{36}$ && "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
  [[ "$generation" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  # shellcheck disable=SC2034 # output contract read by the intake module
  LK_ACC_VERSION=$version LK_ACC_ID=$id LK_ACC_REQUEST=$request LK_ACC_DIGEST=$digest
  # shellcheck disable=SC2034
  LK_ACC_TOKEN=$token LK_ACC_GENERATION=$generation
}

lk_acceptance_revoke() {  # <exact-one-line-tuple>
  local expected=$1
  lk_ensure_private_dir "$LK_DATA" || return 2
  lk_lock_acquire "$LK_LEDGER_LOCK" || return 2
  if [ -f "$LK_ACCEPTANCE" ] && [ ! -L "$LK_ACCEPTANCE" ] && [ "$(< "$LK_ACCEPTANCE")" = "$expected" ]; then
    rm -f "$LK_ACCEPTANCE" || { lk_lock_release "$LK_LEDGER_LOCK"; return 2; }
  fi
  lk_lock_release "$LK_LEDGER_LOCK"
}
