"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const app = fs.readFileSync(path.join(__dirname, "../Sources/Toki/Resources/webui/app.js"), "utf8");
const nodes = Object.fromEntries([
  "modelpicker", "newsession", "confirm", "modelmirror", "screen", "paircontrols", "connectmethods", "pairtitle", "pairinstructions", "paircode", "legacyauth",
].map(id => ["#" + id, { hidden: false, focus() { this.focused = true; }, setAttribute() {} }]));
const ctx = vm.createContext({
  modelMirror: { timer: 42, openedKeys: false }, pendingConfirmAction: () => {},
  clearTimeout(id) { assert.equal(id, 42); },
  authGeneration: 0, TOKEN: "expired", tokenTransport: "header", transportProbe: null,
  transportProbeGeneration: 0, connectionState: "connected", mpAgent: { pid: 11 },
  $: id => nodes[id], document: { body: { classList: { add() {} } } },
  cancelActiveRequests() {}, clearSession() {}, setDocTitle() {}, setPairStatus() {}, setAgentListOpen() {},
});
for (const name of ["lockApp", "closeModelPicker", "closeNewSession", "closeModelMirror"]) {
  const source = app.match(new RegExp("^function " + name + "\\([\\s\\S]*?^}", "m"));
  assert.ok(source, name);
  vm.runInContext(source[0], ctx);
}
ctx.lockApp();
assert.equal(nodes["#modelpicker"].hidden, true, "expired authentication must dismiss the model sheet");
assert.equal(nodes["#newsession"].hidden, true, "expired authentication must dismiss the new session sheet");
assert.equal(ctx.pendingConfirmAction, null);
assert.equal(nodes["#confirm"].hidden, true);
assert.equal(ctx.modelMirror, null);
assert.equal(nodes["#modelmirror"].hidden, true);
assert.equal(ctx.mpAgent, null);
assert.equal(ctx.TOKEN, "");
assert.equal(nodes["#paircontrols"].hidden, false);
assert.equal(nodes["#paircode"].focused, true);

// The legacy opt-in is offered instead of locking the user out, and it keeps the session: only
// the transport changes, so the user does not need a new pairing code.
const promptSource = app.match(/^function showLegacyAuthPrompt\([\s\S]*?^}/m);
assert.ok(promptSource, "showLegacyAuthPrompt");
vm.runInContext(promptSource[0], ctx);
ctx.connectionState = "reconnecting";
ctx.TOKEN = "session";
ctx.showLegacyAuthPrompt();
assert.equal(nodes["#legacyauth"].hidden, false, "the legacy opt-in must be offered");
assert.equal(nodes["#paircontrols"].hidden, true, "the code entry is not needed for the opt-in");
assert.equal(ctx.TOKEN, "session", "the legacy prompt must not clear the session");
console.log("remote authentication overlay tests passed");
