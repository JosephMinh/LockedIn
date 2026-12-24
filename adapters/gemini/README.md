# Gemini CLI adapter

`lockedin-gemini` implements LockedIn's `task_source`, `activity_probe`,
`delivery_probe`, and `notify_command` contract using Gemini CLI's documented
hook system.

Sources checked (Gemini CLI 0.49.0): the official hooks overview at
<https://geminicli.com/docs/hooks/> and the hooks reference at
<https://geminicli.com/docs/hooks/reference>.

## Native surface used

- Hook input: JSON on stdin with `session_id`, `cwd`, `hook_event_name`, and
  `timestamp`.
- Activity evidence: `BeforeAgent`, `BeforeModel`, `BeforeTool`, and `AfterTool`
  mark the session active. `SessionStart` and `AfterAgent` mark it idle.
  `SessionEnd` marks it ended.
- Delivery evidence: hashed `BeforeAgent` prompt arrival, and each queued
  reminder actually returned to Gemini.
- Notification delivery: `BeforeAgent` and `AfterTool` return
  `hookSpecificOutput.additionalContext`; `SessionStart` returns it for the
  first turn. `AfterAgent` returns `{"decision":"deny","reason":"..."}`, which
  Gemini CLI turns into a retry prompt. A reminder queued while the CLI is idle
  is delivered at the next hook point.

## Configure Gemini CLI

Add these entries to `~/.gemini/settings.json` or `.gemini/settings.json`.
Replace `/opt/LockedIn` with the absolute checkout path.

```json
{
  "hooks": {
    "SessionStart": [
      {"hooks": [{"name": "lockedin", "type": "command", "command": "/opt/LockedIn/adapters/gemini/lockedin-gemini hook SessionStart", "timeout": 10000}]}
    ],
    "BeforeAgent": [
      {"hooks": [{"name": "lockedin", "type": "command", "command": "/opt/LockedIn/adapters/gemini/lockedin-gemini hook BeforeAgent", "timeout": 10000}]}
    ],
    "BeforeModel": [
      {"hooks": [{"name": "lockedin", "type": "command", "command": "/opt/LockedIn/adapters/gemini/lockedin-gemini hook BeforeModel", "timeout": 10000}]}
    ],
    "BeforeTool": [
      {"matcher": "", "hooks": [{"name": "lockedin", "type": "command", "command": "/opt/LockedIn/adapters/gemini/lockedin-gemini hook BeforeTool", "timeout": 10000}]}
    ],
    "AfterTool": [
      {"matcher": "", "hooks": [{"name": "lockedin", "type": "command", "command": "/opt/LockedIn/adapters/gemini/lockedin-gemini hook AfterTool", "timeout": 10000}]}
    ],
    "AfterAgent": [
      {"hooks": [{"name": "lockedin", "type": "command", "command": "/opt/LockedIn/adapters/gemini/lockedin-gemini hook AfterAgent", "timeout": 10000}]}
    ],
    "SessionEnd": [
      {"hooks": [{"name": "lockedin", "type": "command", "command": "/opt/LockedIn/adapters/gemini/lockedin-gemini hook SessionEnd", "timeout": 10000}]}
    ]
  }
}
```

## Configure LockedIn

```sh
task_source=command:/opt/LockedIn/adapters/gemini/lockedin-gemini
activity_probe=command:/opt/LockedIn/adapters/gemini/lockedin-gemini
delivery_probe=command:/opt/LockedIn/adapters/gemini/lockedin-gemini
notify_command=/opt/LockedIn/adapters/gemini/lockedin-gemini notify
```

The task id defaults to Gemini's `session_id`. Export `LOCKEDIN_TASK_ID=<id>`
before launching `gemini` to bind the session to a specific commitment, and
optionally place a declaration at `$LOCKEDIN_HOME/tasks/<id>.task`. See
[`../common/README.md`](../common/README.md) for the shared contract, state
layout, and positive-evidence rules.
