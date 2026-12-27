import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import test from "node:test";

const hooks = registerHooks({
  resolve(specifier, context, next) {
    if (specifier !== "@microsoft/copilot-sdk/extension") return next(specifier, context);
    return { url: 'data:text/javascript,export async function joinSession(input){globalThis.calendarDefinitions=input.tools.definitions;return {on(){}}}', shortCircuit: true };
  },
});
const { bridge, calendarTools, ownsMarker, stopOnTransportClose } = await import("./extension.mjs");
const registered = globalThis.calendarDefinitions;
delete globalThis.calendarDefinitions;
hooks.deregister();

const invocation = { sessionId: "session", toolCallId: "host-call", requestId: "host-request",
  toolName: "forge_calendar_refresh" };
const baseUrl = "/me/calendarView?synthetic=1";
const claim = { status: "pending", duplicate: false, request_id: "request", operation_id: "operation",
  window: { start: "start", end: "end" }, entity_url: baseUrl };
const page = { resultType: "success", structuredContent: [{ statusCode: 200, data: { value: [] } }] };
const historyEvent = { id: "original-event", type: "external_tool.requested",
  timestamp: "2026-12-17T08:00:00Z", data: invocation };

function fixture(options = {}) {
  const calls = [];
  const commands = { guard: { status: "enabled" }, claim, lookup: { ...claim, duplicate: true },
    next: (_, input) => ({ status: "pending", entity_url: JSON.parse(input).pages.length ? null : baseUrl }),
    import: { status: "success" },
    insight: { status: "success", presentation: "none", block: "Synthetic agenda: coverage unverified" },
    presentation: (_signal, _input, args) => ({ status: "success", presentation: args.at(-1) }),
    failed: { status: "failed" },
    cancel: { status: "interrupted" }, ...options.commands };
  const session = {
    sessionId: "session",
    rpc: {
      eventLog: { read: async args => {
        calls.push(["history", args]);
        return options.history ?? { cursorStatus: "ok", hasMore: false, events: [historyEvent] };
      } },
      tools: {
        initializeAndValidate: async () => { calls.push(["initialize"]); },
        getCurrentMetadata: async () => ({ tools: options.tools ?? [{
          name: "workiq-fetch", mcpServerName: "workiq", mcpToolName: "fetch", input_schema: {
            properties: { entityUrls: { type: "array" } },
          },
        }] }),
        execute: async args => {
          calls.push(["fetch", args]);
          return options.execute ? options.execute(args) : page;
        },
      },
    },
    log: async (...args) => { calls.push(["log", ...args]); await options.log?.(); },
  };
  const runtime = bridge(() => session, {
    owns: options.owns ?? (() => true), budget: options.budget,
    command: async (action, args, input, signal) => {
      calls.push([action, args, input]);
      const response = commands[action];
      return typeof response === "function" ? response(signal, input, args) : response;
    },
  });
  return { runtime, calls, run: (purpose, context = invocation, args = {}) => runtime.run(purpose, args, context) };
}

test("one registered preview tool fetches for both lifecycle modes without refetching a replay", async () => {
  assert.deepEqual(registered.map(tool => tool.name),
    ["forge_calendar_preview", "forge_calendar_status", "forge_calendar_refresh"]);
  const claimed = new Set();
  const f = fixture({ commands: { claim: (_signal, _input, [purpose]) => {
    if (claimed.has(purpose)) return { ...claim, duplicate: true, status: "already-generated" };
    claimed.add(purpose);
    return claim;
  } } });
  const tool = calendarTools(f.runtime).find(definition => definition.name === registered[0].name);
  const context = { ...invocation, toolName: tool.name };
  for (const args of [{}, { preview: "yesterday" }, { preview: "today", extra: true }, null]) {
    assert.equal((await tool.handler(args, context)).status, "unavailable");
  }
  assert.deepEqual(f.calls, []);
  for (const [index, preview] of ["today", "tomorrow"].entries()) {
    assert.equal((await tool.handler({ preview }, context)).presentation, "generated");
    assert.equal(f.calls.filter(([name]) => name === "fetch").length, index + 1);
    assert.equal((await tool.handler({ preview }, context)).status, "already-generated");
    assert.equal(f.calls.filter(([name]) => name === "fetch").length, index + 1);
  }
  assert.deepEqual(f.calls.filter(([name]) => name === "claim").map(([, args]) => args[0]),
    ["entry", "entry", "exit", "exit"]);
});

test("owned pending entry fetches and presents; only status may also use the pending marker", async () => {
  const pending = { session_id: "session", project: null };
  const active = { ...pending, project: "forge" };
  for (const [marker, purpose] of [[pending, "exit"], [pending, "manual"], [active, "entry"],
    [{ ...pending, session_id: "sibling" }, "entry"], [{ session_id: "session" }, "entry"]]) {
    const f = fixture({ owns: (sid, mode) => ownsMarker(marker, sid, mode) });
    assert.equal((await f.run(purpose)).status, "unavailable");
    assert.deepEqual(f.calls, []);
  }
  const f = fixture({ owns: (sid, mode) => ownsMarker(pending, sid, mode) });
  assert.equal((await f.run("entry")).presentation, "generated");
  assert.deepEqual(f.calls.map(([name]) => name),
    ["guard", "claim", "initialize", "next", "fetch", "next", "import", "insight", "presentation", "log", "presentation"]);
  const status = fixture({ owns: (sid, mode) => ownsMarker(pending, sid, mode) });
  assert.equal((await status.run("status")).status, "pending");
  assert.deepEqual(status.calls.map(([name]) => name), ["guard", "lookup"]);
});

test("takeover during entry stops live work and only cleans up the receipt", async () => {
  const pending = { session_id: "session", project: null };
  for (const phase of ["fetch", "reservation"]) {
    let marker = pending;
    const takeOver = () => { marker = { ...pending, session_id: "sibling" }; };
    const f = fixture({
      owns: (sid, mode) => ownsMarker(marker, sid, mode),
      execute: () => { if (phase === "fetch") takeOver(); return page; },
      commands: { presentation: (_signal, _input, args) => {
        if (args.at(-1) === "started") takeOver();
        return { status: "success", presentation: args.at(-1) };
      } },
    });
    const result = await f.run("entry");
    const names = f.calls.map(([name]) => name);
    assert.equal(names.includes("log"), false);
    assert.equal(names.filter(name => name === "fetch").length, 1);
    if (phase === "fetch") {
      assert.equal(result.status, "interrupted");
      assert.deepEqual(names.slice(-2), ["fetch", "cancel"]);
      assert.equal(names.includes("import"), false);
    } else {
      assert.equal(result.presentation, "unknown");
      assert.deepEqual(f.calls.filter(([name]) => name === "presentation").map(([, args]) => args.at(-1)),
        ["started", "failed"]);
    }
  }
});

test("launch instructions await today's only native preview before listing or picking a project", () => {
  const skill = readFileSync(new URL("../../skills/forge/SKILL.md", import.meta.url), "utf8");
  const launch = skill.slice(skill.indexOf("#### 1b."), skill.indexOf("#### Excursion parking"));
  assert.match(launch, /set-marker pending[\s\S]*?forge_calendar_preview` once with `\{"preview":"today"\}`[\s\S]*?Wait for the native fetch and presentation to return[\s\S]*?list-projects[\s\S]*?single-select project picker[\s\S]*?set-marker active <project> --from-pending/);
  assert.equal([...skill.matchAll(/forge_calendar_preview.*\{"preview":"today"\}/g)].length, 1);
});

test("resume keeps the existing marker and only pending resume returns to the picker", () => {
  const skill = readFileSync(new URL("../../skills/forge/SKILL.md", import.meta.url), "utf8");
  const routing = skill.slice(skill.indexOf("#### 1b."), skill.indexOf("#### 1c."));
  assert.match(routing, /Choose the route before running any `set-marker` command/);
  const [fresh, pending, active] = routing.match(/^- \*\*(?:Fresh launch|Pending resume|Active resume):\*\*.*$/gm);
  assert.match(fresh, /set-marker pending/);
  for (const route of [pending, active]) {
    assert.match(route, /keep it unchanged.*step 1c for status only/);
    assert.doesNotMatch(route, /set-marker/);
  }
  assert.match(pending, /step 1d for selection/);
  assert.match(active, /use its recorded project.*skip step 1d.*step 1e/);
  assert.match(skill, /Only fresh launches and pending resumes use this step/);
  assert.match(skill, /When resuming an unfinished entry, use `forge_calendar_status`/);
});

test("status does not claim, fetch or render; unowned, disabled and subagent calls cannot fetch", async () => {
  const active = fixture();
  assert.equal((await active.run("status")).status, "pending");
  assert.deepEqual(active.calls.map(([name]) => name), ["guard", "lookup"]);
  const wrong = fixture({ owns: () => false });
  assert.equal((await wrong.run("entry")).status, "unavailable");
  assert.deepEqual(wrong.calls, []);
  const denied = fixture({ commands: { guard: { status: "disabled" } } });
  assert.equal((await denied.run("entry")).status, "disabled");
  assert.equal((await denied.run("entry", { ...invocation, agentId: "agent" })).status, "unavailable");
  assert.deepEqual(denied.calls.map(([name]) => name), ["guard"]);
});

test("manual claim uses original host proof, rejects ambiguous or incomplete history and never refetches a replay", async () => {
  const repeated = fixture({ commands: { claim: { ...claim, duplicate: true, status: "already-generated" } } });
  assert.equal((await repeated.run("manual")).status, "already-generated");
  assert.deepEqual(repeated.calls.find(([name]) => name === "claim")[1],
    ["manual", "session", "host-call", historyEvent.timestamp]);
  assert.deepEqual(repeated.calls.map(([name]) => name), ["guard", "history", "claim"]);
  const newRequest = { ...invocation, requestId: "replacement-request" };
  const replacement = { ...historyEvent, id: "replacement-event", data: newRequest,
    timestamp: "2026-12-17T09:00:00Z" };
  for (const events of [[], [historyEvent], [historyEvent, replacement]]) {
    const invalid = fixture({ history: { cursorStatus: "ok", hasMore: false, events } });
    assert.equal((await invalid.run("manual", newRequest)).status, "unavailable");
    assert.deepEqual(invalid.calls.map(([name]) => name), ["guard", "history"]);
  }
  const inverse = { ...replacement, data: { ...invocation, toolCallId: "different-call" } };
  const reusedRequest = fixture({ history: { cursorStatus: "ok", hasMore: false, events: [historyEvent, inverse] } });
  assert.equal((await reusedRequest.run("manual")).status, "unavailable");
  assert.deepEqual(reusedRequest.calls.map(([name]) => name), ["guard", "history"]);
});

test("native paging hands raw result JSON to the helper and only the extension renders the agenda", async () => {
  let checked = 0;
  const continuation = baseUrl + "&next=opaque";
  const first = { ...page, structuredContent: [{ statusCode: 200, data: { value: [], "@odata.nextLink": continuation } }] };
  const f = fixture({
    execute: args => args.arguments.entityUrls[0] === baseUrl ? first : page,
    commands: { next: (_, input) => {
      const pages = JSON.parse(input).pages;
      checked++;
      return { status: "pending", entity_url: !pages.length ? baseUrl :
        pages.at(-1).response[0].data["@odata.nextLink"] ?? null };
    } },
  });
  const result = await f.run("entry");
  assert.equal(result.presentation, "generated");
  assert.equal(JSON.stringify(result).includes("Synthetic agenda"), false);
  const fetches = f.calls.filter(([name]) => name === "fetch");
  assert.deepEqual(fetches.map(([, data]) => data.arguments.entityUrls), [[baseUrl], [continuation]]);
  assert.notEqual(fetches[0][1].toolCallId, fetches[1][1].toolCallId);
  const imported = JSON.parse(f.calls.find(([name]) => name === "import")[2]);
  assert.deepEqual(imported.pages[1].response, page.structuredContent);
  assert.equal(checked, 3);
  assert.deepEqual(f.calls.filter(([name]) => name === "log"),
    [["log", "Synthetic agenda: coverage unverified", { ephemeral: true }]]);
});

test("missing tool, native errors and oversize results never import or render", async () => {
  for (const [reason, options] of [
    ["fetch", { tools: [] }],
    ["fetch", { execute: () => ({ ...page, error: "private" }) }],
    ["paging", { execute: () => ({ ...page, structuredContent: "x".repeat(1024 * 1024 + 1) }) }],
  ]) {
    const f = fixture(options);
    assert.equal((await f.run("entry")).status, "failed");
    assert.equal(f.calls.find(([name]) => name === "failed")[1].at(-1), reason);
    assert.equal(f.calls.some(([name]) => ["import", "log"].includes(name)), false);
  }
});

test("preflight denial stops the next GET and JSON text reaches Python unchanged", async () => {
  const text = '{"results":[{"statusCode":200,"statusCode":401,"data":{"value":[]}}]}';
  const before = fixture({ commands: { next: { status: "superseded" } } });
  assert.equal((await before.run("entry")).status, "superseded");
  assert.equal(before.calls.some(([name]) => name === "fetch"), false);
  const after = fixture({
    execute: () => ({ resultType: "success", textResultForLlm: text }),
    commands: { next: (_, input) => {
      const pages = JSON.parse(input).pages;
      if (!pages.length) return { status: "pending", entity_url: baseUrl };
      assert.equal(pages[0].response_json, text);
      return { status: "failed" };
    } },
  });
  assert.equal((await after.run("entry")).status, "failed");
  assert.equal(after.calls.filter(([name]) => name === "fetch").length, 1);
  assert.equal(after.calls.some(([name]) => name === "import"), false);
});

test("replay renders a committed unshown snapshot once but never replays uncertain presentation", async () => {
  for (const presentation of ["none", "started", "generated"]) {
    const status = presentation === "generated" ? "already-generated" : "success";
    const f = fixture({ commands: { claim: { ...claim, duplicate: true, status, presentation } } });
    const result = await f.run("entry");
    assert.equal(f.calls.filter(([name]) => name === "log").length, presentation === "none" ? 1 : 0);
    assert.equal(f.calls.some(([name]) => name === "initialize" || name === "fetch"), false);
    assert.equal(result.presentation, presentation === "started" ? "unknown" : "generated");
  }
});

test("abort and deadline stop post-fetch work; failed log is not delivery", async () => {
  for (const deadline of [false, true]) {
    const controller = new AbortController();
    const f = fixture({ budget: deadline ? 30 : 60000, execute: async () => {
      if (!deadline) controller.abort();
      return new Promise(() => {});
    } });
    const result = await f.run("entry", { ...invocation, signal: controller.signal });
    assert.equal(result.status, "interrupted");
    assert.equal(f.calls.at(-1)[0], "cancel");
    assert.equal(f.calls.some(([name]) => ["import", "log"].includes(name)), false);
  }
  const controller = new AbortController();
  const committed = fixture({ commands: {
    import: () => {
      controller.abort();
      return { status: "success" };
    },
    cancel: { status: "already_committed" },
  } });
  assert.equal((await committed.run("entry", { ...invocation, signal: controller.signal })).status,
    "already_committed");
  assert.equal(committed.calls.some(([name]) => name === "log"), false);
  const failed = fixture({ log: async () => { throw new Error("synthetic"); } });
  assert.deepEqual(await failed.run("exit"), { status: "unavailable", presentation: "unknown" });
  assert.equal(failed.calls.at(-1)[1].at(-1), "failed");
});

test("legacy transport EOF stops an import helper and permanently latches closed", async () => {
  const input = new EventEmitter();
  let importSignal;
  let reachedImport;
  const importing = new Promise(resolve => { reachedImport = resolve; });
  const f = fixture({ commands: { import: signal => {
    importSignal = signal;
    reachedImport();
    return new Promise(() => {});
  } } });
  stopOnTransportClose(f.runtime, input);
  const running = f.run("entry");
  await importing;
  input.emit("end");
  assert.equal(importSignal.aborted, true);
  assert.equal((await running).status, "interrupted");
  assert.equal(f.calls.at(-1)[0], "cancel");
  assert.equal((await f.run("entry")).status, "unavailable");
  assert.equal(f.calls.some(([name]) => name === "log"), false);
});
