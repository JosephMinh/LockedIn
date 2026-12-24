// LockedIn OpenCode V2 plugin.
//
// Configure the directory in ~/.config/opencode/opencode.jsonc:
//   { "plugins": ["/opt/LockedIn/adapters/opencode"] }
//
// The plugin only bridges OpenCode's documented V2 plugin hooks and event
// stream to the shared adapter executable. That executable owns all state
// (0700/0600, no symlinks) and all LockedIn contract behavior. Positive
// activity evidence is a real OpenCode event or hook; session-file mtimes are
// never consulted.

import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ADAPTER = process.env.LOCKEDIN_OPENCODE_ADAPTER || path.join(HERE, "lockedin-opencode");

function positiveInt(value, fallback) {
  const n = Number.parseInt(value ?? "", 10);
  return Number.isFinite(n) && n >= 0 ? n : fallback;
}

const POLL_MS = positiveInt(process.env.LOCKEDIN_ADAPTER_POLL_MS, 2000);

const EVENT_TYPES = [
  "session.created",
  "session.idle",
  "session.deleted",
  "session.archived",
  "session.execution.started",
  "session.execution.succeeded",
  "session.execution.failed",
  "session.execution.interrupted",
];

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

function eventSessionId(event, fallback) {
  const data = event?.data ?? {};
  return (
    data.sessionID ||
    data.sessionId ||
    data.session?.id ||
    data.info?.sessionID ||
    data.info?.id ||
    event?.sessionID ||
    event?.properties?.sessionID ||
    fallback ||
    ""
  );
}

function splitClaim(line) {
  const index = line.indexOf("\t");
  if (index <= 0) return null;
  return { key: line.slice(0, index), payload: line.slice(index + 1) };
}

async function deliverPending(ctx) {
  const listed = runAdapter(["pending-tasks"]);
  if (!listed.ok || !listed.out) return;
  for (const taskId of listed.out.split("\n").map((line) => line.trim()).filter(Boolean)) {
    const owner = runAdapter(["session", taskId]);
    const sessionID = owner.ok && owner.out ? owner.out : taskId;
    const claimed = runAdapter(["pending-claim", taskId]);
    if (!claimed.ok) continue;
    const item = splitClaim(claimed.out);
    if (!item) continue;
    try {
      await ctx.session.prompt({ sessionID, text: item.payload });
    } catch {
      runAdapter(["pending-release", taskId, item.key]);
      continue;
    }
    runAdapter(["pending-ack", taskId, item.key, "plugin-opencode"]);
  }
}

export default {
  id: "lockedin",
  async setup(ctx) {
    const cwd = ctx?.location?.directory || process.cwd();
    let lastSessionId = "";
    let draining = null;

    const note = (event, sessionID, prompt) => {
      if (!sessionID) return;
      lastSessionId = sessionID;
      const options = {};
      if (prompt) options.env = { ...process.env, LOCKEDIN_HOOK_PROMPT: prompt };
      runAdapter(["hook", event, sessionID, cwd], options);
    };

    const drain = () => {
      if (draining) return draining;
      draining = deliverPending(ctx).finally(() => {
        draining = null;
      });
      return draining;
    };

    if (ctx.session?.hook) {
      await ctx.session.hook("prompt", (event) => {
        note("prompt", event?.sessionID, event?.prompt?.text || "");
      });
      await ctx.session.hook("context", (event) => {
        note("context", event?.sessionID);
      });
    }

    if (ctx.tool?.hook) {
      await ctx.tool.hook("execute.before", (event) => {
        note("tool.execute.before", event?.sessionID);
      });
      await ctx.tool.hook("execute.after", (event) => {
        note("tool.execute.after", event?.sessionID);
      });
    }

    const controller = new AbortController();
    if (ctx.event?.subscribe) {
      void (async () => {
        try {
          for await (const event of ctx.event.subscribe({
            types: EVENT_TYPES,
            signal: controller.signal,
          })) {
            const type = event?.type || "";
            const sessionID = eventSessionId(event, lastSessionId);
            if (!sessionID) continue;
            lastSessionId = sessionID;
            note(type, sessionID);
            if (
              type === "session.idle" ||
              type === "session.created" ||
              type === "session.execution.succeeded" ||
              type === "session.execution.failed" ||
              type === "session.execution.interrupted"
            ) {
              void drain();
            }
          }
        } catch {
          // The subscription ends on cleanup or server shutdown.
        }
      })();
    }

    let timer = null;
    if (POLL_MS > 0) {
      timer = setInterval(() => {
        void drain();
      }, POLL_MS);
      if (typeof timer.unref === "function") timer.unref();
    }

    return () => {
      controller.abort();
      if (timer) clearInterval(timer);
    };
  },
};
