# Optional firstmate adapter

These scripts let a firstmate home drive LockedIn without putting any firstmate
concept in the LockedIn core. They are ordinary executables; LockedIn only runs
them because the operator configures them.

| script | config key | purpose |
| --- | --- | --- |
| `lockedin-source` | `task_source=command:...` | reads a firstmate task through `tasks-axi show` |
| `lockedin-activity` | `activity_probe=command:...` | treats a provably working crew as active (silent) |
| `lockedin-delivery` | `delivery_probe=command:...` | digests inbox messages naming the task after the last reminder |
| `lockedin-notify` | `notify_command=...` | appends a firstmate check wake when `dispatch` delivers a row |

Example `$LOCKEDIN_HOME/config/lockedin.conf`:

```sh
FIRSTMATE_HOME=/home/me/firstmate
task_source=command:/opt/LockedIn/adapters/firstmate/lockedin-source
activity_probe=command:/opt/LockedIn/adapters/firstmate/lockedin-activity
delivery_probe=command:/opt/LockedIn/adapters/firstmate/lockedin-delivery
notify_command=/opt/LockedIn/adapters/firstmate/lockedin-notify
```

Environment read by the adapters:

- `FIRSTMATE_HOME`: the firstmate checkout (required).
- `FIRSTMATE_DATA`: backlog data directory (default `$FIRSTMATE_HOME/data`).
- `FIRSTMATE_STATE`: firstmate state directory (default `$FIRSTMATE_HOME/state`).
- `FIRSTMATE_TASKS_AXI`: `tasks-axi` executable (default on `PATH`).
- `FIRSTMATE_BACKLOG_FILE`: optional `--file` argument for a markdown backlog.
- `FIRSTMATE_CREW_STATE`: crew-state executable (default
  `$FIRSTMATE_HOME/bin/fm-crew-state.sh`).

Keep LockedIn's own state separate from firstmate's: set `LOCKEDIN_HOME` (and
optionally `LOCKEDIN_STATE`/`LOCKEDIN_DATA`) to a LockedIn-owned directory. The
adapters read firstmate; they never write to it except `lockedin-notify`, which
appends to the configured firstmate wake queue through firstmate's own library.
