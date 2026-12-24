# Shared coding-agent adapter helper

`lockedin-adapter` is the one shared helper sourced by every
`adapters/<agent>/lockedin-<agent>` executable. It implements LockedIn's
documented adapter contract ([docs/interface.md](../../docs/interface.md)) and
keeps every agent-specific detail out of `lib/` and `bin/`.

## Contract mapping

| LockedIn configuration | Command invoked | Behaviour |
| --- | --- | --- |
| `task_source=command:...` | `lockedin-<agent> show <id>` | prints a task record v1 |
| (optional task source) | `lockedin-<agent> snapshot` | prints a structural digest of tracked tasks and declarations |
| `activity_probe=command:...` | `lockedin-<agent> active <id>` | exits 0 only on positive evidence of active work |
| `delivery_probe=command:...` | `lockedin-<agent> delivery <id> <last-reminder-epoch>` | prints a sha256 digest of delivery evidence after `<last>`, or `-` |
| `notify_command=...` | `lockedin-<agent> notify` | queues the payload from stdin for delivery through the agent's hook surface |
| native hook/plugin | `lockedin-<agent> hook ...` | records activity state, hashed inbound prompt evidence, and drains a queued reminder into the agent |
| internal bridge helpers | `session`, `pending-tasks`, `pending-claim`, `pending-ack`, `pending-release` | used by the Pi extension and OpenCode plugin (and tests) |

The actual executable path replaces `/opt/LockedIn` in the examples:

```sh
task_source=command:/opt/LockedIn/adapters/<agent>/lockedin-<agent>
activity_probe=command:/opt/LockedIn/adapters/<agent>/lockedin-<agent>
delivery_probe=command:/opt/LockedIn/adapters/<agent>/lockedin-<agent>
notify_command=/opt/LockedIn/adapters/<agent>/lockedin-<agent> notify
```

`notify_command` needs the trailing `notify` argument because `lockedin dispatch`
runs the configured command with no extra arguments.

## Task identity and declarations

- A task's default id is the agent's native session id from the hook JSON:
  `session_id` for Claude Code, Codex CLI, and Gemini CLI;
  `conversation_id` (or `session_id`) for Cursor; `sessionManager.getSessionId()`
  for Pi; the hook's `sessionID` for OpenCode.
- Setting `LOCKEDIN_TASK_ID` in the agent process environment binds every hook
  from that session to that commitment id instead. The native session id is
  still recorded and exposed as `spawn:` when it differs from the task id.
- `$LOCKEDIN_HOME/tasks/<id>.task` is an optional task record v1 declaration.
  Declared `state`, `held`, `blocked`, `priority`, `created`, `blocked_by`,
  `repo`, and `body` win over native defaults. Without it, `show` synthesizes a
  valid record whose body declares `Owner`, `Finish line`, and `Next action` so
  the task can be accepted and enrolled immediately.
- State maps to the record as: `active` -> `in_flight`, `idle`/`SessionStart` ->
  `queued`, `SessionEnd`/`session_shutdown`/`session.deleted` -> `done` (a
  declaration can override any of these).

## Positive evidence only

- `active <id>` exits 0 only when a real native hook or plugin event wrote
  `state=active` and the marker is younger than `LOCKEDIN_ADAPTER_ACTIVE_TTL`
  (default `900` seconds). `Stop`, `AfterAgent`, `agent_settled`, `session.idle`,
  and equivalent native idle events clear it; `SessionEnd` / `session_shutdown`
  mark the session ended. Session-file mtimes, transcript bodies, and status
  lines are never read as activity.
- `delivery <id> <last>` digests rows in the per-adapter delivery log whose
  epoch is strictly greater than `<last>`. Rows contain only the epoch, task id,
  delivery channel, key, and a sha256; prompt and payload text are never stored.
  Inbound prompt hook events and actually injected reminders both produce rows.
- `notify` only queues a private pending file and exits 0 after it is atomically
  written. Delivery evidence is recorded only when a native hook/plugin actually
  injects the reminder into the agent.
- Every state directory is mode 0700, every file 0600, and symlinked state paths
  are refused.
- `snapshot` hashes task/session structure and declaration structure only (not
  body text, timestamps of scans, or file mtimes), so a stable idle or stable
  active session does not churn the digest.

## State layout

```
$LOCKEDIN_ADAPTER_HOME/<agent>/          # default $LOCKEDIN_HOME/adapters/<agent>
  tasks/<task-id>/state                  # version=1 hook state, 0600
  pending/<task-id>/*.msg                # queued notifications awaiting delivery
  claimed/<task-id>/*.msg                # notifications currently claimed by a bridge
  deliveries.log                         # TSV: at, id, via, key, sha256
```

## Environment

- `LOCKEDIN_HOME`: default `${XDG_STATE_HOME:-$HOME/.local/state}/lockedin`.
- `LOCKEDIN_TASKS`: task declaration directory, default `$LOCKEDIN_HOME/tasks`.
- `LOCKEDIN_ADAPTER_HOME`: adapter state root, default `$LOCKEDIN_HOME/adapters`.
- `LOCKEDIN_TASK_ID`: optional binding from the native session to a commitment id.
- `LOCKEDIN_ADAPTER_ACTIVE_TTL`: seconds an active marker stays fresh (default 900).
- `LOCKEDIN_ADAPTER_POLL_MS`: polling interval for the Pi/OpenCode bridges
  (default 2000; `0` disables polling).
- `LOCKEDIN_PI_ADAPTER` / `LOCKEDIN_OPENCODE_ADAPTER`: optional explicit path to
  the adapter executable used by the bridge.
