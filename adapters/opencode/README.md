# OpenCode adapter

This directory contains two files:

- `lockedin-opencode` - the adapter executable implementing LockedIn's
  `task_source`, `activity_probe`, `delivery_probe`, `notify_command`, and hook
  bridge.
- `index.js` - a dependency-free OpenCode V2 server plugin that forwards
  OpenCode's documented plugin hooks and event stream to `lockedin-opencode`, and
  delivers queued reminders with `ctx.session.prompt()`.

Sources checked (OpenCode 1.18.34): the official plugin docs at
<https://opencode.ai/docs/build/plugins/>,
<https://opencode.ai/docs/build/plugins/server/>, and
<https://opencode.ai/docs/build/plugins/migrate-v1/>. This is the V2 plugin API
(`setup(ctx)` default export with an `id`); V1 plugin hooks do not run in V2.

## Native surface used

- Plugin hooks: `ctx.session.hook("prompt", ...)`,
  `ctx.session.hook("context", ...)`, `ctx.tool.hook("execute.before", ...)`,
  and `ctx.tool.hook("execute.after", ...)`.
- Event stream: `ctx.event.subscribe({ types: [...] })` for `session.created`,
  `session.idle`, `session.deleted`, `session.archived`,
  `session.execution.started`, `session.execution.succeeded`,
  `session.execution.failed`, and `session.execution.interrupted`.
- Activity evidence: prompt, context, and tool hooks plus
  `session.execution.started` mark the session active. `session.created`,
  `session.idle`, and `session.execution.succeeded|failed|interrupted` mark it
  idle. `session.deleted` and `session.archived` mark it ended.
- Notification delivery: on each `session.idle` (and on an interval, default
  2000 ms, `LOCKEDIN_ADAPTER_POLL_MS`) the plugin claims a queued reminder and
  sends it with `ctx.session.prompt({ sessionID, text })`. It resolves the task's
  native session id through the adapter's recorded state (or uses the task id
  when they are the same). Delivery is recorded only after the prompt resolves.
- Delivery evidence also includes a sha256 of each real prompt hook text (the
  prompt text itself is never stored).

## Install the plugin

Add this directory to `~/.config/opencode/opencode.jsonc` (configured local
paths must be directories; OpenCode loads `index.js` as the server part):

```json
{
  "plugins": ["/opt/LockedIn/adapters/opencode"]
}
```

Alternatively symlink/copy the whole directory to
`~/.config/opencode/plugins/lockedin/`. If the plugin and adapter are separated,
set `LOCKEDIN_OPENCODE_ADAPTER=/absolute/path/to/lockedin-opencode`.

## Configure LockedIn

```sh
task_source=command:/opt/LockedIn/adapters/opencode/lockedin-opencode
activity_probe=command:/opt/LockedIn/adapters/opencode/lockedin-opencode
delivery_probe=command:/opt/LockedIn/adapters/opencode/lockedin-opencode
notify_command=/opt/LockedIn/adapters/opencode/lockedin-opencode notify
```

The task id defaults to OpenCode's session id. Export `LOCKEDIN_TASK_ID=<id>`
in the OpenCode server environment to bind sessions to a specific commitment,
and optionally place a declaration at `$LOCKEDIN_HOME/tasks/<id>.task`. When
`LOCKEDIN_TASK_ID` is used, the plugin resolves the native session id from the
adapter state before calling `ctx.session.prompt()`. See
[`../common/README.md`](../common/README.md) for the shared contract, state
layout, and positive-evidence rules.

Tests: `bash tests/adapter-opencode.test.sh`.
