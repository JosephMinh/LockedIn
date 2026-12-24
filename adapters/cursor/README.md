# Cursor adapter

`lockedin-cursor` implements LockedIn's `task_source`, `activity_probe`,
`delivery_probe`, and `notify_command` contract using Cursor's documented
`hooks.json` command hooks.

Source checked: the official Cursor hooks reference at
<https://cursor.com/docs/agent/hooks> (`hooks.json` schema version `1`, user
`~/.cursor/hooks.json`, project `.cursor/hooks.json`).

## Native surface used

- Hook input: JSON on stdin with `conversation_id`, `generation_id`,
  `hook_event_name`, `workspace_roots`, and (for tool hooks) `cwd`. The adapter
  reads `conversation_id` (or `session_id` on `sessionStart`) and the first
  `workspace_roots` path.
- Activity evidence: `beforeSubmitPrompt`, `preToolUse`, `postToolUse`,
  `postToolUseFailure`, `afterFileEdit`, and `afterAgentResponse` mark the
  session active. `sessionStart` and `stop` mark it idle. `sessionEnd` marks it
  ended.
- Delivery evidence: hashed `beforeSubmitPrompt` prompt arrival, and each queued
  reminder actually returned to Cursor.
- Notification delivery: `stop` returns `{"followup_message":"..."}` so Cursor
  auto-submits the reminder as the next user message. `sessionStart` and
  `postToolUse` return `{"additional_context":"..."}`. `preToolUse` always
  returns `{"permission":"allow"}` (a permission hook must always return valid
  JSON) and `beforeSubmitPrompt` returns `{"continue":true}`.

## Configure Cursor

Add this to `~/.cursor/hooks.json` or `<project>/.cursor/hooks.json`. Replace
`/opt/LockedIn` with the absolute checkout path.

```json
{
  "version": 1,
  "hooks": {
    "sessionStart": [
      {"command": "/opt/LockedIn/adapters/cursor/lockedin-cursor hook sessionStart"}
    ],
    "beforeSubmitPrompt": [
      {"command": "/opt/LockedIn/adapters/cursor/lockedin-cursor hook beforeSubmitPrompt"}
    ],
    "preToolUse": [
      {"command": "/opt/LockedIn/adapters/cursor/lockedin-cursor hook preToolUse"}
    ],
    "postToolUse": [
      {"command": "/opt/LockedIn/adapters/cursor/lockedin-cursor hook postToolUse"}
    ],
    "postToolUseFailure": [
      {"command": "/opt/LockedIn/adapters/cursor/lockedin-cursor hook postToolUseFailure"}
    ],
    "afterFileEdit": [
      {"command": "/opt/LockedIn/adapters/cursor/lockedin-cursor hook afterFileEdit"}
    ],
    "afterAgentResponse": [
      {"command": "/opt/LockedIn/adapters/cursor/lockedin-cursor hook afterAgentResponse"}
    ],
    "stop": [
      {"command": "/opt/LockedIn/adapters/cursor/lockedin-cursor hook stop", "loop_limit": 10}
    ],
    "sessionEnd": [
      {"command": "/opt/LockedIn/adapters/cursor/lockedin-cursor hook sessionEnd"}
    ]
  }
}
```

## Configure LockedIn

```sh
task_source=command:/opt/LockedIn/adapters/cursor/lockedin-cursor
activity_probe=command:/opt/LockedIn/adapters/cursor/lockedin-cursor
delivery_probe=command:/opt/LockedIn/adapters/cursor/lockedin-cursor
notify_command=/opt/LockedIn/adapters/cursor/lockedin-cursor notify
```

The task id defaults to Cursor's `conversation_id`. Export `LOCKEDIN_TASK_ID=<id>`
in the workspace environment to bind the session to a specific commitment, and
optionally place a declaration at `$LOCKEDIN_HOME/tasks/<id>.task`. See
[`../common/README.md`](../common/README.md) for the shared contract, state
layout, and positive-evidence rules.
