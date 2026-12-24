#!/usr/bin/env bash
# Pi extension bridge: activity from Pi lifecycle events and reminder delivery via
# pi.sendUserMessage().
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/lib.sh

new_fixture adapter-pi
A=$ROOT/adapters/pi/lockedin-pi
EXT=$ROOT/adapters/pi/index.js
mkdir -p "$FIXTURE/repo"

cat > "$FIXTURE/drive-pi.mjs" <<'JS'
import { pathToFileURL } from "node:url";
const mod = await import(pathToFileURL(process.env.EXT_PATH).href);
const handlers = {};
const sent = [];
const pi = {
  on(name, fn) { handlers[name] = fn; },
  sendUserMessage(text, opts) { sent.push({ text, opts: opts ?? null }); },
};
mod.default(pi);
const ctx = {
  sessionManager: { getSessionId: () => process.env.TEST_SESSION_ID, getCwd: () => process.env.TEST_CWD },
  cwd: process.env.TEST_CWD,
  isIdle: () => process.env.TEST_IDLE !== "0",
};
const action = process.argv[2];
if (action === "session_start") await handlers.session_start({ reason: "startup" }, ctx);
else if (action === "input") await handlers.input({ text: process.argv[3] || "", source: "interactive" }, ctx);
else if (action === "before_agent_start") await handlers.before_agent_start({}, ctx);
else if (action === "tool_start") await handlers.tool_execution_start({}, ctx);
else if (action === "settle") await handlers.agent_settled({}, ctx);
else if (action === "shutdown") await handlers.session_shutdown({ reason: "quit" }, ctx);
else throw new Error(`unknown action: ${action}`);
process.stdout.write(JSON.stringify(sent) + "\n");
JS

export EXT_PATH=$EXT
export TEST_SESSION_ID=pi-sess-1
export TEST_CWD=$FIXTURE/repo
export TEST_IDLE=1
export LOCKEDIN_ADAPTER_POLL_MS=0

drive() { node "$FIXTURE/drive-pi.mjs" "$@"; }

out=$(drive session_start)
assert_eq '[]' "$out" "session_start should not inject a message without a pending reminder"
if "$A" active "$TEST_SESSION_ID"; then fail 'session_start must not count as active work'; fi
"$A" show "$TEST_SESSION_ID" | grep -Fxq 'state: queued' || fail 'session_start did not create an idle task'

out=$(drive input 'hello')
assert_eq '[]' "$out" "input should not inject a message without a pending reminder"
"$A" active "$TEST_SESSION_ID" || fail 'Pi input did not count as active work'
drive tool_start >/dev/null
"$A" active "$TEST_SESSION_ID" || fail 'Pi tool_execution_start did not count as active work'
drive before_agent_start >/dev/null
"$A" active "$TEST_SESSION_ID" || fail 'Pi before_agent_start did not count as active work'

drive settle >/dev/null
if "$A" active "$TEST_SESSION_ID"; then fail 'Pi agent_settled did not clear activity'; fi
"$A" show "$TEST_SESSION_ID" | grep -Fxq 'state: queued' || fail 'Pi agent_settled did not map to queued'

grep -Fq 'inbound-input' "$LOCKEDIN_HOME/adapters/pi/deliveries.log" || fail 'Pi input did not record hashed delivery evidence'
! grep -Fq 'hello' "$LOCKEDIN_HOME/adapters/pi/deliveries.log" || fail 'Pi delivery log leaked prompt text'

payload='lockedin review due: task=pi-sess-1 priority=2 - inspect current native activity and task evidence before continuing authorized work'
before_epoch=$FM_TEST_EPOCH
set_time $((FM_TEST_EPOCH + 1))
printf '%s\n' "$payload" | LOCKEDIN_NOTIFICATION_KEY=lockedin-review:pi-1 LOCKEDIN_NOTIFICATION_EPOCH="$FM_TEST_EPOCH" "$A" notify
[ "$("$A" delivery "$TEST_SESSION_ID" "$before_epoch")" = - ] || fail 'delivery probe saw an undelivered notification'
out=$(drive settle)
assert_contains "$out" "$payload" "Pi extension did not send the pending reminder through pi.sendUserMessage"
assert_contains "$out" '"opts":null' "idle sendUserMessage should not pass delivery options"
[ -z "$("$A" pending-tasks)" ] || fail 'Pi extension did not consume the pending reminder'
digest=$("$A" delivery "$TEST_SESSION_ID" "$before_epoch")
[[ "$digest" =~ ^[a-f0-9]{64}$ ]] || fail "delivery probe did not digest the Pi delivery (got [$digest])"
! grep -Fq "$payload" "$LOCKEDIN_HOME/adapters/pi/deliveries.log" || fail 'Pi delivery log leaked payload text'
assert_eq 600 "$(stat -c %a "$LOCKEDIN_HOME/adapters/pi/deliveries.log")" 'Pi delivery log must be 0600'

# While the agent is streaming the extension queues the reminder as a follow-up.
payload2='lockedin review due: task=pi-sess-1 priority=2 - second reminder'
printf '%s\n' "$payload2" | LOCKEDIN_NOTIFICATION_KEY=lockedin-review:pi-2 LOCKEDIN_NOTIFICATION_EPOCH="$FM_TEST_EPOCH" "$A" notify
out=$(TEST_IDLE=0 node "$FIXTURE/drive-pi.mjs" settle)
assert_contains "$out" "$payload2" "Pi extension did not deliver the second pending reminder"
assert_contains "$out" '"deliverAs":"followUp"' "streaming delivery did not use the followUp delivery mode"

drive shutdown >/dev/null
"$A" show "$TEST_SESSION_ID" | grep -Fxq 'state: done' || fail 'Pi session_shutdown did not map to done'

pass 'Pi extension adapter'
