# Codex CLI adapter

`lockedin-codex` implements LockedIn's `task_source`, `activity_probe`,
`delivery_probe`, and `notify_command` contract using Codex CLI's documented
lifecycle hooks.

Sources checked (codex-cli 0.180.0): the official Codex hooks guide at
<https://developers.openai.com/codex/hooks> (also
<https://learn.chatgpt.com/docs/hooks>) and the config reference at
<https://developers.openai.com/codex/config-reference>.

## Native surface used

- Hook input: JSON on stdin with `session_id`, `cwd`, and `hook_event_name`.
- Activity evidence: `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, and
  `PreModelRequest` mark the session active. `SessionStart`, `Stop`, and
  `Interrupt` mark it idle. `SessionEnd` marks it ended.
- Delivery evidence: hashed `UserPromptSubmit` prompt arrival, and each queued
  reminder actually returned to Codex.
- Notification delivery: `Stop` returns
  `{"decision":"block","reason":"..."}`; Codex turns that into a continuation
  prompt. `SessionStart`, `UserPromptSubmit`, `PreToolUse`, and `PostToolUse`
  return `hookSpecificOutput.additionalContext` so a reminder queued while idle
  is delivered at the next hook point.
- Hooks are enabled by default (`features.hooks`); non-managed hooks must be
  reviewed and trusted with `/hooks` before Codex runs them.

## Configure Codex

Add these entries to `$CODEX_HOME/hooks.json` (default `~/.codex/hooks.json`) or
inline `[hooks]` in `config.toml`. Replace `/opt/LockedIn` with the absolute
checkout path.

```json
{
  "hooks": {
    "SessionStart": [
      {"matcher": "startup|resume|clear|compact|fork", "hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/codex/lockedin-codex hook SessionStart"}]}
    ],
    "UserPromptSubmit": [
      {"hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/codex/lockedin-codex hook UserPromptSubmit"}]}
    ],
    "PreToolUse": [
      {"matcher": "", "hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/codex/lockedin-codex hook PreToolUse"}]}
    ],
    "PostToolUse": [
      {"matcher": "", "hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/codex/lockedin-codex hook PostToolUse"}]}
    ],
    "PreModelRequest": [
      {"hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/codex/lockedin-codex hook PreModelRequest"}]}
    ],
    "Stop": [
      {"hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/codex/lockedin-codex hook Stop"}]}
    ],
    "Interrupt": [
      {"hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/codex/lockedin-codex hook Interrupt"}]}
    ],
    "SessionEnd": [
      {"hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/codex/lockedin-codex hook SessionEnd"}]}
    ]
  }
}
```

## Configure LockedIn

```sh
task_source=command:/opt/LockedIn/adapters/codex/lockedin-codex
activity_probe=command:/opt/LockedIn/adapters/codex/lockedin-codex
delivery_probe=command:/opt/LockedIn/adapters/codex/lockedin-codex
notify_command=/opt/LockedIn/adapters/codex/lockedin-codex notify
```

The task id defaults to Codex's `session_id`. Export `LOCKEDIN_TASK_ID=<id>`
before launching `codex` to bind the session to a specific commitment, and
optionally place a declaration at `$LOCKEDIN_HOME/tasks/<id>.task`. See
[`../common/README.md`](../common/README.md) for the shared contract, state
layout, and positive-evidence rules.
