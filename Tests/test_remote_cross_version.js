"use strict";

// The companion page and the Mac it talks to do not update together. rc.toki.aashutosh.dev
// redeploys the moment a release lands on main, while the Mac updates whenever its owner gets
// round to it, and during a beta main trails the release branch instead. So the page has to
// authenticate against a server of either vintage, and this drives its real token-transport
// logic against both rather than asserting on the source text.

const assert = require("node:assert");
const { execFileSync, spawn } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");
const net = require("node:net");
const os = require("node:os");

const repo = path.join(__dirname, "..");
const appSource = fs.readFileSync(
  path.join(repo, "Sources", "Toki", "Resources", "webui", "app.js"),
  "utf8"
);

// Lift the token transport out of the browser file: everything from the fallback flag up to the
// first function that touches the DOM.
const start = appSource.indexOf("let tokenTransport");
const end = appSource.indexOf("function lockApp");
assert.ok(start > -1 && end > start, "app.js no longer exposes the token transport as expected");
const transport = appSource.slice(start, end);

const currentServer = path.join(repo, "Sources", "Toki", "Resources", "toki_remote.py");

// The last server released without the Authorization header, read straight out of git so the
// test tracks what actually shipped rather than a copy that quietly rots. Pinned to the release
// tag, not to main: once this branch merges, main is the current server, and pointing at it would
// leave the test asserting a fallback that correctly no longer happens. Move this when the oldest
// server still in the wild does. Skipped where the tag is unavailable (shallow CI clones).
function previousServer() {
  const ref = process.env.TOKI_PREVIOUS_SERVER_REF || "v2.5.4";
  const target = path.join(os.tmpdir(), `toki-prev-server-${process.pid}.py`);
  try {
    const body = execFileSync(
      "git",
      ["show", `${ref}:Sources/Toki/Resources/toki_remote.py`],
      { cwd: repo, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], maxBuffer: 8 << 20 }
    );
    fs.writeFileSync(target, body);
    return target;
  } catch {
    return null;
  }
}

// The server prints whatever --port it was given rather than what it bound, so ask the OS for a
// free one and hand it over.
function freePort() {
  return new Promise((resolve, reject) => {
    const probe = net.createServer();
    probe.on("error", reject);
    probe.listen(0, "127.0.0.1", () => {
      const { port } = probe.address();
      probe.close(() => resolve(port));
    });
  });
}

function startServer(script, port, extraArgs) {
  return spawn(
    "python3",
    ["-u", script, "--port", String(port), "--bind", "127.0.0.1", "--no-qr", ...extraArgs],
    { stdio: ["ignore", "pipe", "pipe"] }
  );
}

// The server prints its link token and pairing code on stdout as it comes up. Be generous about
// how long that takes: HTTPServer.server_bind resolves the bound address with getfqdn(), which on
// a CI runner with unhelpful DNS can sit there for a while before anything is printed.
const STARTUP_TIMEOUT_MS = Number(process.env.TOKI_TEST_STARTUP_TIMEOUT_MS || 90000);

function credentials(server) {
  return new Promise((resolve, reject) => {
    let seen = "";
    const done = outcome => {
      clearTimeout(timer);
      outcome();
    };
    const timer = setTimeout(
      () => done(() => reject(new Error(
        `server never announced itself within ${STARTUP_TIMEOUT_MS}ms. Output so far:\n${seen || "(nothing)"}`
      ))),
      STARTUP_TIMEOUT_MS
    );
    // Report a server that dies on startup straight away, rather than as a timeout that says
    // nothing about why.
    server.on("error", err => done(() => reject(new Error(`could not spawn python3: ${err.message}`))));
    server.on("exit", (code, signal) => done(() => reject(new Error(
      `server exited early (code ${code}, signal ${signal}). Output:\n${seen || "(nothing)"}`
    ))));
    const read = chunk => {
      seen += chunk.toString();
      const token = seen.match(/token=([\w-]+)/);
      const code = seen.match(/pairing_code=(\d{6})/);
      if (token && code) {
        done(() => resolve({ token: token[1], code: code[1] }));
      }
    };
    server.stdout.on("data", read);
    server.stderr.on("data", read);
  });
}

// Node's fetch does not enforce CORS, so on its own it will happily complete a request a browser
// would have refused to send. The hosted app is cross-origin by definition, and the difference is
// exactly where this went wrong once: Authorization is not a safelisted header, so the browser
// preflights, and a server that does not list it blocks the call with no response to inspect.
// Wrap fetch in the part of the CORS protocol that matters here.
const SAFELISTED = new Set(["accept", "accept-language", "content-language", "content-type"]);
// Content-Type is only safelisted for these values. application/json, which this app posts, is
// not among them and preflights on its own.
const SAFELISTED_CONTENT_TYPES = new Set([
  "application/x-www-form-urlencoded",
  "multipart/form-data",
  "text/plain",
]);

function isSafelisted(name, value) {
  if (!SAFELISTED.has(name)) return false;
  if (name !== "content-type") return true;
  return SAFELISTED_CONTENT_TYPES.has(String(value).split(";")[0].trim().toLowerCase());
}

function corsEnforcingFetch(pageOrigin, onRequest) {
  return async (url, options = {}) => {
    const target = new URL(url);
    const headers = Object.assign({}, options.headers);
    const names = Object.keys(headers).map(h => h.toLowerCase());
    const safelisted = Object.keys(headers).every(h => isSafelisted(h.toLowerCase(), headers[h]));
    if (onRequest) onRequest((options.method || "GET").toUpperCase(), target.pathname);

    if (target.origin !== pageOrigin) {
      const needsPreflight =
        (options.method && !["GET", "HEAD", "POST"].includes(options.method.toUpperCase())) ||
        !safelisted;

      if (needsPreflight) {
        const preflight = await fetch(url, {
          method: "OPTIONS",
          headers: {
            Origin: pageOrigin,
            "Access-Control-Request-Method": (options.method || "GET").toUpperCase(),
            "Access-Control-Request-Headers": names.join(", "),
          },
        });
        const allowedOrigin = preflight.headers.get("access-control-allow-origin");
        const allowedHeaders = (preflight.headers.get("access-control-allow-headers") || "")
          .split(",")
          .map(h => h.trim().toLowerCase())
          .filter(Boolean);
        const ok =
          preflight.ok &&
          (allowedOrigin === "*" || allowedOrigin === pageOrigin) &&
          names.every(n => isSafelisted(n, headers[n]) || allowedHeaders.includes(n));
        // What the browser surfaces to fetch() when preflight fails: a bare TypeError.
        if (!ok) throw new TypeError("Failed to fetch");
      }

      const response = await fetch(url, {
        ...options,
        headers: Object.assign({}, headers, { Origin: pageOrigin }),
      });
      const allowedOrigin = response.headers.get("access-control-allow-origin");
      if (allowedOrigin !== "*" && allowedOrigin !== pageOrigin) {
        throw new TypeError("Failed to fetch");
      }
      return response;
    }
    return fetch(url, options);
  };
}

// Instantiate the page's transport with the globals it expects, and report whether it fell back.
function pageTransport(apiBase, token, fetchImpl) {
  let lockedOut = false;
  let prompted = false;
  const build = new Function(
    "API_BASE",
    "TOKEN",
    "fetch",
    "lockApp",
    "started",
    "navigator",
    "LEGACY_AUTH_KEY",
    "showLegacyAuthPrompt",
    `${transport}\nconnectionState = "connected";\nreturn { api, grantLegacyAuth, get legacy() { return tokenTransport === "query"; }, get legacyRequired() { return legacyAuthRequired; }, set legacyRequired(value) { legacyAuthRequired = value; } };`
  );
  const mod = build(apiBase, token, fetchImpl, () => {
    lockedOut = true;
  }, true, { onLine: true }, "toki.legacyAuth", () => {
    prompted = true;
  });
  return { mod, lockedOut: () => lockedOut, prompted: () => prompted };
}

// The hosted origin the server is built to allow. Requests from it are genuinely cross-origin.
const HOSTED_ORIGIN = "https://rc.toki.aashutosh.dev";

async function check(name, script, extraArgs, expectFallback, { hosted = false, expectLockout = false, expectLegacyPrompt = false } = {}) {
  const port = await freePort();
  const server = startServer(script, port, extraArgs);
  try {
    const { token, code } = await credentials(server);
    const apiBase = `http://127.0.0.1:${port}`;
    // Pairing sends the link token in the query string on every version, so it is not the part
    // that can break; get a session the plain way and test what the page does with it.
    const paired = await fetch(`${apiBase}/api/pair?token=${token}`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Origin: HOSTED_ORIGIN },
      body: JSON.stringify({ code }),
    }).then(r => r.json());
    assert.ok(paired.token, `${name}: pairing did not return a session token`);

    // Record every URL the page asks for: the transport it claims is not the point, the point
    // is whether the session token ended up somewhere it can be logged.
    const requested = [];
    const transportFetch = hosted ? corsEnforcingFetch(HOSTED_ORIGIN) : fetch;
    const fetchImpl = (url, options) => {
      requested.push(String(url));
      return transportFetch(url, options);
    };
    const { mod, lockedOut, prompted } = pageTransport(apiBase, paired.token, fetchImpl);
    let agents;
    try {
      agents = await mod.api("/api/agents");
    } catch (error) {
      if (!expectLockout && !expectLegacyPrompt) throw error;
    }

    if (expectLegacyPrompt) {
      // The header was refused while the server answered. That is not proof, so nothing may go
      // into a URL until the user opts in.
      assert.equal(mod.legacy, false, `${name}: the page fell back before the user opted in`);
      assert.equal(prompted(), true, `${name}: the page should have offered the legacy opt-in`);
      assert.deepEqual(
        requested.filter(url => url.includes("token=")),
        [],
        `${name}: the session token leaked before the opt-in`
      );
      const tab = "check-tab";
      globalThis.sessionStorage = {
        getItem: key => (key === "toki.tab" ? tab : null),
        setItem() {},
        removeItem() {},
      };
      globalThis.localStorage = {
        getItem: key =>
          key === "toki.legacyAuth"
            ? JSON.stringify({ tab, host: apiBase, session: paired.token })
            : null,
        setItem() {},
        removeItem() {},
      };
      try {
        agents = await mod.api("/api/agents");
      } finally {
        delete globalThis.localStorage;
        delete globalThis.sessionStorage;
      }
    }

    if (expectLockout) {
      assert.equal(lockedOut(), true, `${name}: the page should have reported a bad token`);
    } else {
      assert.ok(Array.isArray(agents), `${name}: the page could not read agents`);
      assert.equal(lockedOut(), false, `${name}: the page locked the user out`);
    }
    assert.equal(mod.legacy, expectFallback, `${name}: unexpected token transport`);
    const leaked = requested.filter(url => url.includes("token="));
    if (expectFallback) {
      assert.ok(leaked.length > 0, `${name}: expected the query-token fallback to be used`);
    } else {
      assert.deepEqual(leaked, [], `${name}: the session token leaked into a URL`);
    }
    console.log(`ok  ${name} (fell back to query token: ${mod.legacy})`);
  } finally {
    server.kill();
  }
}

(async () => {
  // Against the server it ships with, the token must stay in the header: the whole point is
  // keeping it out of URLs, and a needless fallback would put it back.
  await check("same-origin page, current server", currentServer, ["--access", "loopback"], false);
  await check("hosted page, current server", currentServer, ["--access", "loopback"], false, {
    hosted: true,
  });

  // A 403 is a response, so the browser was allowed to send Authorization: the server
  // understands Bearer and simply rejected this token. It must not be read as "legacy", and the
  // token must not be retried in the URL. This is the v3.4.7 shape too, which has no marker.
  {
    const requested = [];
    const fetchImpl = async (url) => {
      requested.push(String(url));
      return new Response(JSON.stringify({ error: "bad token" }), {
        status: 403,
        headers: { "Content-Type": "application/json" },
      });
    };
    const { mod } = pageTransport("http://127.0.0.1:1", "expired", fetchImpl);
    try {
      await mod.api("/api/agents");
    } catch {}
    assert.equal(mod.legacy, false, "a rejected Bearer token must not fall back to a query token");
    assert.deepEqual(
      requested.filter(url => url.includes("token=")),
      [],
      "a rejected Bearer token must never be retried in the query string"
    );
    console.log("ok  a rejected Bearer token does not fall back to query");
  }

  // A rejected fetch is not proof of a legacy server: the network can drop a request a current
  // server would have answered. Only a credential-free confirmation may allow the fallback.
  {
    const requested = [];
    let calls = 0;
    const fetchImpl = async (url) => {
      requested.push(String(url));
      calls += 1;
      if (calls === 1) throw new TypeError("Failed to fetch");
      return new Response(JSON.stringify({ error: "bad token" }), {
        status: 403,
        headers: { "Content-Type": "application/json" },
      });
    };
    const { mod } = pageTransport("http://127.0.0.1:1", "session", fetchImpl);
    try {
      await mod.api("/api/agents");
    } catch {}
    assert.equal(mod.legacy, false, "a dropped request must not be mistaken for a legacy server");
    assert.deepEqual(
      requested.filter(url => url.includes("token=")),
      [],
      "a rejected fetch must not put the session token in the query string"
    );
    console.log("ok  a rejected fetch against a current server does not leak the token");
  }

  // Both Bearer requests fail while the credential-free GET answers. That is consistent with a
  // legacy server and with a connection reset, so it is not proof: the token must stay out of
  // URLs until the user explicitly opts in.
  {
    const requested = [];
    const fetchImpl = async (url, options = {}) => {
      requested.push(String(url));
      const headers = options.headers || {};
      if (headers.Authorization || headers.authorization) throw new TypeError("Failed to fetch");
      if (String(url).includes("token=")) {
        return new Response("[]", { status: 200, headers: { "Content-Type": "application/json" } });
      }
      return new Response(JSON.stringify({ error: "bad token" }), { status: 403 });
    };
    // localStorage is shared by every tab; sessionStorage is not. Consent must live in the
    // shared store but only count for the tab that granted it.
    const shared = new Map();
    const tabStorage = tab => ({
      local: {
        getItem: key => (shared.has(key) ? shared.get(key) : null),
        setItem: (key, value) => shared.set(key, String(value)),
        removeItem: key => shared.delete(key),
      },
      session: {
        getItem: key => (key === "toki.tab" ? tab : null),
        setItem() {},
        removeItem() {},
      },
    });
    const useTab = tab => {
      globalThis.localStorage = tab.local;
      globalThis.sessionStorage = tab.session;
    };

    const tabA = tabStorage("tab-a");
    useTab(tabA);
    const a = pageTransport("http://127.0.0.1:1", "session", fetchImpl);
    try {
      await a.mod.api("/api/agents");
    } catch {}
    assert.equal(a.mod.legacy, false, "a refused header is not proof of a legacy server");
    assert.deepEqual(
      requested.filter(url => url.includes("token=")),
      [],
      "the session token must not be in a URL before the user opts in"
    );

    // Consent for another session or another Mac must not count either.
    shared.set("toki.legacyAuth", JSON.stringify({ tab: "tab-a", host: "http://127.0.0.1:1", session: "another" }));
    try {
      await a.mod.api("/api/agents");
    } catch {}
    assert.equal(a.mod.legacy, false, "consent for another session must not enable the fallback");

    shared.set("toki.legacyAuth", JSON.stringify({ tab: "tab-a", host: "http://127.0.0.1:2", session: "session" }));
    try {
      await a.mod.api("/api/agents");
    } catch {}
    assert.equal(a.mod.legacy, false, "consent for another Mac must not enable the fallback");

    // The tab that opts in may use the query transport.
    shared.delete("toki.legacyAuth");
    a.mod.grantLegacyAuth();
    const agents = await a.mod.api("/api/agents");
    assert.ok(Array.isArray(agents), "the opted-in legacy transport should read agents");
    assert.equal(a.mod.legacy, true, "the opt-in should switch to the query transport");
    assert.ok(
      requested.some(url => url.includes("token=")),
      "the opt-in should use the query token"
    );

    // A second tab restores the same paired session but never opted in itself.
    const leakedBefore = requested.filter(url => url.includes("token=")).length;
    const tabB = tabStorage("tab-b");
    useTab(tabB);
    const b = pageTransport("http://127.0.0.1:1", "session", fetchImpl);
    try {
      await b.mod.api("/api/agents");
    } catch {}
    assert.equal(b.mod.legacy, false, "a second tab must not inherit the opt-in");
    assert.equal(
      requested.filter(url => url.includes("token=")).length,
      leakedBefore,
      "a second tab must not send the session token in a URL"
    );

    // Revoking the opt-in must stop the query transport at once, even though it is cached.
    useTab(tabA);
    shared.delete("toki.legacyAuth");
    try {
      await a.mod.api("/api/agents");
    } catch {}
    assert.equal(a.mod.legacy, false, "revoking the opt-in must drop the query transport");
    assert.equal(
      requested.filter(url => url.includes("token=")).length,
      leakedBefore,
      "a revoked opt-in must not keep sending the token in URLs"
    );

    delete globalThis.localStorage;
    delete globalThis.sessionStorage;
    console.log("ok  a refused header waits for the explicit legacy opt-in");
  }

  // A stale legacy prompt must not block re-pairing. A 403 bad token means the server answered
  // the Bearer request, so the session is expired: the prompt goes away and pairing comes back.
  {
    const fetchImpl = async () =>
      new Response(JSON.stringify({ error: "bad token" }), {
        status: 403,
        headers: { "Content-Type": "application/json" },
      });
    const { mod, lockedOut, prompted } = pageTransport("http://127.0.0.1:1", "expired", fetchImpl);
    mod.legacyRequired = true;
    try {
      await mod.api("/api/agents");
    } catch {}
    assert.equal(mod.legacyRequired, false, "a Bearer response must clear the stale prompt");
    assert.equal(lockedOut(), true, "an expired session must return to pairing");
    assert.equal(prompted(), false, "an expired session must not show the legacy prompt");
    console.log("ok  a stale legacy prompt does not block re-pairing");
  }

  const previous = previousServer();
  if (previous) {
    try {
      // The one that actually bites: cross-origin, the header is preflighted, and a server that
      // does not allow it makes the browser block the request with no status to branch on. That
      // is a hint, not proof -- a reset looks the same -- so the page asks before it puts the
      // session token in a URL, and the user's opt-in makes the fallback work.
      await check("hosted page, previous server", previous, [], true, {
        hosted: true,
        expectLegacyPrompt: true,
      });
      // Same-origin, the browser never preflights, so nothing proves the server cannot read the
      // header. A fresh bundled page is always its own server's vintage; only a tab left open
      // across a downgrade can land here, and it reports a bad token rather than leaking it.
      await check("same-origin page, previous server", previous, [], false, { expectLockout: true });
    } finally {
      fs.rmSync(previous, { force: true });
    }
  } else {
    console.log("skip  previous server unavailable (no git history for the release tag)");
  }

  await checkSendIsNeverRepeated();
})().catch(err => {
  console.error(err);
  process.exit(1);
});

// The reason the transport is settled with a GET rather than by retrying whatever was asked for.
// /api/send delivers to the terminal before it writes a response, so a request replayed after a
// lost answer types the message, approval key or /clear a second time. Nothing the page sends may
// reach the server more than once, however the first attempt fails.
async function checkSendIsNeverRepeated() {
  const port = await freePort();
  const server = startServer(currentServer, port, ["--access", "loopback"]);
  try {
    const { token, code } = await credentials(server);
    const apiBase = `http://127.0.0.1:${port}`;
    const paired = await fetch(`${apiBase}/api/pair?token=${token}`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Origin: HOSTED_ORIGIN },
      body: JSON.stringify({ code }),
    }).then(r => r.json());

    const sends = [];
    const browserFetch = corsEnforcingFetch(HOSTED_ORIGIN, (method, pathname) => {
      if (pathname === "/api/send") sends.push(method);
    });
    // Deliver the send, then destroy the answer: what a connection dropped mid-reply looks like
    // to the page. The terminal already has the keystrokes; the page never finds out.
    let dropped = false;
    const flakyFetch = async (url, options) => {
      const response = await browserFetch(url, options);
      if (new URL(url).pathname === "/api/send" && !dropped) {
        dropped = true;
        throw new TypeError("Failed to fetch");
      }
      return response;
    };

    const { mod } = pageTransport(apiBase, paired.token, flakyFetch);
    await mod.api("/api/agents");
    await mod
      .api("/api/send", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ pid: 1, text: "hello" }),
      })
      .catch(() => {});

    assert.equal(
      sends.length,
      1,
      `a lost response made the page send ${sends.length} times; it must never repeat one`
    );
    console.log("ok  a send whose response is lost is not repeated");
  } finally {
    server.kill();
  }
}
