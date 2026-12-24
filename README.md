# LockedIn

Standalone commitment review and reminder tool for coding agents.

LockedIn watches work you have explicitly enrolled, decides when a commitment has
gone quiet without any observable progress, and emits a reminder that any agent,
scheduler, or notification bridge can consume. It also sends a Discord alert when
a commitment reaches the 24-hour cap, and runs a weekly audit that surfaces real
failures instead of noise.

It does not depend on firstmate, Pi, tasks-axi, or any particular agent harness.
It has its own task-source protocol, notification queue, owner token, and
append-only enrollment ledger.

- Reminder back-off is **per commitment and evidence-driven**: 300 seconds at
  the floor, tripled while no observable evidence changes, reset to 300 on
  strong or action evidence, capped at 24 hours.
- Self-reported activity never counts. Status lines, progress/heartbeat/turn
  markers, file mtimes, and free-text body edits are not evidence.
- A reminder that fires at the cap sends **one Discord notice per commitment
  and UTC day**.
- State is owner-only (0700 directories, 0600 files) and the ledger is locked
  for every mutation.

## Requirements

- bash 3.2 or newer, coreutils, `awk`, `sed`, `git` (only for repo-HEAD
  evidence), and `sha256sum` or `shasum`.
- Optional: `curl` for Discord webhook delivery, `shellcheck` for lint, `timeout`
  for the bounded scan wrapper.

## Install

```sh
git clone https://github.com/JosephMinh/LockedIn.git
ln -s "$PWD/LockedIn/bin/lockedin" ~/.local/bin/lockedin
lockedin init
```

`lockedin init` creates the private state/data directories and the owner token.
Nothing is installed system-wide and there is no build step.

## Quick start (file task source)

By default LockedIn reads task records from `$LOCKEDIN_HOME/tasks/<id>.task`:

```sh
mkdir -p ~/.local/state/lockedin/tasks
cat > ~/.local/state/lockedin/tasks/api-123.task <<'EOF'
id: api-123
state: in_flight
held: no
blocked: no
priority: 2
created: 2026-01-04
blocked_by: none
repo: /home/me/src/api
active: no
body: "Owner: me\nFinish line: ship the endpoint\nNext action: write the handler\nArtifact: src/api.rs"
EOF
```

Enroll it through the owner-gated intake:

```sh
lockedin owner init
request=11111111-1111-1111-1111-111111111111
digest=$(printf '%s' "reviewed request content" | sha256sum | cut -d' ' -f1)
lockedin accept api-123 "$request" "$digest"
lockedin enroll api-123 "$request" "$digest"
```

Then run a review pass and inspect what it produced:

```sh
lockedin scan              # one bounded pass; queues due reminders
lockedin notifications     # TSV rows: epoch, seq, kind, key, payload
lockedin ready             # ordered next work with Owner/Finish line/Next action
lockedin needed            # exit 0 if supervision is needed, 1 if provably not
```

`lockedin ack <key>` consumes a queued reminder (and records the owner receipt
that starts the 300-second follow-up window). `lockedin dispatch` delivers every
queued row through a configured `notify_command` and acknowledges what it
delivered.

## Scheduling

Run `scan` every minute and `audit --scheduled` weekly. A scan is bounded to 180
seconds (the example systemd unit sets `TimeoutStartSec=200`) and processes at most
`scan_batch` (default 16) enrolled tasks per pass, resuming from a cursor, so a
large ledger cannot wedge a scheduler. A nonzero scan records one failure
episode (marker, failure log, queued notice) which the weekly audit surfaces;
the next successful scan clears it.

systemd user units are in [`examples/systemd`](examples/systemd):

```sh
mkdir -p ~/.config/systemd/user
cp examples/systemd/lockedin-*.service examples/systemd/lockedin-*.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now lockedin-scan.timer lockedin-audit.timer
```

A cron equivalent is in [`examples/cron`](examples/cron).

## Configuration

Configuration lives in `$LOCKEDIN_HOME/config/lockedin.conf` as `key=value`
lines. The file must be owner-only (0600) because it can hold a Discord webhook.
Environment variables named `LOCKEDIN_<KEY>` override the file. See
[`examples/lockedin.conf`](examples/lockedin.conf) and
[docs/interface.md](docs/interface.md) for the full reference. Commonly used:

| key | default | meaning |
| --- | --- | --- |
| `task_source` | `file:$LOCKEDIN_HOME/tasks` | `file:<dir>` or `command:<executable>` |
| `activity_probe` | empty | `command:<executable>`; exit 0 means the agent is actively working |
| `delivery_probe` | empty | `command:<executable>`; prints an outbound-delivery snapshot |
| `notify_command` | empty | command run by `dispatch` for each queued row |
| `discord_webhook` | empty | Discord webhook URL for cap notices |
| `discord_sender` | empty | executable run as `send --kind blocker --key KEY` with the message on stdin |
| `finding_command` | empty | command run as `CMD <id> <title>` with the finding body on stdin |
| `repo_search_paths` | `$LOCKEDIN_HOME` | colon-separated roots used to resolve a relative `repo:` field |
| `reminder_min_secs` | `300` | fast cadence floor |
| `reminder_max_secs` | `86400` | 24-hour cap |
| `scan_batch` | `16` | tasks reviewed per scan before resuming |

Discord delivery uses `discord_sender` when set, otherwise `discord_webhook`
with `curl`. With neither configured, a cap notice is recorded as a delivery
failure in the audit log instead of being silently lost.

## State layout

```
$LOCKEDIN_HOME/                 default ~/.local/state/lockedin
  config/lockedin.conf          optional configuration
  tasks/                        default file task source
  state/                        mode 0700
    owner                       owner token, mode 0600
    .intake-acceptance          one-shot intake tuple
    notifications.queue         pending reminder/failure rows
    acks/<task-id>              owner acknowledgement receipts
    reminders/<task-id>.state   per-commitment cadence state
    reminders/decisions.log     7-day audit input (30-day retention)
    reminders/scan-failures.log failed scans and undelivered cap notices
    .review-marker              last scan snapshot
    .review-progress            partial-scan cursor
    .review-failure             live scan failure episode
    outbox/                     default outbound-delivery evidence
  data/                         mode 0700
    commitments.md              append-only enrollment ledger
    .commitments.lock           held only during a ledger mutation
    commitment-audit/           weekly summaries
    audit-findings/             filed findings
```

The ledger format, task record format, notification row format, and adapter
protocols are specified in [docs/interface.md](docs/interface.md).

## Evidence rules

A commitment's cadence moves only when something observable changes:

- **strong**: the resolved repository HEAD changed, or a declared artifact's
  sha256 changed.
- **action**: an outbound delivery naming the task appeared after the last
  reminder, a worker spawn generation changed, or the native task structure
  (state, held, blocked, blockers, priority) changed.
- **none**: nothing changed; a firing reminder triples the interval up to the
  cap.

Task bodies are used only to read declarations (`Owner`, `Finish line`,
`Next action`, `Deadline`, `Artifact`/`Artifacts`, `Repo`/`Worktree`). Body edits
themselves never reset a cadence. A commitment that becomes done, held, blocked,
or otherwise ineligible loses its cadence state and restarts at 300 seconds if
it returns.

## Using it with other agents

Any system that can print a task record can be a source, and any system that can
receive a line of text can be a notification target:

- `task_source=command:/path/to/my-source` (implement `show <id>`; exit 3 for
  not found).
- `activity_probe=command:/path/to/my-active` (exit 0 while the worker runs).
- `notify_command=/path/to/my-notifier` (receives `LOCKEDIN_NOTIFICATION_*`
  environment variables and the payload on stdin).
- `delivery_probe=command:/path/to/my-deliveries` for outbound-delivery evidence.

An optional firstmate adapter (task source, activity probe, delivery probe, and
wake-queue notification bridge) lives in
[`adapters/firstmate`](adapters/firstmate/README.md). The core never sources it.

### Coding-agent adapters

Optional, operator-configured adapters for the six most common coding agents
live under `adapters/`. Each is a thin executable over the shared helper in
[`adapters/common`](adapters/common/README.md) and implements the same
`task_source`, `activity_probe`, `delivery_probe`, and `notify_command`
contract using the agent's documented hooks or extension API. The core never
sources them.

| Agent | Adapter | Hook guidance |
| --- | --- | --- |
| Claude Code | [`adapters/claude-code`](adapters/claude-code/lockedin-claude) | [README](adapters/claude-code/README.md) |
| Codex CLI | [`adapters/codex`](adapters/codex/lockedin-codex) | [README](adapters/codex/README.md) |
| Pi | [`adapters/pi`](adapters/pi/lockedin-pi) | [README](adapters/pi/README.md) |
| OpenCode | [`adapters/opencode`](adapters/opencode/lockedin-opencode) | [README](adapters/opencode/README.md) |
| Gemini CLI | [`adapters/gemini`](adapters/gemini/lockedin-gemini) | [README](adapters/gemini/README.md) |
| Cursor | [`adapters/cursor`](adapters/cursor/lockedin-cursor) | [README](adapters/cursor/README.md) |

Tasks are keyed by the agent's native session id by default, or by
`LOCKEDIN_TASK_ID` when you want to bind a session to an existing commitment id.
An optional declaration at `$LOCKEDIN_HOME/tasks/<id>.task` supplies the body;
otherwise the adapter synthesizes a valid `Owner`/`Finish line`/`Next action`.
Activity is positive hook/plugin evidence only, never a session-file mtime.

## Tests

```sh
bash tests/run-tests.sh
```

The suite covers active-work silence, silent tripling to the cap, one Discord
notice per day, weak-only activity immunity, action/strong resets, held/done
cadence reset, the owner-gated ledger, notification dispatch, scan-failure
recording and audit surfacing, enrollment race recovery, the weekly audit,
and shell syntax plus `shellcheck` when installed. It also exercises the
shared coding-agent adapter contract for all six adapters, the Pi extension and
OpenCode plugin bridges, and an end-to-end adapter-driven LockedIn commitment.

## License

MIT. The commitment review design was extracted from firstmate's merged
commitment work (PR #4) and reworked into a standalone tool.
