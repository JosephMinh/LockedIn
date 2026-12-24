# Project agent memory

LockedIn is a standalone bash tool that reviews enrolled commitments, emits
evidence-backed reminders with a 24-hour cap, and runs a weekly audit. It must
never depend on firstmate, Pi, or any one agent harness in its core.

## Layout

- `bin/lockedin` - CLI entrypoint; sources every module in `lib/` and dispatches.
- `lib/lockedin-common.sh` - locations, config loading, hashing, time, private files.
- `lib/lockedin-lock.sh` - directory locks with stale-owner recovery.
- `lib/lockedin-queue.sh` - durable notification queue, acknowledgement receipts.
- `lib/lockedin-ledger.sh` - owner token, append-only enrollment ledger, acceptance.
- `lib/lockedin-source.sh` - task-source protocol, record parsing, evidence snapshots.
- `lib/lockedin-reminder.sh` - cadence state, decision logs, cap notice, pruning.
- `lib/lockedin-scan.sh` - scan/needed/ready/report-failure.
- `lib/lockedin-audit.sh` - weekly audit and findings.
- `lib/lockedin-intake.sh` - owner-gated accept/enroll/cancel/revoke.
- `adapters/common/lockedin-adapter` - shared contract/state helper for the coding-agent adapters.
- `adapters/{claude-code,codex,pi,opencode,gemini,cursor}/` - optional, operator-configured coding-agent adapters (Pi and OpenCode include the extension/plugin glue). The core never sources them.
- `adapters/firstmate/` - optional, operator-configured firstmate bridge. The core never sources it.
- `docs/interface.md` - the stable CLI, record, ledger, queue, and adapter contract.

## Commands

- Tests: `bash tests/run-tests.sh` (each `tests/*.test.sh` runs standalone).
- Syntax and lint: `bash tests/syntax.test.sh` (runs `shellcheck --severity=warning` when installed).
- Quick smoke: `HOME=$(mktemp -d) bin/lockedin paths` then `bin/lockedin init`.

## Conventions and sharp edges

- Keep the core bash 3.2-compatible: no associative arrays, no `mapfile` dependency.
- State directories are 0700 and every state file is 0600; refuse symlinks.
  The config is 0600 too because it can hold a Discord webhook.
- A nonzero `scan` records one failure episode (marker, failure log, queued
  notice) and the weekly audit surfaces it; a successful scan clears it.
- Ledger, queue, and acceptance mutations hold their lock and use atomic rename.
- Evidence tiers are the product: weak activity (status lines, progress/heartbeat
  markers, mtimes, body edits) must never move a cadence. Back-off happens only
  when a reminder fires, never per scan.
- Cross-module globals (`LK_STATE`, `CS_*`, `LK_ACC_*`) are intentional; shellcheck
  analyzes one file at a time, so annotate genuinely shared values with a targeted
  `# shellcheck disable=SC2034` instead of disabling whole files.
- Tests drive a fake clock by putting a `date` stub first on `PATH`; they never
  contact Discord (the sender is a stub). Adapter tests (`tests/adapter-*.test.sh`)
  exercise the executables and the Pi/OpenCode Node bridges against isolated
  `LOCKEDIN_HOME` fixtures.
- The repository is public (https://github.com/JosephMinh/LockedIn). Work on a branch, open a PR, never push to main.

## Maintaining this file

Keep this file for knowledge useful to almost every future agent session in this project.
Do not repeat what the codebase already shows; point to the authoritative file or command instead.
Prefer rewriting or pruning existing entries over appending new ones.
When updating this file, preserve this bar for all agents and keep entries concise.
