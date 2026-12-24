// LockedIn Pi extension.
//
// Load from ~/.pi/agent/extensions/lockedin/ (index.js + lockedin-pi) or with:
//   "extensions": ["/opt/LockedIn/adapters/pi"]
//
// The extension only bridges Pi's documented extension events to the shared
// adapter executable. That executable owns all state (0700/0600, no symlinks)
// and all LockedIn contract behavior. Positive activity evidence is a real Pi
// lifecycle event; session-file mtimes are never consulted.

import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ADAPTER = process.env.LOCKEDIN_PI_ADAPTER || path.join(HERE, "lockedin-pi");

function positiveInt(value, fallback) {
  const n = Number.parseInt(value ?? "", 10);
  return Number.isFinite(n) && n >= 0 ? n : fallback;
}

const POLL_MS = positiveInt(process.env.LOCKEDIN_ADAPTER_POLL_MS, 2000);

function runAdapter(args, options = {}) {
  try {
    const out = execFileSync(ADAPTER, args, {
      encoding: "utf8",
      input: "",
      stdio: ["pipe", "pipe", "pipe"],
      ...options,
    });
    return { ok: true, out: String(out).trim() };
  } catch {
    return { ok: false, out: "" };
  }
}

function sessionInfo(ctx) {
  const sessionId = ctx?.sessionManager?.getSessionId?.() || "";
  const cwd = ctx?.sessionManager?.getCwd?.() || ctx?.cwd || process.cwd();
  return { sessionId, cwd };
}

function mark(event, ctx, prompt) {
  const { sessionId, cwd } = sessionInfo(ctx);
  if (!sessionId) return;
  const env = { ...process.env };
  if (prompt) env.LOCKEDIN_HOOK_PROMPT = prompt;
  runAdapter(["hook", event, sessionId, cwd], { env });
}

function splitClaim(line) {
  const index = line.indexOf("\t");
  if (index <= 0) return null;
  return { key: line.slice(0, index), payload: line.slice(index + 1) };
}

function deliverPending(pi, ctx) {
  const { sessionId } = sessionInfo(ctx);
  if (!sessionId) return;
  const listed = runAdapter(["pending-tasks"]);
  if (!listed.ok || !listed.out) return;
  for (const taskId of listed.out.split("\n").map((line) => line.trim()).filter(Boolean)) {
    const owner = runAdapter(["session", taskId]);
    if (owner.ok && owner.out) {
      if (owner.out !== sessionId) continue;
    } else if (taskId !== sessionId && taskId !== process.env.LOCKEDIN_TASK_ID) {
      continue;
    }
    const claimed = runAdapter(["pending-claim", taskId]);
    if (!claimed.ok) continue;
    const item = splitClaim(claimed.out);
    if (!item) continue;
    try {
      const idle = typeof ctx?.isIdle === "function" ? ctx.isIdle() : true;
      if (idle) {
        pi.sendUserMessage(item.payload);
      } else {
        pi.sendUserMessage(item.payload, { deliverAs: "followUp" });
      }
    } catch {
      runAdapter(["pending-release", taskId, item.key]);
      continue;
    }
    runAdapter(["pending-ack", taskId, item.key, "extension-pi"]);
  }
}

export default function lockedinPi(pi) {
  let timer = null;
  let timerCtx = null;

  const startTimer = (ctx) => {
    if (timer) clearInterval(timer);
    timerCtx = ctx;
    if (POLL_MS <= 0) {
      timer = null;
      return;
    }
    timer = setInterval(() => {
      if (timerCtx) deliverPending(pi, timerCtx);
    }, POLL_MS);
    if (typeof timer.unref === "function") timer.unref();
  };

  pi.on("session_start", async (_event, ctx) => {
    mark("session_start", ctx);
    startTimer(ctx);
  });

  pi.on("input", async (event, ctx) => {
    mark("input", ctx, event?.text || "");
    return undefined;
  });

  pi.on("before_agent_start", async (_event, ctx) => {
    mark("before_agent_start", ctx);
  });

  pi.on("agent_start", async (_event, ctx) => {
    mark("agent_start", ctx);
  });

  pi.on("tool_execution_start", async (_event, ctx) => {
    mark("tool_execution_start", ctx);
  });

  pi.on("tool_execution_end", async (_event, ctx) => {
    mark("tool_execution_end", ctx);
  });

  pi.on("agent_settled", async (_event, ctx) => {
    mark("agent_settled", ctx);
    deliverPending(pi, ctx);
  });

  pi.on("session_shutdown", async (_event, ctx) => {
    mark("session_shutdown", ctx);
    if (timer) clearInterval(timer);
    timer = null;
    timerCtx = null;
  });
}
