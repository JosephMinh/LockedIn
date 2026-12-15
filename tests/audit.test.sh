#!/usr/bin/env bash
# Weekly audit: anomaly detection, durable summary, retention pruning,
# finding delivery, live scan failure, and silence on a clean home.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/lib.sh

new_fixture audit
add_task stuck
enroll stuck
now=$(/usr/bin/date +%s)
set_time "$now"
mkdir -p "$REMINDERS" "$LOCKEDIN_DATA/audit-findings"
chmod 700 "$REMINDERS"
iso() { /usr/bin/date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
{
  printf 'ts=%s iso=%s id=stuck tier=none evidence=no_observable_progress previous=300 next=900 fired=1 cap=0\n' "$((now - 100000))" "$(iso $((now - 100000)))"
  printf 'ts=%s iso=%s id=stuck tier=none evidence=no_observable_progress previous=900 next=2700 fired=1 cap=0\n' "$((now - 1000))" "$(iso $((now - 1000)))"
  printf 'ts=1 iso=1970-01-01T00:00:01Z id=ancient tier=none evidence=no_observable_progress previous=300 next=300 fired=0 cap=0\n'
} > "$DECISIONS"
{
  printf 'ts=%s kind=scan_failed status=2\n' "$((now - 5000))"
  printf 'ts=%s kind=scan_failed status=2\n' "$((now - 4000))"
  printf 'ts=%s kind=discord_failed id=stuck key=lockedin-cap-x\n' "$((now - 3000))"
} > "$FAILURES"
chmod 600 "$DECISIONS" "$FAILURES"
ledger_before=$(sha256sum "$LEDGER")
"$LOCKEDIN" report-failure 2 >/dev/null || true
out=$("$LOCKEDIN" audit) || fail 'weekly audit failed'
[ "$(sha256sum "$LEDGER")" = "$ledger_before" ] || fail 'audit touched the enrollment ledger'
! grep -Fq ' id=ancient ' "$DECISIONS" || fail 'audit kept a decision older than retention'
grep -F ' id=stuck ' "$DECISIONS" >/dev/null || fail 'audit pruned a decision inside retention'
assert_contains "$out" 'task=stuck type=never_left_none' 'audit missed never-left-none'
assert_contains "$out" 'type=repeated_scan_failures' 'audit missed repeated scan failures'
assert_contains "$out" 'type=discord_failed count=1' 'audit missed undelivered cap notice'
assert_contains "$out" 'type=scan_failing' 'audit missed a live scan failure'
[ "$(printf '%s\n' "$out" | wc -l)" -le 6 ] || fail 'audit output was not short'
report=$LOCKEDIN_DATA/commitment-audit/$(/usr/bin/date -u -d "@$now" +%Y-%m-%d).md
[ -f "$report" ] || fail 'audit summary was not written durably'
for fragment in 'lockedin audit week=' 'decisions=' 'tiers=strong:' 'cap_hits=' 'reminders task=stuck fired='; do
  grep -F -- "$fragment" "$report" >/dev/null || fail "audit summary lacks $fragment"
done
[ "$(find "$LOCKEDIN_DATA/audit-findings" -name 'lockedin-audit-*.md' | wc -l)" -ge 3 ] || fail 'audit did not file its findings'

# A clean home is silent.
clean=$FIXTURE/clean
mkdir -p "$clean/state" "$clean/data"
clean_out=$(LOCKEDIN_HOME=$clean LOCKEDIN_STATE=$clean/state LOCKEDIN_DATA=$clean/data "$LOCKEDIN" audit) || fail 'clean audit failed'
[ -z "$clean_out" ] || fail 'clean audit was not silent'

# A finding that cannot be delivered makes the audit fail so a scheduler retries.
failing=$FIXTURE/failing
mkdir -p "$failing/state" "$failing/data" "$failing/config"
cat > "$FIXTURE/bin/fail-finding" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$FIXTURE/bin/fail-finding"
printf 'finding_command=%s\n' "$FIXTURE/bin/fail-finding" > "$failing/config/lockedin.conf"
chmod 600 "$failing/config/lockedin.conf"
LOCKEDIN_HOME=$failing LOCKEDIN_STATE=$failing/state LOCKEDIN_DATA=$failing/data LOCKEDIN_CONFIG=$failing/config/lockedin.conf \
  "$LOCKEDIN" report-failure 2 >/dev/null || true
if LOCKEDIN_HOME=$failing LOCKEDIN_STATE=$failing/state LOCKEDIN_DATA=$failing/data LOCKEDIN_CONFIG=$failing/config/lockedin.conf \
    "$LOCKEDIN" audit > "$FIXTURE/failing.out" 2>/dev/null; then
  fail 'audit reported success although its finding could not be filed'
fi
grep -F 'type=scan_failing' "$FIXTURE/failing.out" >/dev/null || fail 'failing audit lost the anomaly report'
chmod 600 "$failing/config/lockedin.conf"
: > "$failing/config/lockedin.conf"
LOCKEDIN_HOME=$failing LOCKEDIN_STATE=$failing/state LOCKEDIN_DATA=$failing/data LOCKEDIN_CONFIG=$failing/config/lockedin.conf \
  "$LOCKEDIN" audit >/dev/null || fail 'audit did not recover once filing worked'
find "$failing/data/audit-findings" -name '*scan-failing*.md' | grep -q . || fail 'recovered audit did not file the live scan failure'

pass 'weekly audit anomalies, retention, findings, and live failure'
