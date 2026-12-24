# Pi adapter

This directory contains two files:

- `lockedin-pi` - the adapter executable implementing LockedIn's `task_source`,
  `activity_probe`, `delivery_probe`, `notify_command`, and hook bridge.
- `index.js` - a dependency-free Pi extension that forwards Pi's documented
  extension events to `lockedin-pi` and delivers queued reminders with
  `pi.sendUserMessage()`.

Sources checked (Pi 1.10.0): the installed Pi extension documentation
(`@earendil-works/pi-coding-agent/docs/extensions.md`) and the Pi repository
<https://github.com/earendil-works/pi>.

## Native surface used

- Extension events: `session_start`, `input`, `before_agent_start`,
  `agent_start`, `tool_execution_start`, `tool_execution_end`,
  `agent_settled`, `session_shutdown`.
- Session id: `ctx.sessionManager.getSessionId()`; working directory:
  `ctx.sessionManager.getCwd()`.
- Activity evidence: `input`, `before_agent_start`, `agent_start`,
  `tool_execution_start`, and `tool_execution_end` mark the session active.
  `agent_settled` marks it idle. `session_shutdown` marks it ended.
- Notification delivery: the extension polls for queued reminders (default every
  2000 ms, `LOCKEDIN_ADAPTER_POLL_MS`) and also checks at `agent_settled`. When
  Pi is idle it calls `pi.sendUserMessage(payload)`; while streaming it uses
  `pi.sendUserMessage(payload, { deliverAs: "followUp" })`. Delivery is recorded
  only after `pi.sendUserMessage()` succeeds.
- Delivery evidence also includes a sha256 of each real `input` prompt (the
  prompt text itself is never stored).

## Install the extension

Either reference this directory from `~/.pi/agent/settings.json`:

```json
{
  "extensions": ["/opt/LockedIn/adapters/pi"]
}
```

or copy/symlink this whole directory (keeping `index.js` and `lockedin-pi`
together) to `~/.pi/agent/extensions/lockedin/`. If the files are moved apart,
set `LOCKEDIN_PI_ADAPTER=/absolute/path/to/lockedin-pi`.

`index.js` is a plain JavaScript extension with no package dependencies.

## Configure LockedIn

```sh
task_source=command:/opt/LockedIn/adapters/pi/lockedin-pi
activity_probe=command:/opt/LockedIn/adapters/pi/lockedin-pi
delivery_probe=command:/opt/LockedIn/adapters/pi/lockedin-pi
notify_command=/opt/LockedIn/adapters/pi/lockedin-pi notify
```

The task id defaults to Pi's session id. Export `LOCKEDIN_TASK_ID=<id>` before
launching `pi` to bind the session to a specific commitment, and optionally
place a declaration at `$LOCKEDIN_HOME/tasks/<id>.task`. See
[`../common/README.md`](../common/README.md) for the shared contract, state
layout, and positive-evidence rules.

Tests: `bash tests/adapter-pi.test.sh`.
