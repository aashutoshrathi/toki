"use strict";

const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const app = fs.readFileSync(path.join(__dirname, "..", "Sources", "Toki", "Resources", "webui", "app.js"), "utf8");

function functionSource(name) {
  const source = app.match(new RegExp("^(?:async )?function " + name + "\\([\\s\\S]*?^}", "m"));
  assert.ok(source, name + " must remain a top-level function");
  return source[0];
}

const authority = vm.createContext({ URL, URLSearchParams });
vm.runInContext(functionSource("parseTailscaleAuthority"), authority);
vm.runInContext(functionSource("isTailscaleHost"), authority);
vm.runInContext(functionSource("remoteAPIBase"), authority);
vm.runInContext(functionSource("resolveScanLink"), authority);
assert.deepEqual(vm.runInContext("parseTailscaleAuthority('Mac.Example.ts.net:08766')", authority), {
  host: "mac.example.ts.net", port: "8766", authority: "mac.example.ts.net:8766",
});
assert.equal(vm.runInContext("remoteAPIBase('mac.example.ts.net')", authority), "https://mac.example.ts.net");
assert.equal(vm.runInContext("remoteAPIBase('mac.example.ts.net:8766')", authority), "https://mac.example.ts.net:8766");
assert.deepEqual(
  vm.runInContext("resolveScanLink('https://mac.example.ts.net:8766/?token=x', 'https://rc.toki.aashutosh.dev/')", authority),
  { host: "mac.example.ts.net:8766", token: "x" }
);
for (const value of [
  "https://mac.example.ts.net",
  "mac.example.ts.net/path",
  "mac.example.ts.net?token=x",
  "mac.example.ts.net#x",
  "mac.example.ts.net:0",
  "mac.example.ts.net:65536",
  "user@mac.example.ts.net",
]) {
  assert.throws(() => vm.runInContext(`remoteAPIBase(${JSON.stringify(value)})`, authority), value);
}

const manualNodes = { "#manualhost": { value: "" }, "#manualtoken": { value: "token" } };
let connectedHost;
let manualError;
Object.assign(authority, {
  $: id => manualNodes[id], feedback() {},
  connectWith(host) { connectedHost = host; },
  setPairStatus(message) { manualError = message; },
});
vm.runInContext(functionSource("manualConnect"), authority);
for (const host of ["https://Mac.Example.ts.net:8766/", "mac.example.ts.net:8766"]) {
  connectedHost = null;
  manualNodes["#manualhost"].value = host;
  vm.runInContext("manualConnect()", authority);
  assert.equal(connectedHost.toLowerCase(), "mac.example.ts.net:8766");
}
for (const host of ["https://user@mac.example.ts.net/", "https://mac.example.ts.net/path/", "https://mac.example.ts.net/?token=x"]) {
  connectedHost = null;
  manualError = null;
  manualNodes["#manualhost"].value = host;
  vm.runInContext("manualConnect()", authority);
  assert.equal(connectedHost, null);
  assert.ok(manualError);
}

let now = 0;
const timers = new Map();
let nextTimer = 1;
const setTimeoutFake = (fn, ms) => {
  const id = nextTimer++;
  timers.set(id, { at: now + ms, fn });
  return id;
};
const clearTimeoutFake = id => timers.delete(id);
async function tick(ms) {
  now += ms;
  for (const [id, timer] of [...timers]) {
    if (timer.at <= now) {
      timers.delete(id);
      timer.fn();
    }
  }
  for (let i = 0; i < 30; i++) await Promise.resolve();
}

function transportContext(fetchImpl, lockFn = () => {}) {
  const context = vm.createContext({
    API_BASE: "https://mac.example.ts.net",
    TOKEN: "session",
    started: true,
    connectionState: "connected",
    navigator: { onLine: true },
    fetch: fetchImpl,
    lockApp: lockFn,
    setTimeout: setTimeoutFake,
    clearTimeout: clearTimeoutFake,
    Date: { now: () => now },
    AbortController,
    Promise,
  });
  const start = app.indexOf("let tokenTransport");
  const end = app.indexOf("function lockApp");
  vm.runInContext(app.slice(start, end), context);
  vm.runInContext("tokenTransport = 'header'; connectionState = 'connected'", context);
  return context;
}

function heartbeatContext(fetchImpl, lockFn = () => {}) {
  const context = transportContext(fetchImpl, lockFn);
  const heartbeat = functionSource("heartbeat");
  vm.runInContext(`
    let agents = [];
    let current = 1;
    let heartbeatInflight = null;
    let connectionEpoch = 0;
    let controlsEnabled = false;
    let logRefreshes = 0;
    let usageRefreshes = 0;
    function setConnected(ok) { connectionState = ok ? "connected" : "reconnecting"; controlsEnabled = ok; }
    function refreshAgents(options = {}) {
      return api("/api/agents", { __heartbeat: true, __timeout: options.__timeout || 20 })
        .then(result => {
          if (!Array.isArray(result)) throw new Error("Invalid agents response");
          agents = result;
          return true;
        });
    }
    function refreshLog() { logRefreshes++; return Promise.resolve(); }
    function refreshUsage() { usageRefreshes++; return Promise.resolve(); }
    function setOffline() {
      connectionEpoch++;
      cancelActiveRequests();
      connectionState = "offline";
      controlsEnabled = false;
    }
    ${heartbeat}
    connectionState = "reconnecting";
  `, context);
  return context;
}

(async () => {
  const unsupported = transportContext(() => Promise.resolve({
    ok: false, status: 404, text: () => Promise.resolve("Not found"),
  }));
  await assert.rejects(vm.runInContext("api('/api/spawn/options')", unsupported),
    error => error.status == 404 && error.message == "Not found");

  let pending;
  const hungFetch = () => new Promise(resolve => { pending = resolve; });
  const hung = transportContext(hungFetch);
  const heartbeat = vm.runInContext("api('/api/agents', { __heartbeat: true, __timeout: 20 })", hung);
  for (let i = 0; i < 30; i++) await Promise.resolve();
  await tick(20);
  await assert.rejects(heartbeat, /timed out/);
  assert.ok(pending, "the heartbeat started a request");

  let bodySignal;
  const bodyFetch = (url, options) => {
    bodySignal = options.signal;
    return Promise.resolve({
    ok: true,
    status: 200,
    json: () => new Promise(() => {}),
    });
  };
  const body = transportContext(bodyFetch);
  const bodyRequest = vm.runInContext("api('/api/agents', { __heartbeat: true, __timeout: 20 })", body);
  for (let i = 0; i < 30; i++) await Promise.resolve();
  await tick(20);
  await assert.rejects(bodyRequest, /timed out/);
  assert.equal(bodySignal.aborted, true, "a hung response body aborts its fetch");

  let sends = 0;
  const mutation = transportContext(() => {
    sends++;
    return Promise.reject(new TypeError("network failed"));
  });
  await assert.rejects(
    vm.runInContext("api('/api/send', { method: 'POST', __timeout: 20 })", mutation),
    /network failed|timed out/
  );
  assert.equal(sends, 1, "a mutation transport error is never replayed");

  let heartbeatCalls = 0;
  let resolveHeartbeat;
  const singleFlight = heartbeatContext(() => {
    heartbeatCalls++;
    return new Promise(resolve => { resolveHeartbeat = resolve; });
  });
  const first = vm.runInContext("heartbeat()", singleFlight);
  const second = vm.runInContext("heartbeat()", singleFlight);
  for (let i = 0; i < 30; i++) await Promise.resolve();
  assert.equal(heartbeatCalls, 1, "heartbeat requests do not overlap");
  await tick(20);
  assert.equal(await first, false, "a hung heartbeat returns disconnected");
  assert.equal(vm.runInContext("connectionState", singleFlight), "reconnecting");
  assert.equal(vm.runInContext("controlsEnabled", singleFlight), false);
  assert.equal(await second, false, "the overlapping call shares the first heartbeat");

  const falseSuccess = heartbeatContext(() => Promise.resolve({
    ok: true, status: 200, json: () => Promise.resolve({ agents: [] }),
  }));
  assert.equal(await vm.runInContext("heartbeat()", falseSuccess), false);
  assert.equal(vm.runInContext("connectionState", falseSuccess), "reconnecting");
  assert.equal(vm.runInContext("controlsEnabled", falseSuccess), false);

  const recovered = heartbeatContext(() => Promise.resolve({
    ok: true, status: 200, json: () => Promise.resolve([]),
  }));
  assert.equal(await vm.runInContext("heartbeat()", recovered), true);
  assert.equal(vm.runInContext("connectionState", recovered), "connected");
  assert.equal(vm.runInContext("controlsEnabled", recovered), true);
  assert.equal(vm.runInContext("logRefreshes", recovered), 1);
  assert.equal(vm.runInContext("usageRefreshes", recovered), 1);

  let resolveOffline;
  const offline = heartbeatContext(() => new Promise(resolve => { resolveOffline = resolve; }));
  const offlineRequest = vm.runInContext("heartbeat()", offline);
  for (let i = 0; i < 30; i++) await Promise.resolve();
  vm.runInContext("navigator.onLine = false; setOffline()", offline);
  resolveOffline({ ok: true, status: 200, json: () => Promise.resolve([]) });
  assert.equal(await offlineRequest, false);
  assert.equal(vm.runInContext("connectionState", offline), "offline");
  assert.equal(vm.runInContext("controlsEnabled", offline), false);

  const localWhileOffline = heartbeatContext(() => Promise.resolve({
    ok: true, status: 200, json: async () => [],
  }));
  vm.runInContext("navigator.onLine = false; setOffline()", localWhileOffline);
  assert.equal(await vm.runInContext("heartbeat()", localWhileOffline), true,
    "a reachable local server recovers without a browser online event");
  assert.equal(vm.runInContext("connectionState", localWhileOffline), "connected");
  vm.runInContext(functionSource("canPoll"), localWhileOffline);
  assert.equal(vm.runInContext("canPoll()", localWhileOffline), true);
  await vm.runInContext("api('/api/send', { method: 'POST' })", localWhileOffline);

  let resolveStale;
  const stale = heartbeatContext(() => new Promise(resolve => { resolveStale = resolve; }));
  const staleRequest = vm.runInContext("heartbeat()", stale);
  for (let i = 0; i < 30; i++) await Promise.resolve();
  vm.runInContext("authGeneration++; cancelActiveRequests()", stale);
  resolveStale({ ok: true, status: 200, json: () => Promise.resolve([]) });
  assert.equal(await staleRequest, false);
  assert.equal(vm.runInContext("connectionState", stale), "reconnecting");
  assert.equal(vm.runInContext("controlsEnabled", stale), false);

  let badTokenLocks = 0;
  const badToken = heartbeatContext(() => Promise.resolve({
    ok: false, status: 403, text: () => Promise.resolve("bad token"),
  }), () => { badTokenLocks++; });
  assert.equal(await vm.runInContext("heartbeat()", badToken), false);
  assert.equal(badTokenLocks, 1, "only a validated bad-token response locks the session");

  const cancelled = transportContext(() => Promise.resolve({ ok: true, json: () => Promise.resolve([]) }));
  const cancelledRequest = vm.runInContext(`
    (() => {
      let taskRan = false;
      const scope = requestScope(20);
      scope.cancel();
      const promise = requestDeadline(() => { taskRan = true; }, scope);
      promise.taskRan = () => taskRan;
      return promise;
    })()
  `, cancelled);
  await assert.rejects(cancelledRequest, /timed out/);
  assert.equal(cancelledRequest.taskRan(), false, "an already-cancelled request does not start its task");

  let safariRequests = 0;
  const safariStatuses = [];
  const safari = transportContext(() => {
    safariRequests++;
    return Promise.reject(new TypeError("Load failed"));
  });
  Object.assign(safari, {
    current: 11, sending: false, uploading: false, agents: [{ pid: 11, writable: true }],
    updateComposer() {}, feedback() {}, setStatus(message) { safariStatuses.push(message); },
  });
  vm.runInContext(functionSource("send"), safari);
  assert.equal(await vm.runInContext("send({ text: 'hello' })", safari), false);
  assert.equal(safariRequests, 1, "Safari failures never replay a mutation");
  assert.ok(safariStatuses.some(message => message.includes("may have been delivered")));

  let finishUpload;
  const upload = transportContext(() => new Promise(resolve => { finishUpload = resolve; }));
  upload.FileReader = class {
    readAsDataURL() { this.result = "data:image/png;base64,fixture"; this.onload(); }
  };
  vm.runInContext(functionSource("uploadImage"), upload);
  let uploadSettled = false;
  const slowUpload = vm.runInContext("uploadImage({})", upload);
  slowUpload.then(() => { uploadSettled = true; }, () => { uploadSettled = true; });
  for (let i = 0; i < 30; i++) await Promise.resolve();
  await tick(16000);
  assert.equal(uploadSettled, false, "uploads can exceed the terminal mutation deadline");
  finishUpload({ ok: true, json: async () => ({ path: "/tmp/image.png" }) });
  assert.equal(await slowUpload, "/tmp/image.png");
  const stalledUpload = vm.runInContext("uploadImage({})", upload);
  const stalledRejected = assert.rejects(stalledUpload, /timed out/);
  for (let i = 0; i < 30; i++) await Promise.resolve();
  await tick(90000);
  await stalledRejected;

  let resolveTextSend;
  const textDraft = { value: "first draft" };
  const textCtx = vm.createContext({
    current: 11,
    sending: false,
    uploading: false,
    composerRevision: 0,
    $: id => id == "#msg" ? textDraft : null,
    addEcho() {},
    showTyping() {},
    scrollToLatest() {},
    resizeComposer() {},
    renderHeldPromptBar() {},
    markEchoFailed() {},
    send: () => new Promise(resolve => { resolveTextSend = resolve; }),
  });
  vm.runInContext(functionSource("sendText"), textCtx);
  vm.runInContext("sendText('first draft', current, true)", textCtx);
  textDraft.value = "newer draft";
  vm.runInContext("composerRevision++", textCtx);
  resolveTextSend(true);
  for (let i = 0; i < 4; i++) await Promise.resolve();
  assert.equal(textDraft.value, "newer draft", "a newer text draft survives an older send response");

  vm.runInContext("sendText('an earlier failed message')", textCtx);
  resolveTextSend(true);
  for (let i = 0; i < 4; i++) await Promise.resolve();
  assert.equal(textDraft.value, "newer draft", "retrying an older echo does not clear the current draft");

  textDraft.value = " same message ";
  vm.runInContext("sendText('same message')", textCtx);
  resolveTextSend(true);
  for (let i = 0; i < 4; i++) await Promise.resolve();
  assert.equal(textDraft.value, " same message ", "retry never owns an identical pre-existing draft");
  vm.runInContext("sendText('same message', current, true)", textCtx);
  resolveTextSend(true);
  for (let i = 0; i < 4; i++) await Promise.resolve();
  assert.equal(textDraft.value, "", "confirmed composer submit clears its own unchanged draft");

  const retryBody = app.slice(app.indexOf('  const f = e.target.closest(".m.user.failed");'),
    app.indexOf('\n});', app.indexOf('  const f = e.target.closest(".m.user.failed");')));
  Object.assign(textCtx, {
    pendingImage: null, feedback() {},
    e: { target: { closest: () => ({ textContent: "retry me", remove() {} }) } },
  });
  vm.runInContext("function retryEcho() { " + retryBody + "\n}", textCtx);
  textDraft.value = "retry me";
  vm.runInContext("retryEcho()", textCtx);
  resolveTextSend(true);
  for (let i = 0; i < 4; i++) await Promise.resolve();
  assert.equal(textDraft.value, "", "successful bubble retry clears the matching unchanged draft");
  textDraft.value = "new draft";
  vm.runInContext("retryEcho()", textCtx);
  resolveTextSend(true);
  for (let i = 0; i < 4; i++) await Promise.resolve();
  assert.equal(textDraft.value, "new draft", "bubble retry preserves a different draft");

  const imageURL = [];
  let resolveImageSend;
  const oldImage = { blob: {}, url: "old", revision: 1 };
  const newImage = { blob: {}, url: "new", revision: 2 };
  const imageInput = { value: "caption" };
  const imageCtx = vm.createContext({
    current: 11,
    sending: false,
    uploading: false,
    composerRevision: 0,
    pendingImage: oldImage,
    pendingImageRevision: 1,
    MAX_SEND_CHARS: 8000,
    $: id => id == "#msg" ? imageInput : null,
    URL: { revokeObjectURL(url) { imageURL.push(url); } },
    setUploading() {},
    uploadImage: async () => "/tmp/uploaded.png",
    send: () => new Promise(resolve => { resolveImageSend = resolve; }),
    addEcho() {},
    showTyping() {},
    scrollToLatest() {},
    resizeComposer() {},
    feedback() {},
    setStatus() {},
    restoreAttachment() {},
    clearPendingImage() {},
    renderAttachPreview() {},
    pendingEcho: null,
    awaitingReply: false,
  });
  vm.runInContext(functionSource("submitComposer"), imageCtx);
  const imageSend = vm.runInContext("submitComposer()", imageCtx);
  for (let i = 0; i < 30; i++) await Promise.resolve();
  // Set the replacement on the original context after the old upload has reached send().
  imageCtx.pendingImage = newImage;
  imageCtx.pendingImageRevision = 2;
  imageCtx.composerRevision++;
  resolveImageSend(true);
  await imageSend;
  assert.equal(imageCtx.pendingImage, newImage, "a newer image draft survives an older send response");
  assert.ok(!imageURL.includes("new"), "the newer image URL is not revoked by an older send");

  const restoreCtx = vm.createContext({
    current: 11,
    pendingImage: newImage,
    pendingImageRevision: 2,
    URL: { revokeObjectURL(url) { imageURL.push(url); } },
    updateComposer() {},
    feedback() {},
    setStatus() {},
  });
  vm.runInContext(functionSource("restoreAttachment"), restoreCtx);
  vm.runInContext("restoreAttachment({ blob: {}, url: 'old', revision: 1 }, 'old caption', 11)", restoreCtx);
  assert.equal(restoreCtx.pendingImage, newImage, "a failed old upload cannot replace a newer image");

  const formNodes = new Map();
  const form = vm.createContext({
    spawnOptionsCache: { providers: [{ id: "codex", label: "Codex" }], projects: [], hosts: [] },
    spawningSession: false, nsState: {}, connected: false,
    canPoll() { return form.connected; },
    $: id => {
      if (!formNodes.has(id)) formNodes.set(id, { querySelectorAll: () => [] });
      return formNodes.get(id);
    },
    esc: String, escAttr: String, providerLogo: () => "",
  });
  vm.runInContext(functionSource("renderNewSessionForm"), form);
  vm.runInContext("renderNewSessionForm()", form);
  assert.equal(formNodes.get("#nsstart").disabled, true, "form refresh cannot enable Start while offline");
  form.connected = true;
  vm.runInContext("renderNewSessionForm()", form);
  assert.equal(formNodes.get("#nsstart").disabled, false);

  const slashInput = { value: "/help" };
  const slash = vm.createContext({
    current: 11, sending: false, uploading: false, pendingImage: null, composerRevision: 0,
    agents: [{ pid: 11, writable: true, screen: true }],
    $: () => slashInput, isSlashCommand: () => true,
    send: async () => true, openMirror() {}, resizeComposer() {}, renderHeldPromptBar() {},
  });
  vm.runInContext(functionSource("openCommandMirror") + "\n" + functionSource("submitComposer"), slash);
  await vm.runInContext("submitComposer()", slash);
  assert.equal(slashInput.value, "", "confirmed slash command clears its own draft");
  slashInput.value = "/help";
  slash.send = async () => false;
  await vm.runInContext("submitComposer()", slash);
  assert.equal(slashInput.value, "/help", "failed slash command preserves its draft");

  console.log("remote lifecycle authority and deadline tests passed");
})().catch(error => {
  console.error(error);
  process.exit(1);
});
