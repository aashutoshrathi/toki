// Fragments keep tokens out of static-host logs; query params support older links.
const PARAMS = new URLSearchParams(location.hash.slice(1) || location.search);

// Installed PWAs relaunch at start_url without the fragment, so restore the last connection.
const CONN_KEY = "toki-conn";
// The user's explicit consent to the legacy query transport. Bound to one connection and one
// session, so it can never be inherited by another Mac or a freshly paired session.
const LEGACY_AUTH_KEY = "toki.legacyAuth";

function savedConn() {
  try {
    return JSON.parse(localStorage.getItem(CONN_KEY) || "null");
  } catch (e) {
    return null;
  }
}

const REVIVE = PARAMS.get("token") ? null : savedConn();
const LINK_TOKEN = PARAMS.get("token") || (REVIVE && REVIVE.token) || "";
const REMOTE_HOST = REVIVE ? (REVIVE.host || "") : (PARAMS.get("host") || "");

let API_BASE = "";
let CONFIG_ERROR = "";
try {
  API_BASE = REMOTE_HOST ? remoteAPIBase(REMOTE_HOST) : "";
} catch (e) {
  CONFIG_ERROR = e.message;
}

// An empty host is meaningful: it restores a direct same-origin connection.
let connSaved = false;
if (LINK_TOKEN && !CONFIG_ERROR) {
  try {
    localStorage.setItem(CONN_KEY, JSON.stringify({ host: REMOTE_HOST, token: LINK_TOKEN }));
    connSaved = true;
  } catch (e) {}
}

// Remove a token from the visible/synced URL only after localStorage preserves the sole copy.
if (connSaved && (location.hash || location.search)) {
  try {
    history.replaceState(null, "", location.pathname);
  } catch (e) {}
}

function parseTailscaleAuthority(value) {
  if (typeof value != "string" || !value || /[\s/@?#]/.test(value)) return null;
  const parts = value.split(":");
  if (parts.length > 2) return null;
  const host = parts[0].toLowerCase();
  if (host.length > 253) return null;
  const labels = host.split(".");
  if (labels.length < 3 || labels[labels.length - 2] != "ts" || labels[labels.length - 1] != "net") return null;
  if (labels.some(label => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return null;
  let port = "";
  if (parts.length == 2) {
    port = parts[1];
    if (!/^\d+$/.test(port) || Number(port) < 1 || Number(port) > 65535) return null;
    port = String(Number(port));
  }
  return { host, port, authority: host + (port ? ":" + port : "") };
}

function isTailscaleHost(host) {
  if (typeof host != "string" || !host || /[\s/@?#]/.test(host)) return false;
  const parts = host.split(":");
  if (parts.length > 2) return false;
  if (parts[0].length > 253) return false;
  const labels = parts[0].toLowerCase().split(".");
  if (labels.length < 3 || labels[labels.length - 2] != "ts" || labels[labels.length - 1] != "net") return false;
  if (labels.some(label => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return false;
  return parts.length == 1 || /^\d+$/.test(parts[1]) && Number(parts[1]) >= 1 && Number(parts[1]) <= 65535;
}

function remoteAPIBase(host) {
  const parsed = parseTailscaleAuthority(host);
  if (!parsed) throw new Error("Invalid Tailscale host");
  return "https://" + parsed.authority;
}

const $ = s => document.querySelector(s);

function feedback(kind = "tap") {
  if (!navigator.vibrate) return;
  const pattern = kind == "success" ? [10, 24, 10] : kind == "error" ? [24, 35, 24] : 7;
  navigator.vibrate(pattern);
}

const SESSION_KEY = "toki-session:" + API_BASE + ":" + LINK_TOKEN;

// localStorage survives iOS discarding a backgrounded tab; server revocation still wins.
function loadSession() {
  let raw = null;
  try {
    raw = localStorage.getItem(SESSION_KEY);
  } catch (e) {}
  if (!raw) {
    // Migrate pre-2.7 sessions without deleting the legacy copy unless persistence succeeds.
    let legacy = null;
    try {
      legacy = sessionStorage.getItem(SESSION_KEY);
    } catch (e) {}
    if (legacy) {
      try {
        localStorage.setItem(SESSION_KEY, legacy);
        sessionStorage.removeItem(SESSION_KEY);
      } catch (e) {}
      raw = legacy;
    }
  }
  if (!raw) return "";
  let saved;
  try {
    saved = JSON.parse(raw);
  } catch (e) {
    return raw;
  }
  if (!saved || !saved.token) return "";
  if (saved.expires && Date.now() >= saved.expires) {
    clearSession();
    return "";
  }
  return saved.token;
}

function saveSession(token, expiresInSeconds) {
  const record = { token };
  if (expiresInSeconds > 0) record.expires = Date.now() + expiresInSeconds * 1000;
  try {
    localStorage.setItem(SESSION_KEY, JSON.stringify(record));
  } catch (e) {}
}

function clearSession() {
  try {
    localStorage.removeItem(SESSION_KEY);
  } catch (e) {}
  // Pre-2.7 builds used sessionStorage.
  try {
    sessionStorage.removeItem(SESSION_KEY);
  } catch (e) {}
  // Consent belongs to the session it was granted for; a new one has to ask again.
  try {
    localStorage.removeItem(LEGACY_AUTH_KEY);
  } catch (e) {}
}

let TOKEN = loadSession();

let current = null;
let offset = 0;
let agents = [];
let privacyMode = false;

function maskText(t) {
  return "•".repeat(Math.min(Math.max((t || "").length, 4), 14));
}

function dispTitle(t) {
  return privacyMode ? maskText(t) : esc(t);
}

function plainTitle(t) {
  return privacyMode ? maskText(t) : (t || "");
}

function dispPath(p) {
  if (!p) return "";
  return privacyMode ? maskText(p) : esc(p);
}

function dispLinked(t) {
  return privacyMode ? maskText(t) : linkify(t);
}

// Headers keep session tokens out of history and proxy logs. A Mac running Toki older than 2.6.0
// cannot read the header, so the page offers an explicit legacy sign-in instead of guessing: a
// refused header is also what a connection reset looks like.
let tokenTransport = null;
let transportProbe = null;
let transportProbeGeneration = null;
let authGeneration = 0;
// Set when the header was refused while the server answered: consistent with a server that
// predates Bearer, but also with a connection reset. Only the user may settle it.
let legacyAuthRequired = false;
const TAB_KEY = "toki.tab";
let connectionState = "reconnecting";
const HEARTBEAT_TIMEOUT_MS = 3000;
const GET_TIMEOUT_MS = 8000;
const MUTATION_TIMEOUT_MS = 15000;
const activeRequestScopes = new Set();

function requestScope(timeout) {
  const controller = new AbortController();
  const deadline = Date.now() + timeout;
  const timer = setTimeout(() => controller.abort(), timeout);
  const scope = {
    signal: controller.signal,
    remaining() { return Math.max(0, deadline - Date.now()); },
    close() {
      clearTimeout(timer);
      activeRequestScopes.delete(scope);
    },
    cancel() { controller.abort(); },
  };
  activeRequestScopes.add(scope);
  return scope;
}

function cancelActiveRequests() {
  for (const scope of activeRequestScopes) scope.cancel();
}

function requestDeadline(task, scope, message = "Request timed out") {
  if (scope.signal.aborted || scope.remaining() <= 0) return Promise.reject(new Error(message));
  let onAbort;
  const interrupted = new Promise((resolve, reject) => {
    onAbort = () => reject(new Error(message));
    scope.signal.addEventListener("abort", onAbort, { once: true });
  });
  const work = Promise.resolve().then(() => {
    if (scope.signal.aborted) throw new Error(message);
    return task();
  });
  return Promise.race([work, interrupted]).finally(() => scope.signal.removeEventListener("abort", onAbort));
}

function tokenedRequest(p, o, inQuery, scope) {
  // The opt-in can be revoked, or cleared by a lock, while this tab is open. Re-check it here so
  // a cached query transport can never outlive the user's consent.
  if (inQuery && !legacyAuthEnabled()) {
    tokenTransport = null;
    inQuery = false;
  }
  const url = API_BASE + p +
    (inQuery ? (p.includes("?") ? "&" : "?") + "token=" + encodeURIComponent(TOKEN) : "");
  const opts = Object.assign({}, o || {});
  delete opts.__heartbeat;
  delete opts.__timeout;
  delete opts.__authGeneration;
  if (!inQuery) {
    opts.headers = Object.assign({}, o && o.headers, { Authorization: "Bearer " + TOKEN });
  }
  opts.signal = scope.signal;
  return requestDeadline(() => fetch(url, opts), scope);
}

// Credential-free: does the browser let this page send an Authorization header at all? A dummy
// token answers it without exposing the session token. Any response means the preflight allowed
// the header, so the server understands Bearer even if it rejected the token.
async function headerRequestReachesServer(scope) {
  try {
    await requestDeadline(
      () => fetch(API_BASE + "/api/agents", {
        headers: { Authorization: "Bearer toki-probe" },
        signal: scope.signal,
      }),
      scope
    );
    return true;
  } catch (blocked) {
    return false;
  }
}

// The connection this page is talking to. Consent for one Mac must never apply to another.
function connectionIdentity() {
  if (API_BASE) return API_BASE;
  try {
    return typeof location !== "undefined" ? location.origin : "";
  } catch (e) {
    return "";
  }
}

// The user's explicit choice, remembered for this tab, this connection and this session only.
// Nothing else may put the session token in a URL: a refused header is not proof, because a
// connection reset looks the same.
function legacyAuthEnabled() {
  try {
    if (typeof localStorage === "undefined") return false;
    const tab = tabIdentity();
    if (!tab) return false;
    const raw = localStorage.getItem(LEGACY_AUTH_KEY);
    if (!raw) return false;
    const record = JSON.parse(raw);
    return !!record
      && record.tab === tab
      && record.host === connectionIdentity()
      && record.session === TOKEN;
  } catch (e) {
    return false;
  }
}

// sessionStorage is per tab, so consent granted in one tab never covers another one that
// restored the same paired session from localStorage.
function tabIdentity() {
  try {
    let id = sessionStorage.getItem(TAB_KEY);
    if (!id) {
      id = Math.random().toString(36).slice(2) + Date.now().toString(36);
      sessionStorage.setItem(TAB_KEY, id);
    }
    return id;
  } catch (e) {
    return "";
  }
}

function grantLegacyAuth() {
  try {
    const tab = tabIdentity();
    if (!tab) return;
    localStorage.setItem(
      LEGACY_AUTH_KEY,
      JSON.stringify({ tab, host: connectionIdentity(), session: TOKEN })
    );
  } catch (e) {}
}

// Probe with GET: old servers either return 403 same-origin or fail the header preflight cross-origin.
async function resolveTokenTransport(generation, scope) {
  if (tokenTransport) return tokenTransport;
  if (legacyAuthEnabled()) {
    if (generation == authGeneration) tokenTransport = "query";
    return tokenTransport;
  }
  try {
    // Any answer at all proves the browser was allowed to send Authorization, which means the
    // server understands Bearer. A 403 then means the token is bad or expired -- not that the
    // header is unsupported -- so the token must never be retried in the URL.
    await tokenedRequest("/api/agents", undefined, false, scope);
    if (generation == authGeneration) tokenTransport = "header";
    return tokenTransport;
  } catch (rejected) {
    // The request never left: the preflight was refused, or the network failed.
  }
  // Credential-free: is the server reachable at all? Without that, a dropped request says
  // nothing about which transport it supports.
  try {
    await requestDeadline(
      () => fetch(API_BASE + "/api/agents", { signal: scope.signal }),
      scope
    );
  } catch (unreachable) {
    return "header";
  }
  // Reachable, but the header request did not leave. The dummy token settles whether that was
  // the browser refusing Authorization or a one-off failure -- but a reset looks the same, so
  // this is a hint, not proof. Ask the user rather than guessing with their token.
  if (await headerRequestReachesServer(scope)) return "header";
  legacyAuthRequired = true;
  return "header";
}

function tokenTransportOnce(generation, scope) {
  if (tokenTransport) return Promise.resolve(tokenTransport);
  if (!transportProbe || transportProbeGeneration != generation) {
    const probe = resolveTokenTransport(generation, scope);
    const wrapped = probe.finally(() => {
      if (transportProbe == wrapped) {
        transportProbe = null;
        transportProbeGeneration = null;
      }
    });
    transportProbe = wrapped;
    transportProbeGeneration = generation;
  }
  return transportProbe;
}

async function api(p, o) {
  const method = String((o && o.method) || "GET").toUpperCase();
  const heartbeat = !!(o && o.__heartbeat);
  if (!heartbeat && method != "GET" && started && connectionState != "connected") {
    throw new Error(connectionState == "offline" ? "Offline" : "Not connected");
  }
  const generation = authGeneration;
  const timeout = (o && o.__timeout) || (heartbeat ? HEARTBEAT_TIMEOUT_MS : method == "GET" ? GET_TIMEOUT_MS : MUTATION_TIMEOUT_MS);
  const scope = requestScope(timeout);
  try {
    // Never retry terminal mutations: a lost response may arrive after the keystroke was delivered.
    const transport = await requestDeadline(() => tokenTransportOnce(generation, scope), scope);
    if (generation != authGeneration) throw new Error("Stale session");
    const requestToken = TOKEN;
    let r;
    try {
      r = await tokenedRequest(p, o, transport === "query", scope);
    } catch (error) {
      // The header never left. If the transport probe could not rule out an older server,
      // offer the explicit legacy sign-in instead of retrying with the token in a URL.
      if (legacyAuthRequired && generation == authGeneration) showLegacyAuthPrompt();
      throw error;
    }
    if (!r.ok) {
      let detail = "Request failed (" + r.status + ")";
      try {
        detail = await requestDeadline(() => r.text(), scope, "Request timed out");
      } catch (error) {
        if (error.message == "Request timed out") detail = error.message;
      }
      // A generic 403 may be a transient network-policy mismatch; only bad-token ends the session.
      if (r.status == 403 && detail.includes("bad token") && generation == authGeneration && TOKEN == requestToken) {
        // The server answered the Bearer request, so it does understand the header: the session
        // is simply expired. Drop any stale legacy prompt and go back to pairing.
        legacyAuthRequired = false;
        lockApp();
      }
      const error = new Error(detail);
      error.status = r.status;
      throw error;
    }
    const body = await requestDeadline(() => r.json(), scope, "Request timed out");
    if (generation != authGeneration) throw new Error("Stale session");
    return body;
  } finally {
    scope.close();
  }
}

function lockApp() {
  authGeneration++;
  cancelActiveRequests();
  tokenTransport = null;
  transportProbe = null;
  transportProbeGeneration = null;
  legacyAuthRequired = false;
  // A new pairing must not inherit the old session's consent to put tokens in URLs.
  try { localStorage.removeItem(LEGACY_AUTH_KEY); } catch (e) {}
  $("#legacyauth").hidden = true;
  connectionState = "authRequired";
  TOKEN = "";
  clearSession();
  setDocTitle(null);
  document.body.classList.add("locked");
  $("#paircontrols").hidden = false;
  $("#connectmethods").hidden = true;
  $("#pairtitle").textContent = "Session expired";
  $("#pairinstructions").textContent = "Enter the six-digit code shown by Toki on your Mac to reconnect.";
  setPairStatus("");
  setAgentListOpen(false);
  closeModelPicker();
  closeNewSession();
  closeModelMirror();
  pendingConfirmAction = null;
  $("#confirm").hidden = true;
  $("#paircode").focus();
}

// The header was refused while the server answered. That is consistent with a Toki older than
// 2.6.0, but a connection reset looks the same, so the user decides instead of the page guessing
// with their session token. The token is kept: only the transport changes.
function showLegacyAuthPrompt() {
  if (connectionState == "authRequired") return;
  legacyAuthRequired = true;
  document.body.classList.add("locked");
  $("#paircontrols").hidden = true;
  $("#connectmethods").hidden = true;
  $("#pairtitle").textContent = "Older Toki on this Mac?";
  $("#pairinstructions").textContent =
    "Toki could not confirm that this Mac accepts the secure sign-in. If it runs Toki 2.5 or older, use the legacy sign-in. That puts your session token in request URLs, so only do it for a Mac you trust.";
  $("#legacyauth").hidden = false;
  setPairStatus("");
}

// Bearer authentication worked after all, so the prompt was a false alarm: put the app back.
function dismissLegacyAuthPrompt() {
  legacyAuthRequired = false;
  $("#legacyauth").hidden = true;
  if (document.body.classList.contains("locked")) {
    document.body.classList.remove("locked");
    $("#paircontrols").hidden = false;
    $("#connectmethods").hidden = true;
  }
}

function invalidLink(message) {
  TOKEN = "";
  clearSession();
  setDocTitle(null);
  try {
    localStorage.removeItem(CONN_KEY);
  } catch (e) {}
  document.body.classList.add("locked");
  $("#pairtitle").textContent = "Open a new link from Toki";
  $("#pairinstructions").textContent = message;
  $("#paircontrols").hidden = true;
  $("#connectmethods").hidden = false;
  setPairStatus("");
}

let started = false;
let heartbeatInflight = null;
let connectionEpoch = 0;

function setConnected(ok) {
  if (ok) {
    connectionState = "connected";
    // The header worked, so a legacy prompt raised earlier was a false alarm. Dismiss it even
    // though the transport probe may already have cleared the flag.
    if (!$("#legacyauth").hidden) dismissLegacyAuthPrompt();
    $("#conn").hidden = true;
  } else if (!document.body.classList.contains("locked")) {
    connectionState = "reconnecting";
    $("#conn").hidden = false;
  }
  updateComposer(agents.find(a => a.pid == current) || null);
}

function setOffline() {
  if (document.body.classList.contains("locked")) return;
  connectionEpoch++;
  cancelActiveRequests();
  connectionState = "offline";
  $("#conn").hidden = false;
  updateComposer(agents.find(a => a.pid == current) || null);
}

function canPoll() {
  return !!TOKEN && connectionState == "connected";
}

let usageOpen = false;
let lastUsage = null;
let redeeming = false;

// Match Toki's default 20% low-quota alert threshold.
function usageClass(remaining) {
  if (remaining <= 0.2) return "low";
  if (remaining <= 0.35) return "warn";
  return "";
}

const USAGE_PROVIDER_MATCHES = {
  claude: ["claudeCode", "claude", "anthropic"],
  codex: ["codex", "chatgpt", "openai"],
  opencode: ["openCode", "opencode"],
  antigravity: ["antigravity"],
  sarvam: ["sarvamCode", "sarvam"],
  fx: ["fx"],
  zed: ["zed"],
};

function usageAccountForAgent(accounts, agent) {
  if (!Array.isArray(accounts) || !accounts.length) return null;
  const pickLowest = list => {
    const withRatio = list.filter(a => typeof a.remaining == "number");
    return withRatio.length
      ? withRatio.reduce((a, b) => (a.remaining <= b.remaining ? a : b))
      : list[0];
  };
  const prefs = agent && agent.provider ? USAGE_PROVIDER_MATCHES[agent.provider] : null;
  if (prefs) {
    for (const p of prefs) {
      const matches = accounts.filter(a => a && a.provider == p && !a.error);
      if (matches.length) return pickLowest(matches);
    }
    for (const p of prefs) {
      const matches = accounts.filter(a => a && a.provider == p);
      if (matches.length) return pickLowest(matches);
    }
  }
  return pickLowest(accounts);
}

function usagePillWindows(account, agent) {
  const windows = account && Array.isArray(account.windows) ? account.windows : [];
  const valid = windows.filter(w => w && typeof w.left == "number" && w.label);
  if (!valid.length) return [];

  const clamp = v => Math.max(0, Math.min(100, Math.round(v)));
  const direct5 = valid.find(w => /^5h$/i.test(String(w.label).trim()));
  const direct7 = valid.find(w => /^7d$/i.test(String(w.label).trim()));
  if (direct5 || direct7) {
    const out = [];
    if (direct5) out.push({ tag: "5h", left: clamp(direct5.left) });
    if (direct7) out.push({ tag: "7d", left: clamp(direct7.left) });
    return out;
  }

  // Model-grouped windows (e.g. Antigravity: "Gemini Models 5h", "Gemini Models 7d").
  const groups = new Map();
  for (const w of valid) {
    const m = String(w.label).trim().match(/^(.*?)\s+(5h|7d)$/i);
    if (!m) continue;
    const gname = m[1].trim();
    const slot = m[2].toLowerCase();
    if (!groups.has(gname)) groups.set(gname, { name: gname, w5: null, w7: null });
    const g = groups.get(gname);
    if (slot == "5h" && g.w5 == null) g.w5 = clamp(w.left);
    if (slot == "7d" && g.w7 == null) g.w7 = clamp(w.left);
  }
  if (groups.size) {
    const list = [...groups.values()];
    const modelStr = agent && agent.model ? String(agent.model).toLowerCase() : "";
    const tokens = modelStr.split(/[^a-z0-9]+/).filter(t => t.length >= 3 && /[a-z]/.test(t));
    let chosen = null;
    if (tokens.length) {
      let bestScore = 0;
      for (const g of list) {
        const lower = g.name.toLowerCase();
        const score = tokens.reduce((s, t) => s + (lower.includes(t) ? 1 : 0), 0);
        if (score > bestScore) {
          bestScore = score;
          chosen = g;
        }
      }
    }
    if (!chosen) {
      const bottleneck = g => Math.min(
        g.w5 != null ? g.w5 : 100,
        g.w7 != null ? g.w7 : 100
      );
      chosen = list.reduce((a, b) => (bottleneck(b) > bottleneck(a) ? b : a));
    }
    const out = [];
    if (chosen.w5 != null) out.push({ tag: "5h", left: chosen.w5 });
    if (chosen.w7 != null) out.push({ tag: "7d", left: chosen.w7 });
    if (out.length) return out;
  }

  return [];
}

function resetExpiryLabel(iso) {
  const when = Date.parse(iso || "");
  if (!when) return "";
  const days = Math.round((when - Date.now()) / 86400000);
  if (days < 0) return "";
  if (days === 0) return " · expires today";
  return " · expires in " + days + (days === 1 ? " day" : " days");
}

function resetRow(a) {
  const count = Number(a.resets) || 0;
  if (count < 1) return "";
  const label = "Redeem reset (" + count + " available)" + resetExpiryLabel(a.resetExpiry);
  return '<button type="button" class="u-redeem" data-account="' +
    escAttr(a.id) + '"' + (connectionState != "connected" ? " disabled" : "") +
    ' aria-label="' + escAttr(label) + '" title="' + escAttr(label) + '">' +
    '<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
    'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 10a9 9 0 1 1 2.6 8.4M3 4v6h6"/></svg>' +
    '<span aria-hidden="true">' + count + '</span></button>';
}

async function redeemReset(accountID, button) {
  if (redeeming) return;
  if (!confirm("Spend a banked reset now? This discards whatever quota is left in this window.")) return;
  redeeming = true;
  button.disabled = true;
  button.setAttribute("aria-busy", "true");
  setStatus("Redeeming reset…", "sending");
  try {
    await api("/api/reset", { method: "POST", body: JSON.stringify({ id: accountID }) });
    setStatus("Reset sent to your Mac ✓", "success");
    setTimeout(() => {
      $("#usage")._usageMarkup = null;
      refreshUsage();
    }, 2500);
  } catch (e) {
    button.disabled = false;
    setStatus("Couldn’t redeem: " + e.message, "error");
  } finally {
    button.removeAttribute("aria-busy");
    redeeming = false;
    statusTimer = setTimeout(() => setStatus("", ""), 4000);
  }
}

function usageWindowTint(used) {
  if (used >= 0.58) {
    return "hot";
  }
  if (used >= 0.25) {
    return "warm";
  }
  return "ok";
}

function usagePaceText(deviation) {
  if (deviation == 0) {
    return "On track";
  }
  if (deviation > 0) {
    return "Using quota too fast · " + deviation + "% overutilized";
  }
  return "Room to use more · " + Math.abs(deviation) + "% underutilized";
}

function usageMarkerAt(ratio) {
  return Math.max(0, Math.min(100, ratio * 100)) + "%";
}

function usageWindow(w) {
  const left = Math.max(0, Math.min(100, Math.round(w.left)));
  const used = (100 - left) / 100;
  let markers = "";
  if (typeof w.pace == "number") {
    markers += '<span class="u-w-pace" style="--at:' + usageMarkerAt(w.pace) + '"></span>';
  }
  if (typeof w.autoReset == "number") {
    const percent = 100 - Math.round(w.autoReset * 100);
    const help = typeof w.autoResetMinHoursRemaining == "number"
      ? "Auto-resets at or below " + percent + "% left, more than " + w.autoResetMinHoursRemaining + "h before the natural weekly reset, if a banked reset is available."
      : "Auto-resets at " + percent + "% left if a banked reset is available.";
    markers += '<span class="u-w-auto" style="--at:' + usageMarkerAt(w.autoReset) + '" title="' + escAttr(help) +
      '" aria-label="' + escAttr(help) + '"></span>';
  }
  const pace = typeof w.deviation == "number" ? usagePaceText(w.deviation) : "";
  const detail = [w.label, left + "% left", pace, w.reset].filter(Boolean).join(" · ");
  const meta = (pace || w.reset)
    ? '<div class="u-w-meta"><span class="u-w-pace-txt' + (w.deviation > 0 ? " over" : "") + '">' +
      esc(pace) + '</span><span class="u-w-reset">' + esc(w.reset || "") + "</span></div>"
    : "";
  return '<div class="u-w" title="' + escAttr(detail) + '" aria-label="' + escAttr(detail) + '">' +
    '<div class="u-w-track"><span class="u-w-fill ' + usageWindowTint(used) + '" style="width:' + (100 - left) + '%"></span>' +
    markers + '</div><span class="u-w-label">' + esc(w.label) + '</span><span class="u-w-value">' +
    left + '% left</span>' + meta + "</div>";
}

function renderUsage(data) {
  lastUsage = data;
  const toggle = $("#usagetoggle");
  const panel = $("#usage");
  const accounts = (data && data.accounts) || [];
  if (!accounts.length) {
    toggle.hidden = true;
    panel.hidden = true;
    return;
  }
  toggle.hidden = false;
  const cur = (typeof agents != "undefined" && Array.isArray(agents))
    ? agents.find(a => a.pid == current)
    : null;
  const withRatio = accounts.filter(a => typeof a.remaining == "number");
  const lowest = withRatio.length
    ? withRatio.reduce((a, b) => (a.remaining <= b.remaining ? a : b))
    : accounts[0];
  const focus = (typeof usageAccountForAgent == "function" && usageAccountForAgent(accounts, cur)) || lowest;
  const pillWins = typeof usagePillWindows == "function" ? usagePillWindows(focus, cur) : [];
  const focusValue = pillWins.length
    ? pillWins.map(w => w.tag + " " + w.left + "%").join(" · ")
    : (typeof focus.remaining == "number"
      ? Math.round(focus.remaining * 100) + "% left"
      : (focus.value || focus.primary || ""));
  const summary = accounts.length > 1
    ? plainTitle(focus.name) + " " + focusValue + " · " + accounts.length + " accounts"
    : plainTitle(focus.name) + " " + focusValue;
  const stale = !!(data && data.stale);
  $("#usagesummary").textContent = "Account quota · " + summary + (stale ? " · may be out of date" : "");
  toggle.title = plainTitle(focus.name) + (focusValue ? " · " + focusValue : "");
  const pill = $("#usagepill");
  if (pill) {
    if (pillWins.length) {
      pill.classList.toggle("stacked", pillWins.length > 1);
      pill.innerHTML = pillWins.map(w => {
        const cls = usageClass(w.left / 100);
        return '<span class="u-p-row' + (cls ? " " + cls : "") + '">' +
          '<span class="u-p-k">' + esc(w.tag) + '</span>' +
          '<span class="u-p-v">' + w.left + "%</span></span>";
      }).join("");
    } else {
      pill.classList.remove("stacked");
      pill.textContent = typeof focus.remaining == "number"
        ? Math.round(focus.remaining * 100) + "%"
        : (focus.value || "Quota");
    }
  }
  const effectiveRatio = pillWins.length
    ? Math.min(...pillWins.map(w => w.left / 100))
    : (typeof focus.remaining == "number" ? focus.remaining : null);
  const band = effectiveRatio != null ? usageClass(effectiveRatio) : "";
  toggle.classList.toggle("warn", band == "warn");
  toggle.classList.toggle("low", band == "low");
  toggle.classList.toggle("stale", stale);
  toggle.setAttribute("aria-expanded", usageOpen ? "true" : "false");
  panel.hidden = !usageOpen;
  if (!usageOpen) return;

  const ordered = focus && accounts.length > 1
    ? [focus, ...accounts.filter(a => a !== focus)]
    : accounts;
  const markup = '<p class="u-scope">Provider account usage, shared across sessions.</p>' + ordered.map(a => {
    const activeCls = (focus && a === focus && cur && accounts.length > 1) ? " active" : "";
    if (Array.isArray(a.windows) && a.windows.length) {
      return '<div class="u-windows' + (a.error ? " err" : "") + activeCls + '" data-testid="UsageWindows"><div class="u-w-name">' +
        '<span class="u-provider-title">' + dispTitle(a.name) + "</span>" + resetRow(a) + "</div>" +
        a.windows.map(usageWindow).join("") + "</div>";
    }
    const name = '<span class="u-name">' + dispTitle(a.name) + "</span>";
    if (typeof a.remaining != "number") {
      return '<div class="u-row' + (a.error ? " err" : "") + activeCls + '">' + name + resetRow(a) +
        '<span class="u-track"></span><span class="u-value">' +
        esc(a.value || a.primary || "") + "</span></div>";
    }
    const pct = Math.max(0, Math.min(100, Math.round(a.remaining * 100)));
    return '<div class="u-row' + (a.error ? " err" : "") + activeCls + '">' + name + resetRow(a) +
      '<span class="u-track"><span class="u-fill ' + usageClass(a.remaining) +
      '" style="width:' + pct + '%"></span></span>' +
      '<span class="u-value">' + pct + "% left</span></div>";
  }).join("") + (data.stale
    ? '<div class="u-stale">Toki stopped sending updates, so this may be out of date.</div>'
    : "");
  if (panel._usageMarkup != markup) {
    panel.innerHTML = markup;
    panel._usageMarkup = markup;
  }
}

async function refreshUsage() {
  const generation = authGeneration;
  const data = await api("/api/usage");
  if (generation != authGeneration || !TOKEN) return;
  renderUsage(data);
}

function pollUsage() {
  if (canPoll()) refreshUsage().catch(() => {});
}

function pollAgents() {
  heartbeat();
}

function pollLog() {
  if (canPoll()) refreshLog().catch(() => {});
}

function heartbeat() {
  if (!TOKEN || connectionState == "authRequired") {
    return Promise.resolve(false);
  }
  if (heartbeatInflight) return heartbeatInflight;
  const generation = authGeneration;
  const epoch = connectionEpoch;
  const wasConnected = connectionState == "connected";
  heartbeatInflight = (async () => {
    try {
      const valid = await refreshAgents({ heartbeat: true, generation });
      if (!valid || generation != authGeneration || epoch != connectionEpoch || !TOKEN) return false;
      setConnected(true);
      refreshLog().catch(() => {});
      if (!wasConnected) refreshUsage().catch(() => {});
      return true;
    } catch (error) {
      if (generation == authGeneration && epoch == connectionEpoch && TOKEN) setConnected(false);
      return false;
    } finally {
      heartbeatInflight = null;
    }
  })();
  return heartbeatInflight;
}

function startApp() {
  document.body.classList.remove("locked");
  $("#legacyauth").hidden = true;
  updateAlertsButton();
  if (started) {
    heartbeat();
    return;
  }
  started = true;
  connectionState = navigator.onLine === false ? "offline" : "reconnecting";
  heartbeat();
  setInterval(pollAgents, 4000);
  setInterval(pollLog, 2500);
  setInterval(pollUsage, 20000);
}

// The user's explicit opt-in for a Mac running Toki older than 2.6.0. Remembered for this
// browser so the prompt appears once, and only after the header was actually refused.
$("#legacyauth").addEventListener("click", () => {
  grantLegacyAuth();
  legacyAuthRequired = false;
  $("#legacyauth").hidden = true;
  document.body.classList.remove("locked");
  connectionState = "reconnecting";
  heartbeat();
});

$("#usagetoggle").addEventListener("click", () => {
  usageOpen = !usageOpen;
  feedback();
  if (lastUsage) renderUsage(lastUsage);
  pollUsage();
});

$("#usage").addEventListener("click", e => {
  const button = e.target.closest(".u-redeem");
  if (!button || button.disabled) return;
  feedback();
  redeemReset(button.dataset.account, button);
});

// Backgrounded tabs throttle timers; refresh immediately on return.
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState != "visible" || !started || !TOKEN) return;
  heartbeat();
});

window.addEventListener("offline", () => {
  if (started && TOKEN) setOffline();
});

window.addEventListener("online", () => {
  if (!started || !TOKEN) return;
  connectionEpoch++;
  connectionState = "reconnecting";
  heartbeat();
});

function syncOtpCells() {
  const wrap = $("#otpwrap");
  const input = $("#paircode");
  if (!wrap || !input) return;
  const digits = input.value.replace(/\D/g, "").slice(0, 6);
  const formatted = digits.length > 3 ? digits.slice(0, 3) + " " + digits.slice(3) : digits;
  if (input.value !== formatted) input.value = formatted;
  const focused = document.activeElement === input;
  const activeIdx = focused ? Math.min(digits.length, 5) : -1;
  wrap.querySelectorAll(".otp-cell").forEach((cell, i) => {
    cell.textContent = digits[i] || "";
    cell.classList.toggle("filled", i < digits.length);
    cell.classList.toggle("active", i === activeIdx);
  });
}

function setPairStatus(message, invalidField = null) {
  $("#pairstatus").textContent = message;
  for (const id of ["paircode", "manualhost", "manualtoken"]) {
    $("#" + id).setAttribute("aria-invalid", String(id == invalidField));
  }
  const wrap = $("#otpwrap");
  if (wrap) wrap.classList.toggle("invalid", invalidField == "paircode");
  if (invalidField) $("#" + invalidField).focus();
}

let otpAutoTimer = null;
let pairingInflight = false;
for (const id of ["paircode", "manualhost", "manualtoken"]) {
  $("#" + id).addEventListener("input", () => {
    if ($("#" + id).getAttribute("aria-invalid") == "true") setPairStatus("");
    if (id == "paircode") {
      syncOtpCells();
      clearTimeout(otpAutoTimer);
      const digits = $("#paircode").value.replace(/\D/g, "");
      if (digits.length === 6 && !pairingInflight) {
        otpAutoTimer = setTimeout(() => {
          otpAutoTimer = null;
          if (!pairingInflight && $("#paircode").value.replace(/\D/g, "").length === 6) {
            $("#pairform").requestSubmit ? $("#pairform").requestSubmit() : $("#pairform").dispatchEvent(new Event("submit", { cancelable: true }));
          }
        }, 120);
      }
    }
  });
}
$("#paircode").addEventListener("focus", syncOtpCells);
$("#paircode").addEventListener("blur", syncOtpCells);
syncOtpCells();

$("#pairform").addEventListener("submit", async e => {
  e.preventDefault();
  clearTimeout(otpAutoTimer);
  otpAutoTimer = null;
  if (pairingInflight) return;
  const code = $("#paircode").value.replace(/\s/g, "");
  if (!/^\d{6}$/.test(code)) {
    setPairStatus("Enter all six digits.", "paircode");
    return;
  }
  pairingInflight = true;
  setPairStatus("Verifying\u2026");
  const scope = requestScope(MUTATION_TIMEOUT_MS);
  try {
    const r = await requestDeadline(() => fetch(API_BASE + "/api/pair?token=" + encodeURIComponent(LINK_TOKEN), {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ code }),
      signal: scope.signal,
    }), scope);
    const body = await requestDeadline(() => r.json(), scope);
    if (!r.ok) {
      if (body.error == "bad link token") {
        invalidLink("This Remote Control link is invalid or expired. Open Connect in Toki and use its latest link.");
        return;
      }
      if (body.error == "incorrect verification code") {
        feedback("error");
        setPairStatus("That code is incorrect or has rotated. Check the current code in Toki and try again.", "paircode");
        return;
      }
      throw new Error(body.error || "verification failed");
    }
    TOKEN = body.token;
    authGeneration++;
    cancelActiveRequests();
    tokenTransport = null;
    transportProbe = null;
    transportProbeGeneration = null;
    connectionState = "reconnecting";
    saveSession(TOKEN, body.expiresIn);
    setPairStatus("");
    startApp();
  } catch (err) {
    feedback("error");
    setPairStatus(err.message);
  } finally {
    scope.close();
    pairingInflight = false;
  }
});

function esc(s) {
  const d = document.createElement("div");
  d.textContent = s;
  return d.innerHTML;
}

function escAttr(s) {
  return esc(s).replace(/"/g, "&quot;");
}

const md = renderMarkdown;
// Non-Markdown text reaches innerHTML only through this escaping linkifier.
const linkify = renderMarkdown.linkify;

const LOGOS = {
  claude: '<svg class="plogo" viewBox="0 0 100 100" fill="#d97757"><path d="m19.6 66.5 19.7-11 .3-1-.3-.5h-1l-3.3-.2-11.2-.3L14 53l-9.5-.5-2.4-.5L0 49l.2-1.5 2-1.3 2.9.2 6.3.5 9.5.6 6.9.4L38 49.1h1.6l.2-.7-.5-.4-.4-.4L29 41l-10.6-7-5.6-4.1-3-2-1.5-2-.6-4.2 2.7-3 3.7.3.9.2 3.7 2.9 8 6.1L37 36l1.5 1.2.6-.4.1-.3-.7-1.1L33 25l-6-10.4-2.7-4.3-.7-2.6c-.3-1-.4-2-.4-3l3-4.2L28 0l4.2.6L33.8 2l2.6 6 4.1 9.3L47 29.9l2 3.8 1 3.4.3 1h.7v-.5l.5-7.2 1-8.7 1-11.2.3-3.2 1.6-3.8 3-2L61 2.6l2 2.9-.3 1.8-1.1 7.7L59 27.1l-1.5 8.2h.9l1-1.1 4.1-5.4 6.9-8.6 3-3.5L77 13l2.3-1.8h4.3l3.1 4.7-1.4 4.9-4.4 5.6-3.7 4.7-5.3 7.1-3.2 5.7.3.4h.7l12-2.6 6.4-1.1 7.6-1.3 3.5 1.6.4 1.6-1.4 3.4-8.2 2-9.6 2-14.3 3.3-.2.1.2.3 6.4.6 2.8.2h6.8l12.6 1 3.3 2 1.9 2.7-.3 2-5.1 2.6-6.8-1.6-16-3.8-5.4-1.3h-.8v.4l4.6 4.5 8.3 7.5L89 80.1l.5 2.4-1.3 2-1.4-.2-9.2-7-3.6-3-8-6.8h-.5v.7l1.8 2.7 9.8 14.7.5 4.5-.7 1.4-2.6 1-2.7-.6-5.8-8-6-9-4.7-8.2-.5.4-2.9 30.2-1.3 1.5-3 1.2-2.5-2-1.4-3 1.4-6.2 1.6-8 1.3-6.4 1.2-7.9.7-2.6v-.2H49L43 72l-9 12.3-7.2 7.6-1.7.7-3-1.5.3-2.8L24 86l10-12.8 6-7.9 4-4.6-.1-.5h-.3L17.2 77.4l-4.7.6-2-2 .2-3 1-1 8-5.5Z"/></svg>',
  codex: '<svg class="plogo" viewBox="0 0 250 250" fill="#7a9dff"><path d="m84.3 5.1q3.7-1.5 7.7-2.6 3.9-1 7.9-1.6 4-0.5 8.1-0.6 4 0 8 0.5 20.7 2.4 37.1 17.7 0.1 0.1 0.4 0.3 0.1 0 0.2 0 0 0 0.2 0 0 0 0.1 0 0 0 0.1 0 5.2-1.4 10.7-1.9 5.4-0.4 10.7 0.1 5.5 0.4 10.7 1.9 5.2 1.3 10.1 3.6l0.6 0.4 1.6 0.8q5.2 2.5 9.7 6.1 4.7 3.4 8.6 7.7 3.8 4.3 6.9 9.2 3 4.8 5.2 10.2 4.3 10.5 4.3 22.1 0.2 2.1 0 4.2-0.1 2.2-0.2 4.3-0.3 2.1-0.7 4.3-0.4 2.1-0.9 4.1 0 0.2 0 0.4 0 0.2 0 0.5 0 0.1 0.1 0.4 0.1 0.1 0.3 0.3 12.3 12.6 16.3 30 6 29.7-12.2 53.5l-1.9 2.2q-3 3.5-6.5 6.4-3.4 3.1-7.3 5.5-3.8 2.4-8.1 4.2-4.1 1.9-8.5 3.2-0.3 0-0.4 0.2-0.3 0-0.4 0.1-0.1 0.1-0.3 0.4 0 0.1-0.1 0.3c-2.7 7.7-5.3 14.2-10.2 20.7-12.5 16.5-30.8 25.5-51.5 25.5q-24.6-0.1-43.6-18.1-0.2-0.1-0.4-0.2-0.2-0.1-0.4-0.1-0.2 0-0.3 0-0.3 0-0.4 0c-5.4 1.7-10.9 1.9-16.7 1.9q-3.5 0-7-0.5-3.4-0.4-6.9-1.2-3.3-0.8-6.6-2-3.3-1.2-6.4-2.8-3.3-1.6-6.4-3.6-3-2-5.8-4.3-3-2.3-5.5-5-2.5-2.6-4.6-5.6c-2.2-2.7-4.3-5.4-5.8-8.5q-0.8-1.6-1.6-3.2-0.6-1.7-1.3-3.3-0.7-1.7-1.2-3.4-0.5-1.6-1-3.4-1.1-4-1.6-7.9-0.6-4-0.6-8 0-4 0.6-8 0.4-4 1.4-8 0 0 0-0.1 0-0.1 0-0.1 0.2-0.2 0.2-0.3 0-0.1-0.2-0.1 0-0.2 0-0.3 0-0.1-0.1-0.1 0-0.2 0-0.2-0.1-0.1-0.1-0.1-2.4-2.5-4.6-5.2-2.1-2.7-4-5.4-1.7-3-3.2-6-1.5-3.1-2.6-6.3-0.8-2-1.3-4.1-0.7-2-1.1-4-0.4-2.1-0.7-4.2-0.2-2.2-0.4-4.3-0.2-2.8-0.1-5.6 0-2.8 0.3-5.4 0.1-2.8 0.6-5.6 0.4-2.8 1.1-5.5 7-23.1 26.9-36.3 4.3-2.9 8.2-4.5 4.5-1.9 9-3.2 0.2 0 0.3-0.1 0.1-0.2 0.3-0.3 0.1 0 0.1-0.3 0.1-0.1 0.1-0.2 1-3.1 2.2-6 1-2.9 2.5-5.7 1.5-3 3.2-5.6 1.7-2.7 3.7-5.1 2.5-3.2 5.3-5.9 3-2.8 6.1-5.4 3.2-2.4 6.8-4.4 3.5-2 7.2-3.5zm48.3 146.4c-2.3 0.1-4.4 1-6 2.8-1.5 1.6-2.4 3.7-2.4 5.9 0 2.3 0.9 4.4 2.4 6.2 1.6 1.6 3.7 2.5 6 2.6h50.4c2.4 0.1 4.8-0.6 6.5-2.4 1.7-1.6 2.8-4 2.8-6.4 0-2.4-1.1-4.7-2.8-6.3-1.7-1.8-4.1-2.6-6.5-2.4zm-56.7-64.9c-1.2-1.9-3-3.4-5.3-3.9-2.2-0.5-4.5-0.3-6.5 0.9-2 1.1-3.5 3-4.1 5.2-0.7 2.2-0.4 4.6 0.6 6.5l17.7 30.9-17.5 29.5c-1.2 2-1.6 4.5-1.1 6.8 0.7 2.3 2.1 4.1 4.1 5.3 2 1.2 4.4 1.6 6.7 0.9 2.2-0.5 4.2-1.9 5.4-3.9l20.1-34.1q0.7-0.9 0.9-2.1 0.3-1.1 0.3-2.3 0-1.2-0.3-2.2-0.2-1.2-0.8-2.2z"/></svg>',
  opencode: '<svg class="plogo" viewBox="0 0 240 300"><rect x="60" y="60" width="120" height="180" fill="#f1ecec"/><rect x="60" y="120" width="120" height="120" fill="#4b4646"/></svg>',
  antigravity: '<svg class="plogo" viewBox="0 0 433.6116 399.5841"><defs><clipPath id="agshape"><path d="M392.7093,390.1368c24.1674,18.1304,60.4188,6.0437,27.1881-27.1951C320.2075,266.2476,341.3537.3394,217.4969.3394S114.7857,266.2475,15.0959,362.9417c-36.2508,36.2602,3.0208,45.3255,27.1881,27.1952,93.6484-63.4553,87.6065-175.2576,175.2129-175.2576s81.5645,111.8022,175.2124,175.2576h0Z"/></clipPath><linearGradient id="agleft" x1="15%" y1="100%" x2="50%" y2="0%"><stop offset="0%" stop-color="#3087FC"/><stop offset="25%" stop-color="#2C96D4"/><stop offset="45%" stop-color="#3DA7AE"/><stop offset="65%" stop-color="#67C073"/><stop offset="82%" stop-color="#AEC741"/><stop offset="100%" stop-color="#DFBB26"/></linearGradient><linearGradient id="agright" x1="50%" y1="0%" x2="85%" y2="100%"><stop offset="0%" stop-color="#DFBB26"/><stop offset="12%" stop-color="#ED852E"/><stop offset="25%" stop-color="#F6563A"/><stop offset="45%" stop-color="#CB5A77"/><stop offset="65%" stop-color="#8E77C2"/><stop offset="82%" stop-color="#578DF7"/><stop offset="100%" stop-color="#3087FC"/></linearGradient><linearGradient id="agblend" x1="30%" y1="0%" x2="70%" y2="0%"><stop offset="0%" stop-color="#FFF"/><stop offset="100%" stop-color="#000"/></linearGradient><mask id="agmask"><rect width="434" height="400" fill="url(#agblend)"/></mask></defs><g clip-path="url(#agshape)"><rect width="434" height="400" fill="url(#agright)"/><rect width="434" height="400" fill="url(#agleft)" mask="url(#agmask)"/></g></svg>',
  fx: '<svg class="plogo" viewBox="166.241 0 155.861 156" fill="currentColor"><path d="M237.89 0C243.18 0 249.38 1.42 253.03 3.07L255.09 4.01L250.08 18.63L247.68 17.75C244.9 16.72 241.94 15.8 238.49 15.8C234.98 15.8 232.79 16.56 231.08 18.32C229.23 20.23 227.63 23.64 226.23 29.76L225.14 34.85H241.67L260.43 34.95L260.69 34.95L260.84 35.17L278.85 61.63L296.74 34.95H320.87L291.68 76.74L322.1 119.75H299.33L299.18 119.55L241.14 40.48L239.35 49.4H222.07L205.69 127.21C203.93 135.71 201.19 142.84 196.78 147.87C192.27 153.01 186.2 155.75 178.34 155.75C174.18 155.75 170.75 155.11 167.91 154.11L166.24 153.52V137.18L166.9 137.4L169.53 138.28C172.18 139.16 174.41 139.8 177.14 139.8C178.53 139.8 179.7 139.53 180.73 138.98C181.76 138.43 182.68 137.6 183.52 136.44C185.3 133.99 186.72 130.13 187.9 124.67L203.76 49.4H189.87L191.76 39.44L192.04 39.35L206.82 34.47L208.15 28.64C210.52 18.21 213.77 10.94 218.71 6.32C223.74 1.61 230.13 0 237.89 0ZM273.99 99.08L260.07 120.25H234.54L261 82.02L273.99 99.08Z"/></svg>',
  sarvam: '<svg class="plogo" viewBox="0 0 253 250" fill="#f56133"><path d="M252 109C252 108 251 107 251 106C247 100 243 94 237 89L237 89C237 88 236 87 236 87C232 84 228 80 224 77C224 77 224 77 224 77C223 77 223 77 223 76C223 76 222 76 222 76C222 76 222 76 222 76C222 76 222 76 222 75C222 75 222 75 222 75C222 70 222 65 221 60L221 60C221 59 221 58 220 58V58C219 50 216 43 213 36C213 35 212 34 212 33L211 32L210 32C209 32 208 31 207 31C204 30 200 29 197 28C193 27 190 27 186 26C185 26 185 26 184 26C178 26 173 26 167 26C167 26 167 26 166 26C166 26 166 26 166 26C163 22 159 19 155 15C154 15 154 14 153 14L153 14C147 9 140 5 133 2C132 1 132 1 131 0L130 0L129 0C128 1 127 1 126 1C119 4 112 7 106 12L105 12C105 12 105 13 104 13C100 16 95 20 91 24C86 23 81 23 76 23C75 23 74 23 73 23C65 23 58 24 50 26C49 27 48 27 47 27L46 28L46 29C45 29 45 30 44 31C40 38 38 45 36 52C35 52 35 53 35 54C34 59 33 65 32 71C28 74 24 77 19 80C19 81 18 81 18 82C12 87 7 93 2 99L2 99C2 100 1 101 1 101L0 102L0 103C0 104 1 105 1 106C2 114 4 121 8 128L8 128C8 129 8 129 9 130L9 131C11 136 14 140 17 144C16 149 14 155 13 160V160C13 161 13 161 13 162C12 170 12 177 12 185C12 186 12 187 13 188L13 189L14 190C14 191 15 191 16 192L16 192C22 197 28 201 35 204L35 204C36 204 36 204 36 204L37 205C42 207 48 209 53 210C55 215 57 220 60 225L60 225C61 226 61 227 61 227C65 233 70 239 76 245C76 245 77 246 78 247L78 248H80C81 248 82 248 83 248C86 247 90 247 93 247C97 246 100 246 104 245L105 244C106 244 107 244 107 244C113 242 118 240 123 238C123 238 123 238 123 238C123 238 123 238 123 238C128 241 133 243 138 245C138 245 139 245 139 245L140 245C147 248 155 249 162 250L164 250C164 250 165 250 165 250L166 250L167 249C168 249 169 248 170 247C175 243 180 238 184 232L185 231V231C185 230 186 229 186 229C188 226 189 224 191 221L191 220C192 218 193 217 194 215C194 215 194 215 194 214C194 214 194 214 194 214C194 214 194 214 194 214C194 214 194 214 194 214C194 214 195 214 195 214C195 214 196 214 196 214C201 213 206 211 210 210L211 209C212 209 212 209 212 209C219 206 226 202 232 198L233 197L235 196L235 194C236 194 236 194 236 193L236 192C237 184 237 177 237 169C237 168 237 168 237 167C236 164 236 161 235 159C235 156 234 154 234 152C234 152 234 152 234 152C234 151 234 151 234 151C233 151 233 151 233 150C234 150 234 150 234 150C234 149 234 149 234 149C234 149 234 149 235 149C237 145 240 142 242 138L243 137C243 136 243 135 244 135C247 128 250 121 252 114L252 112C253 112 253 111 253 111L253 110L252 109L252 109ZM214 81L215 81L215 81V81L215 82L215 84V84C214 89 213 94 212 100L212 101C211 102 211 103 211 104C210 106 209 108 209 110C203 105 197 101 191 97H191C190 97 190 97 190 96L189 96C189 96 189 96 189 96C189 96 189 96 189 96L187 95L187 94C188 93 188 92 188 91C188 84 188 77 187 70C190 71 192 71 194 72L195 72C196 73 197 73 198 73C203 75 207 77 212 79L214 80L214 80V81ZM189 135L184 140L188 149C190 155 192 161 193 168L193 168C193 169 193 169 193 169C192 169 192 170 192 170C185 172 179 173 173 174L172 174C172 174 171 174 171 174L163 175L161 182C160 182 160 183 160 184L160 184C158 190 155 196 152 201L152 201C151 202 151 202 151 203L150 202C143 200 138 197 132 193C132 193 132 192 131 192L131 192L124 187L118 191C117 192 117 192 116 192C111 196 105 198 99 200H99C98 201 98 201 97 201C97 201 97 201 97 200L96 200C93 194 91 188 89 182L89 181C89 181 89 181 89 180L87 172L81 172C80 171 79 171 78 171C78 171 78 171 77 171C74 171 71 170 68 169C65 168 62 167 59 166L58 166C58 166 57 166 57 165C57 165 57 164 57 164L57 163C59 157 61 151 63 145C63 145 64 145 64 144L64 144C64 143 65 142 65 141L67 136L63 132L62 131C62 131 61 130 61 130C59 127 57 125 55 122C53 119 52 117 50 114L50 114C50 113 49 113 49 112C49 112 49 112 49 112L49 112L51 111C55 107 60 104 66 102L67 101C68 101 68 100 69 100L75 97V90C75 90 75 90 75 90V89C75 89 75 88 75 88V88C75 81 76 75 77 69L77 67C77 67 77 67 77 67C78 67 79 67 80 67L81 67C87 67 92 68 98 69C99 70 100 70 100 70L108 72L112 65C112 65 113 65 113 65L113 64C117 59 122 55 127 51L128 50C128 50 128 50 128 50L128 50C129 50 129 51 130 51L130 51C135 55 139 60 143 65L143 66L143 66C143 66 143 67 144 67L148 73L155 72C155 72 156 72 156 71C156 71 157 71 157 71C164 70 171 69 177 70H178C178 70 178 70 178 70C178 70 178 71 179 72C179 78 180 84 179 91V91L179 91C179 91 179 92 179 93L178 100L185 104C185 104 185 104 185 104L187 105C192 107 197 111 202 115L203 116C203 116 203 117 204 117C203 117 203 118 203 118C198 126 192 133 191 133C190 134 190 135 189 135L189 135H189ZM67 88V88C67 88 67 89 67 90V90C67 90 67 90 67 90C67 90 67 90 67 90C67 90 67 90 67 90V92L65 92C65 93 64 93 63 93L62 94C56 97 51 100 46 104C46 102 45 100 45 98L44 98C44 97 44 96 44 95C43 90 42 84 42 79L42 76L45 75H45C50 72 55 70 61 69C62 69 63 68 64 68C65 68 67 68 68 67C67 74 66 81 67 88L67 88ZM183 35C184 35 184 35 185 35H185C189 35 192 36 195 36C198 37 201 38 205 39H205C205 39 205 39 205 39C205 39 205 40 205 40C208 46 211 53 212 59L212 60C212 60 212 61 212 62L213 64C213 66 213 68 213 70C209 68 205 66 200 65C199 65 198 64 197 64L197 64H197C193 63 190 62 186 62C186 59 185 56 183 53V53C183 52 183 51 182 50C180 44 177 39 174 35C177 34 180 34 183 35ZM164 36L164 36H164L165 38L166 38C169 43 172 48 174 53V53C175 54 175 55 175 56L175 56C176 58 177 59 177 61C170 61 163 61 155 63C155 63 154 63 154 63C154 63 153 63 153 63L152 64L151 62C150 62 150 61 150 60V60C146 55 141 50 136 45C138 44 140 43 142 42L143 42C144 41 145 41 146 41L146 40C151 39 156 37 161 36L164 36L164 36ZM109 20L109 20C110 20 110 19 110 19L111 19C117 15 123 12 129 9H129C129 9 129 9 129 9C129 9 130 9 130 9C136 12 142 16 148 20L148 20C148 21 149 21 149 22C152 24 154 26 156 28C152 29 147 31 143 33L143 33C142 33 141 34 140 34L138 35L138 35C135 36 132 37 130 39C127 37 124 36 122 34L122 34C121 34 120 33 119 33L118 33C113 30 107 28 101 26C104 24 107 22 109 20V20ZM94 36L95 34L98 34L98 34C104 36 110 38 115 40L115 41C116 41 116 41 117 41L118 42C119 43 120 43 122 44L121 44C116 49 111 54 106 59L106 60C106 60 106 60 105 60L104 62L103 62C102 62 101 61 100 61C94 60 88 59 81 58H81C82 56 83 54 84 52C84 51 85 50 85 49L85 49C88 44 90 40 94 36H94ZM43 56C44 55 44 55 44 54C46 47 48 41 52 35L52 35C52 35 52 35 52 35C59 33 66 32 73 32H74C74 32 75 32 76 32C79 32 82 32 86 32C83 36 80 40 78 45V45C77 46 76 47 76 48C74 51 73 55 72 58C72 58 72 58 72 58C71 58 71 58 71 58C68 59 65 59 62 60C61 60 60 60 59 61C53 62 47 64 42 67C42 63 43 59 44 56L43 56ZM17 127L16 126C16 126 16 125 16 125L15 124C13 118 10 111 9 105C9 105 9 104 9 104L10 103C14 97 18 92 23 88C24 87 24 87 25 87C28 84 30 82 33 80C34 86 34 91 35 96C36 97 36 99 36 100V100C37 103 38 106 39 110C39 110 39 110 39 110C39 110 39 110 39 110C39 110 39 110 39 111C39 111 39 111 39 111C37 113 35 115 33 118L32 119C31 120 31 120 31 121C27 125 24 130 22 136C20 133 18 130 17 127ZM41 197L40 196C40 196 39 196 39 196L39 196C33 193 27 189 21 185L21 185L21 184C20 177 20 170 21 163V163C21 163 22 162 22 161V161C22 158 23 154 24 151C28 155 32 159 37 163L38 164C38 164 39 165 39 165C42 167 45 169 47 170C48 170 48 171 48 171C48 171 48 171 48 171C48 174 48 178 48 181C48 182 48 183 48 185C49 190 50 195 51 201C48 200 44 198 41 197V197ZM55 142C53 148 51 154 49 161L49 161C47 160 46 159 44 158C44 158 44 157 43 157L42 156C38 153 34 149 30 145L28 143L29 140L29 140C32 135 35 130 38 126C38 125 38 125 39 125L40 123C41 122 42 120 43 119C44 122 46 124 48 127C50 130 52 133 55 135C55 136 56 137 56 137L57 138L57 138C57 139 56 140 56 141C56 141 56 142 56 142L55 142ZM61 203L60 200L60 200C58 195 57 189 57 184V184C57 183 57 182 57 181C57 179 57 177 57 175C60 176 63 177 65 177C69 178 72 179 76 180C76 180 77 180 77 180C78 180 79 180 80 180L80 182C80 182 80 182 80 182L80 182C80 183 81 183 81 184C83 191 85 197 89 203C87 204 85 204 83 204C82 204 81 204 80 204C79 204 78 204 77 204C72 204 68 204 64 203L61 203V203ZM105 235C104 236 104 236 103 236L102 236C98 237 95 238 92 238C89 239 86 239 82 239C82 239 82 239 82 239C82 239 82 239 81 239C77 234 72 228 69 223C68 222 68 222 68 221L67 221C66 218 64 215 63 212C69 213 75 213 81 213C82 213 83 213 84 213C87 212 91 212 94 211C96 214 98 217 101 220C102 220 102 221 103 222C107 226 111 229 115 232C111 233 108 234 105 235L105 235ZM127 226C126 227 125 228 124 228L122 226L122 226C117 223 113 220 109 216C109 215 108 214 107 214C106 212 104 210 103 208C109 206 115 203 121 200C121 199 122 199 123 199L124 198L125 199C125 199 126 199 126 199H126C126 199 127 200 127 200C133 204 140 207 146 210C145 211 144 213 143 214L141 215C141 216 140 216 140 216C136 220 131 223 127 226L127 226L127 226ZM183 216L183 217C182 219 180 222 179 224C178 225 178 225 178 226L177 227C173 232 169 237 164 241C164 241 164 241 163 241L163 241C156 241 149 239 143 237L142 237C141 237 141 237 141 237C138 236 135 234 132 233C137 230 142 227 146 223C146 222 147 222 147 221L148 220C151 218 153 216 155 213C158 214 162 215 165 215L167 215C168 215 168 215 169 215C174 216 179 216 184 216C184 216 184 216 183 216L183 216ZM194 183L194 184C194 185 194 186 194 187C193 193 192 198 190 203L189 206L189 206L189 207L188 207L186 207H186C180 207 175 207 170 207H169C169 207 169 207 168 207L167 206C164 206 162 206 159 205C163 199 166 193 168 186V186C168 186 169 185 169 184L169 183L171 183C171 183 171 183 171 183H171C172 182 173 182 173 182H173C180 182 188 180 194 178C194 178 194 178 194 178C194 180 194 181 194 183L194 183ZM196 146L194 142L195 141C196 141 196 140 197 140C198 138 205 131 210 123C210 123 210 123 210 123C212 124 213 126 214 127L215 128C215 129 216 130 216 131L217 132C220 136 222 141 224 146L224 147L225 148L225 148L225 148C225 148 225 148 225 148L225 149L224 149L224 149L223 150L223 151C219 154 214 158 210 161C209 162 208 162 207 163C205 164 203 165 201 166C200 159 198 152 196 146L196 146ZM228 190L227 191L227 191C221 195 215 198 209 201H209C209 201 208 201 208 201L207 202C204 203 202 203 199 204C200 199 202 194 202 189C202 187 203 186 203 185L203 184C203 181 203 178 203 175C206 174 209 172 212 170C213 170 214 169 215 168C219 165 223 162 227 159C227 159 227 160 227 160C227 163 228 165 228 168C228 168 228 169 228 170V170C229 177 228 183 227 190L228 190ZM244 111C242 118 239 125 236 131C236 131 236 132 235 132L235 133C233 136 232 138 231 140C229 135 226 131 224 127L224 126C223 125 222 125 222 124L222 124C220 121 218 118 215 115C217 112 218 109 219 106C219 105 220 104 220 103L220 102C221 97 222 92 223 87C225 89 228 91 230 93C230 94 231 94 231 95L232 96C237 100 240 105 244 110C244 111 244 111 244 111L244 111L244 111Z"/><path fill-rule="evenodd" d="M135 134C132 136 130 139 126 141C123 139 121 136 118 134C115 131 113 128 111 125C113 122 115 119 118 116C121 114 123 111 126 109C130 111 132 114 135 116C138 119 140 122 142 125C140 128 138 131 135 134Z"/></svg>',
  zed: '<svg class="plogo" viewBox="0 0 90 90" fill="currentColor"><path fill-rule="evenodd" clip-rule="evenodd" d="M8.4375 5.625C6.8842 5.625 5.625 6.8842 5.625 8.4375V70.3125H0V8.4375C0 3.7776 3.7776 0 8.4375 0H83.7925C87.551 0 89.4333 4.5442 86.7756 7.20186L40.3642 53.6133H53.4375V47.8125H59.0625V55.0195C59.0625 57.3495 57.1737 59.2383 54.8438 59.2383H34.7392L25.0712 68.9062H68.9062V33.75H74.5312V68.9062C74.5312 72.0128 72.0128 74.5312 68.9062 74.5312H19.4462L9.60248 84.375H81.5625C83.1158 84.375 84.375 83.1158 84.375 81.5625V19.6875H90V81.5625C90 86.2224 86.2224 90 81.5625 90H6.20749C2.44898 90 0.566723 85.4558 3.22438 82.7981L49.46 36.5625H36.5625V42.1875H30.9375V35.1562C30.9375 32.8263 32.8263 30.9375 35.1562 30.9375H55.085L64.9288 21.0938H21.0938V56.25H15.4688V21.0938C15.4688 17.9871 17.9871 15.4688 21.0938 15.4688H70.5538L80.3975 5.625H8.4375Z"/></svg>',
};

let logoUid = 0;

function providerLogo(p) {
  if (p == "claude" || p == "claudeCode" || p == "anthropic") return LOGOS.claude;
  if (p == "codex" || p == "openai" || p == "chatgpt") return LOGOS.codex;
  if (p == "opencode" || p == "openCode") return LOGOS.opencode;
  if (p == "antigravity") {
    const id = ++logoUid;
    return LOGOS.antigravity.replace(/\b(agshape|agleft|agright|agblend|agmask)\b/g, "$1_" + id);
  }
  if (p == "fx") return LOGOS.fx;
  if (p == "sarvam" || p == "sarvamCode") return LOGOS.sarvam;
  if (p == "zed") return LOGOS.zed;
  return '<svg class="plogo" viewBox="0 0 24 24" fill="#888"><circle cx="12" cy="12" r="8"/></svg>';
}

// Same aliases providerLogo folds together, so the composer names whoever its avatar is showing.
function providerLabel(p) {
  if (p == "claude" || p == "claudeCode" || p == "anthropic") return "Claude";
  if (p == "codex" || p == "openai" || p == "chatgpt") return "Codex";
  if (p == "opencode" || p == "openCode") return "OpenCode";
  if (p == "antigravity") return "Antigravity";
  if (p == "fx") return "fx";
  if (p == "sarvam" || p == "sarvamCode") return "Sarvam Code";
  return p ? p.charAt(0).toUpperCase() + p.slice(1) : "";
}

// Trim a model id to the part worth glancing at on a phone: drop a provider path prefix
// (anthropic/\u2026, zai/\u2026) and the redundant "claude-" vendor tag.
function shortModel(m) {
  return String(m).split("/").pop().replace(/^claude-/, "");
}

function agentStatusKind(a) {
  if (!a) return "readonly";
  if (a.attention) return "attention";
  if (!a.writable) return "readonly";
  if (a.pid == current && (awaitingReply || Object.keys(toolNodes).length > 0)) return "working";
  return "ready";
}

function agentRow(a, opts = {}) {
  let path = dispPath(a.path);
  if (a.worktree && a.branch) {
    if (a.worktree !== a.path) {
      path = dispPath(a.worktree) + " (" + esc(a.branch) + ") \u2022 " + dispPath(a.path);
    } else {
      path = dispPath(a.worktree) + " (" + esc(a.branch) + ")";
    }
  } else if (a.branch) {
    path += " (" + esc(a.branch) + ")";
  }
  const model = a.model ? '<span class="tm">' + esc(shortModel(a.model)) + "</span>" : "";
  const statusKind = agentStatusKind(a);
  const statusDot = '<span class="astatus ' + statusKind + '" aria-hidden="true"></span>';
  const attChip = opts.inList && a.attention
    ? '<span class="att-chip' + (a.attention.kind == "question" ? " q" : "") + '">' +
      (a.attention.kind == "question" ? "Asking" : "Approve") + "</span>"
    : "";
  const term = a.terminal ? '<span class="tterm">' + esc(a.terminal) + "</span>" : "";
  const topBadges = opts.inList ? model : term;
  const subRow = opts.inList
    ? ((term || path) ? '<span class="tp-row">' + term + (path ? '<span class="tp">' + path + "</span>" : "") + "</span>" : "")
    : (path ? '<span class="tp">' + path + "</span>" : "");
  return statusDot + providerLogo(a.provider) +
    '<span class="t">' +
    '<span class="tl"><span class="ttl">' + dispTitle(a.title) + "</span>" + topBadges + "</span>" +
    subRow +
    "</span>" + attChip;
}

const DEFAULT_TITLE = "Toki Remote Control";

function setDocTitle(agent) {
  const pill = $("#machinepill");
  if (pill) pill.textContent = agent && agent.machine ? agent.machine : "";
  if (!agent) {
    document.title = DEFAULT_TITLE;
    return;
  }
  const chat = plainTitle(agent.title) || DEFAULT_TITLE;
  document.title = agent.machine ? agent.machine + " - " + chat : chat;
}

// The agent picker hangs off the header, but the footer is painted over it and the composer grows,
// so the list has to be measured against whatever room is left rather than a fixed slice of the
// viewport - otherwise its foot is cut in half by the key pad and scrolling never clears it.
function sizeAgentList() {
  const dd = $("#dd");
  if (!dd.classList.contains("open")) return;
  const top = $("#ddlist").getBoundingClientRect().top;
  const vv = window.visualViewport;
  // The keyboard shrinks the visual viewport without moving the footer, so honour whichever is higher.
  const floor = Math.min($("footer").getBoundingClientRect().top,
                         vv ? vv.offsetTop + vv.height : window.innerHeight);
  // Never collapse to a sliver: a couple of scrollable rows beat an unusable list.
  dd.style.setProperty("--dd-max", Math.max(Math.round(floor - top - 10), 132) + "px");
}

function setAgentListOpen(open, focusSelection = false) {
  open = !!open;
  const dd = $("#dd");
  dd.classList.toggle("open", open);
  $("#ddbtn").setAttribute("aria-expanded", String(open));
  const bd = $("#ddbackdrop");
  if (bd) bd.hidden = !open;
  if (!open) return;
  sizeAgentList();
  // With many agents the current one can start out below the fold.
  const sel = $("#ddlist").querySelector(".dditem.sel");
  if (sel) {
    if (focusSelection) sel.focus({ preventScroll: true });
    sel.scrollIntoView({ block: "nearest" });
    return;
  }
  if (focusSelection) {
    const newWrap = $("#drawernew");
    const fallback = (newWrap && !newWrap.hidden && $("#drawernewbtn")) || $("#home") || $("#ddclosebtn");
    if (fallback && fallback.focus) fallback.focus({ preventScroll: true });
  }
}

function handleAgentPickerKeydown(e) {
  const open = $("#dd").classList.contains("open");
  if (e.key == "Escape" && open) {
    e.preventDefault();
    e.stopPropagation();
    setAgentListOpen(false);
    $("#ddbtn").focus();
    return;
  }
  if (e.key == "Tab" && open) {
    // Allow Tab / Shift-Tab to traverse every control inside the drawer (Close, New session,
    // session rows, per-row Close buttons, and Disconnect) before returning focus to #ddbtn.
    const drawer = $("#dddrawer");
    if (drawer && drawer.querySelectorAll) {
      const focusables = Array.from(drawer.querySelectorAll("button")).filter(el => {
        if (el.hidden || el.disabled) return false;
        if (el.id == "drawernewbtn" && $("#drawernew") && $("#drawernew").hidden) return false;
        return true;
      });
      if (focusables.length) {
        const idx = focusables.indexOf(document.activeElement);
        if (!e.shiftKey) {
          if (idx == -1) {
            e.preventDefault();
            focusables[0].focus();
            return;
          }
          if (idx < focusables.length - 1) {
            e.preventDefault();
            focusables[idx + 1].focus();
            return;
          }
        } else {
          if (idx > 0) {
            e.preventDefault();
            focusables[idx - 1].focus();
            return;
          }
        }
      }
    }
    // Leaving the drawer: focus the trigger before hiding so Safari keeps a valid tab-order origin.
    setAgentListOpen(false);
    $("#ddbtn").focus();
    if (e.shiftKey) e.preventDefault();
    return;
  }
  if (!["ArrowDown", "ArrowUp", "Home", "End"].includes(e.key)) return;
  e.preventDefault();
  if (!open) {
    setAgentListOpen(true, true);
    if (e.key != "Home" && e.key != "End") return;
  }
  const items = Array.from($("#ddlist").querySelectorAll(".dditem"));
  if (!items.length) return;
  const currentIndex = items.indexOf(document.activeElement);
  const index = e.key == "Home" ? 0 : e.key == "End" ? items.length - 1
    : (currentIndex + (e.key == "ArrowDown" ? 1 : -1) + items.length) % items.length;
  items[index].focus({ preventScroll: true });
  items[index].scrollIntoView({ block: "nearest" });
}

function renderAgents() {
  const ham = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M4 7h16M4 12h16M4 17h16"/></svg>';
  const btn = $("#ddbtn");
  const head = $("#sessionhead");
  const list = $("#ddlist");
  const jump = $("#attentionjump");
  const newWrap = $("#drawernew");
  const activeEl = list.contains(document.activeElement) ? document.activeElement : null;
  const focusedClosePID = activeEl && activeEl.dataset ? (activeEl.dataset.closePid || null) : null;
  const focusedPID = activeEl && activeEl.dataset ? (activeEl.dataset.pid || focusedClosePID) : null;
  const canSpawn = typeof spawnSupported != "undefined" && spawnSupported;
  if (newWrap) newWrap.hidden = !canSpawn;
  if (!agents.length) {
    btn.innerHTML = ham;
    btn.setAttribute("aria-label", "Open sessions menu");
    if (head) head.innerHTML = '<span class="t"><span class="ttl">No active agents</span></span>';
    list.innerHTML = "";
    // Keep the drawer openable (and open if opened) so Disconnect remains reachable even with 0 agents.
    if (focusedPID) {
      const fallback = ($("#dd").classList.contains("open") && $("#home")) || btn;
      fallback.focus();
    }
    if (jump) jump.hidden = true;
    updateComposer(null);
    setDocTitle(null);
    if (typeof renderEmptyState == "function") renderEmptyState();
    return;
  }
  const cur = agents.find(a => a.pid == current) || (current == null ? agents[0] : null);
  const otherWaiting = agents.filter(a => a.pid != current && a.attention);
  const attBadge = otherWaiting.length
    ? '<span class="att-badge" aria-label="' + otherWaiting.length + ' waiting">' + otherWaiting.length + "</span>"
    : "";
  btn.innerHTML = ham + attBadge;
  btn.setAttribute("aria-label", otherWaiting.length ? "Open sessions (" + otherWaiting.length + " waiting)" : "Open sessions");
  if (head) head.innerHTML = cur ? agentRow(cur)
    : '<span class="t"><span class="ttl">Selected session unavailable</span></span>';
  if (jump) {
    if (otherWaiting.length) {
      const next = otherWaiting[0];
      const why = next.attention.kind == "question" ? "is asking a question" : "needs approval";
      const more = otherWaiting.length > 1 ? " (+" + (otherWaiting.length - 1) + " more)" : "";
      jump.hidden = false;
      jump.dataset.pid = String(next.pid);
      jump.innerHTML = '<span>' + dispTitle(next.title) + " " + why + more + '</span><span class="aj-cta">Jump</span>';
    } else {
      jump.hidden = true;
    }
  }
  updateComposer(cur);
  setDocTitle(cur);
  if (typeof renderUsage == "function" && typeof lastUsage != "undefined" && lastUsage) renderUsage(lastUsage);
  // The server sorts writable agents first, making read-only agents one contiguous group.
  list.innerHTML = agents.map((a, i) => {
    const startsReadOnly = !a.writable && (i == 0 || agents[i - 1].writable);
    const needs = a.attention ? " needs" : "";
    const sel = a.pid == current ? " sel" : "";
    const closeBtn = a.close
      ? '<button type="button" class="ddclose" data-close-pid="' + escAttr(a.pid) +
        '"' + (connectionState != "connected" ? " disabled" : "") +
        ' aria-label="Close session: ' + escAttr(plainTitle(a.title)) + '" title="Close session">&#10005;</button>'
      : "";
    return (startsReadOnly ? '<div class="ddgroup">Read-only</div>' : "") +
      '<div class="ddrow' + sel + needs + '">' +
      '<button type="button" role="option" tabindex="-1" aria-selected="' + (a.pid == current) +
      '" class="dditem' + sel + '" data-pid="' + escAttr(a.pid) + '">' +
      agentRow(a, { inList: true }) + "</button>" + closeBtn + "</div>";
  }).join("");
  list.querySelectorAll(".dditem").forEach(el => el.onclick = ev => {
    ev.stopPropagation();
    if (+el.dataset.pid == current) {
      setAgentListOpen(false);
      btn.focus();
      return;
    }
    current = +el.dataset.pid;
    if (typeof loadingLog != "undefined") loadingLog = true;
    resetTranscript();
    clearPendingImage();  // Attachments are agent-scoped.
    if (typeof restoreHeldPromptFor == "function") restoreHeldPromptFor(current);
    setAgentListOpen(false);
    renderAgents();
    if (typeof renderAttention == "function") renderAttention(agents.find(x => x.pid == current));
    btn.focus();
    refreshLog();
  });
  // Polls replace option nodes. Keep keyboard focus on the same session row (or its close button),
  // or on the selected one if that session has ended, without stealing focus from other controls.
  if (focusedPID && $("#dd").classList.contains("open")) {
    const closeEl = focusedClosePID
      ? Array.from(list.querySelectorAll(".ddclose")).find(el => el.dataset && el.dataset.closePid == focusedClosePID)
      : null;
    const item = closeEl
      || Array.from(list.querySelectorAll(".dditem")).find(el => el.dataset.pid == focusedPID)
      || list.querySelector(".dditem.sel");
    if (item) item.focus({ preventScroll: true });
  }
}

const T3_ICON_ATTRS = 'viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"';
const T3_DESKTOP_ICON = "<svg " + T3_ICON_ATTRS + '><rect x="2" y="3" width="20" height="14" rx="2"/><path d="M8 21h8M12 17v4"/></svg>';
const T3_PHONE_ICON = "<svg " + T3_ICON_ATTRS + '><rect x="7" y="2" width="10" height="20" rx="2"/><path d="M11 18h2"/></svg>';
let t3Markup = "";

function deviceOS() {
  const ua = navigator.userAgent;
  if (/Android/i.test(ua)) {
    return "android";
  }
  if (/iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)) {
    return "ios";
  }
  return "";
}

function isThisDevice(mobileOS) {
  const name = String(mobileOS).toLowerCase();
  const os = deviceOS();
  return os != "" && (name == "ipados" ? "ios" : name) == os;
}

async function openT3OnMac(pid) {
  setStatus("Opening on your Mac\u2026", "sending");
  try {
    await api("/api/open", { method: "POST", body: JSON.stringify({ pid }) });
    setStatus("Opened on your Mac \u2713", "success");
  } catch (e) {
    setStatus("Couldn\u2019t open: " + e.message, "error");
  }
  statusTimer = setTimeout(() => setStatus("", ""), 4000);
}

function renderT3Open(agent) {
  const box = $("#t3open");
  let markup = "";
  if (agent && agent.t3) {
    const phone = (agent.t3.mobile || []).some(isThisDevice) && /^t3code:\/\//.test(agent.t3.link)
      ? '<a id="t3phone" href="' + escAttr(agent.t3.link) + '">' + T3_PHONE_ICON + "Open in T3 Code</a>"
      : "";
    markup = "<span>Running in T3 Code. Reply there:</span>" +
      '<button type="button" id="t3mac" data-pid="' + escAttr(agent.pid) + '">' + T3_DESKTOP_ICON + "Open on Mac</button>" + phone;
  }
  if (markup == t3Markup) {
    return;
  }
  t3Markup = markup;
  box.innerHTML = markup;
  box.hidden = !markup;
  const mac = box.querySelector("#t3mac");
  if (mac) {
    mac.onclick = () => openT3OnMac(Number(mac.dataset.pid));
  }
}

function updateComposer(agent) {
  const writable = !!(agent && agent.writable);
  const enabled = writable && !sending && !uploading &&
    connectionState == "connected";
  $("#readonly").style.display = agent && !writable ? "block" : "none";
  renderT3Open(agent);
  // Hosted UI versions can be newer than the server; gate uploads on its capability flag.
  $("#attach").hidden = !(agent && agent.uploads);
  // agent.screen gates the buttons off for older servers that lack /api/screen. The Model button
  // is a shortcut for providers with a known command; the Screen button mirrors any app's terminal.
  const canMirror = writable && agent && agent.screen;
  $("#model").hidden = !(canMirror && MODEL_COMMANDS[agent.provider]);
  $("#screen").hidden = !canMirror;
  const modelLabel = $("#modellabel");
  if (modelLabel) {
    modelLabel.textContent = agent && agent.model ? shortModel(agent.model) : "Model";
  }
  const supportedKeys = Array.isArray(agent && agent.keys) ? agent.keys : [];
  const ctrlc = $("#keyctrlc");
  if (ctrlc) ctrlc.hidden = !supportedKeys.includes("ctrl_c");
  const shifttab = $("#keyshifttab");
  if (shifttab) shifttab.hidden = !supportedKeys.includes("shift_tab");
  if (!writable || (modelMirror && (!agent || modelMirror.pid != agent.pid))) closeModelMirror();
  document.querySelectorAll("footer button,footer input,footer textarea").forEach(el => {
    // Layout and mirror toggling do not deliver terminal input and remain available during a send.
    if (["terminaltoggle", "expand", "modelrefresh", "helduse", "helddismiss"].includes(el.id)) el.disabled = false;
    else if (el.id == "screen") el.disabled = !(canMirror || modelMirror);
    else el.disabled = !enabled;
  });
  const networkEnabled = connectionState == "connected";
  for (const id of ["drawernewbtn", "nsstart"]) {
    const el = $("#" + id);
    if (el) el.disabled = !networkEnabled;
  }
  document.querySelectorAll(".ddclose,.u-redeem").forEach(el => {
    el.disabled = !networkEnabled;
  });
  renderHeldPromptBar(agent ? agent.pid : null);
  // The avatar names who the reply is going to, which the placeholder alone never did once
  // more than one agent was running.
  $("#composeravatar").innerHTML = agent ? providerLogo(agent.provider) : "";
  const who = agent ? providerLabel(agent.provider) : "";
  $("#msg").placeholder = writable
    ? (who ? "Reply to " + who + "\u2026" : "Reply to the agent\u2026")
    : (agent ? "Read-only session" : "No active session");
}

// A tall field is worth having for a long reply and in the way the rest of the time, so it is a
// toggle rather than the default.
function toggleComposerExpanded() {
  const composer = document.querySelector(".composer");
  const expanded = composer.classList.toggle("expanded");
  $("#expand").setAttribute("aria-pressed", expanded ? "true" : "false");
  $("#expand").title = expanded ? "Collapse the composer" : "Expand the composer";
  if (!expanded) resizeComposer();
  $("#msg").focus();
}

// Clearing is irreversible, so require a second tap within five seconds.
let clearArmed = false;
let clearTimer = null;

function setClearArmed(on) {
  clearArmed = on;
  const b = $("#clear");
  b.classList.toggle("armed", on);
  b.setAttribute("aria-label", on ? "Tap again to clear the agent\u2019s context" : "Clear the agent\u2019s context");
  b.title = on ? "Tap again to clear" : "Clear context (/clear)";
  clearTimeout(clearTimer);
  if (on) clearTimer = setTimeout(() => setClearArmed(false), 5000);
  else if ($("#status") && $("#status").classList.contains("dismissible")) setStatus("", "");
}

function clearContext() {
  if (!clearArmed) {
    setClearArmed(true);
    setStatus("Tap again to clear this agent\u2019s context.", "", () => setClearArmed(false), "Cancel clear context");
    statusTimer = setTimeout(() => setStatus("", ""), 5000);
    return;
  }
  setClearArmed(false);
  send({ text: "/clear" }).then(ok => {
    if (ok) resetTranscript();
  });
}

// The slash command that opens each writable provider's model picker. Toki mirrors the picker the
// command draws; selection is driven with the arrow/Enter footer, so no per-provider parsing.
const MODEL_COMMANDS = {
  claude: "/model",
  codex: "/model",
  sarvam: "/model",
  opencode: "/models",
  fx: "/model",
  antigravity: "/model",
};

// A leading slash command (/usage, /help, /model) opens an interactive view or picker in the CLI's
// own TUI, so it is mirrored and driven with the key footer rather than sent as a plain reply that
// would strand the phone waiting on an answer. A path like /Users/me is deliberately not matched.
const SLASH_COMMAND_RE = /^\/[a-zA-Z][\w-]*( .*)?$/;
function isSlashCommand(text) {
  return SLASH_COMMAND_RE.test(text);
}

// Render a captured terminal screen (with the ANSI color codes tmux -e keeps) as HTML, so a picker
// whose selection is shown only by a highlight color reads correctly on the phone. Plain text with
// no codes passes straight through, escaped; non-color escape sequences are dropped.
const ANSI_BASIC = ["#1a1d23", "#e06c75", "#98c379", "#d5b26a", "#61afef", "#c678dd", "#56b6c2", "#c8cdd6"];
const ANSI_BRIGHT = ["#5c6370", "#ef5f6b", "#a6d189", "#e5c07b", "#7cc0ff", "#d19aea", "#66d0dc", "#ffffff"];

function ansiColor(n) {
  if (n < 8) return ANSI_BASIC[n];
  if (n < 16) return ANSI_BRIGHT[n - 8];
  if (n < 232) {
    n -= 16;
    const c = v => (v ? v * 40 + 55 : 0);
    return `rgb(${c((n / 36 | 0) % 6)},${c((n / 6 | 0) % 6)},${c(n % 6)})`;
  }
  const v = (n - 232) * 10 + 8;
  return `rgb(${v},${v},${v})`;
}

function ansiToHtml(text) {
  // Drop cursor moves and other non-color escapes tmux -e can still emit.
  text = text.replace(/\x1b\[[0-9;?]*[A-Za-ln-z]/g, "").replace(/\x1b\][\s\S]*?(\x07|\x1b\\)/g, "");
  let fg = null, bg = null, bold = false, rev = false, out = "";
  const flush = seg => {
    if (!seg) return;
    let f = rev ? bg || "#0b0d10" : fg, b = rev ? fg || "#e6edf3" : bg;
    const s = (f ? "color:" + f + ";" : "") + (b ? "background:" + b + ";" : "") + (bold ? "font-weight:700" : "");
    out += s ? `<span style="${s}">` + esc(seg) + "</span>" : esc(seg);
  };
  const re = /\x1b\[([0-9;]*)m/g;
  let m, last = 0;
  while ((m = re.exec(text))) {
    flush(text.slice(last, m.index));
    last = re.lastIndex;
    const codes = m[1] ? m[1].split(";").map(Number) : [0];
    for (let j = 0; j < codes.length; j++) {
      const c = codes[j];
      if (c === 0) { fg = bg = null; bold = rev = false; }
      else if (c === 1) bold = true;
      else if (c === 22) bold = false;
      else if (c === 7) rev = true;
      else if (c === 27) rev = false;
      else if (c === 39) fg = null;
      else if (c === 49) bg = null;
      else if (c >= 30 && c <= 37) fg = ANSI_BASIC[c - 30];
      else if (c >= 90 && c <= 97) fg = ANSI_BRIGHT[c - 90];
      else if (c >= 40 && c <= 47) bg = ANSI_BASIC[c - 40];
      else if (c >= 100 && c <= 107) bg = ANSI_BRIGHT[c - 100];
      else if (c === 38 || c === 48) {
        const col = codes[j + 1] === 5 ? (Number.isFinite(codes[j + 2]) ? ansiColor(codes[j + 2]) : null)
          : codes[j + 1] === 2 ? `rgb(${codes[j + 2] || 0},${codes[j + 3] || 0},${codes[j + 4] || 0})` : null;
        j += codes[j + 1] === 5 ? 2 : codes[j + 1] === 2 ? 4 : 0;
        if (c === 38) fg = col; else bg = col;
      }
    }
  }
  flush(text.slice(last));
  return out;
}

// While mirroring, hold the agent whose picker is open and the poll that repaints it.
let modelMirror = null;

// One capture in flight at a time: a slow AppleScript reader can take seconds, so the next poll is
// scheduled only after this one settles rather than on a fixed interval that would stack requests.
async function refreshModelMirror() {
  const pid = modelMirror && modelMirror.pid;
  if (!pid || modelMirror.inflight) return;
  clearTimeout(modelMirror.timer);  // a manual refresh takes over any scheduled poll, never stacks
  modelMirror.inflight = true;
  const pre = $("#modelscreen");
  try {
    const r = await api("/api/screen?pid=" + pid);
    if (!modelMirror || modelMirror.pid != pid) return;
    if (r.ok && r.text) pre.innerHTML = ansiToHtml(r.text);
    else pre.textContent = r.error ? "Can’t read this terminal: " + r.error : "No picker on screen.";
  } catch (e) {
    if (modelMirror && modelMirror.pid == pid) pre.textContent = "Couldn’t read the screen: " + e.message;
  } finally {
    if (modelMirror && modelMirror.pid == pid) {
      modelMirror.inflight = false;
      modelMirror.timer = setTimeout(refreshModelMirror, 700);
    }
  }
}

function openMirror(agent, label, opening, delay, showKeys = true) {
  if (!agent) return;
  closeModelMirror();
  const openedKeys = !!(showKeys && $("#terminalkeys").hidden);
  modelMirror = { pid: agent.pid, inflight: false, openedKeys };
  $("#mmlabel").textContent = label;
  $("#modelmirror").hidden = false;
  $("#modelscreen").textContent = opening;
  const screen = $("#screen");
  if (screen) screen.setAttribute("aria-pressed", "true");
  const msg = $("#msg");
  if (msg && msg.blur) msg.blur();
  if (showKeys) setTerminalControlsOpen(true);
  modelMirror.timer = setTimeout(refreshModelMirror, delay);
}

// Mirror whatever the agent's terminal is already showing, without forcing the terminal keypad
// open (users can tap the keypad icon in the toolbar whenever they want to send navigation keys).
function openScreenMirror(agent) {
  openMirror(agent, "Live terminal", "Reading the screen…", 250, false);
}

function openCommandMirror(agent, cmd, label) {
  if (!agent || !cmd) return;
  // Fire the command in the CLI's own TUI, then mirror whatever it draws -- a picker, /usage
  // output, /help -- and let the key footer drive it, rather than sending it as a reply.
  const result = send({ text: cmd }, agent.pid);
  openMirror(agent, label, "Opening " + cmd + "…", 450, true);
  return result;
}

function openModelMirror(agent) {
  const cmd = agent && MODEL_COMMANDS[agent.provider];
  if (!cmd) return;
  openCommandMirror(agent, cmd, "Model picker: choose with the keys below");
}

function closeModelMirror() {
  if (!modelMirror) return;
  const shouldCloseKeys = modelMirror.openedKeys;
  clearTimeout(modelMirror.timer);
  modelMirror = null;
  $("#modelmirror").hidden = true;
  const screen = $("#screen");
  if (screen) screen.setAttribute("aria-pressed", "false");
  if (shouldCloseKeys) setTerminalControlsOpen(false);
}

function setTerminalControlsOpen(open) {
  $("#terminalkeys").hidden = !open;
  $("#terminaltoggle").setAttribute("aria-expanded", String(open));
}

let notifiedAttention = {};
let notifySeeded = false;

function attentionKey(a) {
  if (!a.attention) return "";
  const q = a.attention.questions && a.attention.questions.length
    ? a.attention.questions.map(x => x.question).join("|")
    : (a.attention.prompt || "");
  return a.attention.kind + ":" + q;
}

function notifyAttention(list) {
  if (!("Notification" in window) || Notification.permission != "granted") {
    notifiedAttention = {};
    return;
  }
  const seen = {};
  for (const a of list) {
    const key = attentionKey(a);
    if (!key) continue;
    seen[a.pid] = key;
    if (notifySeeded && notifiedAttention[a.pid] != key) showAttentionNotification(a);
  }
  notifiedAttention = seen;
  notifySeeded = true;
}

function showAttentionNotification(a) {
  const kind = a.attention.kind == "permission" ? "needs approval" : "needs your input";
  const q = (a.attention.questions && a.attention.questions[0] && a.attention.questions[0].question)
    || a.attention.prompt || "";
  const opts = {
    body: q.replace(/[#*`>]/g, "").trim().slice(0, 140),
    tag: "toki-" + a.pid,
    renotify: true,
    data: { pid: a.pid },
  };
  const title = a.title + " " + kind;
  if (navigator.serviceWorker && navigator.serviceWorker.ready)
    navigator.serviceWorker.ready.then(r => r.showNotification(title, opts))
      .catch(() => {
        try {
          new Notification(title, opts);
        } catch (e) {}
      });
  else try {
    new Notification(title, opts);
  } catch (e) {}
}

function updateAlertsButton() {
  $("#enablealerts").hidden = !("Notification" in window) || Notification.permission != "default" || !TOKEN;
}

const PREFS_KEY = "toki-rc-prefs";
function loadPrefs() {
  try {
    return JSON.parse(localStorage.getItem(PREFS_KEY) || "{}") || {};
  } catch (e) {
    return {};
  }
}
function savePrefs(patch) {
  const next = Object.assign(loadPrefs(), patch);
  try {
    localStorage.setItem(PREFS_KEY, JSON.stringify(next));
  } catch (e) {}
  return next;
}

let spawnSupported = false;
let spawnProbe = null;
let agentsRequestSequence = 0;
let spawnOptionsCache = null;
let pendingSpawnLaunch = null;
let savedSpawnPrompt = "";
let savedSpawnPrompts = [];
let heldSessionPrompts = new Map();
let heldBarSig = null;

function hasComposerText() {
  const msg = $("#msg");
  return !!(msg && msg.value && msg.value.trim());
}

function hasComposerDraft() {
  return hasComposerText() || !!(typeof pendingImage != "undefined" && pendingImage);
}

function queueSavedSpawnPrompt(prompt, notify = false) {
  const clean = (prompt || "").trim();
  if (!clean) return;
  if (!savedSpawnPrompts.includes(clean)) savedSpawnPrompts.push(clean);
  savedSpawnPrompt = savedSpawnPrompts[0] || "";
  if (notify) {
    setStatus("Session closed before its launch prompt was used \u2014 saved in + New session.", "", () => {});
    statusTimer = setTimeout(() => setStatus("", ""), 10000);
  }
}

function consumeSavedSpawnPrompt() {
  if (savedSpawnPrompts.length) savedSpawnPrompts.shift();
  savedSpawnPrompt = savedSpawnPrompts[0] || "";
}

function renderHeldPromptBar(pid = current) {
  const bar = $("#heldprompt");
  if (!bar) return;
  const held = pid != null ? heldSessionPrompts.get(pid) : null;
  if (!held || !held.prompt) {
    if (heldBarSig !== null) {
      heldBarSig = null;
      bar.hidden = true;
      bar.innerHTML = "";
    }
    return;
  }
  const hasText = hasComposerText();
  const masked = !!(typeof privacyMode != "undefined" && privacyMode);
  const sig = pid + "\0" + held.prompt + "\0" + (hasText ? 1 : 0) + "\0" + (masked ? 1 : 0);
  if (heldBarSig === sig) return;
  heldBarSig = sig;
  const preview = (masked && typeof maskText == "function") ? maskText(held.prompt) : held.prompt;
  bar.hidden = false;
  bar.innerHTML =
    '<div class="hp-body">' +
      '<span class="hp-lbl">Held launch prompt</span>' +
      '<span class="hp-txt">' + esc(preview) + '</span>' +
    '</div>' +
    '<button type="button" id="helduse" class="hp-act">' + (hasText ? "Swap draft" : "Use prompt") + '</button>' +
    '<button type="button" id="helddismiss" class="hp-x" aria-label="Dismiss held launch prompt" title="Dismiss held launch prompt">&#10005;</button>';
  const useBtn = bar.querySelector("#helduse");
  if (useBtn) {
    useBtn.onclick = e => {
      e.stopPropagation();
      feedback("tap");
      const entry = heldSessionPrompts.get(pid);
      if (!entry || current != pid) return;
      const msg = $("#msg");
      const prevText = msg ? (msg.value || "") : "";
      if (prevText.trim()) {
        heldSessionPrompts.set(pid, Object.assign({}, entry, { prompt: prevText }));
      } else {
        heldSessionPrompts.delete(pid);
      }
      if (msg) {
        msg.value = entry.prompt;
        composerRevision++;
        if (typeof resizeComposer == "function") resizeComposer();
        if (msg.focus) msg.focus();
      }
      renderHeldPromptBar(pid);
    };
  }
  const xBtn = bar.querySelector("#helddismiss");
  if (xBtn) {
    xBtn.onclick = e => {
      e.stopPropagation();
      feedback("tap");
      heldSessionPrompts.delete(pid);
      renderHeldPromptBar(pid);
    };
  }
}

function restoreHeldPromptFor(pid) {
  const held = pid != null ? heldSessionPrompts.get(pid) : null;
  const msg = $("#msg");
  if (held && held.prompt && msg && !hasComposerDraft()) {
    heldSessionPrompts.delete(pid);
    msg.value = held.prompt;
    composerRevision++;
    if (typeof resizeComposer == "function") resizeComposer();
  }
  renderHeldPromptBar(pid);
}

function findStartupHandoff(meta, excludePid) {
  if (!meta || !meta.tty || (Date.now() - meta.at > 60000)) return null;
  return agents.find(a =>
    a.pid != excludePid &&
    a.tty == meta.tty &&
    a.provider == meta.provider &&
    (!meta.cwd || a.cwd == meta.cwd) &&
    !heldSessionPrompts.has(a.pid)
  ) || null;
}

async function fetchSpawnOptions(dir = "") {
  const generation = authGeneration;
  const qs = dir ? "?dir=" + encodeURIComponent(dir) : "";
  const data = await api("/api/spawn/options" + qs);
  if (generation != authGeneration) throw new Error("Stale session");
  spawnSupported = true;
  if (!dir) spawnOptionsCache = data;
  return data;
}

async function probeSpawnSupport() {
  if (!spawnProbe || spawnProbe.generation != authGeneration) {
    spawnProbe = { generation: authGeneration, pending: false, done: false, retryAt: 0 };
  }
  const probe = spawnProbe;
  if (spawnSupported || probe.pending || probe.done || Date.now() < probe.retryAt) return;
  probe.pending = true;
  try {
    await fetchSpawnOptions();
    if (probe.generation == authGeneration) renderAgents();
  } catch (e) {
    probe.done = e.status == 404 || e.status == 405;
    probe.retryAt = Date.now() + 5000;
  } finally {
    probe.pending = false;
  }
}

async function refreshAgents(options = {}) {
  const sequence = ++agentsRequestSequence;
  const generation = options.generation == null ? authGeneration : options.generation;
  const requestToken = TOKEN;
  const result = await api("/api/agents", options.heartbeat ? {
    __heartbeat: true,
    __timeout: HEARTBEAT_TIMEOUT_MS,
  } : undefined);
  if (generation != authGeneration || requestToken != TOKEN || sequence != agentsRequestSequence) return false;
  if (!Array.isArray(result)) throw new Error("Invalid agents response");
  agents = result;
  if (agents.some(a => a.spawn)) spawnSupported = true;
  else if (!agents.length) probeSpawnSupport();
  let prev = current;
  notifyAttention(agents);
  const livePids = new Set(agents.map(a => a.pid));
  // Follow launcher PID handoffs (e.g. tmux pane shell PID -> agent PID on the same TTY + cwd).
  if (typeof recentlySpawnedMeta != "undefined" && recentlySpawnedMeta &&
      recentlySpawnedMeta.pid == prev && !livePids.has(prev)) {
    const handed = findStartupHandoff(recentlySpawnedMeta, prev);
    if (handed) {
      if (heldSessionPrompts.has(prev)) {
        const entry = heldSessionPrompts.get(prev);
        heldSessionPrompts.delete(prev);
        heldSessionPrompts.set(handed.pid, Object.assign({}, entry, { tty: handed.tty || entry.tty }));
      }
      current = handed.pid;
      prev = handed.pid;
      recentlySpawnedPID = handed.pid;
      recentlySpawnedMeta.pid = handed.pid;
    }
  }
  for (const [pid, entry] of Array.from(heldSessionPrompts.entries())) {
    if (livePids.has(pid)) {
      const liveAgent = agents.find(a => a.pid == pid);
      if (liveAgent && liveAgent.tty && !entry.tty) entry.tty = liveAgent.tty;
      continue;
    }
    const handed = findStartupHandoff(entry, pid);
    heldSessionPrompts.delete(pid);
    if (handed) {
      heldSessionPrompts.set(handed.pid, Object.assign({}, entry, { tty: handed.tty || entry.tty }));
      if (current == pid) {
        current = handed.pid;
        prev = handed.pid;
      }
    } else {
      queueSavedSpawnPrompt(entry.prompt, true);
    }
  }
  let switched = false;
  if (pendingSpawnLaunch) {
    if (Date.now() - pendingSpawnLaunch.at > 30000) {
      const expired = pendingSpawnLaunch;
      pendingSpawnLaunch = null;
      if (expired.prompt) {
        queueSavedSpawnPrompt(expired.prompt, false);
        setStatus("New session didn\u2019t appear yet \u2014 prompt saved in + New session.", "", () => {});
        statusTimer = setTimeout(() => setStatus("", ""), 10000);
      }
    } else {
      const spawned = agents.find(a =>
        !pendingSpawnLaunch.knownPids.has(a.pid) &&
        a.provider == pendingSpawnLaunch.provider &&
        a.cwd == pendingSpawnLaunch.cwd
      );
      if (spawned) {
        const queuedPrompt = pendingSpawnLaunch.prompt;
        pendingSpawnLaunch = null;
        if (hasComposerDraft()) {
          if (queuedPrompt) {
            heldSessionPrompts.set(spawned.pid, {
              prompt: queuedPrompt,
              provider: spawned.provider,
              cwd: spawned.cwd,
              tty: spawned.tty || null,
              at: Date.now(),
            });
          }
          if (prev != null && livePids.has(prev)) {
            setStatus("New " + providerLabel(spawned.provider) + " session is ready \u2014 kept your draft.", "success", () => {});
            statusTimer = setTimeout(() => setStatus("", ""), 8000);
          } else {
            current = spawned.pid;
            loadingLog = true;
            resetTranscript();
            clearPendingImage();
            switched = true;
            if (!hasComposerText() && queuedPrompt) {
              heldSessionPrompts.delete(spawned.pid);
              $("#msg").value = queuedPrompt;
              composerRevision++;
              resizeComposer();
            }
          }
        } else {
          current = spawned.pid;
          loadingLog = true;
          resetTranscript();
          clearPendingImage();
          if (queuedPrompt) {
            $("#msg").value = queuedPrompt;
            composerRevision++;
            resizeComposer();
          }
          switched = true;
        }
      }
    }
  }
  if (!switched && agents.length && !agents.some(a => a.pid == prev) &&
      (prev == null || !hasComposerDraft())) {
    current = agents[0].pid;
    resetTranscript();
    clearPendingImage();
    restoreHeldPromptFor(current);
    switched = true;
  }
  renderAgents();
  renderHeldPromptBar(current);
  renderAttention(agents.find(x => x.pid == current));
  if (switched) refreshLog().catch(() => {});
  return true;
}

// Persist picker selections and rendered approvals across polls until the pending prompt changes.
let answer = null;
let approvalSig = null;

// Include pid to prevent cross-agent selection leaks; JSON encoding avoids delimiter collisions.
function questionSignature(pid, provider, qs) {
  return JSON.stringify([pid, provider, qs.map(q =>
    [q.header || "", q.question || "", q.multi ? 1 : 0, (q.options || []).map(o => o.label)])]);
}

// Normalize pre-2.7.1 string options to the current object shape.
function attentionQuestions(att) {
  const qs = att.questions && att.questions.length
    ? att.questions
    : [{ question: att.prompt || "Agent is waiting on you", header: "", multi: false, options: att.options || [] }];
  return qs.map(q => ({
    question: q.question || "", header: q.header || "", multi: !!q.multi,
    options: (q.options || []).map(o => (typeof o == "string" ? { label: o, description: "" } : o)),
  }));
}

function setAlertVisible(visible) {
  const panel = $("#alert");
  panel.style.display = visible ? "block" : "none";
  document.body.classList.toggle("has-alert", visible);
}

function renderDiffHTML(diff, expanded = false) {
  if (!diff || (!diff.old && !diff.new)) return "";
  const lines = [];
  if (diff.old) {
    diff.old.split("\n").forEach(l => lines.push('<span class="diff-ln del">- ' + esc(l) + "</span>"));
  }
  if (diff.new) {
    diff.new.split("\n").forEach(l => lines.push('<span class="diff-ln add">+ ' + esc(l) + "</span>"));
  }
  const head = diff.path ? '<div class="diff-path">' + dispPath(diff.path) + "</div>" : "";
  return '<div class="tool-diff"' + (expanded ? "" : " hidden") + ">" + head +
    '<div class="diff-lines">' + lines.join("") + "</div></div>";
}

function renderAttention(a) {
  const panel = $("#alert");
  if (!a || !a.attention) {
    answer = null;
    approvalSig = null;
    setAlertVisible(false);
    return;
  }
  setAlertVisible(true);
  panel.className = a.attention.kind == "question" ? "q" : "";
  if (a.attention.kind != "question") {
    answer = null;
    const sig = JSON.stringify([
      a.pid, a.attention.kind || "", a.attention.prompt || "",
      a.attention.detail || "", a.attention.diff || null, privacyMode ? 1 : 0,
    ]);
    // Skip DOM rewrite when the approval has not changed so inline diff scroll stays intact.
    if (approvalSig === sig) return;
    approvalSig = sig;
    const showDetail = a.attention.detail &&
      !(a.attention.diff && a.attention.diff.path && a.attention.detail == a.attention.diff.path);
    const detail = showDetail
      ? '<div class="alert-detail">' + dispLinked(a.attention.detail) + "</div>"
      : "";
    const diff = a.attention.diff ? renderDiffHTML(a.attention.diff, true) : "";
    panel.innerHTML = '<div class="ahead"><span class="ahead-l">Needs your approval</span></div>' +
      '<div class="qq">' + md(a.attention.prompt || "") + "</div>" + detail + diff +
      '<div class="decision-row"><button class="decision approve" data-key="enter">&#10003; Approve</button>' +
      '<button class="decision reject" data-key="esc">&#10005; Reject</button></div>';
    return;
  }
  approvalSig = null;
  const qs = attentionQuestions(a.attention);
  const sig = questionSignature(a.pid, a.provider, qs);
  if (!answer || answer.sig != sig)
    answer = { sig, provider: a.provider, questions: qs, sel: qs.map(() => new Set()) };
  renderQuestions();
}

function isQuickPick(qs) {
  return qs.length == 1 && !qs[0].multi;
}

function answerComplete(qs, sel) {
  return sel.every((s, i) => !(qs[i].options || []).length || s.size > 0);
}

function renderQuestions() {
  const { questions: qs, sel } = answer;
  const answeredCount = sel.filter((s, i) => !(qs[i].options || []).length || s.size > 0).length;
  const prog = qs.length > 1
    ? '<span class="ahead-prog">' + answeredCount + " of " + qs.length + " answered</span>"
    : "";
  let html = '<div class="ahead"><span class="ahead-l">Agent is asking</span>' + prog + "</div>";
  qs.forEach((q, qi) => {
    if (q.header)
      html += '<div class="qhdr">' + esc(q.header) +
        (q.multi ? '<span class="qtag">select all that apply</span>' : "") + "</div>";
    html += '<div class="qq">' + md(q.question || "") + "</div>";
    (q.options || []).forEach((o, oi) => {
      const on = sel[qi].has(oi);
      html += `<button class="opt${on ? " on" : ""}" data-opt="${qi}:${oi}" ` +
        `role="${q.multi ? "checkbox" : "radio"}" aria-checked="${on}">` +
        `<span class="mark ${q.multi ? "box" : "radio"}" aria-hidden="true"></span>` +
        `<span class="olab"><b>${esc(o.label)}</b>` +
        (o.description ? `<em>${esc(o.description)}</em>` : "") + "</span></button>";
    });
  });
  if (!isQuickPick(qs)) {
    // The TUIs default or drop unanswered questions, so require every available choice.
    html += '<div class="decision-row one"><button class="decision approve" data-submit="1"' +
      (answerComplete(qs, sel) ? "" : " disabled") + ">Submit</button></div>";
  }
  $("#alert").innerHTML = html;
}

function toggleOption(spec) {
  // Freeze selection while its computed keystrokes are in flight.
  if (!answer || submitting) return;
  const [qi, oi] = spec.split(":").map(Number);
  const set = answer.sel[qi];
  if (answer.questions[qi].multi) {
    if (set.has(oi)) set.delete(oi);
    else set.add(oi);
  } else {
    set.clear();
    set.add(oi);
  }
  if (isQuickPick(answer.questions)) submitAnswer();
  else renderQuestions();
}

// OpenCode navigates with arrows/Enter/Tab; Claude selects by number and advances with Tab.
// Antigravity numbers its options too, but a single-select number both selects and advances (and on
// the last question submits), while a multi-select number toggles and Enter advances or submits.
// Sarvam's picker is single-select only and a number alone answers the question and moves on --
// Enter would resubmit and Tab opens its notes field, so a digit per question is the whole answer.
function buildKeySequence(provider, questions, sel) {
  const keys = [];
  const anyMulti = questions.some(q => q.multi);
  const last = questions.length - 1;
  questions.forEach((q, qi) => {
    const chosen = [...sel[qi]].sort((x, y) => x - y);
    const n = (q.options || []).length;
    if (provider == "opencode") {
      if (q.multi) {
        for (let i = 0; i < n; i++) {
          if (sel[qi].has(i)) keys.push("enter");
          if (i < n - 1) keys.push("down");
        }
        keys.push("tab");
      } else {
        for (let i = 0, idx = chosen.length ? chosen[0] : 0; i < idx; i++) keys.push("down");
        keys.push("enter");
      }
    } else if (provider == "antigravity" || provider == "sarvam") {
      // The cursor resets to the top of each question, so no inter-question separator: a
      // single-select number carries straight on, and a multi-select needs Enter to move past it.
      chosen.forEach(i => keys.push(String(i + 1)));
      if (q.multi) keys.push("enter");
    } else {
      // Claude's picker caps options to single-digit shortcuts.
      chosen.forEach(i => keys.push(String(i + 1)));
      if (qi < last) keys.push("tab");
    }
  });
  if (provider == "opencode" && (questions.length > 1 || anyMulti)) keys.push("enter");
  else if (provider != "opencode" && provider != "antigravity" && provider != "sarvam" && !isQuickPick(questions)) keys.push("enter");
  return keys;
}

let submitting = false;

async function submitAnswer() {
  if (!answer || submitting) return;
  if (!answerComplete(answer.questions, answer.sel)) return;
  const keys = buildKeySequence(answer.provider, answer.questions, answer.sel);
  if (!keys.length) return;
  const pending = answer;
  submitting = true;
  const ok = await send({ keys });
  submitting = false;
  // A poll may replace the picker while sending; never settle its replacement.
  if (answer !== pending) return;
  if (ok) {
    answer = null;
    $("#alert").style.display = "none";
    document.body.classList.remove("has-alert");
  } else {
    renderQuestions();
  }
}

let unreadCount = 0;

function nearBottom() {
  const el = $("#log");
  return el.scrollHeight - el.scrollTop - el.clientHeight < 140;
}

function updateScrollButton() {
  const el = $("#log");
  const btn = $("#tolatest");
  if (!el || !btn) return;
  const dist = el.scrollHeight - el.scrollTop - el.clientHeight;
  if (dist < 140) {
    unreadCount = 0;
    btn.hidden = true;
    btn.classList.remove("unread");
    return;
  }
  if (unreadCount > 0) {
    btn.hidden = false;
    btn.classList.add("unread");
    btn.textContent = "\u2193 " + unreadCount + " new";
  } else if (dist > 220) {
    btn.hidden = false;
    btn.classList.remove("unread");
    btn.textContent = "\u2193 Latest";
  } else {
    btn.hidden = true;
  }
}

function scrollToLatest() {
  const el = $("#log");
  el.scrollTop = el.scrollHeight;
  unreadCount = 0;
  $("#tolatest").hidden = true;
  $("#tolatest").classList.remove("unread");
}

let awaitingReply = false;
let pendingEcho = null;

function addEcho(text) {
  clearEmptyState();
  if (pendingEcho) pendingEcho.node.classList.remove("pending");
  const d = document.createElement("div");
  d.className = "m user pending";
  d.innerHTML = linkify(text);
  $("#log").appendChild(d);
  pendingEcho = { node: d, text: text.trim() };
}

function markEchoFailed() {
  if (!pendingEcho) return;
  const n = pendingEcho.node;
  n.classList.remove("pending");
  n.classList.add("failed");
  n.setAttribute("role", "button");
  n.setAttribute("aria-label", "Failed to send. Tap to retry.");
  pendingEcho = null;
}

let typingTimer = null;
let awaitingSince = 0;

function fmtElapsed(ms) {
  const s = Math.max(0, Math.floor(ms / 1000));
  return s < 60 ? s + "s" : Math.floor(s / 60) + "m " + (s % 60) + "s";
}

function showTyping() {
  if ($("#typing")) return;
  awaitingSince = Date.now();
  const d = document.createElement("div");
  d.className = "m assistant typing";
  d.id = "typing";
  d.setAttribute("role", "status");
  d.setAttribute("aria-label", "Agent is replying\u2026");
  d.innerHTML = '<span class="td"></span><span class="td"></span><span class="td"></span>';
  const elapsed = document.createElement("span");
  elapsed.className = "elapsed";
  d.appendChild(elapsed);
  $("#log").appendChild(d);
  clearInterval(typingTimer);
  const tick = () => { elapsed.textContent = fmtElapsed(Date.now() - awaitingSince); };
  tick();
  typingTimer = setInterval(tick, 1000);
}

function hideTyping() {
  const t = $("#typing");
  if (t) t.remove();
  clearInterval(typingTimer);
  typingTimer = null;
}

function clearPending() {
  pendingEcho = null;
  awaitingReply = false;
  hideTyping();
  setClearArmed(false);
}

// Epoch invalidates polls that began against an earlier transcript.
let logSession = null;
let logEpoch = 0;
// Only one transcript fetch in flight at a time: a poll overlapping send()'s refreshLog() would
// otherwise request the same offset twice and append duplicate messages.
let logInflight = false;
let logQueued = false;

// Tool results resolve earlier rows by tool-use id.
let toolNodes = {};

let lastMsgRole = null;
let lastMsgTs = 0;
let recentlySpawnedPID = null;
let recentlySpawnedMeta = null;
let loadingLog = false;

function clearEmptyState() {
  const el = $("#log").querySelector(".empty-state, .shimmer-wrap");
  if (el) el.remove();
}

function shimmerMarkup(opts = {}) {
  const head = opts.title
    ? '<div class="shimmer-head">' + (opts.logo || "") +
      '<div class="shimmer-head-txt"><span class="shimmer-title">' + esc(opts.title) + '</span>' +
      (opts.sub ? '<span class="shimmer-sub">' + opts.sub + "</span>" : "") + "</div></div>"
    : "";
  const userRow = opts.hasPrompt
    ? '<div class="shimmer-bubble user"><span class="shimmer-line w-70"></span><span class="shimmer-line w-45"></span></div>'
    : "";
  const watch = opts.watch
    ? '<div class="shimmer-actions"><button type="button" class="empty-cta secondary empty-mirror">Watch live terminal</button></div>'
    : "";
  return '<div class="shimmer-wrap' + (opts.compact ? " compact" : "") + '" role="status" aria-live="polite">' +
    head + userRow +
    '<div class="shimmer-bubble"><span class="shimmer-line w-85"></span><span class="shimmer-line w-65"></span><span class="shimmer-line w-40"></span></div>' +
    '<div class="shimmer-bubble short"><span class="shimmer-line w-55"></span></div>' +
    watch + "</div>";
}

function renderEmptyState() {
  const log = $("#log");
  if (!log || log.querySelector(".m, .tool-group")) return;
  const cur = agents.find(a => a.pid == current);
  const spawnMeta = recentlySpawnedMeta && recentlySpawnedMeta.pid == current ? recentlySpawnedMeta : null;
  const spawnWithinCap = !spawnMeta || (Date.now() - spawnMeta.at < 20000);
  const isStarting = !!(
    spawnWithinCap && (
      (cur && cur.starting) ||
      (recentlySpawnedPID && current == recentlySpawnedPID)
    )
  );
  if (isStarting) {
    const prov = (cur && cur.provider) || (spawnMeta && spawnMeta.provider) || "";
    const path = (cur && (cur.path || cur.cwd)) || (spawnMeta && spawnMeta.path) || "";
    log.innerHTML = shimmerMarkup({
      logo: prov ? providerLogo(prov) : "",
      title: "Starting " + (providerLabel(prov) || "session") + "\u2026",
      sub: path ? dispPath(path) : "Waiting for the CLI to initialize",
      hasPrompt: !!(spawnMeta && spawnMeta.hasPrompt),
      watch: !!(cur && cur.screen),
    });
    return;
  }
  if (!cur) {
    const cta = spawnSupported
      ? '<button type="button" class="empty-cta empty-new">+ Start a new session</button>'
      : "";
    log.innerHTML = '<div class="empty-state">' +
      '<svg width="42" height="42" aria-hidden="true"><use href="#toki-mark"/></svg>' +
      (current != null && hasComposerDraft()
        ? '<h3>Selected session unavailable</h3><p>Your draft is kept. Choose a session from the menu to continue.</p>'
        : '<h3>No active agents</h3><p>Start a coding agent on your Mac or launch one right from here.</p>') + cta + "</div>";
    return;
  }
  if (loadingLog) {
    log.innerHTML = shimmerMarkup({ compact: true });
    return;
  }
  log.innerHTML = '<div class="empty-state">' + providerLogo(cur.provider) +
    '<h3>' + dispTitle(cur.title) + '</h3>' +
    '<p>' + (cur.writable ? "Ready — send a message below to get started." : "Waiting for activity from this read-only session.") + "</p></div>";
}

function resetTranscript() {
  hideAutocomplete();
  logEpoch++;
  logSession = null;
  logInflight = false;
  logQueued = false;
  offset = 0;
  toolNodes = {};
  unreadCount = 0;
  lastMsgRole = null;
  lastMsgTs = 0;
  $("#log").innerHTML = "";
  clearPending();
  renderEmptyState();
}

function shortDuration(ms) {
  if (!(ms > 0)) return "";
  const seconds = Math.round(ms / 1000);
  if (seconds < 1) return "";
  if (seconds < 60) return seconds + "s";
  return Math.floor(seconds / 60) + "m " + (seconds % 60) + "s";
}

function formatMsgTime(iso) {
  if (!iso) return "";
  const ms = Date.parse(iso);
  if (!Number.isFinite(ms)) return "";
  try {
    return new Date(ms).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
  } catch (e) {
    return "";
  }
}

function toolRow(e) {
  const hasDetail = !!(e.detail && e.detail != e.text);
  const params = Array.isArray(e.params) && e.params.length ? e.params : null;
  const hasDiff = !!(e.diff && (e.diff.old || e.diff.new));
  const expandable = hasDetail || !!params || hasDiff || (e.text && e.text.length > 52);

  let extra = "";
  if (hasDetail) {
    extra += '<div class="tool-detail">' + dispLinked(e.detail) + "</div>";
  }
  if (params) {
    extra += '<div class="tool-kv">' + params.map(([k, v]) => {
      const shown = privacyMode ? maskText(v) : linkify(v);
      return '<div class="tool-kv-row"><span class="tool-k">' + esc(k) +
        '</span><span class="tool-v">' + shown + "</span></div>";
    }).join("") + "</div>";
  }
  if (hasDiff) {
    extra += renderDiffHTML(e.diff, true);
  }
  if (!extra && expandable && e.text) {
    extra = '<div class="tool-detail">' + dispLinked(e.text) + "</div>";
  }

  const chev = expandable ? '<span class="tool-chev" aria-hidden="true"></span>' : "";
  const head = '<span class="tool-line"><span class="tool-state" aria-hidden="true"></span><b>' +
    esc(e.tool) + '</b><span class="tool-text">' + dispLinked(e.text || "") + "</span>" + chev + "</span>";
  if (!expandable) return head;
  return '<button type="button" class="tool-head-btn" aria-expanded="false">' + head +
    '</button><div class="tool-extra" hidden>' + extra + "</div>";
}

function updateToolGroupHeader(group) {
  const body = group.querySelector(".tg-body");
  if (!body) return;
  const rows = Array.from(body.querySelectorAll(":scope > .m.tool"));
  const names = [];
  let totalSec = 0;
  rows.forEach(r => {
    const n = r.dataset.tool || "";
    if (n && !names.includes(n)) names.push(n);
    totalSec += Number(r.dataset.durSec || 0);
  });
  const preview = names.slice(0, 3).join(", ") + (names.length > 3 ? " +" + (names.length - 3) : "");
  const dur = totalSec >= 1 ? shortDuration(totalSec * 1000) : "";
  const summary = group.querySelector(".tg-summary");
  const durEl = group.querySelector(".tg-dur");
  if (summary) summary.innerHTML = "<b>" + rows.length + " tools</b>" + (preview ? " · " + esc(preview) : "");
  if (durEl) durEl.textContent = dur;
}

function isCollapsibleTool(el) {
  return !!(el && el.classList && el.classList.contains("m") && el.classList.contains("tool") &&
    !el.classList.contains("running") && !el.classList.contains("failed"));
}

function collapseCompletedTools() {
  const log = $("#log");
  if (!log) return;
  let node = log.firstElementChild;
  while (node) {
    // Absorb a single completed tool right after an existing tool-group.
    if (node.classList.contains("tool-group") && isCollapsibleTool(node.nextElementSibling)) {
      const body = node.querySelector(".tg-body");
      while (isCollapsibleTool(node.nextElementSibling)) {
        body.appendChild(node.nextElementSibling);
      }
      updateToolGroupHeader(node);
      node = node.nextElementSibling;
      continue;
    }
    if (!isCollapsibleTool(node)) {
      node = node.nextElementSibling;
      continue;
    }
    const run = [node];
    let cur = node.nextElementSibling;
    while (isCollapsibleTool(cur)) {
      run.push(cur);
      cur = cur.nextElementSibling;
    }
    if (run.length >= 2) {
      const group = document.createElement("div");
      group.className = "tool-group";
      group.innerHTML = '<button type="button" class="tg-btn" aria-expanded="false">' +
        '<span class="tg-chev" aria-hidden="true"></span><span class="tg-summary"></span>' +
        '<span class="tg-dur"></span></button><div class="tg-body"></div>';
      const body = group.querySelector(".tg-body");
      log.insertBefore(group, run[0]);
      run.forEach(r => body.appendChild(r));
      updateToolGroupHeader(group);
      node = group.nextElementSibling;
    } else {
      node = cur;
    }
  }
}

function resolveToolNode(entry) {
  const node = toolNodes[entry.id];
  if (!node) return;
  delete toolNodes[entry.id];
  node.el.classList.remove("running");
  node.el.classList.add(entry.failed ? "failed" : "ok");
  const started = Date.parse(node.ts || "");
  const ended = Date.parse(entry.ts || "");
  const durMs = ended - started;
  const took = shortDuration(durMs);
  if (took) {
    node.el.dataset.durSec = String(Math.round(durMs / 1000));
    const stamp = document.createElement("span");
    stamp.className = "tool-took";
    stamp.textContent = took;
    const line = node.el.querySelector(".tool-line") || node.el;
    line.appendChild(stamp);
  }
  collapseCompletedTools();
}

async function refreshLog() {
  if (!current) return;
  if (connectionState != "connected") return;
  if (logInflight) {
    logQueued = true;
    return;
  }
  logInflight = true;
  logQueued = false;
  const epoch = logEpoch;
  const reqOffset = offset;
  const generation = authGeneration;
  const requestToken = TOKEN;
  const requestPID = current;
  let r;
  try {
    r = await api(`/api/transcript?pid=${current}&offset=${reqOffset}`);
  } finally {
    if (epoch == logEpoch) {
      logInflight = false;
      loadingLog = false;
    }
  }
  if (epoch != logEpoch) return;
  if (generation != authGeneration || requestToken != TOKEN || requestPID != current) return;
  if (reqOffset != offset) return;
  if (r.reset) {
    resetTranscript();
    return;
  }
  // Session identity catches rotation even when the new file has already surpassed the old offset.
  if (r.session != null && r.session !== logSession) {
    const rotated = logSession !== null;
    logSession = r.session;
    if (rotated) {
      resetTranscript();
      return;
    }
  }
  offset = r.offset;
  const stick = nearBottom();
  let added = 0;
  for (const e of r.entries) {
    if (e.role == "resolved") {
      resolveToolNode(e);
      continue;
    }
    if (e.role == "meta") continue;
    clearEmptyState();
    if (recentlySpawnedPID == current) {
      recentlySpawnedPID = null;
      recentlySpawnedMeta = null;
    }
    if (e.role == "user" && pendingEcho && e.text.trim() == pendingEcho.text) {
      pendingEcho.node.remove();
      pendingEcho = null;
    }
    if (e.role == "assistant") {
      awaitingReply = false;
      // Settle the bubble visually without dropping pendingEcho: an earlier assistant message can
      // arrive in the same poll right before the newly-sent user entry, which still needs to dedupe.
      if (pendingEcho) pendingEcho.node.classList.remove("pending");
    }
    if (!added) hideTyping();
    const d = document.createElement("div");
    const isCont = (e.role == "user" || e.role == "assistant") && e.role == lastMsgRole;
    d.className = "m " + e.role + (isCont ? " cont" : "");
    if (e.role == "tool") {
      d.dataset.tool = e.tool || "";
      d.innerHTML = toolRow(e);
      // OpenCode tools lack completion ids, so they cannot safely show an in-flight state.
      if (e.id) {
        d.classList.add("running");
        toolNodes[e.id] = { el: d, ts: e.ts };
      }
    }
    else if (e.role == "assistant") d.innerHTML = md(e.text);
    else d.innerHTML = linkify(e.text);
    if ((e.role == "user" || e.role == "assistant") && e.ts) {
      const ms = Date.parse(e.ts);
      if (Number.isFinite(ms) && Math.abs(ms - lastMsgTs) > 180000) {
        const tsEl = document.createElement("span");
        tsEl.className = "m-ts";
        tsEl.textContent = formatMsgTime(e.ts);
        d.appendChild(tsEl);
        lastMsgTs = ms;
      }
    }
    lastMsgRole = e.role;
    $("#log").appendChild(d);
    added++;
  }
  if (added) collapseCompletedTools();
  if (!$("#log").querySelector(".m, .tool-group")) renderEmptyState();
  if (awaitingReply) showTyping();
  if (added) {
    if (stick) scrollToLatest();
    else {
      unreadCount += added;
      updateScrollButton();
    }
  }
  if (logQueued) {
    logQueued = false;
    refreshLog().catch(() => {});
  }
}

let sending = false;
// Upload and terminal send share one guard; disable every send path while either owns it.
let uploading = false;
let composerRevision = 0;
let statusTimer = null;

function setUploading(on) {
  uploading = on;
  document.body.classList.toggle("uploading", on);
  updateComposer(agents.find(a => a.pid == current) || null);
}

function setStatus(message, kind, onDismiss = null, dismissLabel = "Dismiss") {
  clearTimeout(statusTimer);
  const el = $("#status");
  el.className = (kind || "") + (onDismiss && message ? " dismissible" : "");
  if (!message) {
    el.textContent = "";
    return;
  }
  if (onDismiss) {
    el.innerHTML = '<span class="status-txt">' + esc(message) + '</span>' +
      '<button type="button" class="status-x" aria-label="' + escAttr(dismissLabel) +
      '" title="' + escAttr(dismissLabel) + '">&#10005;</button>';
    const x = el.querySelector(".status-x");
    if (x) {
      x.onclick = e => {
        e.stopPropagation();
        feedback("tap");
        setStatus("", "");
        onDismiss();
      };
    }
  } else {
    el.textContent = message;
  }
}

// Callers that await first pass their captured pid to prevent cross-agent delivery.
async function send(body, pid = current) {
  if (!pid || sending || uploading) return false;
  if (connectionState != "connected") return false;
  const agent = agents.find(a => a.pid == pid);
  if (!agent || !agent.writable) return false;
  sending = true;
  updateComposer(agent);
  setStatus("Sending\u2026", "sending");
  try {
    const r = await api("/api/send", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pid, ...body }),
    });
    feedback("success");
    setStatus("Sent \u2713 via " + r.how, "success");
    // Do not update the visible log if navigation changed agents during the request.
    if (pid == current) {
      const stick = nearBottom();
      awaitingReply = true;
      showTyping();
      if (stick) scrollToLatest();
      refreshLog().catch(() => {});
    }
    return true;
  } catch (e) {
    feedback("error");
    const uncertain = /timed out|network|failed to fetch|load failed/i.test(e.message || "");
    setStatus(uncertain
      ? "Couldn\u2019t confirm the send - it may have been delivered."
      : "Couldn\u2019t send: " + e.message, "error");
    return false;
  } finally {
    sending = false;
    updateComposer(agents.find(a => a.pid == current) || null);
    statusTimer = setTimeout(() => setStatus("", ""), 4000);
  }
}

function sendText(text, pid = current, clearSubmittedDraft = false) {
  if (!pid) return;
  const revision = composerRevision;
  const submittedDraft = $("#msg").value;
  addEcho(text);
  awaitingReply = true;
  showTyping();
  scrollToLatest();
  send({ text }, pid).then(ok => {
    if (!ok) {
      markEchoFailed();
      awaitingReply = false;
      hideTyping();
      return;
    }
    if (clearSubmittedDraft && current == pid && composerRevision == revision &&
        $("#msg").value == submittedDraft && submittedDraft.trim() == text.trim()) {
      $("#msg").value = "";
      resizeComposer();
      renderHeldPromptBar(current);
    }
  });
}

// Mirror server caps so invalid image replies stay editable instead of failing after upload.
const MAX_IMAGE_BYTES = 12 * 1024 * 1024;
const MAX_SEND_CHARS = 8000;

let pendingImage = null;
let pendingImageRevision = 0;

function uploadsSupported() {
  const a = agents.find(x => x.pid == current);
  return !!(a && a.uploads);
}

function setPendingImage(blob) {
  if (!blob || !(blob.type || "").startsWith("image/")) return;
  // Paste bypasses the capability-gated attach button.
  if (!uploadsSupported()) return;
  if (blob.size > MAX_IMAGE_BYTES) {
    feedback("error");
    setStatus("That image is too large (max 12 MB).", "error");
    return;
  }
  if (pendingImage) URL.revokeObjectURL(pendingImage.url);
  pendingImageRevision++;
  pendingImage = { blob, url: URL.createObjectURL(blob), revision: pendingImageRevision };
  renderAttachPreview();
}

function clearPendingImage() {
  if (pendingImage) URL.revokeObjectURL(pendingImage.url);
  pendingImageRevision++;
  pendingImage = null;
  renderAttachPreview();
}

function renderAttachPreview() {
  const preview = $("#attachpreview");
  if (!pendingImage) {
    preview.hidden = true;
    preview.innerHTML = "";
    return;
  }
  preview.hidden = false;
  preview.innerHTML = '<img alt="Attached image"><button type="button" id="attachremove" ' +
    'aria-label="Remove image">&#10005;</button>';
  preview.querySelector("img").src = pendingImage.url;
}

async function uploadImage(blob) {
  const dataUrl = await new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => reject(new Error("could not read the image"));
    reader.readAsDataURL(blob);
  });
  const r = await api("/api/upload", {
    __timeout: 90000,
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ image: dataUrl }),
  });
  if (!r || !r.path) throw new Error("no path returned");
  return r.path;
}

async function submitComposer() {
  if (sending || uploading) return;
  const input = $("#msg");
  const caption = input.value.trim();
  const draftRevision = composerRevision;
  if (!pendingImage) {
    if (!caption) return;
    const pid = current;
    const agent = agents.find(a => a.pid == pid);
    if (isSlashCommand(caption) && agent && agent.writable && agent.screen) {
      const submittedDraft = input.value;
      const ok = await openCommandMirror(agent, caption, "Running " + caption + ": drive it with the keys below");
      if (ok && current == pid && composerRevision == draftRevision && input.value == submittedDraft) {
        input.value = "";
        resizeComposer();
        renderHeldPromptBar(current);
      }
      return;
    }
    sendText(caption, pid, true);
    return;
  }
  const pid = current;
  const image = pendingImage;
  setUploading(true);
  let echoed = false;
  try {
    const path = await uploadImage(image.blob);
    // A bare absolute path can be parsed as a slash command.
    const message = caption ? caption + " " + path : "Image: " + path;
    setUploading(false);
    if (message.length > MAX_SEND_CHARS) {
      restoreAttachment(image, caption, pid);
      feedback("error");
      setStatus("Message is too long to send with an image. Shorten it and try again.", "error");
      return;
    }
    // Echo only into the bound agent's log, using exact sent text for transcript deduplication.
    if (current == pid) {
      addEcho(message);
      echoed = true;
      awaitingReply = true;
      showTyping();
      scrollToLatest();
    }
    const ok = await send({ text: message }, pid);
    if (ok) {
      if (current == pid && pendingImage === image && composerRevision == draftRevision) {
        clearPendingImage();
        input.value = "";
        resizeComposer();
      }
      else if (pendingImage === image) {
        clearPendingImage();
      }
    } else if (echoed && pendingEcho) {
      markEchoFailed();
      awaitingReply = false;
      hideTyping();
      restoreAttachment(image, caption, pid);
    } else {
      restoreAttachment(image, caption, pid);
    }
  } catch (e) {
    setUploading(false);
    restoreAttachment(image, caption, pid);
    feedback("error");
    setStatus("Couldn’t upload the image: " + e.message, "error");
  }
}

// Restore only into the bound agent's shared composer; otherwise a retry could be misdelivered.
function restoreAttachment(image, caption, pid) {
  if (pendingImage !== image || image.revision != pendingImageRevision) {
    if (pendingImage !== image) URL.revokeObjectURL(image.url);
    return;
  }
  if (current != pid) {
    URL.revokeObjectURL(image.url);
    // Navigation may have disabled this footer while uploading was still true.
    updateComposer(agents.find(a => a.pid == current) || null);
    feedback("error");
    setStatus("Image not sent. Reopen that agent to try again.", "error");
    return;
  }
  pendingImage = image;
  renderAttachPreview();
  const input = $("#msg");
  if (!input.value.trim()) {
    input.value = caption;
    resizeComposer();
  }
  updateComposer(agents.find(a => a.pid == current) || null);
}

document.addEventListener("pointerdown", e => {
  const button = e.target.closest("button");
  if (button && !button.disabled) feedback("tap");
}, { passive: true });

document.addEventListener("click", async e => {
  const b = e.target.closest("button");
  if (!b || b.disabled) return;
  if (uploading && (b.id == "send" || b.id == "clear" || b.id == "model" || b.id == "screen" ||
      b.dataset.key || b.dataset.opt || b.dataset.submit || b.dataset.text)) return;
  if (b.id == "send") {
    hideAutocomplete();
    submitComposer();
  } else if (b.id == "attach") {
    $("#fileinput").click();
  } else if (b.id == "attachremove") {
    clearPendingImage();
  } else if (b.id == "clear") {
    clearContext();
  } else if (b.id == "model") {
    openModelPicker(agents.find(a => a.pid == current));
  } else if (b.id == "screen") {
    if (modelMirror) closeModelMirror();
    else openScreenMirror(agents.find(a => a.pid == current));
  } else if (b.id == "modelrefresh") {
    if (modelMirror) refreshModelMirror();
  } else if (b.dataset.key) {
    approvalSig = null;
    $("#alert").style.display = "none";
    document.body.classList.remove("has-alert");
    await send({ key: b.dataset.key });
    if (modelMirror) refreshModelMirror();
  } else if (b.dataset.opt) {
    toggleOption(b.dataset.opt);
  } else if (b.dataset.submit) {
    submitAnswer();
  } else if (b.dataset.text) {
    await send({ text: b.dataset.text, raw: true });
    if (modelMirror) refreshModelMirror();
  }
});

async function copyText(text) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch (e) {}
  }
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.style.position = "fixed";
  ta.style.opacity = "0";
  document.body.appendChild(ta);
  ta.select();
  let ok = false;
  try { ok = document.execCommand("copy"); } catch (e) {}
  ta.remove();
  return ok;
}

$("#log").addEventListener("click", e => {
  if (e.target.closest("a")) return;
  const copyBtn = e.target.closest(".code-copy");
  if (copyBtn) {
    const code = copyBtn.closest(".code-block") && copyBtn.closest(".code-block").querySelector("code");
    if (code) {
      copyText(code.textContent).then(ok => {
        feedback(ok ? "success" : "error");
        copyBtn.textContent = ok ? "Copied \u2713" : "Failed";
        copyBtn.classList.toggle("copied", ok);
        setTimeout(() => {
          copyBtn.textContent = "Copy";
          copyBtn.classList.remove("copied");
        }, 1800);
      });
    }
    return;
  }
  const tgBtn = e.target.closest(".tg-btn");
  if (tgBtn) {
    const group = tgBtn.closest(".tool-group");
    const open = group.classList.toggle("open");
    tgBtn.setAttribute("aria-expanded", String(open));
    feedback("tap");
    return;
  }
  const toolBtn = e.target.closest(".tool-head-btn");
  if (toolBtn) {
    const card = toolBtn.closest(".m.tool");
    const extra = card && card.querySelector(".tool-extra");
    if (extra) {
      const open = extra.hidden;
      extra.hidden = !open;
      card.classList.toggle("expanded", open);
      toolBtn.setAttribute("aria-expanded", String(open));
      feedback("tap");
    }
    return;
  }
  const diffBtn = e.target.closest(".diff-toggle");
  if (diffBtn) {
    const diff = diffBtn.nextElementSibling;
    if (diff && diff.classList.contains("tool-diff")) {
      const open = diff.hidden;
      diff.hidden = !open;
      diffBtn.setAttribute("aria-expanded", String(open));
      diffBtn.textContent = open ? "Hide diff" : "View diff";
      feedback("tap");
    }
    return;
  }
  if (e.target.closest(".empty-new")) {
    openNewSession();
    return;
  }
  if (e.target.closest(".empty-mirror")) {
    const cur = agents.find(a => a.pid == current);
    if (cur) openScreenMirror(cur);
    return;
  }
  if (uploading) return;
  const f = e.target.closest(".m.user.failed");
  if (!f) return;
  const text = f.textContent;
  f.remove();
  feedback("tap");
  sendText(text, current, !pendingImage);
});

function resizeComposer() {
  const input = $("#msg");
  if (document.querySelector(".composer").classList.contains("expanded")) {
    input.style.height = "";
    input.style.overflowY = "auto";
    return;
  }
  input.style.height = "auto";
  input.style.height = Math.min(input.scrollHeight, 200) + "px";
  input.style.overflowY = input.scrollHeight > 200 ? "auto" : "hidden";
}

$("#expand").addEventListener("click", toggleComposerExpanded);
$("#terminaltoggle").addEventListener("click", () => setTerminalControlsOpen($("#terminalkeys").hidden));
$("#msg").addEventListener("input", () => {
  composerRevision++;
  resizeComposer();
  updateAutocomplete();
  renderHeldPromptBar(current);
});
$("#msg").addEventListener("keydown", e => {
  if (e.key == "Escape" && !$("#acmenu").hidden) {
    e.preventDefault();
    hideAutocomplete();
    return;
  }
  if (e.key == "Enter" && !e.isComposing && (e.metaKey || e.ctrlKey)) {
    e.preventDefault();
    $("#send").click();
  }
});

// --- Contextual '/' Slash Commands & '@' Workspace File Autocomplete ---
const SLASH_SUGGESTIONS = [
  { cmd: "/model", desc: "Switch model", forProviders: ["claude", "codex", "sarvam", "fx", "antigravity"] },
  { cmd: "/models", desc: "Switch model", forProviders: ["opencode"] },
  { cmd: "/compact", desc: "Compact conversation context" },
  { cmd: "/usage", desc: "Inspect CLI usage" },
  { cmd: "/status", desc: "Show session status" },
  { cmd: "/help", desc: "Show CLI commands" },
  { cmd: "/clear", desc: "Clear context" },
];

let acTimer = null;
let acReqId = 0;

function hideAutocomplete() {
  clearTimeout(acTimer);
  acReqId++;
  const menu = $("#acmenu");
  if (menu) {
    menu.hidden = true;
    menu.innerHTML = "";
  }
}

function renderAutocomplete(items, onPick) {
  const menu = $("#acmenu");
  if (!menu) return;
  if (!items.length) {
    hideAutocomplete();
    return;
  }
  const pid = current;
  const generation = authGeneration;
  const request = acReqId;
  menu.innerHTML = items.map((item, idx) =>
    '<button type="button" class="ac-item" role="option" data-ac="' + idx + '">' +
    '<span class="ac-main">' + esc(item.label) + "</span>" +
    (item.desc ? '<span class="ac-desc">' + esc(item.desc) + "</span>" : "") + "</button>"
  ).join("");
  menu.hidden = false;
  menu.querySelectorAll(".ac-item").forEach(btn => {
    btn.onclick = () => {
      const valid = current == pid && generation == authGeneration && request == acReqId &&
        agents.some(a => a.pid == pid && a.writable);
      const picked = items[Number(btn.dataset.ac)];
      hideAutocomplete();
      if (valid && picked) onPick(picked);
    };
  });
}

function updateAutocomplete() {
  const input = $("#msg");
  const agent = agents.find(a => a.pid == current);
  if (!input || !agent || !agent.writable) {
    hideAutocomplete();
    return;
  }
  const val = input.value;
  // Slash command mode: leading "/" with no spaces or newlines yet (matches exact "/model" too).
  if (/^\/[a-zA-Z0-9_-]*$/.test(val)) {
    clearTimeout(acTimer);
    acReqId++;
    const q = val.toLowerCase();
    const matches = SLASH_SUGGESTIONS.filter(s =>
      (!s.forProviders || s.forProviders.includes(agent.provider)) &&
      s.cmd.startsWith(q)
    );
    renderAutocomplete(matches.map(s => ({ label: s.cmd, desc: s.desc, cmd: s.cmd })), picked => {
      input.value = "";
      resizeComposer();
      if (picked.cmd == "/clear") {
        clearContext();
      } else if (picked.cmd == "/model" || picked.cmd == "/models") {
        openModelPicker(agent);
      } else if (agent.screen) {
        openCommandMirror(agent, picked.cmd, "Running " + picked.cmd + ": drive it with the keys below");
      } else {
        sendText(picked.cmd);
      }
    });
    return;
  }
  // @file workspace autocomplete mode
  if (!agent.files) {
    hideAutocomplete();
    return;
  }
  const caret = typeof input.selectionStart == "number" ? input.selectionStart : val.length;
  const before = val.slice(0, caret);
  const m = before.match(/(^|\s)@([^\s@]{0,60})$/);
  if (!m) {
    hideAutocomplete();
    return;
  }
  const query = m[2];
  const replaceStart = caret - query.length - 1;
  const pid = agent.pid;
  clearTimeout(acTimer);
  const reqId = ++acReqId;
  acTimer = setTimeout(async () => {
    try {
      const r = await api("/api/files?pid=" + encodeURIComponent(pid) + "&q=" + encodeURIComponent(query));
      if (reqId != acReqId || current != pid) return;
      const files = Array.isArray(r.files) ? r.files : [];
      renderAutocomplete(files.slice(0, 12).map(f => ({ label: "@" + f, path: f })), picked => {
        const curVal = input.value;
        const nextVal = curVal.slice(0, replaceStart) + "@" + picked.path + " " + curVal.slice(caret);
        input.value = nextVal;
        const nextCaret = replaceStart + picked.path.length + 2;
        try { input.setSelectionRange(nextCaret, nextCaret); } catch (e) {}
        resizeComposer();
        input.focus();
      });
    } catch (e) {
      if (reqId == acReqId) hideAutocomplete();
    }
  }, 150);
}

// --- T3-Style Native Model Switcher Sheet (#modelpicker) ---
let mpAgent = null;

function closeModelPicker() {
  const modal = $("#modelpicker");
  if (modal) modal.hidden = true;
  mpAgent = null;
}

function renderModelPickerList() {
  const list = $("#mplist");
  if (!list || !mpAgent) return;
  const q = ($("#mpsearch").value || "").trim().toLowerCase();
  const providers = (spawnOptionsCache && spawnOptionsCache.providers) || [];
  const spec = providers.find(p => p.id == mpAgent.provider);
  const canDirect = !!(spec ? spec.directModelSwitch : mpAgent.provider == "claude");
  const models = [];
  const pushUnique = m => {
    if (m && !models.includes(m)) models.push(m);
  };
  if (mpAgent.model) pushUnique(mpAgent.model);
  if (spec && Array.isArray(spec.models)) spec.models.forEach(pushUnique);
  if (mpAgent.provider == "claude") ["sonnet", "opus", "haiku"].forEach(pushUnique);

  const filtered = q ? models.filter(m => m.toLowerCase().includes(q)) : models;
  const rows = [];
  filtered.forEach(m => {
    const isCurrent = mpAgent.model && (m == mpAgent.model || shortModel(mpAgent.model) == shortModel(m));
    rows.push({
      model: m,
      label: shortModel(m),
      tag: isCurrent ? "Current \u2713" : (canDirect ? "Switch" : "Via TUI"),
      active: !!isCurrent,
    });
  });
  if (canDirect && q && !models.some(m => m.toLowerCase() == q)) {
    rows.push({ model: $("#mpsearch").value.trim(), label: $("#mpsearch").value.trim(), tag: "Use custom", active: false });
  }
  if (!rows.length) {
    list.innerHTML = '<div class="sheet-sub" style="padding:10px 4px">Use the live terminal picker below to browse all models for ' +
      esc(providerLabel(mpAgent.provider)) + ".</div>";
    return;
  }
  list.innerHTML = rows.map(r =>
    '<button type="button" class="mp-item' + (r.active ? " active" : "") + '" role="option" data-model="' +
    escAttr(r.model) + '"><span class="mp-name">' + esc(r.label) +
    '</span><span class="mp-tag">' + esc(r.tag) + "</span></button>"
  ).join("");
  list.querySelectorAll(".mp-item").forEach(btn => {
    btn.onclick = async () => {
      const chosen = btn.dataset.model;
      const target = mpAgent;
      closeModelPicker();
      if (!target) return;
      if (canDirect) {
        const prefs = loadPrefs();
        const savedModels = Object.assign({}, prefs.models, { [target.provider]: chosen });
        savePrefs({ models: savedModels });
        const ok = await send({ text: "/model " + chosen }, target.pid);
        if (ok) setStatus("Switched model to " + shortModel(chosen) + " \u2713", "success");
      } else {
        openModelMirror(target);
      }
    };
  });
}

async function openModelPicker(agent) {
  if (!agent) return;
  // Older servers without /api/spawn/options go straight to the live TUI mirror.
  if (!agent.spawn && !spawnSupported && agent.provider != "claude") {
    openModelMirror(agent);
    return;
  }
  mpAgent = agent;
  const sub = $("#mpsub");
  if (sub) {
    sub.textContent = providerLabel(agent.provider) +
      (agent.model ? " · Current: " + shortModel(agent.model) : "");
  }
  $("#mpsearch").value = "";
  $("#modelpicker").hidden = false;
  renderModelPickerList();
  if (agent.spawn || spawnSupported) {
    fetchSpawnOptions().then(() => { if (mpAgent) renderModelPickerList(); }).catch(() => {});
  }
}

$("#mpclose").addEventListener("click", closeModelPicker);
$("#mpsearch").addEventListener("input", renderModelPickerList);
$("#mptui").addEventListener("click", () => {
  const target = mpAgent;
  closeModelPicker();
  if (target) openModelMirror(target);
});
$("#modelpicker").addEventListener("click", e => {
  if (e.target.id == "modelpicker") closeModelPicker();
});

// --- T3-Style '+ New Session' Bottom Sheet (#newsession) ---
let nsState = { provider: "", model: "", cwd: "", host: "", browseDir: "" };

let spawningSession = false;
let restoredSavedPromptInSheet = false;

function syncCwdInput() {
  const input = $("#nscwd");
  if (!input) return;
  input.value = privacyMode ? maskText(nsState.cwd || "") : (nsState.cwd || "");
  input.readOnly = privacyMode;
}

function closeNewSession() {
  const modal = $("#newsession");
  if (modal) modal.hidden = true;
}

function renderNewSessionForm() {
  const opts = spawnOptionsCache;
  if (!opts) return;
  const providers = opts.providers || [];
  const hosts = opts.hosts || [];
  const projects = opts.projects || [];

  const provEl = $("#nsproviders");
  if (!providers.length) {
    provEl.innerHTML = '<p class="sheet-sub">No supported agent CLIs were found on this Mac.</p>';
    $("#nsstart").disabled = true;
    return;
  }
  $("#nsstart").disabled = spawningSession || !canPoll();
  if (!providers.some(p => p.id == nsState.provider)) nsState.provider = providers[0].id;
  const activeProv = providers.find(p => p.id == nsState.provider) || providers[0];

  provEl.innerHTML = providers.map(p =>
    '<button type="button" class="ns-prov' + (p.id == nsState.provider ? " on" : "") +
    '" data-provider="' + escAttr(p.id) + '">' + providerLogo(p.id) +
    "<span>" + esc(p.label) + "</span></button>"
  ).join("");
  provEl.querySelectorAll(".ns-prov").forEach(btn => {
    btn.onclick = () => {
      if (spawningSession) return;
      nsState.provider = btn.dataset.provider;
      const prefs = loadPrefs();
      nsState.model = (prefs.models && prefs.models[nsState.provider]) || "";
      renderNewSessionForm();
    };
  });

  // Models for selected provider
  const modelSec = $("#nsmodelsec");
  const modelsEl = $("#nsmodels");
  if (activeProv.supportsModel) {
    modelSec.hidden = false;
    const list = [""].concat(activeProv.models || []);
    if (nsState.model && !list.includes(nsState.model)) list.push(nsState.model);
    modelsEl.innerHTML = list.map(m =>
      '<button type="button" class="ns-chip' + (m == nsState.model ? " on" : "") +
      '" data-nsmodel="' + escAttr(m) + '">' + esc(m ? shortModel(m) : "Default") + "</button>"
    ).join("");
    modelsEl.querySelectorAll(".ns-chip").forEach(btn => {
      btn.onclick = () => {
        if (spawningSession) return;
        nsState.model = btn.dataset.nsmodel;
        renderNewSessionForm();
      };
    });
  } else {
    modelSec.hidden = true;
    nsState.model = "";
  }

  // Recent projects (active agent's folder pre-selected on open)
  const recEl = $("#nsrecent");
  recEl.innerHTML = projects.map(p =>
    '<button type="button" class="ns-proj' + (p.path == nsState.cwd ? " on" : "") +
    '" data-cwd="' + escAttr(p.path) + '">' +
    '<span class="ns-proj-name">' + dispTitle(p.name) + "</span>" +
    '<span class="ns-proj-sub">' + dispPath(p.display) + (p.branch ? " (" + esc(p.branch) + ")" : "") + "</span></button>"
  ).join("");
  recEl.querySelectorAll(".ns-proj").forEach(btn => {
    btn.onclick = () => {
      if (spawningSession) return;
      nsState.cwd = btn.dataset.cwd;
      syncCwdInput();
      renderNewSessionForm();
    };
  });

  // Launch hosts
  const hostSec = $("#nshostsec");
  const hostsEl = $("#nshosts");
  if (hosts.length) {
    if (!hosts.some(h => h.id == nsState.host)) nsState.host = hosts[0].id;
    hostSec.hidden = false;
    hostsEl.innerHTML = hosts.map(h =>
      '<button type="button" class="ns-chip' + (h.id == nsState.host ? " on" : "") +
      '" data-host="' + escAttr(h.id) + '">' + esc(h.label) + "</button>"
    ).join("");
    hostsEl.querySelectorAll(".ns-chip").forEach(btn => {
      btn.onclick = () => {
        if (spawningSession) return;
        nsState.host = btn.dataset.host;
        renderNewSessionForm();
      };
    });
  } else {
    hostSec.hidden = true;
  }
}

async function browseFolders(dir) {
  const browser = $("#nsbrowser");
  const dirsEl = $("#nsdirs");
  const pathEl = $("#nsbpath");
  const upBtn = $("#nsup");
  browser.hidden = false;
  dirsEl.innerHTML = '<span class="sheet-sub">Loading folders\u2026</span>';
  try {
    const data = await fetchSpawnOptions(dir || nsState.cwd || "~");
    const b = data.browse;
    if (!b) return;
    nsState.browseDir = b.current;
    nsState.cwd = b.current;
    syncCwdInput();
    pathEl.textContent = privacyMode ? maskText(b.display) : b.display;
    upBtn.disabled = !b.parent;
    upBtn.dataset.parent = b.parent || "";
    if (!b.dirs.length) {
      dirsEl.innerHTML = '<span class="sheet-sub">No subfolders here.</span>';
    } else {
      dirsEl.innerHTML = b.dirs.map(d =>
        '<button type="button" class="ns-dir" data-dir="' + escAttr(d.path) + '">' + dispTitle(d.name) + "</button>"
      ).join("");
      dirsEl.querySelectorAll(".ns-dir").forEach(btn => {
        btn.onclick = () => browseFolders(btn.dataset.dir);
      });
    }
    renderNewSessionForm();
  } catch (e) {
    dirsEl.innerHTML = '<span class="sheet-sub">Could not open folder: ' + esc(e.message) + "</span>";
  }
}

async function openNewSession() {
  const modal = $("#newsession");
  if (!modal) return;
  if (savedSpawnPrompt) {
    $("#nsprompt").value = savedSpawnPrompt;
    $("#nsstatus").textContent = savedSpawnPrompts.length > 1
      ? "Restored your unsent prompt (" + savedSpawnPrompts.length + " saved)."
      : "Restored your unsent prompt from the previous launch.";
    restoredSavedPromptInSheet = true;
  } else {
    $("#nsstatus").textContent = "";
    $("#nsprompt").value = "";
    restoredSavedPromptInSheet = false;
  }
  $("#nsbrowser").hidden = true;
  modal.hidden = false;
  const cur = agents.find(a => a.pid == current);
  const prefs = loadPrefs();
  try {
    const data = await fetchSpawnOptions();
    const providers = data.providers || [];
    const projects = data.projects || [];
    const defaultProvider = (prefs.provider && providers.some(p => p.id == prefs.provider) && prefs.provider)
      || (cur && providers.some(p => p.id == cur.provider) && cur.provider)
      || (providers[0] && providers[0].id) || "";
    const defaultCwd = (cur && cur.cwd) || (projects[0] && projects[0].path) || data.home || "";
    nsState = {
      provider: defaultProvider,
      model: (prefs.models && prefs.models[defaultProvider]) || "",
      cwd: defaultCwd,
      host: prefs.host || (data.hosts && data.hosts[0] && data.hosts[0].id) || "",
      browseDir: defaultCwd,
    };
    syncCwdInput();
    renderNewSessionForm();
  } catch (e) {
    $("#nsstatus").textContent = "Couldn\u2019t load launcher options: " + e.message;
  }
}

$("#nscancel").addEventListener("click", closeNewSession);
$("#newsession").addEventListener("click", e => {
  if (e.target.id == "newsession") closeNewSession();
});
$("#nscwd").addEventListener("input", () => {
  if (!privacyMode) nsState.cwd = $("#nscwd").value.trim();
});
$("#nsbrowsebtn").addEventListener("click", () => {
  const browser = $("#nsbrowser");
  if (!browser.hidden) {
    browser.hidden = true;
  } else {
    browseFolders((!privacyMode && $("#nscwd").value.trim()) || nsState.cwd || "~");
  }
});
$("#nsup").addEventListener("click", () => {
  const parent = $("#nsup").dataset.parent;
  if (parent) browseFolders(parent);
});
$("#nsstart").addEventListener("click", async () => {
  if (spawningSession) return;
  const cwd = (privacyMode ? nsState.cwd : $("#nscwd").value.trim()) || nsState.cwd || "";
  const prompt = $("#nsprompt").value.trim();
  if (!nsState.provider) {
    $("#nsstatus").textContent = "Choose an agent to launch.";
    return;
  }
  if (!cwd) {
    $("#nsstatus").textContent = "Enter or choose a project folder.";
    $("#nscwd").focus();
    return;
  }
  const btn = $("#nsstart");
  spawningSession = true;
  btn.disabled = true;
  btn.textContent = "Starting\u2026";
  $("#nsstatus").textContent = "";
  const knownPids = new Set(agents.map(a => a.pid));
  try {
    const r = await api("/api/spawn", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        provider: nsState.provider,
        cwd,
        model: nsState.model || null,
        prompt: prompt || null,
        host: nsState.host || null,
      }),
    });
    const prefs = loadPrefs();
    const models = Object.assign({}, prefs.models || {});
    if (nsState.model) models[nsState.provider] = nsState.model;
    savePrefs({ provider: nsState.provider, models, host: r.host || nsState.host });
    if (restoredSavedPromptInSheet) {
      consumeSavedSpawnPrompt();
      restoredSavedPromptInSheet = false;
    }
    closeNewSession();
    feedback("success");
    if (r.pid) {
      if (pendingSpawnLaunch && pendingSpawnLaunch.prompt) {
        queueSavedSpawnPrompt(pendingSpawnLaunch.prompt, false);
      }
      pendingSpawnLaunch = null;
      current = r.pid;
      clearPendingImage();
      recentlySpawnedPID = r.pid;
      recentlySpawnedMeta = {
        pid: r.pid,
        provider: nsState.provider,
        cwd: r.cwd || cwd,
        path: r.cwd || cwd,
        tty: r.tty || null,
        hasPrompt: !!(prompt && r.promptForwarded),
        at: Date.now(),
      };
      loadingLog = true;
      resetTranscript();
      if (prompt && !r.promptForwarded) {
        if (hasComposerText()) {
          heldSessionPrompts.set(r.pid, {
            prompt,
            provider: nsState.provider,
            cwd: r.cwd || cwd,
            tty: r.tty || null,
            at: Date.now(),
          });
        } else {
          $("#msg").value = prompt;
          resizeComposer();
        }
      }
      renderHeldPromptBar(r.pid);
      setStatus("Started " + providerLabel(nsState.provider) + " via " + r.host + " \u2713", "success");
      statusTimer = setTimeout(() => setStatus("", ""), 4000);
    } else {
      if (pendingSpawnLaunch && pendingSpawnLaunch.prompt) {
        queueSavedSpawnPrompt(pendingSpawnLaunch.prompt, false);
      }
      // Do not put an unforwarded prompt into the previous agent's composer; hold it until
      // the newly launched session in the exact resolved folder appears in /api/agents.
      pendingSpawnLaunch = {
        provider: nsState.provider,
        cwd: r.cwd || cwd,
        prompt: (prompt && !r.promptForwarded) ? prompt : "",
        knownPids,
        at: Date.now(),
      };
      setStatus(
        "Started " + providerLabel(nsState.provider) + " via " + r.host +
        (pendingSpawnLaunch.prompt ? " — switching once it appears…" : " \u2713"),
        "success"
      );
      statusTimer = setTimeout(() => setStatus("", ""), 4000);
    }
    await refreshAgents();
    if (current) refreshLog().catch(() => {});
  } catch (e) {
    feedback("error");
    let msg = e.message;
    try { msg = JSON.parse(e.message).error || msg; } catch (_) {}
    $("#nsstatus").textContent = "Couldn\u2019t start session: " + msg;
  } finally {
    spawningSession = false;
    btn.disabled = !canPoll() || !((spawnOptionsCache && spawnOptionsCache.providers || []).length);
    btn.textContent = "Start session";
  }
});

// Reset so choosing the same file after removal still fires change.
$("#fileinput").addEventListener("change", e => {
  const file = e.target.files && e.target.files[0];
  if (file) setPendingImage(file);
  e.target.value = "";
});

$("#msg").addEventListener("paste", e => {
  for (const item of (e.clipboardData && e.clipboardData.items) || []) {
    if (item.type && item.type.startsWith("image/")) {
      const blob = item.getAsFile();
      if (blob) {
        e.preventDefault();
        setPendingImage(blob);
        return;
      }
    }
  }
});

const footer = $("footer");
new ResizeObserver(() => {
  const stick = nearBottom();
  document.documentElement.style.setProperty("--footer-height", footer.offsetHeight + "px");
  sizeAgentList();  // An expanded composer or a mirrored screen eats into the picker's room.
  if (stick) scrollToLatest();
}).observe(footer);
resizeComposer();

$("#ddbtn").addEventListener("click", e => {
  e.stopPropagation();
  setAgentListOpen(!$("#dd").classList.contains("open"), true);
});
$("#dddrawer").addEventListener("click", e => e.stopPropagation());
$("#ddlist").addEventListener("click", e => {
  const closeBtn = e.target.closest(".ddclose");
  if (!closeBtn) return;
  e.stopPropagation();
  const pid = Number(closeBtn.dataset.closePid);
  const target = agents.find(a => a.pid == pid);
  if (target) {
    setAgentListOpen(false);
    showCloseSessionConfirm(target);
  }
});
$("#ddclosebtn").addEventListener("click", () => {
  setAgentListOpen(false);
  $("#ddbtn").focus();
});
$("#drawernewbtn").addEventListener("click", () => {
  setAgentListOpen(false);
  openNewSession();
});
$("#ddbackdrop").addEventListener("click", () => setAgentListOpen(false));
$("#attentionjump").addEventListener("click", () => {
  const pid = Number($("#attentionjump").dataset.pid);
  if (!pid || pid == current) return;
  current = pid;
  loadingLog = true;
  resetTranscript();
  clearPendingImage();
  restoreHeldPromptFor(current);
  renderAgents();
  renderAttention(agents.find(a => a.pid == current));
  refreshLog();
});
$("#dd").addEventListener("keydown", handleAgentPickerKeydown);
document.addEventListener("click", () => setAgentListOpen(false));
window.addEventListener("resize", sizeAgentList);
window.addEventListener("orientationchange", sizeAgentList);
if (window.visualViewport) window.visualViewport.addEventListener("resize", sizeAgentList);
$("#tolatest").addEventListener("click", scrollToLatest);
$("#log").addEventListener("scroll", updateScrollButton, { passive: true });

// Long-press tooltip for icon/action buttons on touch devices (suppresses accidental click on hold).
(() => {
  const tip = $("#btntip");
  if (!tip) return;
  const TIP_SELECTOR = ".composer button, header button, .mm-head button";
  let holdTimer = null;
  let hideTimer = null;
  let suppressClickUntil = 0;
  let startX = 0;
  let startY = 0;

  function hideTip() {
    clearTimeout(hideTimer);
    tip.hidden = true;
  }

  function showTipFor(btn) {
    const label = btn.getAttribute("title") || btn.getAttribute("aria-label") || "";
    if (!label) return;
    clearTimeout(hideTimer);
    tip.textContent = label;
    tip.hidden = false;
    const rect = btn.getBoundingClientRect();
    const tipW = tip.offsetWidth || 120;
    const pad = 12;
    const center = Math.max(pad + tipW / 2, Math.min(window.innerWidth - pad - tipW / 2, rect.left + rect.width / 2));
    const above = rect.top > 56;
    tip.style.left = center + "px";
    tip.style.top = (above ? rect.top - 10 : rect.bottom + 10) + "px";
    tip.style.transform = above ? "translate(-50%,-100%)" : "translate(-50%,0)";
    feedback("tap");
    hideTimer = setTimeout(hideTip, 1800);
  }

  document.addEventListener("pointerdown", e => {
    const btn = e.target && e.target.closest ? e.target.closest(TIP_SELECTOR) : null;
    if (!btn || btn.disabled || btn.id == "send") return;
    startX = e.clientX;
    startY = e.clientY;
    clearTimeout(holdTimer);
    holdTimer = setTimeout(() => {
      holdTimer = null;
      suppressClickUntil = Date.now() + 500;
      showTipFor(btn);
    }, 420);
  }, { passive: true });

  document.addEventListener("pointermove", e => {
    if (!holdTimer) return;
    if (Math.hypot(e.clientX - startX, e.clientY - startY) > 10) {
      clearTimeout(holdTimer);
      holdTimer = null;
    }
  }, { passive: true });

  for (const ev of ["pointerup", "pointercancel"]) {
    document.addEventListener(ev, () => {
      clearTimeout(holdTimer);
      holdTimer = null;
    }, { passive: true });
  }

  document.addEventListener("contextmenu", e => {
    if (e.target && e.target.closest && e.target.closest(TIP_SELECTOR)) e.preventDefault();
  });

  document.addEventListener("click", e => {
    if (Date.now() < suppressClickUntil) {
      e.preventDefault();
      e.stopPropagation();
      suppressClickUntil = 0;
      return;
    }
    if (!tip.hidden) hideTip();
  }, true);
})();

$("#enablealerts").addEventListener("click", async () => {
  try {
    await Notification.requestPermission();
  } catch (e) {}
  updateAlertsButton();
});

$("#privacytoggle").addEventListener("click", () => {
  privacyMode = !privacyMode;
  feedback("tap");
  document.body.classList.toggle("privacy", privacyMode);
  const button = $("#privacytoggle");
  button.setAttribute("aria-pressed", String(privacyMode));
  button.setAttribute("aria-label", privacyMode ? "Show agent names" : "Hide agent names");
  button.title = privacyMode ? "Show agent names" : "Hide agent names";
  renderAgents();
  renderAttention(agents.find(x => x.pid == current));
  syncCwdInput();
  if (lastUsage) renderUsage(lastUsage);
});

// Persist before reloading because an installed PWA may discard the new fragment at start_url.
function connectWith(host, token) {
  try {
    localStorage.setItem(CONN_KEY, JSON.stringify({ host, token }));
  } catch (e) {}
  const parts = host ? ["host=" + encodeURIComponent(host)] : [];
  parts.push("token=" + encodeURIComponent(token));
  location.hash = parts.join("&");
  location.reload();
}

function manualConnect() {
  const host = $("#manualhost").value.trim().replace(/^https?:\/\//i, "").replace(/\/+$/, "");
  const token = $("#manualtoken").value.trim();
  if (!token) {
    feedback("error");
    setPairStatus("Enter the connection token from Toki.", "manualtoken");
    return;
  }
  try {
    remoteAPIBase(host);
  } catch (e) {
    feedback("error");
    setPairStatus("Enter your Mac\u2019s Tailscale host, like name.tailnet.ts.net or name.tailnet.ts.net:8766.", "manualhost");
    return;
  }
  connectWith(host, token);
}

// Drop both persisted and URL state; replace also keeps the tokened URL out of history.
function goHome() {
  try {
    localStorage.removeItem(CONN_KEY);
  } catch (e) {}
  clearSession();
  location.replace(location.pathname);
}

let pendingConfirmAction = null;

function showDisconnectConfirm() {
  setAgentListOpen(false);
  $("#confirmtitle").textContent = "Disconnect this device?";
  $("#confirmbody").textContent = "You\u2019ll return to the connect screen and need Toki\u2019s code or QR to pair again.";
  $("#confirmok").textContent = "Disconnect";
  pendingConfirmAction = goHome;
  $("#confirm").hidden = false;
  $("#confirmcancel").focus();
}

function showCloseSessionConfirm(agent) {
  const closeToken = agent.closeToken || null;
  $("#confirmtitle").textContent = "Close this session?";
  $("#confirmbody").textContent = agent.writable
    ? "This will stop " + plainTitle(agent.title) + " and close its terminal on your Mac."
    : "This will stop the " + plainTitle(agent.title) + " process on your Mac.";
  $("#confirmok").textContent = "Close session";
  pendingConfirmAction = async () => {
    setStatus("Closing session\u2026", "sending");
    try {
      const payload = { pid: agent.pid };
      if (closeToken) payload.closeToken = closeToken;
      const r = await api("/api/close", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      feedback("success");
      setStatus("Session closed \u2713", "success");
      if (current == agent.pid) {
        current = null;
        resetTranscript();
      }
      await refreshAgents();
      if (current) refreshLog().catch(() => {});
    } catch (e) {
      feedback("error");
      let msg = e.message;
      try { msg = JSON.parse(e.message).error || msg; } catch (_) {}
      setStatus("Couldn\u2019t close session: " + msg, "error");
    } finally {
      statusTimer = setTimeout(() => setStatus("", ""), 4000);
    }
  };
  $("#confirm").hidden = false;
  $("#confirmcancel").focus();
}

function hideDisconnectConfirm() {
  pendingConfirmAction = null;
  $("#confirm").hidden = true;
  $("#ddbtn").focus();
}

$("#home").addEventListener("click", showDisconnectConfirm);
$("#confirmcancel").addEventListener("click", hideDisconnectConfirm);
$("#confirmok").addEventListener("click", () => {
  const action = pendingConfirmAction;
  hideDisconnectConfirm();
  if (action) action();
});
$("#confirm").addEventListener("click", e => {
  if (e.target.id == "confirm") hideDisconnectConfirm();
});
// Trap focus inside the modal.
$("#confirm").addEventListener("keydown", e => {
  if (e.key == "Tab") {
    const first = $("#confirmcancel");
    const last = $("#confirmok");
    if (e.shiftKey && document.activeElement == first) {
      e.preventDefault();
      last.focus();
    } else if (!e.shiftKey && document.activeElement == last) {
      e.preventDefault();
      first.focus();
    }
  }
});
document.addEventListener("keydown", e => {
  if (e.key == "Escape") {
    if (!$("#confirm").hidden) hideDisconnectConfirm();
    else if (!$("#modelpicker").hidden) closeModelPicker();
    else if (!$("#newsession").hidden) closeNewSession();
  }
});
$("#pairhome").addEventListener("click", goHome);

$("#manualconnect").addEventListener("click", manualConnect);
[$("#manualhost"), $("#manualtoken")].forEach(el => el.addEventListener("keydown", e => {
  if (e.key == "Enter") {
    e.preventDefault();
    manualConnect();
  }
}));

const CAN_SCAN = !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia && window.isSecureContext);
$("#scanbtn").hidden = !CAN_SCAN;
$("#scanor").hidden = !CAN_SCAN;

let scanStream = null;
let scanRAF = null;
let scanDetector = null;
let jsqrPromise = null;
let lastScanValue = "";
let lastScanAt = 0;
let scanErrTimer = null;
const scanCanvas = document.createElement("canvas");

function loadJsQR() {
  if (window.jsQR) return Promise.resolve();
  if (!jsqrPromise) jsqrPromise = new Promise((res, rej) => {
    const s = document.createElement("script");
    s.src = "jsqr.js";
    s.onload = res;
    s.onerror = () => rej(new Error("load failed"));
    document.head.appendChild(s);
  });
  return jsqrPromise;
}

async function openScanner() {
  const video = $("#scanvideo");
  $("#scanstatus").textContent = "";
  $("#scanner").hidden = false;
  try {
    scanStream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: { ideal: "environment" } } });
    video.srcObject = scanStream;
    await video.play();
  } catch (e) {
    $("#scanstatus").textContent = e.name == "NotAllowedError"
      ? "Allow camera access, then tap Scan again."
      : "Couldn\u2019t open the camera: " + e.message;
    return;
  }
  if ("BarcodeDetector" in window) {
    try {
      scanDetector = new BarcodeDetector({ formats: ["qr_code"] });
    } catch (e) {
      scanDetector = null;
    }
  }
  if (!scanDetector) {
    try {
      await loadJsQR();
    } catch (e) {
      $("#scanstatus").textContent = "Couldn\u2019t load the scanner. Check your connection and retry.";
      return;
    }
  }
  scanRAF = requestAnimationFrame(scanTick);
}

function closeScanner() {
  if (scanRAF) cancelAnimationFrame(scanRAF);
  scanRAF = null;
  if (scanStream) {
    scanStream.getTracks().forEach(t => t.stop());
    scanStream = null;
  }
  $("#scanvideo").srcObject = null;
  $("#scanner").hidden = true;
  scanDetector = null;
}

function decodeFrame(video) {
  if (scanDetector) return scanDetector.detect(video).then(c => c.length ? c[0].rawValue : null).catch(() => null);
  if (!window.jsQR) return Promise.resolve(null);
  const w = video.videoWidth;
  const h = video.videoHeight;
  scanCanvas.width = w;
  scanCanvas.height = h;
  const ctx = scanCanvas.getContext("2d", { willReadFrequently: true });
  ctx.drawImage(video, 0, 0, w, h);
  const img = ctx.getImageData(0, 0, w, h);
  const code = window.jsQR(img.data, w, h, { inversionAttempts: "dontInvert" });
  return Promise.resolve(code ? code.data : null);
}

async function scanTick() {
  if (!scanStream) return;
  const video = $("#scanvideo");
  if (video.readyState >= 2 && video.videoWidth) {
    let value = null;
    try {
      value = await decodeFrame(video);
    } catch (e) {}
    if (value && !(value == lastScanValue && Date.now() - lastScanAt < 2500)) {
      lastScanValue = value;
      lastScanAt = Date.now();
      handleScan(value);
    }
  }
  if (scanStream) scanRAF = requestAnimationFrame(scanTick);
}

function scanError(msg) {
  $("#scanstatus").textContent = msg;
  feedback("error");
  clearTimeout(scanErrTimer);
  scanErrTimer = setTimeout(() => {
    $("#scanstatus").textContent = "";
  }, 2600);
}

// Accept hosted links naming a Mac in their fragment and direct links to the Mac itself.
function resolveScanLink(value, pageURL) {
  let pageOrigin = "";
  try {
    pageOrigin = new URL(pageURL).origin;
  } catch (e) {}
  let target;
  try {
    target = new URL(value, pageURL);
  } catch (e) {
    return { error: "That QR code isn\u2019t a Toki link." };
  }
  const params = new URLSearchParams(target.hash.slice(1) || target.search);
  const token = params.get("token");
  if (!token) return { error: "That QR code isn\u2019t a Toki Remote Control link." };
  const named = (params.get("host") || "").trim();
  if (named) {
    return isTailscaleHost(named)
      ? { host: named, token }
      : { error: "That link\u2019s address isn\u2019t a Tailscale name. Open Connect in Toki and scan its current code." };
  }
  // Cross-origin HTTPS pages can reach only the Tailscale form, not a plain-HTTP LAN link.
  if (pageOrigin && target.origin == pageOrigin) return { host: "", token };
  if (isTailscaleHost(target.host)) return { host: target.host, token };
  return { error: "This page can\u2019t reach " + target.host + ". Open that link directly on this device, or switch Toki\u2019s host to Tailscale." };
}

function handleScan(value) {
  const link = resolveScanLink(value, location.href);
  if (link.error) return scanError(link.error);
  feedback("success");
  closeScanner();
  connectWith(link.host, link.token);
}

$("#scanbtn").addEventListener("click", openScanner);
$("#scancancel").addEventListener("click", closeScanner);
document.addEventListener("visibilitychange", () => {
  if (document.hidden && scanStream) closeScanner();
});

if ("serviceWorker" in navigator && window.isSecureContext)
  window.addEventListener("load", () => navigator.serviceWorker.register("sw.js").catch(() => {}));

if (CONFIG_ERROR)
  invalidLink("This link has an invalid server address. Open Connect in Toki and use a new link.");
else if (!LINK_TOKEN)
  invalidLink("This page needs a private link from Toki. Open Remote Control settings on your Mac, then choose Connect.");
else if (TOKEN) startApp();
else lockApp();
