# Claude Code adapter

`lockedin-claude` implements LockedIn's `task_source`, `activity_probe`,
`delivery_probe`, and `notify_command` contract using Claude Code's documented
hook events.

Sources checked (Claude Code 2.1.357): the official hooks reference at
<https://code.claude.com/docs/en/hooks> (also served at
<https://docs.claude.com/en/docs/claude-code/hooks>) and the installed
`claude --help` / `claude agents --help`.

## Native surface used

- Hook input: JSON on stdin with `session_id`, `cwd`, and `hook_event_name`.
- Activity evidence: `UserPromptSubmit`, `PreToolUse`, `PostToolUse`,
  `PostToolUseFailure` mark the session active. `Stop` and `SessionStart` mark it
  idle. `SessionEnd` marks it ended. No transcript mtime or body text is used.
- Delivery evidence: hashed `UserPromptSubmit` prompt arrival, and each queued
  reminder actually returned as `hookSpecificOutput.additionalContext`.
- Notification delivery: `Stop`, `SessionStart`, `UserPromptSubmit`,
  `PreToolUse`, and `PostToolUse` can return
  `hookSpecificOutput.additionalContext`; `Stop` uses it to give Claude one more
  instruction before stopping. A reminder queued while an interactive session is
  idle is injected on the next hook point (normally the next prompt).

## Configure Claude Code

Add these entries to `~/.claude/settings.json` (or `.claude/settings.json` for a
project). Replace `/opt/LockedIn` with the absolute checkout path.

```json
{
  "hooks": {
    "SessionStart": [
      {"hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/claude-code/lockedin-claude hook SessionStart"}]}
    ],
    "UserPromptSubmit": [
      {"hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/claude-code/lockedin-claude hook UserPromptSubmit"}]}
    ],
    "PreToolUse": [
      {"matcher": "", "hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/claude-code/lockedin-claude hook PreToolUse"}]}
    ],
    "PostToolUse": [
      {"matcher": "", "hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/claude-code/lockedin-claude hook PostToolUse"}]}
    ],
    "PostToolUseFailure": [
      {"matcher": "", "hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/claude-code/lockedin-claude hook PostToolUseFailure"}]}
    ],
    "Stop": [
      {"hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/claude-code/lockedin-claude hook Stop"}]}
    ],
    "SessionEnd": [
      {"hooks": [{"type": "command", "command": "/opt/LockedIn/adapters/claude-code/lockedin-claude hook SessionEnd"}]}
    ]
  }
}
```

## Configure LockedIn

```sh
task_source=command:/opt/LockedIn/adapters/claude-code/lockedin-claude
activity_probe=command:/opt/LockedIn/adapters/claude-code/lockedin-claude
delivery_probe=command:/opt/LockedIn/adapters/claude-code/lockedin-claude
notify_command=/opt/LockedIn/adapters/claude-code/lockedin-claude notify
```

The task id defaults to Claude's `session_id`. Export `LOCKEDIN_TASK_ID=<id>`
before launching `claude` to bind the session to a specific commitment, and
optionally place a declaration at `$LOCKEDIN_HOME/tasks/<id>.task`. See
[`../common/README.md`](../common/README.md) for the shared contract, state
layout, and positive-evidence rules.
