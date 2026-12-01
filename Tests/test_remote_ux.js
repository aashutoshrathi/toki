"use strict";

const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const root = path.join(__dirname, "..", "Sources", "Toki", "Resources", "webui");
const html = fs.readFileSync(path.join(root, "index.html"), "utf8");
const app = fs.readFileSync(path.join(root, "app.js"), "utf8");
const css = fs.readFileSync(path.join(root, "styles.css"), "utf8");

assert.match(html, /<textarea id="msg"/);
assert.match(html, /Return adds a line/);
assert.match(html, /Ctrl \+ Return sends/);
assert.match(html, /aria-keyshortcuts="Meta\+Enter Control\+Enter"/);
// The send button is a labelled pill rather than an icon: it is the one control in the
// composer that should pull the eye, and an unlabelled arrow made it a guess.
assert.match(html, /<button id="send"[^>]+>Send<\/button>/);
// The composer is two rows now, so the field gets the full width and the tools sit under it.
assert.match(html, /<div class="composer-top">/);
assert.match(html, /<div class="composer-actions">/);
assert.match(html, /<span class="composer-avatar" id="composeravatar"/);
assert.match(html, /<button id="expand"/);
// Every control that carried wiring has to survive the restructure.
for (const id of ["msg", "attach", "model", "screen", "clear", "send"]) {
  assert.match(html, new RegExp('id="' + id + '"'), id + " went missing from the composer");
}
assert.match(css, /\.composer\.expanded textarea/);
assert.match(html, /<small>Reject<\/small>/);
assert.match(app, /Approve<\/button>/);
assert.match(app, /Reject<\/button>/);
assert.match(app, /navigator\.vibrate/);
assert.match(app, /e\.preventDefault\(\)/);
assert.match(app, /e\.metaKey\s*\|\|\s*e\.ctrlKey/);
assert.match(app, /function resizeComposer/);
assert.match(app, /new ResizeObserver/);
assert.match(app, /if\s*\(!pid\s*\|\|\s*sending\s*\|\|\s*uploading\)\s*return/);
// An awaited send (image upload) is bound to the agent chosen at Send, not the live `current`.
assert.match(app, /async function send\(body, pid = current\)/);
assert.match(app, /await send\(\{ text: message \}, pid\)/);
assert.match(app, /Sent \\u2713 via/);
// Only a composer submission may clear its draft after a confirmed send.
assert.match(app, /function sendText/);
assert.match(app, /function submitComposer/);
assert.match(app, /sendText\(caption, pid, true\)/);
assert.match(app, /function addEcho/);
assert.match(app, /pendingEcho/);
// A typing indicator covers the wait for the reply, and is reconciled against the polled transcript.
assert.match(app, /function showTyping/);
assert.match(app, /awaitingReply/);
assert.match(css, /\.m\.typing/);
assert.match(css, /@keyframes tblink/);
// Tap-to-retry on a failed message, and the question/approval panel is dismissed on answer.
assert.match(app, /\.m\.user\.failed/);
assert.match(app, /f\.remove\(\);\s*feedback\("tap"\);\s*sendText\(text, current, !pendingImage\)/);
assert.match(app, /\$\("#alert"\)\.style\.display\s*=\s*"none"/);
assert.match(css, /Tap to retry/);
// Privacy toggle masks agent names in the picker for recordings.
assert.match(html, /id="privacytoggle"/);
assert.match(app, /function dispTitle/);
assert.match(app, /privacyMode/);
assert.match(css, /body\.privacy/);
// The picker shows each agent's folder under its title, and the privacy toggle masks that too.
assert.match(app, /function agentRow/);
assert.match(app, /function dispPath/);
assert.match(app, /dispPath\(a\.path\)/);
assert.match(app, /class="tp"/);
assert.match(css, /#dd \.tp\{/);
// The picker is capped to the room left above the footer. The footer is painted over the header,
// so a list sized as a flat slice of the viewport ran its last rows behind the key pad, and the
// composer growing (or a mirrored screen) moved that edge without the list ever hearing about it.
assert.match(app, /function sizeAgentList/);
assert.match(app, /function setAgentListOpen/);
assert.match(app, /\$\("footer"\)\.getBoundingClientRect\(\)\.top/);
assert.match(app, /window\.visualViewport/);
assert.match(app, /setProperty\("--dd-max"/);
assert.match(app, /window\.addEventListener\("resize", sizeAgentList\)/);
assert.match(css, /max-height:var\(--dd-max,60vh\)/);
// While it is open the picker outranks the footer, so a list clamped to its floor stays readable.
assert.match(css, /header:has\(#dd\.open\)\{z-index:6\}/);
// Every open goes through the helper: a raw class toggle would leave the list unmeasured.
assert.ok(!/\$\("#dd"\)\.classList\.(toggle|add)\("open"\)/.test(app),
          "the picker is opened without sizing it against the footer");
// A Clear button sends /clear, behind a confirm tap: it sits beside Send and cannot be undone.
assert.match(html, /id="clear"/);
assert.match(app, /function clearContext/);
assert.match(app, /send\(\{\s*text:\s*"\/clear"\s*\}\)/);
assert.match(app, /setClearArmed\(true\)/);
assert.match(app, /if\s*\(!clearArmed\)/);
assert.match(css, /#clear\.armed\{/);
// Clearing drops the log itself rather than waiting for the server to notice the new session, and
// a poll already in flight against the old transcript is discarded instead of appended.
assert.match(app, /function resetTranscript/);
assert.match(app, /if\s*\(ok\)\s*resetTranscript\(\)/);
assert.match(app, /const epoch = logEpoch/);
assert.match(app, /if\s*\(epoch\s*!=\s*logEpoch\)\s*return/);
assert.match(app, /if\s*\(logInflight\)/);
assert.match(app, /if\s*\(reqOffset\s*!=\s*offset\)\s*return/);
assert.match(app, /r\.session\s*!==\s*logSession/);
// Every kind of message links its URLs: the agent's reply through the Markdown renderer, your own
// messages and the tool rows through linkify, which escapes as it goes.
assert.match(app, /const linkify = renderMarkdown\.linkify/);
assert.match(app, /d\.innerHTML = linkify\(e\.text\)/);
assert.match(app, /d\.innerHTML = linkify\(text\)/);
assert.match(app, /function dispLinked/);
assert.match(app, /dispLinked\(e\.text \|\| ""\)/);
assert.match(app, /dispLinked\(e\.detail\)/);
// Tapping a link inside a message that failed to send opens the link instead of retrying the send.
assert.match(app, /if\s*\(e\.target\.closest\("a"\)\)\s*return/);
assert.match(css, /\.m a\{/);
assert.match(css, /\.user a\{/);
assert.match(css, /#alert \.qq a\{/);

// Restyled question banner (header label + badge/label option layout) and film grain.
assert.match(app, /class="ahead"/);
assert.match(app, /data-opt="\$\{qi\}:\$\{oi\}"/);
assert.match(app, /class="mark \$\{q\.multi \? "box" : "radio"\}"/);
assert.match(app, /<span class="olab">/);
assert.match(css, /feTurbulence/);
assert.match(css, /button:not\(:disabled\):active/);
assert.match(css, /\.decision\.reject/);
assert.match(css, /min-height:44px/);

// Multi-select / multi-question pickers: options toggle in place and a Submit button turns the
// accumulated choices into the keystrokes each TUI needs.
assert.match(app, /function buildKeySequence/);
assert.match(app, /function toggleOption/);
// Sarvam's picker submits on the option number itself: no Tab (that opens its notes field) and
// no trailing Enter (that would resubmit), so it rides Antigravity's digits-only branch.
assert.match(app, /provider == "antigravity" \|\| provider == "sarvam"/);
assert.match(app, /provider != "antigravity" && provider != "sarvam"/);
assert.match(app, /data-submit="1"/);
assert.match(app, /send\(\{ keys \}\)/);
// Submit is gated on every question being answered, and the pending answer is keyed by agent pid,
// so a partial answer is never delivered and one agent's picks never leak to another.
assert.match(app, /function answerComplete\(qs, sel\)/);
assert.match(app, /answerComplete\(answer\.questions, answer\.sel\)/);
assert.match(app, /questionSignature\(a\.pid,/);
// Signature is collision-proof (JSON), not delimiter-joined.
assert.match(app, /return JSON\.stringify\(\[pid, provider,/);
// Options expose their checked state to assistive tech, and a failed submit keeps the picks.
assert.match(app, /role="\$\{q\.multi \? "checkbox" : "radio"\}" aria-checked="\$\{on\}"/);
assert.match(app, /const ok = await send\(\{ keys \}\)/);

// The browser tab title is "<machine> - <chat>", the footer's numbered Choice keys still type into
// the terminal, and leaving an active session asks first.
assert.match(app, /function setDocTitle/);
assert.match(app, /agent\.machine \+ " - " \+ chat/);
assert.match(app, /await send\(\{ text: b\.dataset\.text, raw: true \}\)/);
assert.match(app, /function showDisconnectConfirm/);
assert.match(app, /\$\("#home"\)\.addEventListener\("click", showDisconnectConfirm\)/);
assert.match(html, /id="confirm"[^>]*role="dialog"[^>]*aria-modal="true"/);
assert.match(html, /id="confirmok"/);
assert.match(css, /#confirm\[hidden\]\{display:none\}/);
assert.match(css, /\.opt \.mark\.box/);
assert.match(css, /\.opt\.on \.mark/);
assert.match(css, /\.decision-row\.one/);

// Image input: an attachment can be picked, pasted, or shot, previewed, then uploaded to the Mac
// and referenced by path in the reply.
assert.match(app, /function uploadImage/);
assert.match(app, /"\/api\/upload"/);
// A caption-less image sends "Image: <path>", never a bare "/path" the TUI reads as a slash command.
assert.match(app, /"Image: " \+ path/);
assert.match(app, /function setPendingImage/);
assert.match(app, /addEventListener\("paste"/);
assert.match(html, /id="fileinput"[^>]*accept="image\/\*"/);
assert.match(html, /id="attach"/);
assert.match(html, /id="attachpreview"/);
assert.match(css, /#attachpreview img/);

// Every element app.js reaches for at load must exist in the page. A missing one throws on the
// first line that touches it and takes the whole script down with it, which looks from the phone
// like the app simply never started.
const RUNTIME_IDS = new Set(["typing"]); // created by showTyping, never in the served HTML
const pageIds = new Set([...html.matchAll(/id="([^"]+)"/g)].map(m => m[1]));
const wanted = new Set([
  ...[...app.matchAll(/\$\("#([a-zA-Z0-9_-]+)"\)/g)].map(m => m[1]),
  ...[...app.matchAll(/getElementById\("([a-zA-Z0-9_-]+)"\)/g)].map(m => m[1]),
]);
const missing = [...wanted].filter(id => !pageIds.has(id) && !RUNTIME_IDS.has(id));
assert.deepEqual(missing, [], "app.js selects ids that index.html does not define: " + missing);

// Replacing option nodes on each poll must preserve keyboard focus.
const document = { activeElement: null };
function node(id, dataset = {}) {
  const classes = new Set();
  return {
    id, dataset, hidden: false, disabled: false, attrs: {}, style: {}, children: [],
    classList: {
      contains: name => classes.has(name),
      toggle(name, on) { if (on) classes.add(name); else classes.delete(name); },
    },
    setAttribute(name, value) { this.attrs[name] = String(value); },
    focus() { document.activeElement = this; },
    scrollIntoView() {},
    contains(other) { return this.children.includes(other); },
    querySelectorAll() { return this.children; },
    querySelector() { return this.children.find(child => child.attrs["aria-selected"] == "true"); },
  };
}
const ids = ["dd", "ddbtn", "ddlist", "sessionhead", "terminalkeys", "terminaltoggle", "readonly", "attach",
  "model", "screen", "modelrefresh", "expand", "send", "clear", "fileinput", "msg", "composeravatar",
  "modelmirror", "modelscreen", "mmlabel", "paircode", "manualhost", "manualtoken", "pairstatus",
  "drawernewbtn", "nsstart"];
const nodes = Object.fromEntries(ids.map(id => ["#" + id, node(id)]));
const key = node("key", { key: "enter" });
const inputIDs = ["attach", "model", "send", "clear", "fileinput", "msg"];
const navigationIDs = ["terminaltoggle", "expand", "modelrefresh", "screen"];
const footerControls = [...inputIDs, ...navigationIDs].map(id => nodes["#" + id]).concat(key);
document.querySelectorAll = selector => selector == "footer button,footer input,footer textarea"
  ? footerControls
  : [];
Object.defineProperty(nodes["#ddlist"], "innerHTML", {
  set(value) {
    this.markup = value;
    this.children = [...value.matchAll(/<button[^>]*aria-selected="([^"]+)"[^>]*data-pid="([^"]+)"/g)]
      .map(([, selected, pid]) => {
        const item = node("", { pid });
        item.attrs["aria-selected"] = selected;
        return item;
      });
  },
});

let resetCount = 0;
let attachmentClearCount = 0;
const context = vm.createContext({
  document, $: id => nodes[id],
  escAttr: s => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;"),
  agents: [
    { pid: 11, title: "One", provider: "codex", writable: true, screen: true, uploads: true },
    { pid: 22, title: "Two", provider: "claude", writable: true },
    { pid: 33, title: "Read only", provider: "zed", writable: false },
  ],
  current: 11, sending: false, uploading: false, modelMirror: null,
  connectionState: "connected", authGeneration: 0, TOKEN: "session", started: true,
  composerRevision: 0,
  MODEL_COMMANDS: { codex: "/model" },
  agentRow: a => a.title, plainTitle: t => t,
  providerLogo: () => "logo", providerLabel: p => p,
  setDocTitle() {}, sizeAgentList() {}, refreshLog() {}, refreshModelMirror() {}, renderT3Open() {},
  renderHeldPromptBar() {},
  resetTranscript() { resetCount++; }, clearPendingImage() { attachmentClearCount++; },
  setTimeout() { return 1; }, clearTimeout() {},
});
for (const name of ["setPairStatus", "setAgentListOpen", "handleAgentPickerKeydown", "renderAgents",
  "updateComposer", "setTerminalControlsOpen", "openMirror", "closeModelMirror"]) {
  const found = app.match(new RegExp("^function " + name + "\\([\\s\\S]*?^}", "m"));
  assert.ok(found, name + " must be a top-level function");
  vm.runInContext(found[0], context);
}
function run(code) { return vm.runInContext(code, context); }
function press(key, shiftKey = false) {
  const event = { key, shiftKey, prevented: false, preventDefault() { this.prevented = true; }, stopPropagation() {} };
  context.handleAgentPickerKeydown(event);
  return event;
}

run("renderAgents()");
nodes["#ddbtn"].focus();
press("ArrowDown");
assert.equal(nodes["#ddbtn"].attrs["aria-expanded"], "true");
assert.equal(document.activeElement.dataset.pid, "11");
press("ArrowDown");
assert.equal(document.activeElement.dataset.pid, "22");
run("renderAgents()");
assert.equal(document.activeElement.dataset.pid, "22", "polling must preserve the focused option");
press("End");
assert.equal(document.activeElement.dataset.pid, "33");
press("ArrowDown");
assert.equal(document.activeElement.dataset.pid, "11", "arrow navigation wraps");
press("Home");
assert.equal(document.activeElement.dataset.pid, "11");
press("ArrowUp");
assert.equal(document.activeElement.dataset.pid, "33");
document.activeElement.onclick({ stopPropagation() {} });
assert.equal(run("current"), 33);
assert.equal(resetCount, 1);
assert.equal(attachmentClearCount, 1, "switching sessions must drop the previous attachment");
assert.equal(document.activeElement, nodes["#ddbtn"]);
assert.equal(nodes["#ddbtn"].attrs["aria-expanded"], "false");

press("ArrowDown");
run("agents = agents.filter(a => a.pid != 33); current = 11; renderAgents()");
assert.equal(document.activeElement.dataset.pid, "11", "ended sessions fall back to the selected option");
press("Escape");
assert.equal(document.activeElement, nodes["#ddbtn"]);
assert.equal(nodes["#ddbtn"].attrs["aria-expanded"], "false");
press("ArrowDown");
assert.equal(press("Tab").prevented, false, "Tab must continue to the next page control");
assert.equal(document.activeElement, nodes["#ddbtn"]);
press("ArrowDown");
assert.equal(press("Tab", true).prevented, true, "Shift-Tab returns to the trigger");
press("ArrowDown");
run("agents = []; renderAgents()");
assert.equal(document.activeElement, nodes["#ddbtn"]);
// Drawer stays openable even with 0 agents and spawnSupported=false so Disconnect stays reachable.
assert.equal(nodes["#ddbtn"].attrs["aria-expanded"], "true");
run("setAgentListOpen(false); setAgentListOpen(true)");
assert.equal(nodes["#ddbtn"].attrs["aria-expanded"], "true");
run("setAgentListOpen(false)");
assert.equal(nodes["#ddbtn"].attrs["aria-expanded"], "false");

run(`agents = [{ pid: '1" onfocus="alert(1)', title: "Hostile", provider: "codex", writable: true }]; renderAgents()`);
assert.match(nodes["#ddlist"].markup, /data-pid="1&quot; onfocus=&quot;alert\(1\)"/);
assert.ok(!nodes["#ddlist"].markup.includes('" onfocus="'), "a raw quote from the agent pid reached the markup");
run("agents = []");

// A send/upload blocks every terminal-input route, while layout and dismissal remain operable.
for (const state of ["sending = true; uploading = false", "sending = false; uploading = true"]) {
  run(state + "; updateComposer({pid:11, provider:'codex', writable:true, screen:true, uploads:true})");
  for (const id of inputIDs) assert.equal(nodes["#" + id].disabled, true, id + " must be gated");
  assert.equal(key.disabled, true);
  for (const id of navigationIDs) assert.equal(nodes["#" + id].disabled, false, id + " must remain operable");
}
run("sending = false; uploading = false; updateComposer({pid:11,provider:'codex',writable:true})");
assert.equal(nodes["#send"].disabled, false);
run("agents = [{pid:11,title:'One',provider:'codex',writable:true}]; current = 99; renderAgents()");
assert.equal(nodes["#send"].disabled, true, "a missing selected session must not enable Send for another agent");
assert.match(nodes["#sessionhead"].innerHTML, /Selected session unavailable/);
run("current = 11; renderAgents()");
assert.equal(nodes["#send"].disabled, false, "selecting a live session enables Send again");
run("connectionState = 'offline'; updateComposer({pid:11,provider:'codex',writable:true})");
assert.equal(nodes["#send"].disabled, true);
assert.equal(nodes["#drawernewbtn"].disabled, true);
assert.equal(nodes["#nsstart"].disabled, true);
run("connectionState = 'connected'; updateComposer({pid:11,provider:'codex',writable:true})");
run("updateComposer({pid:33,provider:'zed',writable:false})");
for (const id of inputIDs) assert.equal(nodes["#" + id].disabled, true);
assert.equal(key.disabled, true);

assert.match(html, /id="terminalkeys"[^>]*hidden/);
run("setTerminalControlsOpen(false); openMirror({pid:11}, 'Live terminal', 'Reading', 250)");
assert.equal(nodes["#terminalkeys"].hidden, false, "mirroring must reveal the terminal keys");
assert.equal(nodes["#terminaltoggle"].attrs["aria-expanded"], "true");
assert.equal(nodes["#screen"].attrs["aria-pressed"], "true", "terminal button must highlight while open");
run("closeModelMirror()");
assert.equal(nodes["#screen"].attrs["aria-pressed"], "false", "terminal button highlight clears on collapse");
run("setTerminalControlsOpen(false)");
assert.equal(nodes["#terminalkeys"].hidden, true);

assert.match(html, /id="pairstatus"[^>]*role="status"[^>]*aria-live="polite"/);
assert.match(html, /id="paircode"[\s\S]*?aria-describedby="pairinstructions pairstatus"/);
run("setPairStatus('Enter all six digits.', 'paircode')");
assert.equal(document.activeElement, nodes["#paircode"]);
assert.equal(nodes["#paircode"].attrs["aria-invalid"], "true");
assert.equal(nodes["#pairstatus"].textContent, "Enter all six digits.");
run("setPairStatus('Network unavailable')");
assert.equal(nodes["#paircode"].attrs["aria-invalid"], "false", "network failures are not invalid codes");

// Mobile redesign contracts: inline model pill + native switcher, + New Session sheet,
// collapsible tool groups, inline edit diffs, @file & / autocomplete, capability-gated keys,
// cross-agent attention jump, segmented OTP cells, and touch-visible quota metadata.
assert.match(html, /id="modelpicker"[^>]*role="dialog"/);
assert.match(html, /id="newsession"[^>]*role="dialog"/);
assert.match(html, /id="modellabel"/);
assert.match(html, /id="attentionjump"/);
assert.match(html, /id="acmenu"/);
assert.match(html, /id="keyctrlc"[^>]*data-key="ctrl_c"[^>]*hidden/);
assert.match(html, /id="keyshifttab"[^>]*data-key="shift_tab"[^>]*hidden/);
assert.match(html, /id="otpwrap"/);
assert.match(html, /id="dddrawer"/);
assert.doesNotMatch(html, /id="modelclose"/);
assert.doesNotMatch(html, /id="mmkeys"/);
assert.match(css, /#screen\[aria-pressed="true"\]/);
assert.match(app, /"\/api\/close"/);
assert.match(app, /function showCloseSessionConfirm/);
assert.match(app, /function collapseCompletedTools/);
assert.match(app, /function renderDiffHTML/);
assert.match(app, /function openModelPicker/);
assert.match(app, /function openNewSession/);
assert.match(app, /function updateAutocomplete/);
assert.match(app, /"\/api\/spawn"/);
assert.match(app, /"\/api\/files\?pid="/);
// Review regression contracts: pairing guard, approval sig stability, autocomplete invalidation,
// spawn in-flight guard, pendingSpawnLaunch safety, closeToken, and drawer Tab traversal.
assert.match(app, /let pairingInflight = false/);
assert.match(app, /let approvalSig = null/);
assert.match(app, /if \(approvalSig === sig\) return/);
assert.match(app, /acReqId\+\+/);
assert.match(app, /let spawningSession = false/);
assert.match(app, /let pendingSpawnLaunch = null/);
assert.match(app, /let savedSpawnPrompt = ""/);
assert.match(app, /let restoredSavedPromptInSheet = false/);
assert.match(app, /function setStatus\(message, kind, onDismiss = null, dismissLabel = "Dismiss"\)/);
assert.match(app, /cwd: r\.cwd \|\| cwd/);
assert.match(app, /focusedClosePID/);
assert.match(app, /send\(\{ text: cmd \}, agent\.pid\)/);
assert.match(app, /closeToken/);
assert.match(app, /function syncCwdInput/);
assert.match(app, /drawer\.querySelectorAll\("button"\)/);

// Verify Tab / Shift-Tab traverses all controls inside #dddrawer (Close, New session, rows,
// per-row Close, and Disconnect) before leaving back to #ddbtn.
const drawerClose = node("ddclosebtn");
const drawerNewBtn = node("drawernewbtn");
const rowItem = node("row1");
const rowClose = node("row1close");
const drawerHome = node("home");
const drawerButtons = [drawerClose, drawerNewBtn, rowItem, rowClose, drawerHome];
nodes["#dddrawer"] = {
  id: "dddrawer",
  querySelectorAll(sel) { return sel == "button" ? drawerButtons : []; },
};
nodes["#drawernew"] = { id: "drawernew", hidden: false };
run("setAgentListOpen(true)");
nodes["#ddbtn"].focus();
assert.equal(press("Tab").prevented, true);
assert.equal(document.activeElement, drawerClose, "Tab enters drawer at Close button");
assert.equal(press("Tab").prevented, true);
assert.equal(document.activeElement, drawerNewBtn, "Tab reaches New session");
assert.equal(press("Tab").prevented, true);
assert.equal(document.activeElement, rowItem, "Tab reaches session row");
assert.equal(press("Tab").prevented, true);
assert.equal(document.activeElement, rowClose, "Tab reaches per-row Close button");
assert.equal(press("Tab").prevented, true);
assert.equal(document.activeElement, drawerHome, "Tab reaches Disconnect device");
assert.equal(press("Tab").prevented, false, "Tab past Disconnect closes drawer and continues");
assert.equal(document.activeElement, nodes["#ddbtn"]);
assert.equal(nodes["#ddbtn"].attrs["aria-expanded"], "false");
// Shift-Tab backwards from Disconnect returns to rowClose instead of prematurely closing.
run("setAgentListOpen(true)");
drawerHome.focus();
assert.equal(press("Tab", true).prevented, true);
assert.equal(document.activeElement, rowClose);
// Shift-Tab from first control closes drawer and returns to #ddbtn.
drawerClose.focus();
assert.equal(press("Tab", true).prevented, true);
assert.equal(document.activeElement, nodes["#ddbtn"]);
assert.equal(nodes["#ddbtn"].attrs["aria-expanded"], "false");
assert.match(app, /class="u-w-meta"/);
assert.match(app, /class="code-copy"|closest\("\.code-copy"\)/);
assert.match(html, /id="heldprompt"[^>]*hidden/);
assert.match(css, /\.tool-group/);
assert.match(css, /\.code-copy/);
assert.match(css, /#heldprompt/);
assert.match(css, /body\.has-alert #log/);
assert.match(css, /@media\(hover:none\) and \(pointer:coarse\)/);

// Delayed launch draft preservation, PID handoff, and held prompt recovery (#203).
(async () => {
  const esc = s => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  const escAttr = s => esc(s).replace(/"/g, "&quot;");
  let heldUseBtn = null;
  let heldDismissBtn = null;
  let heldRenderCount = 0;
  let resizeCount = 0;
  let refreshLogCount = 0;
  let nextAgents = [];

  const msgEl = { value: "", focused: false, focus() { this.focused = true; } };
  const statusEl = { className: "", textContent: "", innerHTML: "", querySelector() { return null; } };
  const heldBarEl = {
    hidden: true,
    _innerHTML: "",
    set innerHTML(val) {
      heldRenderCount++;
      this._innerHTML = val;
      heldUseBtn = val.includes('id="helduse"') ? { onclick: null } : null;
      heldDismissBtn = val.includes('id="helddismiss"') ? { onclick: null } : null;
    },
    get innerHTML() { return this._innerHTML; },
    querySelector(sel) {
      if (sel == "#helduse") return heldUseBtn;
      if (sel == "#helddismiss") return heldDismissBtn;
      return null;
    },
  };
  const draftNodes = { "#msg": msgEl, "#status": statusEl, "#heldprompt": heldBarEl };

  const draftCtx = vm.createContext({
    Map, Set, Array, Date, Object,
    $: id => draftNodes[id],
    esc, escAttr,
    agents: [],
    current: 11,
    loadingLog: false,
    pendingImage: null,
    recentlySpawnedPID: null,
    recentlySpawnedMeta: null,
    spawnSupported: true,
    agentsRequestSequence: 0,
    pendingSpawnLaunch: null,
    savedSpawnPrompt: "",
    savedSpawnPrompts: [],
    heldSessionPrompts: new Map(),
    heldBarSig: null,
    statusTimer: null,
    composerRevision: 0,
    authGeneration: 0,
    TOKEN: "session",
    connectionState: "connected",
    started: true,
    api: async () => nextAgents,
    notifyAttention() {},
    renderAgents() {},
    renderAttention() {},
    resetTranscript() {},
    clearPendingImage() { draftCtx.pendingImage = null; },
    resizeComposer() { resizeCount++; },
    providerLabel: p => p == "codex" ? "Codex" : p,
    feedback() {},
    refreshLog: async () => { refreshLogCount++; },
    setTimeout() { return 1; },
    clearTimeout() {},
  });

  for (const name of [
    "hasComposerText", "hasComposerDraft", "queueSavedSpawnPrompt", "consumeSavedSpawnPrompt",
    "setStatus", "renderHeldPromptBar", "restoreHeldPromptFor", "findStartupHandoff", "refreshAgents",
  ]) {
    const found = app.match(new RegExp("^(?:async )?function " + name + "\\([\\s\\S]*?^}", "m"));
    assert.ok(found, name + " must be a top-level function in app.js");
    vm.runInContext(found[0], draftCtx);
  }

  const agentA = { pid: 11, provider: "claude", cwd: "/repo-a", tty: "ttys001", writable: true, spawn: true };
  const agentC = { pid: 22, provider: "claude", cwd: "/repo-c", tty: "ttys002", writable: true, spawn: true };
  const agentB = { pid: 99, provider: "codex", cwd: "/repo-b", tty: "ttys003", writable: true, spawn: true };

  // 1. Typing after delayed /api/spawn returns pid: null and before next poll finds pid 99:
  // preserves draft and keeps active composer on Agent A while holding prompt for pid 99.
  draftCtx.current = 11;
  draftCtx.agents = [agentA, agentC];
  draftCtx.pendingSpawnLaunch = {
    provider: "codex",
    cwd: "/repo-b",
    prompt: "Audit auth flow",
    knownPids: new Set([11, 22]),
    at: Date.now(),
  };
  msgEl.value = "Finish the migration first";
  nextAgents = [agentA, agentC, agentB];
  await draftCtx.refreshAgents();

  assert.equal(msgEl.value, "Finish the migration first");
  assert.equal(draftCtx.current, 11);
  assert.equal(draftCtx.pendingSpawnLaunch, null);
  assert.equal(draftCtx.heldSessionPrompts.get(99).prompt, "Audit auth flow");
  assert.equal(heldBarEl.hidden, true, "held bar stays hidden while viewing another session");

  // 2. Switching to an unrelated session with an empty composer does not consume pid 99's prompt.
  msgEl.value = "";
  draftCtx.current = 22;
  draftCtx.restoreHeldPromptFor(22);
  assert.equal(msgEl.value, "");
  assert.equal(draftCtx.heldSessionPrompts.get(99).prompt, "Audit auth flow");

  // 3. Switching to intended session 99 while composer is empty auto-restores its held prompt.
  draftCtx.current = 99;
  draftCtx.restoreHeldPromptFor(99);
  assert.equal(msgEl.value, "Audit auth flow");
  assert.equal(draftCtx.heldSessionPrompts.has(99), false);

  // 4. Switching to 99 while composer still has a draft preserves draft, shows stable #heldprompt bar,
  // and Swap draft exchanges non-destructively (independent of #status toasts & polls).
  draftCtx.current = 11;
  msgEl.value = "Unsent note";
  draftCtx.pendingSpawnLaunch = {
    provider: "codex",
    cwd: "/repo-b",
    prompt: "Check CI logs",
    knownPids: new Set([11]),
    at: Date.now(),
  };
  nextAgents = [agentB];
  await draftCtx.refreshAgents();
  assert.equal(draftCtx.current, 99);
  assert.equal(msgEl.value, "Unsent note");
  assert.equal(heldBarEl.hidden, false);
  assert.match(heldBarEl.innerHTML, />Swap draft<\/button>/);

  // Unchanged polls must not rewrite #heldprompt (preserves keyboard focus on buttons).
  const rendersBeforePoll = heldRenderCount;
  await draftCtx.refreshAgents();
  assert.equal(heldRenderCount, rendersBeforePoll, "polling must not rewrite unchanged #heldprompt");

  // Unrelated status toasts do not hide #heldprompt.
  draftCtx.setStatus("Sent \u2713 via tmux", "success");
  assert.equal(heldBarEl.hidden, false);

  // Swap draft exchanges non-destructively; clearing #msg switches to Use prompt.
  heldUseBtn.onclick({ stopPropagation() {} });
  assert.equal(msgEl.value, "Check CI logs");
  assert.equal(draftCtx.heldSessionPrompts.get(99).prompt, "Unsent note");
  msgEl.value = "";
  draftCtx.renderHeldPromptBar(99);
  assert.match(heldBarEl.innerHTML, />Use prompt<\/button>/);
  heldUseBtn.onclick({ stopPropagation() {} });
  assert.equal(msgEl.value, "Unsent note");
  assert.equal(heldBarEl.hidden, true);
  assert.equal(draftCtx.heldSessionPrompts.has(99), false);

  // 5. Image-only draft on an exited session drops dead attachment and restores the launch prompt.
  draftCtx.current = 11;
  msgEl.value = "";
  draftCtx.pendingImage = { blob: { name: "dead.png" }, url: "blob:dead" };
  draftCtx.pendingSpawnLaunch = {
    provider: "codex",
    cwd: "/repo-b",
    prompt: "Launch after image",
    knownPids: new Set([11]),
    at: Date.now(),
  };
  nextAgents = [agentB];
  await draftCtx.refreshAgents();
  assert.equal(draftCtx.current, 99);
  assert.equal(draftCtx.pendingImage, null);
  assert.equal(msgEl.value, "Launch after image");

  // 6. Startup-window PID handoff (tmux pane PID 88 -> agent PID 89 on same TTY + cwd) keeps prompt attached,
  // while a reused TTY in a different cwd does NOT steal the held prompt.
  draftCtx.current = 88;
  msgEl.value = "Draft on tmux session";
  draftCtx.heldSessionPrompts.set(88, {
    prompt: "Sarvam task",
    provider: "sarvam",
    cwd: "/repo-s",
    tty: "ttys005",
    at: Date.now(),
  });
  draftCtx.recentlySpawnedPID = 88;
  draftCtx.recentlySpawnedMeta = { pid: 88, provider: "sarvam", cwd: "/repo-s", tty: "ttys005", at: Date.now() };
  nextAgents = [{ pid: 89, provider: "sarvam", cwd: "/repo-s", tty: "ttys005", writable: true, spawn: true }];
  await draftCtx.refreshAgents();
  assert.equal(draftCtx.current, 89);
  assert.equal(draftCtx.heldSessionPrompts.get(89).prompt, "Sarvam task");

  draftCtx.savedSpawnPrompts = [];
  draftCtx.savedSpawnPrompt = "";
  nextAgents = [{ pid: 90, provider: "sarvam", cwd: "/other-repo", tty: "ttys005", writable: true, spawn: true }];
  await draftCtx.refreshAgents();
  assert.equal(draftCtx.heldSessionPrompts.has(90), false, "reused TTY in different cwd must not inherit prompt");
  assert.equal(draftCtx.savedSpawnPrompt, "Sarvam task");

  // 7. Multiple exiting held sessions queue into FIFO savedSpawnPrompts without dropping earlier ones.
  draftCtx.savedSpawnPrompts = [];
  draftCtx.savedSpawnPrompt = "";
  draftCtx.heldSessionPrompts.clear();
  draftCtx.heldSessionPrompts.set(301, { prompt: "First exited prompt", provider: "codex", cwd: "/a", tty: null, at: Date.now() });
  draftCtx.heldSessionPrompts.set(302, { prompt: "Second exited prompt", provider: "codex", cwd: "/b", tty: null, at: Date.now() });
  nextAgents = [agentA];
  await draftCtx.refreshAgents();
  assert.deepEqual(Array.from(draftCtx.savedSpawnPrompts), ["First exited prompt", "Second exited prompt"]);
  assert.equal(draftCtx.savedSpawnPrompt, "First exited prompt");
  draftCtx.consumeSavedSpawnPrompt();
  assert.equal(draftCtx.savedSpawnPrompt, "Second exited prompt");
  draftCtx.consumeSavedSpawnPrompt();
  assert.equal(draftCtx.savedSpawnPrompt, "");

  // 8. Happy path (empty composer): immediately switches and fills #msg.
  draftCtx.current = 11;
  msgEl.value = "";
  draftCtx.pendingImage = null;
  draftCtx.pendingSpawnLaunch = {
    provider: "codex",
    cwd: "/repo-b",
    prompt: "Start fresh task",
    knownPids: new Set([11]),
    at: Date.now(),
  };
  nextAgents = [agentA, agentB];
  await draftCtx.refreshAgents();
  assert.equal(draftCtx.current, 99);
  assert.equal(msgEl.value, "Start fresh task");
  assert.equal(draftCtx.heldSessionPrompts.size, 0);
  assert.ok(resizeCount > 0 && refreshLogCount > 0);

  console.log("remote mobile UX and accessibility tests passed");
})().catch(err => {
  console.error(err);
  process.exit(1);
});
