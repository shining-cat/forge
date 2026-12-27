import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join } from "node:path";
import { fileURLToPath } from "node:url";
import { joinSession } from "@microsoft/copilot-sdk/extension";

const LIMIT = 1024 * 1024;
const HOME = fileURLToPath(new URL("../..", import.meta.url));
const ACTIONS = ["guard", "lookup", "claim", "next", "import", "failed", "cancel", "insight", "presentation"];
const id = value => typeof value === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(value);
const object = value => value !== null && typeof value === "object" && !Array.isArray(value);
const generic = ({ status, local_day, operation_id, presentation }) =>
  ({ status, local_day, operation_id, presentation: presentation === "started" ? "unknown" : presentation });
const unavailable = { status: "unavailable" };

export function ownsMarker(marker, sessionId, purpose) {
  if (!object(marker) || marker.session_id !== sessionId) return false;
  const pending = marker.project === null;
  const active = typeof marker.project === "string" && !!marker.project.trim() &&
    marker.project !== "__pending__";
  switch (purpose) {
    case "entry": return pending;
    case "status": return pending || active;
    case "exit":
    case "manual": return active;
    default: return false;
  }
}

function ownsForge(sessionId, purpose) {
  const conf = readFileSync(join(HOME, "forge.conf"), "utf8");
  const vault = /^VAULT_PATH=(.+)$/m.exec(conf)?.[1];
  if (!vault || !isAbsolute(vault)) return false;
  try {
    const marker = JSON.parse(readFileSync(join(vault, "_shared/forge-active"), "utf8"));
    return ownsMarker(marker, sessionId, purpose);
  } catch (error) {
    if (error instanceof SyntaxError || error.code === "ENOENT") return false;
    throw error;
  }
}

function helper(action, args, input, signal) {
  return new Promise((resolve, reject) => {
    const fail = () => reject(new Error("calendar helper unavailable"));
    if (!ACTIONS.includes(action) || Buffer.byteLength(input ?? "") > LIMIT) return fail();
    const child = spawn("/bin/bash", [join(HOME, "scripts/forge-calendar.sh"), `m365-native-${action}`, ...args], {
      shell: false, signal, killSignal: "SIGKILL", stdio: ["pipe", "pipe", "ignore"],
      env: { PATH: process.env.PATH, HOME: homedir(), COPILOT_HOME: HOME },
    });
    let size = 0;
    const chunks = [];
    child.on("error", fail);
    child.stdin.on("error", fail);
    child.stdout.on("error", fail);
    child.stdout.on("data", chunk => {
      size += chunk.length;
      if (size <= LIMIT) chunks.push(chunk);
      else { child.kill("SIGKILL"); fail(); }
    });
    child.on("close", code => {
      try {
        if (code !== 0 || size > LIMIT) return fail();
        const result = JSON.parse(Buffer.concat(chunks).toString("utf8"));
        if (!object(result) || typeof result.status !== "string") return fail();
        resolve(result);
      } catch { fail(); }
    });
    child.stdin.end(input);
  });
}

async function originalTimestamp(session, invocation, step) {
  const { sessionId, toolCallId, toolName, requestId } = invocation;
  if (!id(toolCallId) || !id(requestId)) throw new Error("missing invocation identity");
  let cursor, original;
  for (let page = 0; page < 4; page++) {
    const batch = await step(() => session.rpc.eventLog.read({
      view: "history", types: ["external_tool.requested"], agentScope: "primary",
      includeEphemeral: false, max: 64, cursor,
    }));
    if (batch.cursorStatus !== "ok") break;
    for (const event of batch.events) {
      if (event.type !== "external_tool.requested" ||
          (event.data?.toolCallId !== toolCallId && event.data?.requestId !== requestId)) continue;
      if (original || !id(event.id) || event.checkpoint || event.ephemeral || event.agentId || event.occurredAt ||
          event.data.sessionId !== sessionId || event.data.toolName !== toolName ||
          event.data.toolCallId !== toolCallId || event.data.requestId !== requestId ||
          !Number.isFinite(Date.parse(event.timestamp))) {
        throw new Error("ambiguous invocation history");
      }
      original = event.timestamp;
    }
    if (batch.hasMore === false && original) return original;
    if (batch.hasMore !== true || !batch.cursor || batch.cursor === cursor) break;
    cursor = batch.cursor;
  }
  throw new Error("missing invocation history");
}

function pageInput(reply, url) {
  if (reply?.resultType !== "success" || reply.error != null) throw new Error("fetch failed");
  if (reply.structuredContent !== undefined)
    return { entity_url: url, response: reply.structuredContent };
  if (typeof reply.textResultForLlm !== "string") throw new Error("missing Work IQ result");
  // Python must see the original text so it can reject duplicate JSON members.
  return { entity_url: url, response_json: reply.textResultForLlm };
}

export function bridge(getSession, { command = helper, owns = ownsForge, budget = 60000 } = {}) {
  let active;
  let closed = false;
  function stop(permanent = false) {
    closed ||= permanent;
    active?.abort();
  }
  async function run(purpose, args, invocation) {
    const session = getSession();
    const sid = session?.sessionId;
    if (closed || !id(sid) || invocation.sessionId !== sid || invocation.agentId != null ||
        !object(args) || Object.keys(args).length || active) return unavailable;
    const controller = new AbortController();
    const { signal } = controller;
    const stopCall = () => controller.abort();
    invocation.signal?.addEventListener("abort", stopCall, { once: true });
    if (invocation.signal?.aborted) stopCall();
    active = controller;
    const deadline = performance.now() + budget;
    const timer = setTimeout(stopCall, budget);
    const assertLive = () => {
      if (performance.now() >= deadline) stopCall();
      signal.throwIfAborted();
      if (!owns(sid, purpose)) { stopCall(); signal.throwIfAborted(); }
    };
    const step = async work => {
      assertLive();
      let onAbort;
      const stopped = new Promise((_, reject) => {
        onAbort = () => reject(new Error("calendar interrupted"));
        signal.addEventListener("abort", onAbort, { once: true });
      });
      try {
        const result = await Promise.race([stopped, work()]);
        assertLive();
        return result;
      } finally { signal.removeEventListener("abort", onAbort); }
    };
    const call = (name, args = [], input) => step(() => command(name, args, input, signal));
    const cleanup = async (action, args) => {
      const cleanupSignal = AbortSignal.timeout(1000);
      try { return await command(action, args, undefined, cleanupSignal); }
      catch { return unavailable; }
    };
    let identity, committed = false, presenting = false, stage = "unavailable";
    const present = async () => {
      const insight = await call("insight", identity);
      if (insight.status !== "success" || insight.presentation !== "none" ||
          typeof insight.block !== "string") return generic(insight);
      presenting = true;
      const reserved = await call("presentation", [...identity, "started"]);
      if (reserved.status !== "success" || reserved.presentation !== "started") {
        presenting = false;
        return generic(reserved);
      }
      await step(() => session.log(insight.block, { ephemeral: true }));
      return generic(await call("presentation", [...identity, "generated"]));
    };
    try {
      const guard = await call("guard");
      if (guard.status !== "enabled") return generic(guard);
      if (purpose === "status") return generic(await call("lookup", ["entry", sid]));
      const extra = purpose === "manual" ?
        [invocation.toolCallId, await originalTimestamp(session, invocation, step)] : [];
      const claim = await call("claim", [purpose, sid, ...extra]);
      if (!id(claim.operation_id) || !id(claim.request_id)) return generic(claim);
      identity = [purpose, sid, claim.operation_id, claim.request_id];
      if (claim.duplicate === true && claim.status === "success" && claim.presentation === "none") {
        committed = true;
        return await present();
      }
      if (claim.duplicate !== false || claim.status !== "pending" || !object(claim.window)) return generic(claim);
      const tools = session.rpc.tools;
      stage = "fetch";
      await step(() => tools.initializeAndValidate());
      const matches = (await step(() => tools.getCurrentMetadata())).tools.filter(
        tool => tool.mcpServerName === "workiq" && tool.mcpToolName === "fetch");
      if (matches.length !== 1 || typeof matches[0].name !== "string" ||
          !Object.hasOwn(matches[0].input_schema?.properties ?? {}, "entityUrls")) throw new Error("Work IQ unavailable");
      const payload = { request_id: claim.request_id, window: claim.window, pages: [] };
      for (;;) {
        const input = JSON.stringify(payload);
        stage = "paging";
        if (Buffer.byteLength(input) > LIMIT) throw new Error("calendar payload too large");
        const next = await call("next", identity, input);
        if (next.status !== "pending") return generic(next);
        if (next.entity_url === null) {
          stage = "import";
          const result = await call("import", identity, input);
          if (result.status !== "success") return generic(result);
          committed = true;
          return await present();
        }
        const url = next.entity_url;
        if (payload.pages.length >= 50 || typeof url !== "string" || !url.startsWith("/me/calendarView?")) {
          throw new Error("invalid calendar continuation");
        }
        stage = "fetch";
        const reply = await step(() => tools.execute({
          name: matches[0].name, arguments: { entityUrls: [url] }, toolCallId: randomUUID(),
        }));
        payload.pages.push(pageInput(reply, url));
      }
    } catch {
      if (!identity) return unavailable;
      if (presenting) {
        await cleanup("presentation", [...identity, "failed"]);
        return { status: "unavailable", presentation: "unknown" };
      }
      if (signal.aborted) {
        const result = await cleanup("cancel", identity);
        return generic(result);
      }
      if (committed) return unavailable;
      return generic(await cleanup("failed", [...identity, stage]));
    } finally {
      clearTimeout(timer);
      invocation.signal?.removeEventListener("abort", stopCall);
      active = undefined;
    }
  }
  return { run, stop };
}

export function stopOnTransportClose(native, input) {
  const close = () => native.stop(true);
  for (const event of ["end", "close", "error"]) input.once(event, close);
  if (input.readableEnded || input.destroyed) close();
}

export function calendarTools(native) {
  const preview = {
    name: "forge_calendar_preview",
    description: "Read your M365 calendar, update the private local cache, and show today's preview at Forge entry or tomorrow's at Forge exit.",
    parameters: {
      type: "object",
      properties: { preview: { type: "string", enum: ["today", "tomorrow"] } },
      required: ["preview"],
      additionalProperties: false,
    },
    handler: (args, invocation) => {
      if (!object(args) || Object.keys(args).length !== 1 || !Object.hasOwn(args, "preview")) return unavailable;
      if (args.preview === "today") return native.run("entry", {}, invocation);
      if (args.preview === "tomorrow") return native.run("exit", {}, invocation);
      return unavailable;
    },
  };
  return [preview, ...Object.entries({ status: "status", refresh: "manual" }).map(([name, purpose]) => ({
    name: `forge_calendar_${name}`,
    description: `Forge M365 calendar ${name}; use only in the corresponding Forge flow.`,
    parameters: { type: "object", properties: {}, additionalProperties: false },
    handler: (args, invocation) => native.run(purpose, args, invocation),
  }))];
}

let session;
const native = bridge(() => session);
// The legacy SDK uses the parent process's stdio. Latch EOF before its RPC drain.
stopOnTransportClose(native, process.stdin);
session = await joinSession({ tools: { definitions: calendarTools(native) } });
session.on("abort", () => native.stop());
session.on("session.shutdown", () => native.stop(true));
