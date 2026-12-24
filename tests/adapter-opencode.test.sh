#!/usr/bin/env bash
# OpenCode V2 plugin bridge: activity from documented plugin hooks and events,
# and reminder delivery through ctx.session.prompt().
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/lib.sh

new_fixture adapter-opencode
A=$ROOT/adapters/opencode/lockedin-opencode
EXT=$ROOT/adapters/opencode/index.js
mkdir -p "$FIXTURE/repo"

cat > "$FIXTURE/drive-oc.mjs" <<'JS'
import { pathToFileURL } from "node:url";
const mod = await import(pathToFileURL(process.env.EXT_PATH).href);
const sessionHooks = {};
const toolHooks = {};
const prompts = [];
const queue = [];
let waiter = null;
function push(event) {
  queue.push(event);
  if (waiter) { const wake = waiter; waiter = null; wake(); }
}
async function* subscribe({ signal }) {
  while (!signal?.aborted) {
    if (queue.length === 0) {
      await new Promise((resolve) => {
        waiter = resolve;
        signal?.addEventListener("abort", resolve, { once: true });
      });
    }
    if (signal?.aborted) return;
    while (queue.length) yield queue.shift();
  }
}
const ctx = {
  location: { directory: process.env.TEST_CWD },
  session: {
    hook: async (name, callback) => { sessionHooks[name] = callback; },
    prompt: async (input) => { prompts.push(input); },
  },
  tool: {
    hook: async (name, callback) => { toolHooks[name] = callback; },
  },
  event: { subscribe },
};
const cleanup = await mod.default.setup(ctx);
const action = process.argv[2];
const sid = process.env.TEST_SESSION_ID;
if (action === "prompt") {
  await sessionHooks.prompt({ sessionID: sid, prompt: { text: "hello" } });
} else if (action === "context") {
  await sessionHooks.context({ sessionID: sid });
} else if (action === "tool") {
  await toolHooks["execute.before"]({ sessionID: sid });
} else if (action === "idle") {
  push({ type: "session.idle", data: { sessionID: sid } });
  await new Promise((resolve) => setTimeout(resolve, 150));
} else if (action === "deleted") {
  push({ type: "session.deleted", data: { sessionID: sid } });
  await new Promise((resolve) => setTimeout(resolve, 150));
} else if (action === "poll") {
  await new Promise((resolve) => setTimeout(resolve, 300));
} else {
  throw new Error(`unknown action: ${action}`);
}
cleanup();
process.stdout.write(JSON.stringify(prompts) + "\n");
JS

export EXT_PATH=$EXT
export TEST_SESSION_ID=oc-sess-1
export TEST_CWD=$FIXTURE/repo
export LOCKEDIN_ADAPTER_POLL_MS=0

drive() { node "$FIXTURE/drive-oc.mjs" "$@"; }

out=$(drive prompt)
assert_eq '[]' "$out" "prompt hook should not deliver a reminder without a pending notification"
"$A" active "$TEST_SESSION_ID" || fail 'OpenCode prompt hook did not count as active work'
"$A" show "$TEST_SESSION_ID" | grep -Fxq 'state: in_flight' || fail 'OpenCode prompt hook did not map to in_flight'

drive context >/dev/null
"$A" active "$TEST_SESSION_ID" || fail 'OpenCode context hook did not count as active work'
drive tool >/dev/null
"$A" active "$TEST_SESSION_ID" || fail 'OpenCode tool hook did not count as active work'

drive idle >/dev/null
if "$A" active "$TEST_SESSION_ID"; then fail 'OpenCode session.idle did not clear activity'; fi
"$A" show "$TEST_SESSION_ID" | grep -Fxq 'state: queued' || fail 'OpenCode session.idle did not map to queued'

grep -Fq 'inbound-prompt' "$LOCKEDIN_HOME/adapters/opencode/deliveries.log" || fail 'OpenCode prompt hook did not record hashed delivery evidence'
! grep -Fq 'hello' "$LOCKEDIN_HOME/adapters/opencode/deliveries.log" || fail 'OpenCode delivery log leaked prompt text'

payload='lockedin review due: task=oc-sess-1 priority=2 - inspect current native activity and task evidence before continuing authorized work'
before_epoch=$FM_TEST_EPOCH
set_time $((FM_TEST_EPOCH + 1))
printf '%s\n' "$payload" | LOCKEDIN_NOTIFICATION_KEY=lockedin-review:oc-1 LOCKEDIN_NOTIFICATION_EPOCH="$FM_TEST_EPOCH" "$A" notify
[ "$("$A" delivery "$TEST_SESSION_ID" "$before_epoch")" = - ] || fail 'delivery probe saw an undelivered notification'
out=$(drive idle)
assert_contains "$out" "\"sessionID\":\"$TEST_SESSION_ID\"" "OpenCode plugin did not target the recorded session"
assert_contains "$out" "$payload" "OpenCode plugin did not deliver the pending reminder through ctx.session.prompt"
[ -z "$("$A" pending-tasks)" ] || fail 'OpenCode plugin did not consume the pending reminder'
digest=$("$A" delivery "$TEST_SESSION_ID" "$before_epoch")
[[ "$digest" =~ ^[a-f0-9]{64}$ ]] || fail "delivery probe did not digest the OpenCode delivery (got [$digest])"
grep -Fq 'plugin-opencode' "$LOCKEDIN_HOME/adapters/opencode/deliveries.log" || fail 'OpenCode plugin did not record delivery evidence'
! grep -Fq "$payload" "$LOCKEDIN_HOME/adapters/opencode/deliveries.log" || fail 'OpenCode delivery log leaked payload text'
assert_eq 600 "$(stat -c %a "$LOCKEDIN_HOME/adapters/opencode/deliveries.log")" 'OpenCode delivery log must be 0600'

# Polling delivers when no session.idle event fires.
payload2='lockedin review due: task=oc-sess-1 priority=2 - polled reminder'
printf '%s\n' "$payload2" | LOCKEDIN_NOTIFICATION_KEY=lockedin-review:oc-2 LOCKEDIN_NOTIFICATION_EPOCH="$FM_TEST_EPOCH" "$A" notify
out=$(LOCKEDIN_ADAPTER_POLL_MS=50 node "$FIXTURE/drive-oc.mjs" poll)
assert_contains "$out" "$payload2" "OpenCode plugin polling did not deliver the pending reminder"
[ -z "$("$A" pending-tasks)" ] || fail 'OpenCode plugin polling did not consume the pending reminder'

drive deleted >/dev/null
"$A" show "$TEST_SESSION_ID" | grep -Fxq 'state: done' || fail 'OpenCode session.deleted did not map to done'

pass 'OpenCode plugin adapter'
