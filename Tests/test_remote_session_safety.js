"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const app = fs.readFileSync(path.join(__dirname, "../Sources/Toki/Resources/webui/app.js"), "utf8");
function load(ctx, ...names) {
  for (const name of names) {
    const source = app.match(new RegExp("^(?:async )?function " + name + "\\([\\s\\S]*?^}", "m"));
    assert.ok(source, name);
    vm.runInContext(source[0], ctx);
  }
}
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

async function suggestions() {
  const button = { dataset: { ac: "0" } };
  const menu = { hidden: true, innerHTML: "", querySelectorAll: () => [button] };
  const input = { value: "/compact" };
  const sends = [];
  const ctx = vm.createContext({
    current: 1, authGeneration: 0, acReqId: 0, acTimer: null,
    agents: [{ pid: 1, writable: true, screen: true, provider: "claude" }],
    SLASH_SUGGESTIONS: [{ cmd: "/compact", desc: "Compact" }],
    $: id => id == "#msg" ? input : menu, esc: String, clearTimeout() {},
    resizeComposer() {}, openCommandMirror: (agent, cmd) => sends.push({ pid: agent.pid, cmd }),
  });
  load(ctx, "hideAutocomplete", "renderAutocomplete", "updateAutocomplete");
  ctx.updateAutocomplete();
  const oldPick = button.onclick;
  ctx.current = 2;
  oldPick();
  assert.equal(sends.length, 0, "a stale slash suggestion must not send to the previous agent");
  assert.equal(input.value, "/compact", "rejecting a stale suggestion preserves the draft");

  ctx.current = 1;
  ctx.updateAutocomplete();
  button.onclick();
  assert.deepEqual(sends, [{ pid: 1, cmd: "/compact" }], "a current suggestion still runs once");
  input.value = "/compact";
  ctx.updateAutocomplete();
  ctx.authGeneration++;
  button.onclick();
  assert.equal(sends.length, 1, "a suggestion cannot cross an authentication session");

  let filePicks = 0;
  ctx.renderAutocomplete([{ label: "@file", path: "file" }], () => filePicks++);
  const filePick = button.onclick;
  ctx.hideAutocomplete();
  filePick();
  assert.equal(filePicks, 0, "dismissed file suggestions cannot be picked through stale DOM callbacks");

  // Session transitions call the real transcript reset, which removes the old menu immediately.
  Object.assign(ctx, {
    logEpoch: 0, logSession: null, logInflight: false, logQueued: false, offset: 0,
    toolNodes: {}, unreadCount: 0, lastMsgRole: null, lastMsgTs: 0,
    clearPending() {}, renderEmptyState() {},
  });
  load(ctx, "resetTranscript");
  ctx.renderAutocomplete([{ label: "@file" }], () => filePicks++);
  ctx.resetTranscript();
  assert.equal(menu.hidden, true);
}

async function snapshots() {
  const a = { pid: 1, provider: "sarvam", cwd: "/a", spawn: true };
  const b = { pid: 2, provider: "sarvam", cwd: "/b", spawn: true };
  const input = { value: "" };
  const requests = [];
  const ctx = vm.createContext({
    current: 1, agents: [a], authGeneration: 0, TOKEN: "session", agentsRequestSequence: 0,
    pendingImage: null, pendingSpawnLaunch: null, recentlySpawnedMeta: null,
    heldSessionPrompts: new Map(), spawnSupported: true, spawnProbed: true,
    $: () => input, api: () => { const request = deferred(); requests.push(request); return request.promise; },
    notifyAttention() {}, renderAgents() {}, renderHeldPromptBar() {}, renderAttention() {},
    resetTranscript() {}, clearPendingImage() { ctx.pendingImage = null; },
    restoreHeldPromptFor() {}, refreshLog: async () => {},
  });
  load(ctx, "hasComposerText", "hasComposerDraft", "refreshAgents");
  const oldPoll = ctx.refreshAgents();
  // A spawn response selects B and restores its unforwarded launch prompt before refreshing.
  ctx.current = 2;
  input.value = "Work intended for B";
  const afterSpawn = ctx.refreshAgents();
  requests[1].resolve([a, b]);
  await afterSpawn;
  requests[0].resolve([a]);
  await oldPoll;
  assert.equal(ctx.current, 2, "a pre-spawn snapshot must not redirect B's launch prompt to A");
  assert.equal(ctx.agents.length, 2);
  assert.equal(input.value, "Work intended for B");

  const missing = ctx.refreshAgents();
  requests[2].resolve([a]);
  await missing;
  assert.equal(ctx.current, 2, "a fresh list temporarily missing B must not retarget its draft either");
  input.value = "";
  ctx.pendingImage = { url: "blob:draft" };
  const missingImage = ctx.refreshAgents();
  requests[3].resolve([a]);
  await missingImage;
  assert.equal(ctx.current, 2);
  assert.ok(ctx.pendingImage, "an attachment keeps its original recipient");

  ctx.pendingImage = null;
  const emptyDraft = ctx.refreshAgents();
  requests[4].resolve([a]);
  await emptyDraft;
  assert.equal(ctx.current, 1, "an empty composer may follow the remaining session");

  const first = ctx.refreshAgents();
  const newer = ctx.refreshAgents();
  requests[5].resolve([b]);
  await first;
  assert.equal(ctx.current, 1, "an older reply is ignored even while the latest request is pending");
  requests[6].resolve([a]);
  await newer;
}

async function probeRecovery() {
  let now = 0;
  let calls = 0;
  let fail = true;
  const ctx = vm.createContext({
    authGeneration: 0, TOKEN: "session", spawnSupported: false, spawnProbed: false,
    spawnProbe: null, spawnOptionsCache: null, Date: { now: () => now },
    api: async () => { calls++; if (fail) throw new Error("Request timed out"); return { providers: [] }; },
    renderAgents() {},
  });
  load(ctx, "fetchSpawnOptions", "probeSpawnSupport");
  await ctx.probeSpawnSupport();
  await ctx.probeSpawnSupport();
  assert.equal(calls, 1, "failed probes back off instead of retrying on every render");
  now = 6000;
  fail = false;
  await ctx.probeSpawnSupport();
  assert.equal(calls, 2, "a transient failure must not permanently hide New session");
  assert.equal(ctx.spawnSupported, true);

  ctx.spawnSupported = false;
  ctx.authGeneration++;
  ctx.api = async () => { calls++; throw Object.assign(new Error("Not found"), { status: 404 }); };
  await ctx.probeSpawnSupport();
  now += 6000;
  await ctx.probeSpawnSupport();
  assert.equal(calls, 3, "an older server's unsupported endpoint is not polled indefinitely");

  ctx.authGeneration++;
  const pending = deferred();
  ctx.api = () => { calls++; return pending.promise; };
  const inFlight = ctx.probeSpawnSupport();
  await ctx.probeSpawnSupport();
  assert.equal(calls, 4, "capability probes are single-flight");
  ctx.authGeneration++;
  ctx.api = async () => { calls++; return { providers: [] }; };
  await ctx.probeSpawnSupport();
  pending.reject(Object.assign(new Error("Not found"), { status: 404 }));
  await inFlight;
  assert.equal(ctx.spawnSupported, true, "an old failed probe cannot undo a new session's success");
  assert.equal(calls, 5);
}

(async () => {
  let failed = false;
  for (const test of [suggestions, snapshots, probeRecovery]) {
    try { await test(); console.log(test.name + " passed"); }
    catch (error) { failed = true; console.error(error); }
  }
  if (failed) process.exitCode = 1;
})();
