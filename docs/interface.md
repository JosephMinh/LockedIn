# LockedIn interface reference

This document is the contract for scripts and agents that drive LockedIn. The
CLI is stable for the v1 record formats below; unknown record fields are
ignored so producers can add fields without breaking a reader.

## Command line

```
lockedin <command> [args]
```

| command | exit status | behaviour |
| --- | --- | --- |
| `scan` | 0 ok, 2 task source unreadable | one bounded review pass; queues due reminders and records a failure episode on nonzero exit |
| `scan-work` | same | internal unbounded body used by `scan` |
| `needed` | 0 supervision needed, 1 provably not | cheap check for a scheduler; conservative 0 whenever a live enrollment exists |
| `ready` | 0 | ordered next work with continuation fields |
| `notifications [--kind K] [--json]` | 0, 2 unknown argument | pending queue rows |
| `ack <key>` | 0 idempotent, 2 receipt error | consume rows and record review receipts |
| `dispatch` | 0 delivered, 1 delivery failed, 2 not configured | run `notify_command`, ack successes |
| `record-ack <id> <fp>` | 0, 2 invalid | write an owner receipt manually |
| `report-failure <status>` | 0, 2 invalid | record a failed scan episode once |
| `audit` | 0 clean, 1 finding delivery failed, 2 bad argument | weekly summary and pruning |
| `owner init` | 0 | create the owner token if absent |
| `owner show` | 0 | print the owner token path |
| `accept <id> <request> <digest>` | 0, 3 refused | record a one-shot acceptance |
| `enroll <id> <request> [digest]` | 0, 3 refused | consume acceptance, append enrollment |
| `cancel <id> <request>` | 0, 3 refused | append a cancellation for the current binding |
| `revoke` | 0, 3 refused | read an exact acceptance tuple on stdin and drop it |
| `enrollments [--all]` | 0 | active or historical ids |
| `init`, `paths`, `status`, `version`, `help` | 0 | housekeeping |

A task id is `[A-Za-z0-9._-]+`. A request reference is 36 characters of
`[a-f0-9-]` (a UUID shape). A content digest is 64 lowercase hex characters.

## Task record format v1

A task source prints one record per `show <id>` call:

```
id: api-123
state: in_flight          # queued | in_flight | done | held
held: no                  # yes | no
blocked: no               # yes | no
priority: 2               # 0..4 or -
created: 2026-01-04       # YYYY-MM-DD or -
blocked_by: none          # id[,id...] or none
repo: /home/me/src/api    # absolute path or -
active: no                # yes | no (optional when activity_probe is set)
spawn: g1                 # optional opaque spawn generation
body: "Owner: me\nFinish line: ...\nNext action: ..."
```

- Missing structural fields default to `queued`, `held: no`, `blocked: no`,
  `priority: -`, `created: -`, `blocked_by: none`, `repo: -`, `active: no`.
- `body` is one line with `\n` for a newline and `\\` for a backslash. It may
  also be unquoted.
- A task is **eligible** when its state is `queued` or `in_flight`, it is not
  held, and it is not blocked.
- `done`, or a native row that no longer exists, retires the commitment and
  deletes its cadence state and pending review rows. A genuine read failure is
  still a failure.

The body is read for declarations only:

```
Owner: <who>
Finish line: <what done means>
Next action: <what to do next>
Deadline: YYYY-MM-DD or YYYY-MM-DDTHH:MM[:SS]Z
Artifact: relative/or/absolute/path[, another]
Artifacts: ...
Repo: /path            (also Repository, Worktree, Project)
```

`ready` and intake require `Owner`, `Finish line`, and `Next action`.

## Task source protocol

`task_source` selects the adapter:

- `file:<dir>` (default `file:$LOCKEDIN_HOME/tasks`): reads `<dir>/<id>.task`.
- `command:<executable>`: runs `<executable> show <id>`. Exit 0 with a record,
  exit 3 for not found, any other status is a read failure.

A command source may also implement `snapshot`, which must print a structural
digest of the source (no free-text bodies). When `snapshot` is absent or fails,
the snapshot is marked untracked: LockedIn still scans, but it will not use the
snapshot to skip a scan or to prove that nothing needs supervision. LockedIn
also treats a marker older than `review_secs` as no proof, so a scheduler gated
on `needed` still gets a scan at least that often.

`activity_probe` is `command:<executable>` and is called as
`<executable> active <id>`. Exit 0 only on positive evidence that the agent is
working; that commitment stays silent. With no probe, the record's `active:`
field is used.

`delivery_probe` is `command:<executable>` and is called as
`<executable> delivery <id> <last-reminder-epoch>`. It must print an opaque
snapshot line (or `-`). It replaces the built-in outbox scan.

`repo_search_paths` is a colon-separated list of roots. A relative `repo:` value
is tried as-is and joined with each root; the first real git work tree wins.
Repository HEAD is used only as strong evidence.

## Enrollment ledger

`$LOCKEDIN_DATA/commitments.md` is append-only markdown. LockedIn understands
exactly two record lines and ignores everything else:

```
<!-- lockedin-enroll:v1 id=<id> scope=<32 hex> request=<36 chars> digest=<64 hex> -->
<!-- lockedin-cancel:v1 id=<id> scope=<32 hex> -->
```

Replaying records in order for one `scope` gives the active enrollment set.
`scope` is the first 32 hex characters of `sha256(owner_scope)`, where
`owner_scope` defaults to `$LOCKEDIN_HOME`. Two homes therefore never share
enrollments even if they read the same ledger. A malformed record makes the
ledger read fail closed (exit 2) rather than silently dropping an enrollment.

Every mutation takes `$LOCKEDIN_DATA/.commitments.lock` (a directory lock with a
pid file, stale-owner recovery) and writes the new ledger through a 0600 temp
file plus rename. The file is never rewritten in place.

## Owner and intake

`$LOCKEDIN_STATE/owner` holds a random owner token (0600, single link). A
mutation requires that token, either from the file or `LOCKEDIN_OWNER_TOKEN`.

Enrollment is two step and single use:

1. `accept <id> <request> <digest>` verifies the task is eligible and carries the
   three continuation fields, then writes
   `$LOCKEDIN_STATE/.intake-acceptance`:
   `v1<TAB><id><TAB><request><TAB><digest><TAB><token><TAB><generation>`.
2. `enroll <id> <request> [digest]` re-reads the acceptance under the ledger
   lock, verifies it is unchanged and belongs to the current owner token,
   verifies the task again, and appends the enrollment record.

`cancel` appends a cancellation only when `<request>` is still the current
binding, then drops pending review rows, acknowledgement receipts, and cadence
state for that task. `revoke` removes an acceptance only when the exact tuple on
stdin still matches. A cancel followed by a new enrollment is allowed; an
enrollment over a different active binding is refused.

## Notification queue

`$LOCKEDIN_STATE/notifications.queue` is a private TSV file:

```
<epoch>\t<seq>\t<kind>\t<key>\t<payload>
```

`kind` is `reminder`, `failure`, or `cap`. Keys are unique while queued. A
reminder key is `lockedin-review:<32 hex fingerprint>` and its payload is:

```
lockedin review due: task=<id> priority=<p> - inspect current native activity and task evidence before continuing authorized work
```

Appends and removals run under `$LOCKEDIN_STATE/notifications.lock`. Consumers
should treat the queue as durable: a row exists until acknowledged. The
`notifications --json` form prints one object per row with `epoch`, `seq`,
`kind`, `key`, and `payload`.

`dispatch` runs `notify_command` once per row with:

```
LOCKEDIN_NOTIFICATION_EPOCH
LOCKEDIN_NOTIFICATION_SEQ
LOCKEDIN_NOTIFICATION_KIND
LOCKEDIN_NOTIFICATION_KEY
LOCKEDIN_NOTIFICATION_PAYLOAD
```

and the payload on stdin. Exit 0 acknowledges that row; any other status leaves
it queued for a retry.

## Reminder cadence

For each eligible commitment the scan keeps
`$LOCKEDIN_STATE/reminders/<id>.state`:

```
version=1
interval=<seconds>            # current interval
cycle_interval=<seconds>      # interval governing the next due check
anchor_at=<epoch>             # last strong/action reset
last_reminder_at=<epoch>
still_since=<epoch>
last_decision_at=<epoch>
repo_head=<sha|->             # last observed HEAD
artifacts=<sha|->             # last observed artifact digest
action_seen=<sha|->           # last observed delivery digest
spawn_seen=<value|->
cap_notice_day=<YYYYMMDD|->
struct_state=<value> struct_held=<value> struct_blocked=<value>
struct_blockers=<value> struct_priority=<value>
```

The next reminder is due at
`max(anchor_at, last_reminder_at, acknowledged_at) + cycle_interval`. A
commitment with no reminder and no acknowledgement is due immediately.

Evidence tiers and their effect:

| tier | source | effect |
| --- | --- | --- |
| strong | repo HEAD changed, artifact sha256 changed | interval 300, anchor now |
| action | outbound delivery, spawn generation, native structure change | interval 300, anchor now |
| none | nothing observable | no change until a reminder fires |

When a reminder fires:

- If its interval was already at `reminder_max_secs`, it is a cap reminder.
- If the tier was `none` and there was no evidence since the previous reminder,
  the next interval is `min(previous * 3, reminder_max_secs)`.
- Otherwise the interval is unchanged.
- A cap reminder sends at most one Discord notice per commitment and UTC day.
  A failed delivery is logged as `kind=discord_failed` and is not retried that
  day.

Decisions are appended to `reminders/decisions.log` and
`reminders/<id>.log` only when a reminder fires or evidence changes the cycle:

```
ts=<epoch> iso=<UTC> id=<id> tier=<strong|action|none> evidence=<token>
previous=<seconds> next=<seconds> fired=<0|1> cap=<0|1>
```

Quiet scans write nothing.

## Scan bookkeeping

- `$LOCKEDIN_STATE/.review-marker` caches the source snapshot, active/native
  failure flags, and pending `notified=<id>:<fingerprint>:<epoch>` observations.
- `$LOCKEDIN_STATE/.review-progress` holds the batch cursor when a scan stops
  after `scan_batch` tasks. The next scan resumes after it.
- `$LOCKEDIN_STATE/.review-failure` exists only while scans are failing. A
  successful scan removes it. A nonzero `scan` exit calls `report-failure` with
  that status, which queues one failure notification, appends to the failure
  log, and writes the marker; the manual `report-failure <status>` command does
  the same. The original scan status is still returned to the caller.

`needed` returns 1 only when the enrollment set is empty, or when a matching
fresh marker proves `active=0`. The marker's `active=` is 1 if the last scan saw
any eligible, active, or unreadable task, and 0 only when every enrolled task was
done. With live enrollments it therefore returns 0 conservatively; it never
under-reports the need for supervision.

A scan is skipped when the marker is younger than `review_secs`, the source
snapshot matches, and no follow-up is due. A skipped scan is why a fifteen-minute
scheduler is not required: the cadence is evaluated whenever a scan actually
runs, and back-off is driven by firings, not by scan frequency.

## Weekly audit

`audit` reads the last `audit_window_secs` (default 7 days) of decisions and
failures, prunes log lines older than `log_retention_secs` (default 30 days),
writes `$LOCKEDIN_DATA/commitment-audit/<YYYY-MM-DD>.md`, and prints only
anomalies:

- `never_left_none`: a commitment with at least two decisions, all in tier
  `none`, spanning at least 24 hours.
- `repeated_scan_failures`: two or more scan-failure episodes in the window.
- `discord_failed`: one or more undelivered cap notices.
- `scan_failing`: the failure marker still exists right now (reported even when
  its log line is old).

Each anomaly is filed through `finding_command` (called as
`CMD <finding-id> <title>` with the body on stdin) or, by default, written to
`$LOCKEDIN_DATA/audit-findings/<finding-id>.md`. A filed finding leaves a
`.filed-<id>` marker so a retry is idempotent. If any finding cannot be filed the
audit exits non-zero, leaving the caller's weekly stamp unadvanced so it retries.

## Security properties

- State and data directories are 0700; tokens, ledgers, logs, markers, and
  queue files are 0600 and must be owned by the running user.
- The config file can hold a Discord webhook, so it must be an owner-only 0600
  regular file; LockedIn refuses to start otherwise.
- Symlinks are refused for every state file and directory.
- The ledger, queue, and acceptance are mutated under locks with atomic rename.
- Enrollment and cancellation are owner-token gated.
- LockedIn never executes content from a task body or ledger; task sources and
  notification commands are operator-configured executables.
