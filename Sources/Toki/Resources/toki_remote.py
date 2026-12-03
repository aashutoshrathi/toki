#!/usr/bin/env python3
"""Dependency-free companion server for Toki Remote Control.

SECURITY: terminal keystroke injection is arbitrary command execution. Sessions require both a
random link token and a separately displayed verification code and are time-limited. Only use this
server on a trusted network.
"""

import argparse
import base64
import binascii
import ctypes
import ctypes.util
import hashlib
import io
import ipaddress
import json
import os
import re
import secrets
import shlex
import shutil
import signal
import socketserver
import sqlite3
import struct
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HOME = os.path.expanduser("~")
QUIET_PERIOD = 10.0  # seconds; same reasoning as Toki's attentionQuietPeriod
# TUIs can treat an Enter sent with pasted text as part of the paste rather than a submit key.
SUBMIT_DELAY = 0.15
# Picker navigation needs time to repaint between synthetic keystrokes.
SEQ_KEY_DELAY = 0.12
MAX_SEQ_KEYS = 200
NAMED_KEYS = ("enter", "esc", "up", "down", "tab", "ctrl_c", "shift_tab")
AUTO_ACCEPTED_EDITS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}
SPAWNED_AGENTS = []
SPAWNED_BOUNDS = []
SPAWNED_RECENT_PIDS = {}
SPAWNED_AGENTS_LOCK = threading.Lock()
SPAWNED_AGENT_TTL = 60.0
MAX_TMUX_CMD_BYTES = 12000
CLOSED_PIDS = {}
CLOSED_PIDS_LOCK = threading.Lock()
CLOSED_PID_TTL = 15.0
SPAWN_TIMESTAMPS = []
SPAWN_RATE_LOCK = threading.Lock()
SPAWN_RATE_LIMIT = 5
SPAWN_RATE_WINDOW = 60.0
SAFE_MODEL_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9._:/@-]{0,127}$")
MAX_DIFF_CHARS = 2000
MAX_DIFF_LINES = 40
CANONICAL_AGENTS = None
CANONICAL_AGENTS_AT = 0.0
CANONICAL_AGENTS_LOCK = threading.Lock()
USAGE_SNAPSHOT = []
USAGE_SNAPSHOT_AT = 0.0
USAGE_LOCK = threading.Lock()
# Toki publishes every 15s; after this, live discovery is safer than a stale canonical snapshot.
CANONICAL_MAX_AGE = 90.0
T3_LINK_PREFIX = "t3code://threads/"
T3_LINK_MAX_CHARS = 512
T3_OS_MAX_CHARS = 32
T3_MOBILE_MAX = 8

# Byte-mode QR, EC level L, versions 1–10, mask 0; verified with cv2.QRCodeDetector.

_QR_BLOCKS = {
    1: ([19], 7), 2: ([34], 10), 3: ([55], 15), 4: ([80], 20), 5: ([108], 26),
    6: ([68, 68], 18), 7: ([78, 78], 20), 8: ([97, 97], 24), 9: ([116, 116], 30),
    10: ([68, 68, 69, 69], 18),
}
_QR_CAP = {1: 17, 2: 32, 3: 53, 4: 78, 5: 106, 6: 134, 7: 154, 8: 192, 9: 230, 10: 271}
_QR_ALIGN = {1: [], 2: [6, 18], 3: [6, 22], 4: [6, 26], 5: [6, 30], 6: [6, 34],
             7: [6, 22, 38], 8: [6, 24, 42], 9: [6, 26, 46], 10: [6, 28, 50]}

_EXP = [0] * 512
_LOG = [0] * 256
_x = 1
for _i in range(255):
    _EXP[_i] = _x
    _LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= 0x11D
for _i in range(255, 512):
    _EXP[_i] = _EXP[_i - 255]


def _rs_ecc(data, n):
    gen = [1]
    for i in range(n):
        nxt = [0] * (len(gen) + 1)
        for j, g in enumerate(gen):
            nxt[j] ^= g
            nxt[j + 1] ^= _EXP[(_LOG[g] + i) % 255] if g else 0
        gen = nxt
    rem = list(data) + [0] * n
    for i in range(len(data)):
        factor = rem[i]
        if factor:
            for j in range(1, len(gen)):
                rem[i + j] ^= _EXP[(_LOG[gen[j]] + _LOG[factor]) % 255] if gen[j] else 0
    return rem[len(data):]


def qr_matrix(text):
    data = text.encode("utf-8")
    version = next((v for v in range(1, 11) if _QR_CAP[v] >= len(data)), None)
    if version is None:
        raise ValueError("payload too long for QR v10-L")
    block_lens, ec_len = _QR_BLOCKS[version]
    total_data = sum(block_lens)

    bits = []
    def put(value, length):
        for i in range(length - 1, -1, -1):
            bits.append((value >> i) & 1)
    put(0b0100, 4)
    put(len(data), 16 if version >= 10 else 8)
    for b in data:
        put(b, 8)
    put(0, min(4, total_data * 8 - len(bits)))
    while len(bits) % 8:
        bits.append(0)
    codewords = [int("".join(map(str, bits[i:i + 8])), 2) for i in range(0, len(bits), 8)]
    for i in range(total_data - len(codewords)):
        codewords.append((0xEC, 0x11)[i % 2])

    blocks, pos = [], 0
    for length in block_lens:
        blocks.append(codewords[pos:pos + length])
        pos += length
    eccs = [_rs_ecc(b, ec_len) for b in blocks]
    final = []
    for i in range(max(block_lens)):
        for b in blocks:
            if i < len(b):
                final.append(b[i])
    for i in range(ec_len):
        for e in eccs:
            final.append(e[i])
    data_bits = []
    for cw in final:
        for i in range(7, -1, -1):
            data_bits.append((cw >> i) & 1)

    size = 17 + 4 * version
    m = [[0] * size for _ in range(size)]
    func = [[False] * size for _ in range(size)]

    def set_func(r, c, val):
        m[r][c] = val
        func[r][c] = True

    def finder(r, c):
        for dr in range(-4, 5):
            for dc in range(-4, 5):
                rr, cc = r + dr, c + dc
                if 0 <= rr < size and 0 <= cc < size:
                    dist = max(abs(dr), abs(dc))
                    set_func(rr, cc, 1 if dist != 2 and dist != 4 else 0)

    finder(3, 3)
    finder(3, size - 4)
    finder(size - 4, 3)
    for i in range(size):
        if not func[6][i]:
            set_func(6, i, (i + 1) % 2)
        if not func[i][6]:
            set_func(i, 6, (i + 1) % 2)
    centers = _QR_ALIGN[version]
    lo, hi = (centers[0], centers[-1]) if centers else (0, 0)
    for r in centers:
        for c in centers:
            if (r, c) in ((lo, lo), (lo, hi), (hi, lo)):
                continue  # the three finder corners carry no alignment pattern
            for dr in range(-2, 3):
                for dc in range(-2, 3):
                    set_func(r + dr, c + dc, 1 if max(abs(dr), abs(dc)) != 1 else 0)
    for i in range(9):
        if not func[8][i]:
            set_func(8, i, 0)
        if not func[i][8]:
            set_func(i, 8, 0)
    for i in range(8):
        set_func(size - 1 - i, 8, 0)
        set_func(8, size - 1 - i, 0)
    if version >= 7:
        for i in range(18):
            a, b = size - 11 + i % 3, i // 3
            set_func(a, b, 0)
            set_func(b, a, 0)

    idx = 0
    right = size - 1
    while right >= 1:
        if right == 6:
            right -= 1
        for vert in range(size):
            for j in range(2):
                c = right - j
                upward = ((right + 1) & 2) == 0
                r = size - 1 - vert if upward else vert
                if not func[r][c] and idx < len(data_bits):
                    bit = data_bits[idx]
                    idx += 1
                    if (r + c) % 2 == 0:  # mask 0
                        bit ^= 1
                    m[r][c] = bit
        right -= 2

    fmt_data = (0b01 << 3) | 0  # EC L, mask 0
    rem = fmt_data
    for _ in range(10):
        rem = (rem << 1) ^ ((rem >> 9) * 0x537)
    fmt = ((fmt_data << 10) | rem) ^ 0x5412
    def fbit(i):
        return (fmt >> i) & 1
    for i in range(6):
        m[i][8] = fbit(i)
    m[7][8] = fbit(6)
    m[8][8] = fbit(7)
    m[8][7] = fbit(8)
    for i in range(9, 15):
        m[8][14 - i] = fbit(i)
    for i in range(8):
        m[8][size - 1 - i] = fbit(i)
    for i in range(8, 15):
        m[size - 15 + i][8] = fbit(i)
    m[size - 8][8] = 1  # dark module

    if version >= 7:
        rem = version
        for _ in range(12):
            rem = (rem << 1) ^ ((rem >> 11) * 0x1F25)
        vbits = (version << 12) | rem
        for i in range(18):
            bit = (vbits >> i) & 1
            a, b = size - 11 + i % 3, i // 3
            m[a][b] = bit
            m[b][a] = bit
    return m


def qr_terminal(text):
    """ANSI half-block rendering with explicit colors, so it scans on any theme."""
    matrix = qr_matrix(text)
    quiet, size = 2, len(matrix)
    width = size + 2 * quiet

    def module(r, c):
        rr, cc = r - quiet, c - quiet
        return matrix[rr][cc] if 0 <= rr < size and 0 <= cc < size else 0

    lines = []
    for r in range(0, width, 2):
        row = []
        for c in range(width):
            fg = 16 if module(r, c) else 231
            bg = 16 if module(r + 1, c) else 231
            row.append(f"\x1b[38;5;{fg}m\x1b[48;5;{bg}m▀")
        lines.append("".join(row) + "\x1b[0m")
    return "\n".join(lines)


def shell(cmd, timeout=5, input_text=None, cwd=None):
    try:
        out = subprocess.run(
            cmd, input=input_text, capture_output=True, text=True, timeout=timeout, cwd=cwd
        )
        return out.stdout if out.returncode == 0 else None
    except Exception:
        return None


def provider_of(command):
    parts = command.split()
    if not parts:
        return None
    exe = os.path.basename(parts[0]).lower()
    entry = parts[1].lower() if len(parts) > 1 else ""
    # Ahead of the rest: an agent server Zed downloaded is Zed's session whatever CLI is inside
    # it. The whole command is matched because the install path runs through "Application
    # Support", whose space splits the entrypoint argument in two.
    if "/zed/external_agents/" in command.lower():
        return "zed"
    if exe == "claude":
        return "claude"
    if exe == "codex" or exe.startswith("codex-") or (exe in ("node", "bun") and "/@openai/codex/" in entry):
        return "codex"
    if exe == "opencode":
        return None if entry in ("serve", "web") else "opencode"
    if exe == "sarvam-code":
        return "sarvam"
    if exe == "fx":
        return "fx"
    if exe == "agy":
        return "antigravity"
    return None


def discover_agents():
    out = shell(["/bin/ps", "-axo", "pid=,ppid=,tty=,etime=,command="])
    if not out:
        return []
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 4)
        if len(parts) != 5:
            continue
        pid, ppid, tty, etime, command = parts
        provider = provider_of(command)
        if not provider:
            continue
        rows.append({
            "pid": int(pid), "ppid": int(ppid), "provider": provider,
            "tty": None if tty in ("??", "?", "-") else tty,
            "etime": etime, "command": command,
        })
    with CANONICAL_AGENTS_LOCK:
        fresh = time.time() - CANONICAL_AGENTS_AT <= CANONICAL_MAX_AGE
        canonical = list(CANONICAL_AGENTS) if CANONICAL_AGENTS is not None and fresh else None
    if canonical is not None:
        return merge_spawned_agents(agents_from_snapshot(rows, canonical), rows)

    pids = {r["pid"] for r in rows}
    roots = [r for r in rows if r["ppid"] not in pids]
    for r in roots:
        r["cwd"] = cwd_of_pid(r["pid"])
        if r["provider"] == "claude":
            r["session"] = newest_claude_session(r["command"], r["cwd"])
        elif r["provider"] == "codex":
            r["session"] = newest_codex_session(r["command"], r["cwd"])
        elif r["provider"] == "sarvam":
            r["session"] = newest_sarvam_session(r["command"], r["cwd"])
        elif r["provider"] == "opencode":
            r["session"] = newest_opencode_session(r["command"], r["cwd"])
        elif r["provider"] == "fx":
            r["session"] = newest_fx_session(r["cwd"])
        elif r["provider"] == "antigravity":
            r["session"] = newest_agy_session(r["cwd"], pid=r["pid"])
        else:
            r["session"] = None
    return merge_spawned_agents(dedupe_agents(roots), rows)


def sanitised_t3(raw):
    if not isinstance(raw, dict):
        return None
    link = raw.get("link")
    mobile = raw.get("mobile")
    if not isinstance(link, str) or not link.startswith(T3_LINK_PREFIX) or len(link) > T3_LINK_MAX_CHARS:
        return None
    if not isinstance(mobile, list):
        return None
    systems = [m for m in mobile if isinstance(m, str) and len(m) <= T3_OS_MAX_CHARS]
    return {"link": link, "mobile": systems[:T3_MOBILE_MAX]}


def sanitised_tmux(raw):
    if not isinstance(raw, dict):
        return None
    socket = raw.get("socket")
    pane = raw.get("pane")
    if (
        not isinstance(socket, str)
        or not socket.startswith("/")
        or len(socket) > 1024
        or any(ord(ch) < 32 for ch in socket)
    ):
        return None
    if not isinstance(pane, str) or not re.fullmatch(r"%[0-9]+", pane):
        return None
    return {"socket": socket, "pane": pane}


def agents_from_snapshot(processes, snapshot):
    """Enrich only the agents Toki's canonical scanner says are active."""
    by_pid = {process["pid"]: process for process in processes}
    result = []
    for item in snapshot:
        process = by_pid.get(item.get("pid"))
        # An editor's built-in agent runs inside the editor and owns no process, so Toki marks it
        # and it is carried through rather than dropped as a PID that has gone away.
        if not process and item.get("process") is False:
            process = {"pid": item.get("pid"), "ppid": 0, "provider": item.get("provider"),
                       "tty": None, "etime": "", "command": ""}
        if not process:
            continue
        agent = dict(process)
        agent["provider"] = item.get("provider") or agent["provider"]
        agent["cwd"] = item.get("cwd")
        agent["tty"] = item.get("tty")
        agent["host"] = item.get("host")
        agent["host_name"] = item.get("hostName")
        agent["process"] = item.get("process", True)
        agent["title"] = item.get("title")
        agent["t3"] = sanitised_t3(item.get("t3"))
        tmux = sanitised_tmux(item.get("tmux"))
        agent["tmux"] = tmux
        agent["rex_block"] = None if tmux else item.get("rexBlock")
        agent["rex_server"] = None if tmux else item.get("rexServer")
        # Toki's start-time match distinguishes co-located agents; cwd fallback cannot.
        provided = item.get("session")
        if provided:
            agent["session"] = provided
        elif item.get("process") is False:
            # A processless row names one conversation; the newest in its folder may be another.
            agent["session"] = None
        elif agent["provider"] == "claude":
            agent["session"] = newest_claude_session(agent["command"], agent["cwd"])
        elif agent["provider"] == "codex":
            agent["session"] = newest_codex_session(agent["command"], agent["cwd"])
        elif agent["provider"] == "sarvam":
            agent["session"] = newest_sarvam_session(agent["command"], agent["cwd"])
        elif agent["provider"] == "opencode":
            agent["session"] = newest_opencode_session(agent["command"], agent["cwd"])
        elif agent["provider"] == "fx":
            agent["session"] = newest_fx_session(agent["cwd"])
        elif agent["provider"] == "antigravity":
            agent["session"] = newest_agy_session(agent["cwd"], pid=agent["pid"])
        else:
            agent["session"] = None
        result.append(agent)
    return result


def read_control_messages():
    """Toki's side of the pipe: agent snapshots to display, and revocations to act on."""
    global CANONICAL_AGENTS, CANONICAL_AGENTS_AT, USAGE_SNAPSHOT, USAGE_SNAPSHOT_AT
    for line in sys.stdin:
        try:
            payload = json.loads(line)
        except ValueError:
            continue
        if not isinstance(payload, dict):
            continue
        revoke = payload.get("revoke")
        if isinstance(revoke, str) and revoke:
            revoked = revoke_device(revoke)
            if revoked:
                publish_devices()
            req_id = payload.get("request_id")
            if isinstance(req_id, str) and req_id:
                ack = json.dumps({"request_id": req_id, "id": revoke, "revoked": bool(revoked)})
                print(f"revoke_result={ack}", flush=True)
            continue
        usage = payload.get("usage")
        if isinstance(usage, list):
            with USAGE_LOCK:
                USAGE_SNAPSHOT = usage
                USAGE_SNAPSHOT_AT = time.time()
            continue
        agents = payload.get("agents")
        if not isinstance(agents, list):
            continue
        with CANONICAL_AGENTS_LOCK:
            CANONICAL_AGENTS = agents
            CANONICAL_AGENTS_AT = time.time()


def reset_is_redeemable(account_id):
    """True only for an account Toki has published as holding a banked reset. The id also has to be
    safe to write on the line-based channel back to Toki, which a forged line could otherwise abuse."""
    if not isinstance(account_id, str) or not account_id or len(account_id) > 256:
        return False
    if any(c in account_id for c in "\r\n"):
        return False
    with USAGE_LOCK:
        accounts = list(USAGE_SNAPSHOT)
    return any(
        isinstance(a, dict) and a.get("id") == account_id and (a.get("resets") or 0) > 0
        for a in accounts
    )


def open_is_allowed(pid):
    """The pid is written to the line-based channel back to Toki, so only a real int may reach it."""
    if not isinstance(pid, int) or isinstance(pid, bool):
        return False
    with CANONICAL_AGENTS_LOCK:
        agents = list(CANONICAL_AGENTS) if CANONICAL_AGENTS is not None else []
    return any(isinstance(a, dict) and a.get("pid") == pid and a.get("t3") for a in agents)


def current_usage():
    """The last usage Toki published, and whether it is old enough to distrust."""
    with USAGE_LOCK:
        accounts = list(USAGE_SNAPSHOT)
        published = USAGE_SNAPSHOT_AT
    if not published:
        return {"accounts": [], "stale": False, "waiting": True}
    return {
        "accounts": accounts,
        "stale": time.time() - published > CANONICAL_MAX_AGE,
        "waiting": False,
    }


def dedupe_agents(agents):
    """Show a transcript once when several processes resolve to the same session."""
    result = []
    positions = {}
    for agent in agents:
        session = agent.get("session")
        key = (
            (agent.get("provider"), os.path.realpath(session))
            if session
            else (agent.get("provider"), agent.get("pid"))
        )
        previous = positions.get(key)
        if previous is None:
            positions[key] = len(result)
            result.append(agent)
        elif not result[previous].get("tty") and agent.get("tty"):
            result[previous] = agent
    return result


def cwd_of_pid(pid):
    try:  # Linux fast path; absent on macOS
        return os.readlink(f"/proc/{pid}/cwd")
    except OSError:
        pass
    out = shell(["/usr/sbin/lsof", "-a", "-p", str(pid), "-d", "cwd", "-Fn"])
    if not out:
        return None
    for line in out.splitlines():
        if line.startswith("n") and len(line) > 1:
            return line[1:]
    return None


def claude_project_dir(cwd):
    return os.path.join(HOME, ".claude", "projects", claude_project_folder_name(cwd))


# Mirrors Claude Code's own naming: one dash per non-alphanumeric UTF-16 unit, and names over
# 200 units are cut and suffixed with its 32-bit string hash in base 36.
def claude_project_folder_name(cwd):
    encoded = re.sub(r"[^a-zA-Z0-9]", lambda m: "-" * (2 if ord(m.group()) > 0xFFFF else 1), cwd)
    if len(encoded) <= 200:
        return encoded
    units = cwd.encode("utf-16-le")
    value = 0
    for i in range(0, len(units), 2):
        value = (value * 31 + int.from_bytes(units[i:i + 2], "little")) & 0xFFFFFFFF
    value = abs(value - (1 << 32)) if value >> 31 else value
    digits = ""
    while True:
        value, digit = divmod(value, 36)
        digits = "0123456789abcdefghijklmnopqrstuvwxyz"[digit] + digits
        if not value:
            return encoded[:200] + "-" + digits


def newest_claude_session(command, cwd):
    m = re.search(r"--resume\s+(\S+\.jsonl)", command)
    if m and os.path.exists(m.group(1)):
        return m.group(1)
    m = re.search(r"(?:--resume|--session-id|-r)[\s=]+([a-f0-9]{8}-[a-f0-9-]+)", command)
    if m and cwd:
        p = os.path.join(claude_project_dir(cwd), m.group(1) + ".jsonl")
        if os.path.exists(p):
            return p
    if not cwd:
        return None
    d = claude_project_dir(cwd)
    try:
        files = [os.path.join(d, f) for f in os.listdir(d) if f.endswith(".jsonl")]
    except OSError:
        return None
    return max(files, key=os.path.getmtime, default=None)


_NOISE_PREFIXES = ("Caveat: The messages below", "<local-command-stdout>",
                   "<command-message>", "[Request interrupted")
_HARNESS_TAGS = (
    "INSTRUCTIONS",
    "system-reminder",
    "recommended_plugin",
    "recommended_plugins",
    "environment_context",
    "user_instructions",
    "apps_instructions",
    "plugins_instructions",
    "skills_instructions",
)
_HARNESS_BLOCK_RE = re.compile(
    r"<(" + "|".join(map(re.escape, _HARNESS_TAGS)) + r")(?:\s[^>]*)?>.*?</\1\s*>",
    flags=re.I | re.S,
)
_HARNESS_TAG_RE = re.compile(
    r"^\s*</?(?:" + "|".join(map(re.escape, _HARNESS_TAGS)) + r")(?:\s|>)",
    flags=re.I,
)
_HARNESS_HEADING_RE = re.compile(
    r"^\s*#\s+(?:AGENTS|CLAUDE)\.md\s+instructions\b",
    flags=re.I,
)
_USER_REQUEST_RE = re.compile(
    r"^#{1,3}\s+My request for Codex:\s*",
    flags=re.I | re.M,
)


def clean_user_text(text):
    """Strip harness noise from user messages; None means 'do not show'."""
    text = _HARNESS_BLOCK_RE.sub("", text).strip()
    request_marker = _USER_REQUEST_RE.search(text)
    if request_marker:
        text = text[request_marker.end():].strip()
    if not text or _HARNESS_TAG_RE.match(text) or _HARNESS_HEADING_RE.match(text):
        return None
    m = re.match(r"<command-name>(/?\S+)</command-name>", text)
    if m:
        args = re.search(r"<command-args>(.*?)</command-args>", text, re.S)
        arg_str = (" " + args.group(1).strip()) if args and args.group(1).strip() else ""
        name = m.group(1)
        return (name if name.startswith("/") else "/" + name) + arg_str
    m = re.match(r"<bash-input>(.*?)</bash-input>", text, re.S)
    if m:
        return "$ " + m.group(1).strip()
    for prefix in _NOISE_PREFIXES:
        if text.startswith(prefix):
            return None
    return text


def parse_claude_transcript(path, offset=0):
    """Incremental parse from byte offset. Returns (entries, new_offset)."""
    entries = []
    try:
        with open(path, "rb") as f:
            f.seek(offset)
            data = f.read()
    except OSError:
        return [], offset
    end = data.rfind(b"\n")
    if end == -1:
        return [], offset
    consumed = end + 1
    for raw in data[:consumed].split(b"\n"):
        if not raw.strip():
            continue
        try:
            j = json.loads(raw)
        except ValueError:
            continue
        entry_type = j.get("type")
        msg = j.get("message")
        if isinstance(msg, dict):
            content = msg.get("content")
            if entry_type == "user":
                texts = []
                if isinstance(content, str):
                    texts = [content]
                elif isinstance(content, list):
                    for block in content:
                        if block.get("type") == "text":
                            texts.append(block.get("text", ""))
                        elif block.get("type") == "tool_result":
                            # Tool output is unbounded; the UI only needs completion state.
                            entries.append({
                                "role": "resolved",
                                "id": block.get("tool_use_id"),
                                "ts": j.get("timestamp"),
                                "failed": bool(block.get("is_error")),
                            })
                ts = j.get("timestamp")
                for t in texts:
                    cleaned = clean_user_text(t)
                    if cleaned:
                        item = {"role": "user", "text": cleaned}
                        if isinstance(ts, str) and ts:
                            item["ts"] = ts
                        entries.append(item)
            elif entry_type == "assistant" and isinstance(content, list):
                ts = j.get("timestamp")
                for block in content:
                    btype = block.get("type")
                    if btype == "text" and block.get("text", "").strip():
                        item = {"role": "assistant", "text": block["text"]}
                        if isinstance(ts, str) and ts:
                            item["ts"] = ts
                        entries.append(item)
                    elif btype == "tool_use":
                        name = block.get("name", "?")
                        inp = block.get("input") or {}
                        tool_entry = {
                            "role": "tool", "tool": name, "id": block.get("id"),
                            "text": claude_tool_summary(name, inp),
                            "detail": claude_tool_detail(name, inp),
                            "ts": ts,
                            "questions": extract_questions(name, inp),
                        }
                        diff = claude_tool_diff(name, inp)
                        if diff:
                            tool_entry["diff"] = diff
                        params = _format_tool_params(inp, skip=("old_string", "new_string", "content"))
                        if params:
                            tool_entry["params"] = params
                        entries.append(tool_entry)
        if "permissionMode" in j:
            entries.append({"role": "meta", "mode": j["permissionMode"]})
    return entries, offset + consumed


def claude_tool_summary(name, inp):
    for key in ("description", "command", "file_path", "pattern", "prompt", "url"):
        v = inp.get(key)
        if isinstance(v, str) and v.strip():
            return v.strip().splitlines()[0][:160]
    return ""


_TOOL_DETAIL_KEYS = {
    "Bash": ("command",),
    "Read": ("file_path", "offset", "limit"),
    "Edit": ("file_path",),
    "Write": ("file_path",),
    "NotebookEdit": ("notebook_path",),
    "Grep": ("pattern", "path", "glob"),
    "Glob": ("pattern", "path"),
    "WebFetch": ("url",),
    "WebSearch": ("query",),
    "Task": ("subagent_type",),
}


def _clip_diff_text(text):
    if not isinstance(text, str) or not text:
        return ""
    lines = text.splitlines()
    clipped = "\n".join(lines[:MAX_DIFF_LINES])
    if len(clipped) > MAX_DIFF_CHARS:
        clipped = clipped[:MAX_DIFF_CHARS]
    if len(lines) > MAX_DIFF_LINES or len(text) > len(clipped):
        clipped += "\n…"
    return clipped


def claude_tool_diff(name, inp):
    if not isinstance(inp, dict):
        return None
    if name == "Edit":
        path = inp.get("file_path")
        old = inp.get("old_string")
        new = inp.get("new_string")
        if isinstance(path, str) and (isinstance(old, str) or isinstance(new, str)):
            return {
                "path": display_path(path),
                "old": _clip_diff_text(old or ""),
                "new": _clip_diff_text(new or ""),
            }
    elif name == "Write":
        path = inp.get("file_path")
        content = inp.get("content")
        if isinstance(path, str) and isinstance(content, str):
            return {
                "path": display_path(path),
                "old": "",
                "new": _clip_diff_text(content),
            }
    return None


def claude_tool_detail(name, inp):
    if not isinstance(inp, dict):
        return ""
    summary = claude_tool_summary(name, inp)
    parts = []
    for key in _TOOL_DETAIL_KEYS.get(name, ()):
        value = inp.get(key)
        if value in (None, "", []):
            continue
        text = " ".join(str(value).split())
        if text and text != summary:
            parts.append(text)
    return " · ".join(parts)[:240]


def normalize_questions(questions, multi_key):
    """A picker payload as the phone needs it: every question, its header, whether it takes more
    than one answer, and each option's label and description.

    Claude's AskUserQuestion and OpenCode's `question` tool carry the same shape under different
    names -- Claude marks a multi-select with `multiSelect`, OpenCode with `multiple` -- so both
    reach here with the key that means "more than one" for that provider.
    """
    if not isinstance(questions, list) or not questions:
        return None
    out = []
    for q in questions:
        if not isinstance(q, dict):
            continue
        options = []
        for o in q.get("options", []):
            if isinstance(o, dict) and o.get("label"):
                options.append({"label": o.get("label", ""),
                                "description": o.get("description", "") or ""})
            elif isinstance(o, str) and o:
                options.append({"label": o, "description": ""})
        out.append({"question": q.get("question", ""),
                    "header": q.get("header", "") or "",
                    "multi": bool(q.get(multi_key)),
                    "options": options})
    return out or None


def extract_questions(name, inp):
    """AskUserQuestion payload: all questions, each with tappable options."""
    if name != "AskUserQuestion":
        return None
    return normalize_questions(inp.get("questions"), "multiSelect")


def question_attention(qs):
    """An attention payload for a picker. The phone renders every question from `questions`; the
    top-level `prompt`/`options` stay populated from the first for the notification text and any
    client that predates multi-question support."""
    if not qs:
        return {"kind": "question", "prompt": "Agent is waiting on you", "options": [], "questions": []}
    first = qs[0]
    return {"kind": "question", "prompt": first.get("question", ""),
            "options": [o["label"] for o in first.get("options", [])],
            "questions": qs}


def claude_attention(path):
    if not quiet_enough(path):
        return None
    entries, _ = parse_claude_transcript(path, 0)
    pending, order, mode = {}, [], None
    for e in entries:
        if e["role"] == "meta":
            mode = e.get("mode", mode)
        elif e["role"] == "tool":
            pending[e["id"]] = e
            order.append(e["id"])
        elif e["role"] == "resolved":
            pending.pop(e.get("id"), None)
    last = next((pending[i] for i in reversed(order) if i in pending), None)
    if not last:
        return None
    name = last["tool"]
    if name == "AskUserQuestion":
        qs = last.get("questions") or []
        return question_attention(qs)
    if name in ("ExitPlanMode", "EnterPlanMode"):
        return {"kind": "question", "prompt": "Waiting on plan approval", "options": []}
    if mode in ("auto", "bypassPermissions"):
        return None
    if mode == "acceptEdits" and name in AUTO_ACCEPTED_EDITS:
        return None
    att = {"kind": "permission", "prompt": f"Allow {name}?", "options": []}
    summary = last.get("text") or last.get("detail")
    if summary:
        att["detail"] = summary
    if last.get("diff"):
        att["diff"] = last["diff"]
    return att


def quiet_enough(path):
    try:
        return time.time() - os.path.getmtime(path) >= QUIET_PERIOD
    except OSError:
        return False


CODEX_SESSIONS = os.path.join(HOME, ".codex", "sessions")
# Sarvam Code is a Codex fork with the same rollout format under its own home.
SARVAM_SESSIONS = os.path.join(
    os.path.expanduser(os.environ.get("SARVAM_HOME") or os.path.join(HOME, ".sarvam")), "sessions")
_codex_cwd_cache = {}  # path -> cwd (immutable per file)


def codex_recent_files(limit=80, sessions_dir=CODEX_SESSIONS):
    files = []
    for root, _, names in os.walk(sessions_dir):
        for n in names:
            if n.endswith(".jsonl"):
                p = os.path.join(root, n)
                try:
                    files.append((os.path.getmtime(p), p))
                except OSError:
                    pass
    files.sort(reverse=True)
    return [p for _, p in files[:limit]]


def codex_session_cwd(path):
    if path in _codex_cwd_cache:
        return _codex_cwd_cache[path]
    cwd = None
    try:
        with open(path, "r", errors="replace") as f:
            for _ in range(20):
                line = f.readline()
                if not line:
                    break
                try:
                    j = json.loads(line)
                except (ValueError, RecursionError):
                    continue
                if not isinstance(j, dict):
                    continue
                payload = j.get("payload") or {}
                if not isinstance(payload, dict):
                    continue
                if j.get("type") in ("session_meta", "turn_context") and payload.get("cwd"):
                    cwd = payload["cwd"]
                    break
    except OSError:
        pass
    _codex_cwd_cache[path] = cwd
    return cwd


def newest_codex_session(command, cwd, sessions_dir=CODEX_SESSIONS):
    m = re.search(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})", command)
    candidates = codex_recent_files(sessions_dir=sessions_dir)
    if m:
        for p in candidates:
            if m.group(1) in os.path.basename(p):
                return p
    if cwd:
        for p in candidates:
            if codex_session_cwd(p) == cwd:
                return p
    return candidates[0] if candidates else None


def newest_sarvam_session(command, cwd):
    return newest_codex_session(command, cwd, sessions_dir=SARVAM_SESSIONS)


def codex_call_summary(payload):
    name = payload.get("name") or payload.get("type", "tool")
    args = payload.get("arguments")
    if payload.get("type") == "local_shell_call":
        cmd = (payload.get("action") or {}).get("command")
        if isinstance(cmd, list):
            return "shell", " ".join(map(str, cmd))[:160]
    if isinstance(args, str):
        try:
            parsed = json.loads(args)
        except ValueError:
            parsed = None
        if isinstance(parsed, dict):
            cmd = parsed.get("command")
            if isinstance(cmd, list):
                return name, " ".join(map(str, cmd))[:160]
            if isinstance(cmd, str):
                return name, cmd[:160]
            pairs = " ".join(f"{k}={v}" for k, v in parsed.items()
                             if isinstance(v, (str, int, float)))
            if pairs:
                return name, pairs[:160]
        return name, args[:160]
    # Unified-exec calls carry the command text in `input`, not `arguments`.
    text = payload.get("input")
    if isinstance(text, str) and text.strip():
        return name, " ".join(text.split())[:160]
    return name, ""


def sarvam_questions(payload):
    """Sarvam Code's `request_user_input` carries Claude-shaped questions in the call arguments.
    Sarvam has no multi-select -- a question is answered by pressing one option's number, which
    also submits it -- so the multi key asked of normalize_questions is one that never appears."""
    args = payload.get("arguments")
    if not isinstance(args, str):
        return None
    try:
        parsed = json.loads(args)
    except ValueError:
        return None
    if not isinstance(parsed, dict):
        return None
    return normalize_questions(parsed.get("questions"), "multiSelect")


def parse_codex_transcript(path, offset=0):
    entries = []
    try:
        with open(path, "rb") as f:
            f.seek(offset)
            data = f.read()
    except OSError:
        return [], offset
    end = data.rfind(b"\n")
    if end == -1:
        return [], offset
    consumed = end + 1
    for raw in data[:consumed].split(b"\n"):
        if not raw.strip():
            continue
        try:
            j = json.loads(raw)
        except ValueError:
            continue
        jtype = j.get("type")
        payload = j.get("payload") or {}
        if jtype == "turn_context" and payload.get("approval_policy"):
            entries.append({"role": "meta", "mode": payload["approval_policy"]})
        elif jtype == "response_item":
            ptype = payload.get("type")
            if ptype == "message":
                role = payload.get("role")
                ts = j.get("timestamp")
                for block in payload.get("content") or []:
                    text = (block.get("text") or "").strip() if isinstance(block, dict) else ""
                    if not text:
                        continue
                    if role == "user":
                        cleaned = clean_user_text(text)
                        if cleaned:
                            item = {"role": "user", "text": cleaned}
                            if isinstance(ts, str) and ts:
                                item["ts"] = ts
                            entries.append(item)
                    elif role == "assistant":
                        item = {"role": "assistant", "text": text}
                        if isinstance(ts, str) and ts:
                            item["ts"] = ts
                        entries.append(item)
            elif ptype in ("function_call", "local_shell_call", "custom_tool_call"):
                name, summary = codex_call_summary(payload)
                questions = sarvam_questions(payload) if name == "request_user_input" else None
                if questions:
                    # The raw arguments are one JSON blob; the question is the readable part.
                    summary = questions[0].get("question", "")[:160]
                entries.append({"role": "tool", "tool": name,
                                "id": payload.get("call_id") or payload.get("id"),
                                "text": summary, "questions": questions})
            elif ptype in ("function_call_output", "custom_tool_call_output"):
                entries.append({"role": "resolved", "id": payload.get("call_id")})
    return entries, offset + consumed


def newest_fx_session(cwd):
    if not cwd:
        return None
    base = os.path.expanduser("~/.fx/sessions")
    try:
        index = json.load(open(os.path.join(base, "index.json")))
    except Exception:
        return None
    best, best_ts = None, -1
    for s in index.get("sessions", []):
        if s.get("workspace_root") != cwd:
            continue
        ts = s.get("updated_at_ms") or 0
        if ts > best_ts:
            best_ts, best = ts, s.get("id")
    if not best:
        return None
    path = os.path.join(base, best, "events.jsonl")
    return path if os.path.exists(path) else None


AGY_CID_RE = re.compile(
    r"/\.gemini/antigravity-cli/(?:(conversations)|(brain))/([0-9a-fA-F]{8}-[0-9a-fA-F-]{27,36})(?:\.db|/|$)"
)


def parse_agy_conversation_id(lsof_output):
    """Extract an Antigravity process's active conversation UUID from `lsof -nP -Fn` output.

    Prefers an open `conversations/<uuid>.db` handle over `brain/<uuid>` directory handles.
    """
    if not lsof_output:
        return None
    brain_cid = None
    for line in lsof_output.splitlines():
        if not line.startswith("n"):
            continue
        m = AGY_CID_RE.search(line[1:])
        if not m:
            continue
        if m.group(1):
            return m.group(3)
        if brain_cid is None:
            brain_cid = m.group(3)
    return brain_cid


def agy_conversation_id_for_pid(pid):
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
        return None
    out = shell(["/usr/sbin/lsof", "-nP", "-Fn", "-p", str(pid)], timeout=3)
    return parse_agy_conversation_id(out)


def _agy_transcript_for_cid(base, cid):
    if not cid:
        return None
    for name in ("transcript_full.jsonl", "transcript.jsonl"):
        path = os.path.join(base, "brain", cid, ".system_generated", "logs", name)
        if os.path.exists(path):
            return path
    return None


def newest_agy_session(cwd, pid=None):
    base = os.path.expanduser("~/.gemini/antigravity-cli")
    if pid is not None:
        cid = agy_conversation_id_for_pid(pid)
        if cid:
            return _agy_transcript_for_cid(base, cid)
    if not cwd:
        return None
    latest = {}
    try:
        for line in open(os.path.join(base, "history.jsonl")):
            line = line.strip()
            if not line:
                continue
            try:
                e = json.loads(line)
            except ValueError:
                continue
            if e.get("workspace") != cwd:
                continue
            cid, ts = e.get("conversationId"), e.get("timestamp", 0)
            if cid and ts > latest.get(cid, 0):
                latest[cid] = ts
    except OSError:
        return None
    if not latest:
        return None
    cid = max(latest, key=latest.get)
    return _agy_transcript_for_cid(base, cid)


def jsonl_lines(path, offset):
    try:
        with open(path, "rb") as f:
            f.seek(offset)
            data = f.read()
    except OSError:
        return None, offset
    end = data.rfind(b"\n")
    if end == -1:
        return None, offset
    consumed = end + 1
    out = []
    for raw in data[:consumed].split(b"\n"):
        if not raw.strip():
            continue
        try:
            obj = json.loads(raw)
        except (ValueError, RecursionError):
            continue
        if isinstance(obj, dict):
            out.append(obj)
    return out, offset + consumed


def parse_fx_transcript(path, offset=0):
    records, new_offset = jsonl_lines(path, offset)
    if records is None:
        return [], offset
    entries = []
    for j in records:
        if j.get("kind") != "history_turn_committed":
            continue
        turn = (j.get("payload") or {}).get("turn") or {}
        user = turn.get("user") or {}
        cleaned = clean_user_text(user.get("text") or "") if isinstance(user, dict) else ""
        if cleaned:
            entries.append({"role": "user", "text": cleaned})
        for step in ((turn.get("execution") or {}).get("tool_steps") or []):
            if isinstance(step, dict):
                entries.append({"role": "tool", "tool": step.get("name") or "tool",
                                "id": step.get("id"), "text": "", "questions": None})
        assistant = turn.get("assistant")
        if isinstance(assistant, str) and assistant.strip():
            entries.append({"role": "assistant", "text": assistant.strip()})
    return entries, new_offset


USER_REQUEST_RE = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.S)


def _format_tool_params(inp, skip=()):
    if not isinstance(inp, dict):
        return []
    rows = []
    skip_set = set(skip)
    for k, v in inp.items():
        if k in skip_set or v in (None, "", [], {}):
            continue
        if isinstance(v, (dict, list)):
            continue
        val = str(v)
        if len(val) > 600:
            val = val[:600] + "…"
        rows.append([str(k), val])
        if len(rows) >= 8:
            break
    return rows


def agy_tool_summary(name, args):
    if not isinstance(args, dict):
        return ""
    for key in ("toolSummary", "toolAction", "Path", "CommandLine", "query", "Prompt", "Description", "file_path", "command", "pattern", "url"):
        v = args.get(key)
        if isinstance(v, str) and v.strip():
            first = v.strip().splitlines()[0]
            if key in ("Path", "file_path") and first.startswith("/"):
                first = display_path(first)
            return first[:160]
    return ""


def agy_tool_detail(name, args):
    if not isinstance(args, dict):
        return ""
    if name == "run_command" and isinstance(args.get("CommandLine"), str):
        return args["CommandLine"].strip()[:600]
    if name in ("read_file", "edit_file", "write_file") and isinstance(args.get("Path"), str):
        p = display_path(args["Path"])
        start, end = args.get("StartLine"), args.get("EndLine")
        if isinstance(start, int) and isinstance(end, int):
            return f"{p} (L{start}–{end})"
        if isinstance(start, int):
            return f"{p} (from L{start})"
        return p
    if name == "search_web" and isinstance(args.get("query"), str):
        return args["query"].strip()[:300]
    return ""


def agy_tool_diff(name, args):
    if not isinstance(args, dict):
        return None
    if name == "edit_file":
        path = args.get("Path")
        old, new = args.get("Target"), args.get("Replacement")
        if isinstance(path, str) and (isinstance(old, str) or isinstance(new, str)):
            return {
                "path": display_path(path),
                "old": _clip_diff_text(old or ""),
                "new": _clip_diff_text(new or ""),
            }
    elif name == "write_file":
        path = args.get("Path")
        content = args.get("Content")
        if isinstance(path, str) and isinstance(content, str):
            return {
                "path": display_path(path),
                "old": "",
                "new": _clip_diff_text(content),
            }
    return None


def parse_agy_transcript(path, offset=0):
    records, new_offset = jsonl_lines(path, offset)
    if records is None:
        return [], offset
    entries = []
    for j in records:
        jtype = j.get("type")
        ts = j.get("created_at") if isinstance(j.get("created_at"), str) else None
        if jtype == "USER_INPUT":
            content = j.get("content")
            if isinstance(content, str):
                m = USER_REQUEST_RE.search(content)
                cleaned = clean_user_text((m.group(1) if m else content).strip())
                if cleaned:
                    item = {"role": "user", "text": cleaned}
                    if ts:
                        item["ts"] = ts
                    entries.append(item)
        elif jtype == "PLANNER_RESPONSE":
            content = j.get("content")
            if isinstance(content, str) and content.strip():
                item = {"role": "assistant", "text": content.strip()}
                if ts:
                    item["ts"] = ts
                entries.append(item)
        for call in (j.get("tool_calls") or []):
            if isinstance(call, dict):
                name = call.get("name") or "tool"
                args = call.get("args") or {}
                summary = agy_tool_summary(name, args)
                detail = agy_tool_detail(name, args)
                diff = agy_tool_diff(name, args)
                params = _format_tool_params(
                    args,
                    skip=("WaitMsBeforeAsync", "NotificationTimeoutSeconds", "Target", "Replacement", "Content", "ArtifactMetadata"),
                )
                tool_entry = {
                    "role": "tool", "tool": name,
                    "id": call.get("id") or call.get("tool_call_id"),
                    "text": summary,
                    "detail": detail,
                    "questions": None,
                }
                if ts:
                    tool_entry["ts"] = ts
                if params:
                    tool_entry["params"] = params
                if diff:
                    tool_entry["diff"] = diff
                entries.append(tool_entry)
    return entries, new_offset


TRANSCRIPT_PARSERS = {
    "claude": parse_claude_transcript,
    "codex": parse_codex_transcript,
    "sarvam": parse_codex_transcript,
    "fx": parse_fx_transcript,
    "antigravity": parse_agy_transcript,
}


# Read-only tools (view_file, grep_search, find_by_name) run without asking, so only these leave the
# transcript resting on a proposal antigravity is blocked on.
AGY_APPROVAL_TOOLS = ("run_command",)
AGY_QUESTION_TOOL = "ask_question"
AGY_BLOCKING_TOOLS = AGY_APPROVAL_TOOLS + (AGY_QUESTION_TOOL,)


def agy_attention(path):
    """Antigravity writes the tool call it wants to run, then blocks for approval, so a pending
    permission is the final record: a model proposal (PLANNER_RESPONSE) holding a blocking call
    with nothing appended after it. Answering appends the call's result, moving the tail past the
    call and clearing this. A blocking call is either an approval-gated command or an ask_question
    picker; the latter carries the questions to show instead of an approve/reject.

    This does not fire for an auto-approved command that is merely executing. The instant such a
    command starts, Antigravity appends a "running as a background task" record (verified against a
    live session), and then more planner output, so the tail is no longer a lone call. A trailing
    blocking call therefore means the agent is waiting on the human, not running a command."""
    if not quiet_enough(path):
        return None
    records, _ = jsonl_lines(path, 0)
    last = records[-1] if records else None
    if not isinstance(last, dict) or last.get("type") != "PLANNER_RESPONSE":
        return None
    calls = last.get("tool_calls") or []
    pending = next((c for c in reversed(calls)
                    if isinstance(c, dict) and c.get("name") in AGY_BLOCKING_TOOLS), None)
    if not pending:
        return None
    args = pending.get("args") if isinstance(pending.get("args"), dict) else {}
    if pending.get("name") == AGY_QUESTION_TOOL:
        qs = normalize_questions(args.get("questions"), "is_multi_select")
        return question_attention(qs) if qs else None
    label = (args.get("toolSummary") or args.get("toolAction")
             or args.get("CommandLine") or pending.get("name"))
    return {"kind": "permission", "prompt": f"Allow: {label}?", "options": []}


def codex_attention(path):
    if not quiet_enough(path):
        return None
    entries, _ = parse_codex_transcript(path, 0)
    pending, order, policy = {}, [], None
    for e in entries:
        if e["role"] == "meta":
            policy = e.get("mode", policy)
        elif e["role"] == "tool":
            # `wait` polls a running unified-exec cell for up to its yield_time_ms, so an
            # unresolved wait means the command is still running, not that it needs approval.
            if e["tool"] == "wait":
                continue
            pending[e["id"]] = e
            order.append(e["id"])
        elif e["role"] == "resolved":
            pending.pop(e.get("id"), None)
    last = next((pending[i] for i in reversed(order) if i in pending), None)
    if not last:
        return None
    # A question is not an approval: the policy only auto-answers approvals, so Sarvam's
    # request_user_input blocks the turn under `never` just the same.
    if last.get("questions"):
        return question_attention(last["questions"])
    if policy == "never":
        return None
    label = last["text"] or last["tool"]
    return {"kind": "permission", "prompt": f"Approve: {label}?", "options": []}


_title_cache = {}  # path -> (mtime, title)


OPENCODE_DB = os.path.join(
    os.environ.get("OPENCODE_DATA_DIR") or os.path.join(HOME, ".local", "share", "opencode"),
    "opencode.db",
)


ZED_DB_ROOTS = (
    os.path.join(HOME, "Library", "Application Support", "Zed", "db"),
    os.path.join(HOME, ".local", "share", "zed", "db"),
)

# Zed's threads sidebar, newest first. `main_worktree_paths` and `folder_paths` are newline-joined
# path lists and sqlite3 separates rows by newline too, so the first path is cut out in SQL rather
# than splitting a row that would already have been mangled.
ZED_THREAD_QUERY = """
SELECT agent_id, title, updated_at,
       CASE WHEN instr(paths, char(10)) > 0 THEN substr(paths, 1, instr(paths, char(10)) - 1) ELSE paths END
FROM (SELECT ifnull(agent_id, '') AS agent_id,
             replace(replace(ifnull(nullif(title_override, ''), ifnull(title, '')), char(10), ' '), char(13), ' ') AS title,
             ifnull(updated_at, '') AS updated_at,
             ifnull(nullif(main_worktree_paths, ''), ifnull(folder_paths, '')) AS paths
      FROM sidebar_threads
      WHERE ifnull(archived, 0) = 0
      ORDER BY updated_at DESC
      LIMIT 40);
"""

# title_override and main_worktree_paths arrived in later Zed migrations; an install that has not
# run them answers the query above with an error rather than rows.
ZED_THREAD_QUERY_LEGACY = """
SELECT agent_id, title, updated_at,
       CASE WHEN instr(paths, char(10)) > 0 THEN substr(paths, 1, instr(paths, char(10)) - 1) ELSE paths END
FROM (SELECT ifnull(agent_id, '') AS agent_id,
             replace(replace(ifnull(title, ''), char(10), ' '), char(13), ' ') AS title,
             ifnull(updated_at, '') AS updated_at,
             ifnull(folder_paths, '') AS paths
      FROM sidebar_threads
      ORDER BY updated_at DESC
      LIMIT 40);
"""


def zed_databases():
    """One database per Zed release channel, and several channels can be installed at once."""
    found = []
    for root in ZED_DB_ROOTS:
        try:
            channels = sorted(os.listdir(root))
        except OSError:
            continue
        for channel in channels:
            path = os.path.join(root, channel, "db.sqlite")
            if os.path.exists(path):
                found.append(path)
    return found


def zed_threads():
    """Zed's own record of every agent thread: the only place a Zed session names itself."""
    rows = []
    for db in zed_databases():
        out = shell(["/usr/bin/sqlite3", "-readonly", "-separator", "\x1f", db, ZED_THREAD_QUERY])
        if out is None:
            out = shell(["/usr/bin/sqlite3", "-readonly", "-separator", "\x1f", db,
                         ZED_THREAD_QUERY_LEGACY])
        for line in (out or "").splitlines():
            fields = line.split("\x1f")
            if len(fields) != 4:
                continue
            directory = fields[3].strip()
            rows.append({
                "agent": fields[0].strip(),
                "title": fields[1].strip(),
                "updated": fields[2].strip(),
                "cwd": directory if directory.startswith("/") else None,
            })
    rows.sort(key=lambda row: row["updated"], reverse=True)
    return rows


def zed_thread_title(cwd):
    """Zed hands an ACP server the worktree as its working directory and tells it nothing else, so
    the folder is the only link back to the conversation the user is looking at."""
    if not cwd:
        return None
    target = os.path.realpath(cwd)
    for row in zed_threads():
        if row["cwd"] and os.path.realpath(row["cwd"]) == target:
            return row["title"] or (row["agent"] or None)
    return None


def opencode_query(sql, params=()):
    if not os.path.exists(OPENCODE_DB):
        return []
    try:
        con = sqlite3.connect(f"file:{OPENCODE_DB}?mode=ro", uri=True, timeout=1)
        try:
            return con.execute(sql, params).fetchall()
        finally:
            con.close()
    except sqlite3.Error:
        return []


def newest_opencode_session(command, cwd):
    if not cwd:
        return None
    rows = opencode_query("SELECT id FROM session WHERE directory=? ORDER BY time_updated DESC LIMIT 1", (cwd,))
    return rows[0][0] if rows else None


def opencode_session_ts(session_id):
    rows = opencode_query("SELECT time_updated FROM session WHERE id=?", (session_id,))
    return rows[0][0] / 1000 if rows and rows[0][0] else 0.0


def opencode_title(session_id):
    rows = opencode_query("SELECT title FROM session WHERE id=?", (session_id,))
    return rows[0][0] if rows and rows[0][0] else None


def opencode_questions(pdata):
    """The questions a running `question` tool is waiting on, from its stored call arguments."""
    try:
        data = json.loads(pdata)
    except (ValueError, TypeError):
        return None
    inp = (data.get("state") or {}).get("input") or {}
    return normalize_questions(inp.get("questions"), "multiple")


def opencode_attention(session_id):
    rows = opencode_query(
        "SELECT json_extract(data,'$.tool'), time_updated, data FROM part "
        "WHERE session_id=? AND json_extract(data,'$.state.status')='running' "
        "ORDER BY time_updated DESC LIMIT 1",
        (session_id,),
    )
    if not rows:
        return None
    tool, ts, pdata = rows[0]
    if not ts or time.time() - ts / 1000 < QUIET_PERIOD:
        return None
    # OpenCode's picker matches Claude's question shape and can be answered from the phone.
    if tool == "question":
        qs = opencode_questions(pdata)
        if qs:
            return question_attention(qs)
    return {"kind": "permission", "prompt": f"Allow {tool}?" if tool else "OpenCode is waiting on you", "options": []}


def _claude_model(j):
    if j.get("type") != "assistant":
        return None
    msg = j.get("message")
    model = msg.get("model") if isinstance(msg, dict) else None
    if not isinstance(model, str) or not model or model == "<synthetic>":
        return None
    return model


def _agy_model(j):
    if j.get("type") != "PLANNER_RESPONSE":
        return None
    model = j.get("model")
    return model if isinstance(model, str) and model else None


def _codex_model(j):
    return (j.get("payload") or {}).get("model") if j.get("type") == "turn_context" else None


def _fx_model(j):
    """fx records the model on session_started and on each usage checkpoint, both under a `model`
    key nested in the payload; walk the record for the last one so a mid-session switch is caught."""
    if j.get("kind") not in ("session_started", "usage_checkpointed"):
        return None
    found, stack = None, [j.get("payload")]
    while stack:
        o = stack.pop()
        if isinstance(o, dict):
            for k, v in o.items():
                if k == "model" and isinstance(v, str):
                    found = v
                elif isinstance(v, (dict, list)):
                    stack.append(v)
        elif isinstance(o, list):
            stack.extend(o)
    return found


AGY_MODEL_RE = re.compile(r"gemini-[0-9]+(?:\.[0-9]+)*(?:-[a-z]+)*", re.I)


def agy_model(session_path):
    """Antigravity records the active model on each PLANNER_RESPONSE in its transcript. Fall back
    to the newest gen_metadata blob in its per-conversation db when the transcript has none yet,
    taking the last model match because the blob header lists subagent tier defaults (e.g.
    flash_lite) ahead of the active model."""
    from_transcript = jsonl_model(session_path, _agy_model)
    if from_transcript:
        return from_transcript
    parts = session_path.split(os.sep)
    try:
        cid = parts[parts.index("brain") + 1]
    except (ValueError, IndexError):
        return None
    db = os.path.join(HOME, ".gemini", "antigravity-cli", "conversations", cid + ".db")
    if not os.path.exists(db):
        return None
    try:
        con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=1)
        try:
            row = con.execute("SELECT data FROM gen_metadata ORDER BY idx DESC LIMIT 1").fetchone()
        finally:
            con.close()
    except (sqlite3.Error, OSError, ValueError):
        return None
    if not row or row[0] is None:
        return None
    raw = row[0]
    if isinstance(raw, str):
        blob = raw
    elif isinstance(raw, (bytes, bytearray, memoryview)):
        blob = bytes(raw).decode("utf-8", "replace")
    else:
        return None
    matches = AGY_MODEL_RE.findall(blob)
    return matches[-1] if matches else None


def opencode_model(session_id):
    rows = opencode_query("SELECT model FROM session WHERE id=?", (session_id,))
    raw = rows[0][0] if rows and rows[0][0] else None
    if not raw:
        return None
    # OpenCode stores the model as a JSON object ({"id","providerID","variant"}); show its id.
    try:
        obj = json.loads(raw)
    except (ValueError, TypeError):
        return raw
    return obj.get("id") or obj.get("model") or raw if isinstance(obj, dict) else raw


JSONL_MODEL_EXTRACTORS = {"claude": _claude_model, "codex": _codex_model, "sarvam": _codex_model, "fx": _fx_model}
# path -> (offset, model): the model as of the bytes read so far, so each poll parses only what was
# appended since the last one rather than re-reading a growing session in full.
_model_stream = {}


def jsonl_model(path, extract):
    """The current model in a jsonl session, read incrementally. The model line can sit anywhere --
    far behind the tail in a long session -- so a bounded tail scan would miss it, but re-reading the
    whole file every poll would not; this keeps the last value and consumes only the new bytes."""
    try:
        size = os.path.getsize(path)
    except OSError:
        _model_stream.pop(path, None)
        return None
    prev = _model_stream.get(path)
    # A shorter file than last time means the session was replaced; start over.
    offset, model = prev if prev and prev[0] <= size else (0, None)
    records, new_offset = jsonl_lines(path, offset)
    for j in (records or []):
        v = extract(j)
        if v:
            model = v
    _model_stream[path] = (new_offset if records is not None else offset, model)
    if len(_model_stream) > 128:
        _model_stream.pop(next(iter(_model_stream)))
    return model


def model_of(agent):
    """The model an agent is currently running, or None when it cannot be read for that provider."""
    provider, session = agent.get("provider"), agent.get("session")
    if not session:
        return None
    if provider == "antigravity":
        return agy_model(session)
    if provider == "opencode":
        return opencode_model(session)
    extract = JSONL_MODEL_EXTRACTORS.get(provider)
    return jsonl_model(session, extract) if extract else None


def opencode_tool_summary(tool, inp):
    if not isinstance(inp, dict):
        return ""
    for key in ("filePath", "path", "command", "pattern", "query", "description"):
        value = inp.get(key)
        if value:
            return str(value).replace("\n", " ")[:120]
    return ""


def opencode_entries(session_id):
    rows = opencode_query(
        "SELECT json_extract(m.data,'$.role'), p.data FROM part p "
        "JOIN message m ON p.message_id = m.id "
        "WHERE p.session_id=? ORDER BY m.time_created, p.time_created, p.id",
        (session_id,),
    )
    entries = []
    for role, pdata in rows:
        try:
            data = json.loads(pdata)
        except (ValueError, TypeError):
            continue
        kind = data.get("type")
        if kind == "text":
            if data.get("synthetic"):
                continue
            text = (data.get("text") or "").strip()
            if text:
                entries.append({"role": "assistant" if role == "assistant" else "user", "text": text})
        elif kind == "tool":
            state = data.get("state") or {}
            tool = data.get("tool", "tool")
            entry = {
                "role": "tool",
                "tool": tool,
                "text": opencode_tool_summary(tool, state.get("input") or {}),
            }
            if tool == "question":
                qs = normalize_questions((state.get("input") or {}).get("questions"), "multiple")
                if qs:
                    entry["questions"] = qs
                    entry["text"] = state.get("title") or opencode_tool_summary(tool, state.get("input") or {})
            entries.append(entry)
    return entries


def agent_recency(agent):
    session = agent.get("session")
    if not session:
        return 0.0
    if agent["provider"] == "opencode":
        return opencode_session_ts(session)
    return os.path.getmtime(session) if os.path.exists(session) else 0.0


_machine_name = None


def machine_name():
    """The Mac's friendly name, so a phone paired to more than one Mac can tell their tabs apart.

    ComputerName is what the user set in System Settings; fall back to the network node name, minus
    the .local that would otherwise clutter a browser tab title. Resolved once -- it does not change
    under a running server.
    """
    global _machine_name
    if _machine_name is None:
        name = shell(["/usr/sbin/scutil", "--get", "ComputerName"])
        if not name:
            try:
                name = os.uname().nodename
            except OSError:
                name = ""
        name = (name or "").strip().splitlines()[0].strip() if name else ""
        if name.endswith(".local"):
            name = name[:-len(".local")]
        _machine_name = name or "Mac"
    return _machine_name


def display_path(cwd):
    """The agent's folder written the way you'd write it: ~/Git/toki, not /Users/you/Git/toki."""
    if not cwd:
        return ""
    home = HOME.rstrip("/")
    if not home:
        return cwd
    if cwd == home:
        return "~"
    if cwd.startswith(home + "/"):
        return "~" + cwd[len(home):]
    return cwd


def chat_title(provider, path, cwd):
    fallback = os.path.basename(cwd) if cwd else provider
    if provider == "zed":
        return zed_thread_title(cwd) or fallback
    if provider == "opencode":
        raw_title = opencode_title(path) if path else None
        return (clean_user_text(raw_title) if raw_title else None) or fallback
    if not path:
        return fallback
    try:
        mtime = os.path.getmtime(path)
    except OSError:
        return fallback
    cached = _title_cache.get(path)
    if cached and cached[0] == mtime:
        return cached[1] or fallback
    title = None
    if provider == "claude":
        # The last /rename wins over the last inferred title.
        try:
            with open(path, "r", errors="replace") as f:
                contents = f.read()
        except OSError:
            contents = ""
        custom = re.findall(r'"customTitle"\s*:\s*"([^"]+)"', contents)
        ai = re.findall(r'"aiTitle"\s*:\s*"([^"]+)"', contents)
        candidates = list(reversed(custom)) + list(reversed(ai))
        for candidate in candidates:
            title = clean_user_text(candidate)
            if title:
                break
    if not title:
        parse = TRANSCRIPT_PARSERS.get(provider, parse_codex_transcript)
        entries, _ = parse(path, 0)
        first = next((e["text"] for e in entries if e["role"] == "user"), None)
        if first:
            first = " ".join(first.split())
            title = first[:44] + "…" if len(first) > 45 else first
    _title_cache[path] = (mtime, title)
    if len(_title_cache) > 128:
        _title_cache.pop(next(iter(_title_cache)))
    return title or fallback


TMUX_KEYS = {
    "enter": "Enter", "esc": "Escape", "up": "Up", "down": "Down", "tab": "Tab",
    "ctrl_c": "C-c", "shift_tab": "BTab",
}
ITERM_KEYS = {
    "enter": '(character id 13)', "esc": '(character id 27)',
    "up": '((character id 27) & "[A")', "down": '((character id 27) & "[B")',
    "tab": '(character id 9)',
    "ctrl_c": '(character id 3)',
    "shift_tab": '((character id 27) & "[Z")',
}
GHOSTTY_KEYS = {
    "enter": "enter", "esc": "escape", "up": "arrowUp", "down": "arrowDown", "tab": "tab",
}
GHOSTTY_RAW_KEYS = {
    "ctrl_c": "(character id 3)",
    "shift_tab": '((character id 27) & "[Z")',
}
REX_KEYS = {
    "enter": "enter", "esc": "escape", "up": "up", "down": "down", "tab": "tab",
    "ctrl_c": "ctrl+c", "shift_tab": "shift+tab",
}
ITERM_BUNDLE_ID = "com.googlecode.iterm2"
GHOSTTY_BUNDLE_ID = "com.mitchellh.ghostty"
GHOSTTY_PROCESS_NAME = "Ghostty"
REX_BUNDLE_ID = "com.superlogical.rex"
TERMINAL_BUNDLE_ID = "com.apple.Terminal"
SCRIPTED_TERMINAL_HOSTS = {ITERM_BUNDLE_ID, GHOSTTY_BUNDLE_ID, REX_BUNDLE_ID}
NO_TERMINAL_ROUTE = "no route to tty (not tmux/iTerm/Ghostty/Rex/Terminal?)"


def safe_rex_block(block):
    return bool(re.fullmatch(r"block:[A-Za-z0-9_-]+", block or ""))


def safe_rex_server(server):
    if not isinstance(server, str) or not server or server.startswith("-"):
        return False
    return not any(ch.isspace() or ord(ch) < 32 for ch in server)


def rex_binary():
    candidates = [
        os.path.join(
            HOME, "Library", "Application Support", "com.superlogical.rex",
            "RexServer", "Versions", "Current", "Rex Server.app", "Contents", "MacOS", "rex",
        ),
        "/opt/homebrew/bin/rex",
        "/usr/local/bin/rex",
        os.path.join(HOME, ".local", "bin", "rex"),
        "/usr/bin/rex",
    ]
    for path in candidates:
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return shutil.which("rex")


def rex_base_cmd(rex, server=None):
    cmd = [rex, "--autostart=false"]
    if safe_rex_server(server):
        cmd.extend(["-S", server])
    return cmd


def parse_rex_env(ps_output, command_output=None):
    """Extract REX_BLOCK and optional REX_SERVER strictly from the environment suffix of `ps -ww -E`.

    `command_output` is the matching `ps -ww` argv output without `-E`. When macOS hides a process's
    environment (SIP/hardened runtime), both outputs match and the suffix is empty, preventing
    REX_BLOCK=... inside argv prompt text from being misread as an environment variable.
    """
    if not ps_output or not command_output:
        return None, None
    trimmed_env = ps_output.rstrip("\r\n")
    trimmed_cmd = command_output.rstrip("\r\n")
    if not trimmed_cmd or not trimmed_env.startswith(trimmed_cmd):
        return None, None
    suffix = trimmed_env[len(trimmed_cmd):]
    if not suffix or not suffix[0].isspace():
        return None, None
    block, server = None, None
    for token in reversed(suffix.split()):
        if block is None and token.startswith("REX_BLOCK="):
            candidate = token[len("REX_BLOCK="):]
            if safe_rex_block(candidate):
                block = candidate
        elif server is None and token.startswith("REX_SERVER="):
            candidate = token[len("REX_SERVER="):]
            if safe_rex_server(candidate):
                server = candidate
        if block is not None and server is not None:
            break
    return block, server


def rex_env_for_pid(pid):
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
        return None, None
    cmd_out = shell(["/bin/ps", "-ww", "-p", str(pid), "-o", "command="])
    if not cmd_out:
        return None, None
    env_out = shell(["/bin/ps", "-ww", "-E", "-p", str(pid), "-o", "command="])
    return parse_rex_env(env_out, cmd_out)


def rex_block_for_pids(rex, pids, server=None):
    """Fallback lookup via Rex's own server when `ps -E` cannot read a process's environment."""
    wanted = {p for p in pids if isinstance(p, int) and not isinstance(p, bool) and p > 0}
    if not wanted:
        return None
    base = rex_base_cmd(rex, server)
    ls_out = shell(base + ["ls", "--json"], timeout=5)
    if not ls_out:
        return None
    try:
        sessions = json.loads(ls_out).get("sessions") or []
    except (ValueError, AttributeError):
        return None
    for session in sessions:
        sid = session.get("session_id") if isinstance(session, dict) else None
        if not sid:
            continue
        blocks_out = shell(base + ["block", "ls", "-s", sid, "--json"], timeout=5)
        if not blocks_out:
            continue
        try:
            blocks = json.loads(blocks_out).get("blocks") or []
        except (ValueError, AttributeError):
            continue
        for block in blocks:
            if not isinstance(block, dict) or block.get("creator_name") != "com.superlogical.terminal":
                continue
            bid = block.get("block_id")
            if not safe_rex_block(bid):
                continue
            proc_out = shell(base + ["block", "call", "-s", sid, "-b", bid, "process"], timeout=5)
            if not proc_out:
                continue
            try:
                proc = json.loads(proc_out)
            except ValueError:
                continue
            if not isinstance(proc, dict):
                continue
            found = set()
            for key in ("child", "foreground"):
                entry = proc.get(key)
                if isinstance(entry, dict) and isinstance(entry.get("pid"), int):
                    found.add(entry["pid"])
            for entry in proc.get("ancestors") or []:
                if isinstance(entry, dict) and isinstance(entry.get("pid"), int):
                    found.add(entry["pid"])
            if wanted & found:
                return bid
    return None


def rex_target_for_agent(tty=None, pid=None, rex_block=None, rex_server=None):
    """Resolve (rex_binary, block_id, server) for a Rex-hosted agent, or (None, None, None)."""
    rex = rex_binary()
    if not rex:
        return None, None, None
    safe_server = rex_server if safe_rex_server(rex_server) else None
    if safe_rex_block(rex_block):
        return rex, rex_block, safe_server
    block, server = rex_env_for_pid(pid)
    if block:
        return rex, block, server
    candidate_pids = []
    if isinstance(pid, int) and not isinstance(pid, bool) and pid > 0:
        candidate_pids.append(pid)
    if safe_tty(tty):
        short_tty = tty[5:] if tty.startswith("/dev/") else tty
        out = shell(["/bin/ps", "-t", short_tty, "-o", "pid="])
        for raw_pid in reversed((out or "").split()):
            try:
                candidate_pid = int(raw_pid)
            except ValueError:
                continue
            if candidate_pid not in candidate_pids:
                candidate_pids.append(candidate_pid)
            block, server = rex_env_for_pid(candidate_pid)
            if block:
                return rex, block, server
    block = rex_block_for_pids(rex, candidate_pids, server=safe_server)
    if block:
        return rex, block, safe_server
    return None, None, None


def tmux_binary():
    for tmux in ("/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/opt/local/bin/tmux", "/usr/bin/tmux"):
        if os.path.exists(tmux):
            return tmux
    return None


def tmux_cmd(tmux, socket, *args):
    return [tmux, "-S", socket, *args] if socket else [tmux, *args]


def tmux_pane_for_tty(tty):
    dev = tty if tty.startswith("/dev/") else f"/dev/{tty}"
    for tmux in ("/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"):
        if not os.path.exists(tmux):
            continue
        out = shell([tmux, "list-panes", "-a", "-F", "#{pane_tty}\t#{pane_id}"])
        if not out:
            continue
        for line in out.splitlines():
            cols = line.split("\t")
            if len(cols) == 2 and cols[0] == dev:
                return tmux, cols[1]
    return None, None


def resolve_tmux_route(tty, route=None, tmux_route=None):
    """Return (tmux_bin, socket, pane) from an explicit route, Toki's tmux metadata, or default tmux."""
    if route is not None:
        if len(route) == 3:
            return route
        return route[0], None, route[1]
    if tmux_route:
        tmux = tmux_binary()
        return (tmux, tmux_route["socket"], tmux_route["pane"]) if tmux else (None, tmux_route["socket"], None)
    tmux, pane = tmux_pane_for_tty(tty)
    return tmux, None, pane


def osascript(source):
    return shell(["/usr/bin/osascript", "-e", source], timeout=6) is not None


def safe_tty(tty):
    return bool(re.fullmatch(r"(/dev/)?[a-zA-Z0-9]+", tty or ""))


def agent_is_writable(agent):
    tty = agent.get("tty")
    if not safe_tty(tty):
        return False
    if agent.get("tmux"):
        return tmux_binary() is not None
    host = agent.get("host")
    if host is None or host in SCRIPTED_TERMINAL_HOSTS:
        return True
    return tmux_pane_for_tty(tty)[1] is not None


def initial_transcript_window(entries, limit=60):
    """The first payload: the last `limit` visible messages plus the `resolved` events that
    complete the tool calls among them. A `resolved` follows its `tool`, so keeping everything from
    the oldest shown message onward carries each call's completion; without it, a call that finished
    before the transcript opened stays `running`. `meta` is dropped."""
    visible = [i for i, e in enumerate(entries) if e["role"] in ("user", "assistant", "tool")]
    start = visible[-limit] if len(visible) > limit else 0
    return [e for e in entries[start:] if e["role"] in ("user", "assistant", "tool", "resolved")]


def transcript_id(agent):
    """Identify the transcript an offset belongs to, so a client can tell when it was replaced.

    An offset is a position inside one particular file and means nothing in another. /clear starts
    a fresh session, and the old offset then indexes into the middle of the new transcript. Size
    alone can't catch that: it only shows up as `offset > size` while the new file is still shorter
    than the old offset, and a session that outgrows it between two polls slips through.

    Device and inode name the file itself, so a swap is visible however the two compare in length.
    OpenCode's "session" is an id rather than a path, so it already identifies itself.
    """
    session = agent.get("session") if agent else None
    if not session:
        return ""
    try:
        st = os.stat(session)
    except OSError:
        return session
    return f"{st.st_dev}:{st.st_ino}"


def agent_order(agent):
    """Most recent first, but every agent you can reply to ahead of every one you can't.

    Read-only sessions (Codex desktop and friends) are only there to be watched, so a busy one
    would otherwise sit at the top of the picker -- and be selected by default -- while the agent
    actually waiting on you is further down.
    """
    writable = agent.get("_writable")
    return (agent_is_writable(agent) if writable is None else writable, agent_recency(agent))


def applescript_str(s):
    # AppleScript string literals cannot contain raw newlines; escape backslashes first.
    return '"' + (
        s.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\r\n", "\\n")
        .replace("\n", "\\n")
        .replace("\r", "\\n")
    ) + '"'


def iterm_write(tty, payload_expr):
    dev = tty if tty.startswith("/dev/") else f"/dev/{tty}"
    return osascript(f'''
        if application id "{ITERM_BUNDLE_ID}" is running then
          tell application id "{ITERM_BUNDLE_ID}"
            repeat with w in windows
              repeat with t in tabs of w
                repeat with s in sessions of t
                  if tty of s is "{dev}" then
                    tell s to write text {payload_expr} newline NO
                    return
                  end if
                end repeat
              end repeat
            end repeat
          end tell
        end if
        error "tty not found"''')


def ghostty_write(tty, text=None, key=None):
    """Send text or one named key to the exact Ghostty surface for `tty`."""
    dev = tty if tty.startswith("/dev/") else f"/dev/{tty}"
    if key:
        if key in GHOSTTY_RAW_KEYS:
            operation = f"input text {GHOSTTY_RAW_KEYS[key]} to t"
        else:
            operation = f'send key "{GHOSTTY_KEYS[key]}" to t'
    else:
        operation = f"input text {applescript_str(text)} to t"
    return osascript(f'''
        if application id "{GHOSTTY_BUNDLE_ID}" is running then
          tell application id "{GHOSTTY_BUNDLE_ID}"
            repeat with t in terminals
              if tty of t is "{dev}" then
                {operation}
                return
              end if
            end repeat
          end tell
        end if
        error "tty not found"''')


def osascript_out(source):
    return shell(["/usr/bin/osascript", "-e", source], timeout=6)


def iterm_read(tty):
    dev = tty if tty.startswith("/dev/") else f"/dev/{tty}"
    return osascript_out(f'''
        if application id "{ITERM_BUNDLE_ID}" is running then
          tell application id "{ITERM_BUNDLE_ID}"
            repeat with w in windows
              repeat with t in tabs of w
                repeat with s in sessions of t
                  if tty of s is "{dev}" then
                    return text of s
                  end if
                end repeat
              end repeat
            end repeat
          end tell
        end if
        error "tty not found"''')


def terminal_read(tty):
    dev = tty if tty.startswith("/dev/") else f"/dev/{tty}"
    return osascript_out(f'''
        if application id "{TERMINAL_BUNDLE_ID}" is running then
          tell application id "{TERMINAL_BUNDLE_ID}"
            repeat with w in windows
              repeat with t in tabs of w
                if tty of t is "{dev}" then
                  return contents of t
                end if
              end repeat
            end repeat
          end tell
        end if
        error "tty not found"''')


def ghostty_read(tty):
    """Read Ghostty's AXTextArea after AppleScript selects the exact tty."""
    dev = tty if tty.startswith("/dev/") else f"/dev/{tty}"
    return osascript_out(f'''
        if application id "{GHOSTTY_BUNDLE_ID}" is not running then error "Ghostty not running"
        tell application id "{GHOSTTY_BUNDLE_ID}"
          set matched to false
          repeat with t in terminals
            if tty of t is "{dev}" then
              focus t
              set matched to true
              exit repeat
            end if
          end repeat
          if matched is false then error "tty not found"
        end tell
        delay 0.05
        tell application "System Events"
          tell process "{GHOSTTY_PROCESS_NAME}"
            set focusedElement to value of attribute "AXFocusedUIElement"
            if role of focusedElement is not "AXTextArea" then error "focused surface unavailable"
            return value of attribute "AXValue" of focusedElement
          end tell
        end tell''')


def rex_write(tty, text=None, key=None, target=None, pid=None, rex_block=None, rex_server=None):
    """Send text (via stdin) or one named key to the exact Rex block for an agent."""
    rex, block, server = (
        target if target is not None else rex_target_for_agent(tty=tty, pid=pid, rex_block=rex_block, rex_server=rex_server)
    )
    if not rex or not block:
        return None
    base = rex_base_cmd(rex, server)
    if key:
        return shell(base + ["send-key", "-b", block, REX_KEYS[key]], timeout=6) is not None
    return shell(base + ["send", "-b", block], timeout=6, input_text=text) is not None


def rex_read(tty, target=None, pid=None, rex_block=None, rex_server=None):
    """Capture a Rex terminal block with VT color escapes, without stealing focus."""
    rex, block, server = (
        target if target is not None else rex_target_for_agent(tty=tty, pid=pid, rex_block=rex_block, rex_server=rex_server)
    )
    if not rex or not block:
        return None
    return shell(rex_base_cmd(rex, server) + ["capture", "-b", block, "--trim", "--format=vt"], timeout=6)


ANSI_SGR_RE = re.compile(r"\x1b\[[0-9;]*m")
ANSI_OSC_RE = re.compile(r"\x1b\][\s\S]*?(?:\x07|\x1b\\)")


def trim_screen(text):
    """The tail of a captured screen, bounded by lines and bytes. Trailing blank lines a pane pads
    itself with are dropped so the picker sits at the bottom of the mirror. Color escape codes are
    kept for the phone to render, but ignored when judging whether a trailing line is blank."""
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    lines = text.split("\n")
    while lines and not ANSI_SGR_RE.sub("", ANSI_OSC_RE.sub("", lines[-1])).strip():
        lines.pop()
    if len(lines) > MAX_SCREEN_LINES:
        lines = lines[-MAX_SCREEN_LINES:]
    out = "\n".join(lines)
    if len(out) > MAX_SCREEN_CHARS:
        # Cut on a line boundary so a kept color escape is never split mid-sequence.
        out = out[-MAX_SCREEN_CHARS:]
        nl = out.find("\n")
        out = out[nl + 1:] if nl != -1 else out
    return out


def screen_readers(host):
    if host == ITERM_BUNDLE_ID:
        return (iterm_read,)
    if host == GHOSTTY_BUNDLE_ID:
        return (ghostty_read,)
    if host == REX_BUNDLE_ID:
        return (rex_read,)
    if host == TERMINAL_BUNDLE_ID:
        return (terminal_read,)
    return (iterm_read, ghostty_read, rex_read, terminal_read) if host is None else ()


def capture_screen(tty, route=None, host=None, pid=None, rex_block=None, rex_server=None, rex_target=None, tmux_route=None):
    """The visible terminal text for an agent's tty, or None when no route can read it. Mirrors an
    interactive picker (e.g. /model) on the phone through the same routes send_input writes to:
    tmux, iTerm, Ghostty, Rex, then Terminal. tmux, iTerm, and Terminal report the visible region;
    Ghostty's accessibility value and Rex's scrollback capture are bounded to their recent tail here.

    The tmux and Rex routes keep color escape codes so a picker whose selection is shown only by a
    highlight color -- OpenCode's, for one -- is legible on the phone; the app-scripted routes can
    only read plain text."""
    if not safe_tty(tty):
        return None
    tmux, socket, pane = resolve_tmux_route(tty, route=route, tmux_route=tmux_route)
    if pane:
        out = shell(tmux_cmd(tmux, socket, "capture-pane", "-e", "-p", "-t", pane))
        return trim_screen(out) if out is not None else None
    if tmux_route:
        # Agent is known to live inside tmux; never read the outer terminal surface instead.
        return None
    for reader in screen_readers(host):
        if reader is rex_read:
            out = reader(tty, target=rex_target, pid=pid, rex_block=rex_block, rex_server=rex_server)
        else:
            out = reader(tty)
        if out is not None:
            return trim_screen(out)
    return None


def send_tmux_input(tmux, pane, text, key, raw, socket=None):
    if key:
        return shell(tmux_cmd(tmux, socket, "send-keys", "-t", pane, TMUX_KEYS[key])) is not None
    ok = shell(tmux_cmd(tmux, socket, "send-keys", "-t", pane, "-l", "--", text)) is not None
    if raw:
        return ok
    time.sleep(SUBMIT_DELAY)
    return ok and shell(tmux_cmd(tmux, socket, "send-keys", "-t", pane, "Enter")) is not None


def send_iterm_input(tty, text, key, raw):
    payload = ITERM_KEYS[key] if key else applescript_str(text)
    if not iterm_write(tty, payload):
        return None
    if not key and not raw:
        time.sleep(SUBMIT_DELAY)
        iterm_write(tty, ITERM_KEYS["enter"])
    return True


def send_ghostty_input(tty, text, key, raw):
    if not ghostty_write(tty, text=text, key=key):
        return None
    if key or raw:
        return True
    time.sleep(SUBMIT_DELAY)
    return ghostty_write(tty, key="enter")


def send_rex_input(tty, text, key, raw, target=None, pid=None, rex_block=None, rex_server=None):
    resolved = (
        target if target is not None else rex_target_for_agent(tty=tty, pid=pid, rex_block=rex_block, rex_server=rex_server)
    )
    if not resolved or not resolved[0] or not resolved[1]:
        return None
    ok = rex_write(tty, text=text, key=key, target=resolved)
    if not ok:
        return False
    if key or raw:
        return True
    time.sleep(SUBMIT_DELAY)
    return bool(rex_write(tty, key="enter", target=resolved))


def scripted_input_routes(host):
    # Bare Terminal.app provides no session-addressed keystroke API. Use tmux if
    # it owns the tty, otherwise keep the session read-only.
    if host == ITERM_BUNDLE_ID:
        return ((send_iterm_input, "iterm"),)
    if host == GHOSTTY_BUNDLE_ID:
        return ((send_ghostty_input, "ghostty"),)
    if host == REX_BUNDLE_ID:
        return ((send_rex_input, "rex"),)
    if host is None:
        return (
            (send_iterm_input, "iterm"),
            (send_ghostty_input, "ghostty"),
            (send_rex_input, "rex"),
        )
    return ()


def send_input(tty, text=None, key=None, raw=False, route=None, host=None, pid=None, rex_block=None, rex_server=None, rex_target=None, tmux_route=None):
    """Deliver input to the agent's terminal. Returns (ok, how)."""
    if not safe_tty(tty):
        return False, "unsafe tty"
    tmux, socket, pane = resolve_tmux_route(tty, route=route, tmux_route=tmux_route)
    if pane:
        if socket:
            return send_tmux_input(tmux, pane, text, key, raw, socket=socket), "tmux"
        return send_tmux_input(tmux, pane, text, key, raw), "tmux"
    if tmux_route:
        # Agent is known to live inside tmux; never deliver input to the outer terminal block.
        return False, NO_TERMINAL_ROUTE
    for writer, name in scripted_input_routes(host):
        if writer is send_rex_input:
            result = writer(tty, text, key, raw, target=rex_target, pid=pid, rex_block=rex_block, rex_server=rex_server)
        else:
            result = writer(tty, text, key, raw)
        if result is not None:
            return result, name
    return False, NO_TERMINAL_ROUTE


LAUNCHABLE_PROVIDERS = (
    {"id": "claude", "label": "Claude Code", "binaries": ("claude",), "supportsModel": True,
     "directModelSwitch": True, "defaultModels": ("sonnet", "opus", "haiku")},
    {"id": "codex", "label": "Codex", "binaries": ("codex",), "supportsModel": True,
     "directModelSwitch": False, "defaultModels": ("gpt-5.4", "o3", "codex-mini")},
    {"id": "opencode", "label": "OpenCode", "binaries": ("opencode",), "supportsModel": False,
     "directModelSwitch": False, "defaultModels": ()},
    {"id": "antigravity", "label": "Antigravity", "binaries": ("agy",), "supportsModel": True,
     "directModelSwitch": False, "defaultModels": ()},
    {"id": "sarvam", "label": "Sarvam Code", "binaries": ("sarvam-code",), "supportsModel": False,
     "directModelSwitch": False, "defaultModels": ()},
    {"id": "fx", "label": "fx", "binaries": ("fx",), "supportsModel": False,
     "directModelSwitch": False, "defaultModels": ()},
)
LAUNCHABLE_PROVIDER_MAP = {p["id"]: p for p in LAUNCHABLE_PROVIDERS}

EXTRA_BIN_DIRS = (
    os.path.join(HOME, ".local", "bin"),
    os.path.join(HOME, ".opencode", "bin"),
    "/opt/homebrew/bin",
    "/usr/local/bin",
    os.path.join(HOME, ".bun", "bin"),
    os.path.join(HOME, ".npm-global", "bin"),
    os.path.join(HOME, ".cargo", "bin"),
)


def find_provider_binary(provider):
    """Locate an allowlisted provider CLI executable on disk without invoking a shell."""
    spec = LAUNCHABLE_PROVIDER_MAP.get(provider)
    if not spec:
        return None
    for name in spec["binaries"]:
        found = shutil.which(name)
        if found and os.access(found, os.X_OK):
            return found
        for directory in EXTRA_BIN_DIRS:
            candidate = os.path.join(directory, name)
            if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                return candidate
    return None


def git_branch_of(cwd):
    if not cwd or not os.path.isdir(cwd):
        return None
    try:
        out = subprocess.check_output(
            ["git", "rev-parse", "--abbrev-ref", "HEAD"],
            stderr=subprocess.DEVNULL, cwd=cwd, text=True, timeout=2,
        ).strip()
        return out or None
    except Exception:
        return None


AGY_MODELS_LOCK = threading.Lock()
AGY_MODELS_CACHE = {"at": 0.0, "models": [], "fetching": False}
AGY_MODELS_TTL = 600.0
_ANSI_ESC_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def parse_agy_models_output(text):
    """Parse `agy models` stdout (`<model-id>\\t<Name>` or `<model-id>  <Name>`), stripping spinner/ANSI noise."""
    models = []
    if not text:
        return models
    for raw_line in text.splitlines():
        # Spinner frames use carriage returns on the same line; keep the final segment.
        parts = [p for p in raw_line.split("\r") if p.strip()]
        if not parts:
            continue
        clean = _ANSI_ESC_RE.sub("", parts[-1]).strip()
        m = re.match(r"^([a-zA-Z0-9][a-zA-Z0-9._:/@-]{1,127})(?:\t|\s{2,})\S", clean)
        if not m:
            continue
        mid = m.group(1)
        if SAFE_MODEL_RE.fullmatch(mid) and mid not in models:
            models.append(mid)
    return models


def _fetch_agy_models_cli():
    binary = find_provider_binary("antigravity")
    if not binary:
        return []
    out = shell([binary, "models"], timeout=15)
    return parse_agy_models_output(out) if out else []


def warm_agy_models_async():
    """Start a background `agy models` refresh if the cache is stale and no fetch is in flight."""
    now = time.time()
    with AGY_MODELS_LOCK:
        if AGY_MODELS_CACHE["fetching"]:
            return
        if AGY_MODELS_CACHE["models"] and (now - AGY_MODELS_CACHE["at"]) < AGY_MODELS_TTL:
            return
        AGY_MODELS_CACHE["fetching"] = True

    def _run():
        try:
            models = _fetch_agy_models_cli()
            if models:
                with AGY_MODELS_LOCK:
                    AGY_MODELS_CACHE["at"] = time.time()
                    AGY_MODELS_CACHE["models"] = list(models)
        finally:
            with AGY_MODELS_LOCK:
                AGY_MODELS_CACHE["fetching"] = False

    threading.Thread(target=_run, daemon=True).start()


def _agy_models_from_recent_dbs():
    """Offline/instant fallback: inspect recently updated local conversation DBs."""
    models = []
    conv_dir = os.path.join(HOME, ".gemini", "antigravity-cli", "conversations")
    if not os.path.isdir(conv_dir):
        return models
    try:
        dbs = []
        for name in os.listdir(conv_dir):
            if name.endswith(".db"):
                fp = os.path.join(conv_dir, name)
                try:
                    dbs.append((os.path.getmtime(fp), fp))
                except OSError:
                    continue
        dbs.sort(reverse=True)
        for _, db_path in dbs[:8]:
            cid = os.path.splitext(os.path.basename(db_path))[0]
            fake_transcript = os.path.join(
                HOME, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl"
            )
            m = agy_model(fake_transcript)
            if m and m not in models:
                models.append(m)
    except OSError:
        pass
    return models


def discover_agy_models(blocking=False):
    """Return available Antigravity model IDs via cached `agy models`, falling back to recent local DBs.

    Non-blocking by default so HTTP handlers never stall on a multi-second CLI fetch: returns cached
    models (or recent local DB models) immediately while warming the cache in the background.
    """
    now = time.time()
    with AGY_MODELS_LOCK:
        cached = list(AGY_MODELS_CACHE["models"])
        fresh = bool(cached and (now - AGY_MODELS_CACHE["at"]) < AGY_MODELS_TTL)
    if fresh:
        return cached
    if blocking:
        models = _fetch_agy_models_cli()
        if models:
            with AGY_MODELS_LOCK:
                AGY_MODELS_CACHE["at"] = time.time()
                AGY_MODELS_CACHE["models"] = list(models)
            return models
        return cached or _agy_models_from_recent_dbs()
    warm_agy_models_async()
    return cached or _agy_models_from_recent_dbs()


def discover_provider_models(active_agents=None):
    """Collect recently used models per provider on this Mac plus sensible defaults."""
    seen = {p["id"]: [] for p in LAUNCHABLE_PROVIDERS}

    def add(provider, model):
        if provider not in seen or not isinstance(model, str):
            return
        m = model.strip()
        if not m or m == "<synthetic>" or len(m) > 128 or m in seen[provider]:
            return
        if len(seen[provider]) < 40:
            seen[provider].append(m)

    for a in active_agents or ():
        add(a.get("provider"), model_of(a))

    # Available Antigravity models (cached `agy models` + recent conversation DB fallback)
    for m in discover_agy_models():
        add("antigravity", m)

    # Recent Codex session models
    for path in codex_recent_files(limit=12):
        add("codex", jsonl_model(path, _codex_model))

    # Recent OpenCode session models
    for (raw,) in opencode_query("SELECT DISTINCT model FROM session WHERE model IS NOT NULL ORDER BY time_updated DESC LIMIT 8"):
        if not raw:
            continue
        try:
            obj = json.loads(raw)
            val = obj.get("id") or obj.get("model") if isinstance(obj, dict) else raw
        except (ValueError, TypeError):
            val = raw
        add("opencode", val)

    # Recent Claude session models
    claude_projects = os.path.join(HOME, ".claude", "projects")
    if os.path.isdir(claude_projects):
        try:
            candidates = []
            for d in os.listdir(claude_projects):
                full = os.path.join(claude_projects, d)
                if not os.path.isdir(full):
                    continue
                try:
                    for f in os.listdir(full):
                        if f.endswith(".jsonl"):
                            fp = os.path.join(full, f)
                            candidates.append((os.path.getmtime(fp), fp))
                except OSError:
                    continue
            candidates.sort(reverse=True)
            for _, fp in candidates[:8]:
                add("claude", jsonl_model(fp, _claude_model))
        except OSError:
            pass

    for p in LAUNCHABLE_PROVIDERS:
        for default_model in p["defaultModels"]:
            add(p["id"], default_model)
    return seen


def discover_launchable_providers(active_agents=None):
    models_by_provider = discover_provider_models(active_agents)
    out = []
    for spec in LAUNCHABLE_PROVIDERS:
        binary = find_provider_binary(spec["id"])
        if not binary:
            continue
        out.append({
            "id": spec["id"],
            "label": spec["label"],
            "supportsModel": spec["supportsModel"],
            "directModelSwitch": spec["directModelSwitch"],
            "models": models_by_provider.get(spec["id"], []),
        })
    return out


def discover_launch_hosts():
    """Return available terminal launch backends ordered by reliability and zero focus-stealing."""
    hosts = []
    if tmux_binary():
        hosts.append({"id": "tmux", "label": "tmux (background)", "background": True})
    if rex_binary():
        hosts.append({"id": "rex", "label": "Rex", "background": True})
    if sys.platform == "darwin":
        if os.path.isdir("/Applications/Ghostty.app"):
            hosts.append({"id": "ghostty", "label": "Ghostty", "background": False})
        if os.path.isdir("/Applications/iTerm.app"):
            hosts.append({"id": "iterm", "label": "iTerm2", "background": False})
        if os.path.isdir("/System/Applications/Utilities/Terminal.app"):
            hosts.append({"id": "terminal", "label": "Terminal", "background": False})
    return hosts


def _claude_session_cwd(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for _ in range(15):
                line = f.readline()
                if not line:
                    break
                try:
                    j = json.loads(line)
                except (ValueError, RecursionError):
                    continue
                if not isinstance(j, dict):
                    continue
                cwd = j.get("cwd")
                if isinstance(cwd, str) and cwd.startswith("/"):
                    return cwd
    except OSError:
        return None
    return None


def discover_recent_projects(active_agents=None, limit=12):
    """Collect deduplicated existing project directories ordered by recency."""
    ordered = []
    seen = set()

    def add(raw_path):
        if not isinstance(raw_path, str) or not raw_path:
            return
        try:
            real = os.path.realpath(os.path.expanduser(raw_path))
        except OSError:
            return
        if real in seen or not os.path.isdir(real):
            return
        seen.add(real)
        ordered.append(real)

    for a in active_agents or ():
        add(a.get("cwd"))

    for path in codex_recent_files(limit=24):
        add(codex_session_cwd(path))
        if len(ordered) >= limit:
            break

    if len(ordered) < limit:
        claude_projects = os.path.join(HOME, ".claude", "projects")
        if os.path.isdir(claude_projects):
            try:
                subdirs = []
                for name in os.listdir(claude_projects):
                    full = os.path.join(claude_projects, name)
                    if os.path.isdir(full):
                        try:
                            subdirs.append((os.path.getmtime(full), full))
                        except OSError:
                            continue
                subdirs.sort(reverse=True)
                for _, full in subdirs[:20]:
                    try:
                        files = [os.path.join(full, f) for f in os.listdir(full) if f.endswith(".jsonl")]
                        if not files:
                            continue
                        newest = max(files, key=os.path.getmtime)
                        add(_claude_session_cwd(newest))
                    except OSError:
                        continue
                    if len(ordered) >= limit:
                        break
            except OSError:
                pass

    if len(ordered) < limit:
        for (directory,) in opencode_query(
            "SELECT DISTINCT directory FROM session WHERE directory IS NOT NULL ORDER BY time_updated DESC LIMIT 12"
        ):
            add(directory)
            if len(ordered) >= limit:
                break

    if not ordered and os.path.isdir(HOME):
        add(HOME)

    projects = []
    for p in ordered[:limit]:
        projects.append({
            "path": p,
            "display": display_path(p),
            "name": os.path.basename(p.rstrip(os.sep)) or p,
            "branch": git_branch_of(p),
        })
    return projects


def list_subdirectories(raw_path, limit=60):
    """Safely browse existing subdirectories on disk for the mobile folder picker."""
    if not isinstance(raw_path, str) or any(ord(c) < 32 for c in raw_path):
        return None
    target = raw_path.strip() or HOME
    try:
        resolved = os.path.realpath(os.path.expanduser(target))
    except OSError:
        return None
    if not os.path.isdir(resolved):
        return None
    dirs = []
    try:
        for entry in sorted(os.scandir(resolved), key=lambda e: e.name.lower()):
            if entry.name.startswith("."):
                continue
            try:
                if entry.is_dir():
                    dirs.append({"name": entry.name, "path": entry.path})
            except OSError:
                continue
            if len(dirs) >= limit:
                break
    except OSError:
        return None
    parent = os.path.dirname(resolved)
    return {
        "current": resolved,
        "display": display_path(resolved),
        "parent": parent if parent != resolved else None,
        "dirs": dirs,
    }


def _login_shell():
    candidate = os.environ.get("SHELL", "/bin/zsh")
    if candidate in ("/bin/zsh", "/bin/bash", "/usr/bin/zsh", "/usr/bin/bash", "/opt/homebrew/bin/zsh", "/opt/homebrew/bin/bash") and os.path.isfile(candidate):
        return candidate
    return "/bin/zsh" if os.path.isfile("/bin/zsh") else "/bin/sh"


def build_provider_command(provider, binary, model=None, prompt=None):
    """Build a strictly structured argv list for launching an interactive CLI session."""
    argv = [binary]
    if model:
        if provider == "claude":
            argv.extend(["--model", model])
        elif provider == "codex":
            argv.extend(["-m", model])
        elif provider == "antigravity":
            argv.extend(["--model", model])
    if prompt:
        if provider in ("claude", "codex"):
            argv.extend(["--", prompt])
        elif provider == "opencode":
            argv.append(f"--prompt={prompt}")
        elif provider == "antigravity":
            argv.append(f"--prompt-interactive={prompt}")
    return argv


def _check_spawn_rate_limit(now=None):
    now = time.time() if now is None else now
    with SPAWN_RATE_LOCK:
        cutoff = now - SPAWN_RATE_WINDOW
        SPAWN_TIMESTAMPS[:] = [t for t in SPAWN_TIMESTAMPS if t > cutoff]
        if len(SPAWN_TIMESTAMPS) >= SPAWN_RATE_LIMIT:
            return False
        SPAWN_TIMESTAMPS.append(now)
        return True


def _register_spawned_agent(entry):
    raw_pid = entry.get("pid")
    bound = {
        "pid": raw_pid if (isinstance(raw_pid, int) and not isinstance(raw_pid, bool) and raw_pid > 0) else None,
        "tty": entry.get("tty"),
        "provider": entry.get("provider"),
        "cwd": entry.get("cwd"),
        "title": entry.get("title") or os.path.basename((entry.get("cwd") or "").rstrip(os.sep)) or entry.get("provider"),
        "model": entry.get("model"),
        "spawned_at": entry.get("spawned_at", time.time()),
        "known_pids": entry.get("known_pids"),
    }
    with SPAWNED_AGENTS_LOCK:
        now = time.time()
        for pid, at in list(SPAWNED_RECENT_PIDS.items()):
            if now - at > 60:
                del SPAWNED_RECENT_PIDS[pid]
        if bound["known_pids"] is not None:
            bound["known_pids"].update(SPAWNED_RECENT_PIDS)
        if bound["pid"] is not None:
            SPAWNED_RECENT_PIDS[bound["pid"]] = now
            for pending in SPAWNED_BOUNDS:
                if pending.get("known_pids") is not None:
                    pending["known_pids"].add(bound["pid"])
            bound["known_pids"] = None
        if bound["pid"] is not None or bound["tty"]:
            SPAWNED_AGENTS.append(entry)
        SPAWNED_BOUNDS.append(bound)


def _session_predates(provider, session, cutoff):
    """True when `session` was created strictly before `cutoff` (epoch seconds).

    Prevents a newly spawned session from temporarily inheriting a pre-existing transcript file
    from the same workspace before the CLI writes its own session file.
    """
    if not session:
        return False
    if provider == "opencode":
        rows = opencode_query("SELECT time_created FROM session WHERE id=?", (session,))
        if not rows or not rows[0][0]:
            return False
        return (rows[0][0] / 1000.0) < cutoff
    try:
        st = os.stat(session)
    except OSError:
        return False
    created = getattr(st, "st_birthtime", None)
    if created is None or created <= 0:
        created = st.st_mtime
    return created < cutoff


def _apply_spawned_session_guards(agents, ps_rows=None, now=None):
    """Strip pre-existing transcripts from newly spawned sessions until their own session exists.

    A bound lives for the lifetime of its spawned process and ends as soon as either the process
    exits or its own post-launch transcript appears.
    """
    now = time.time() if now is None else now
    rows_by_tty = {}
    for r in ps_rows or ():
        if r.get("tty"):
            rows_by_tty.setdefault(r["tty"], []).append(r)
    with SPAWNED_AGENTS_LOCK:
        active_bounds = []
        for pid, at in list(SPAWNED_RECENT_PIDS.items()):
            if now - at > 60:
                del SPAWNED_RECENT_PIDS[pid]
        for b in SPAWNED_BOUNDS:
            pid, tty = b.get("pid"), b.get("tty")
            age = now - b.get("spawned_at", 0)
            if tty and tty in rows_by_tty and (pid is None or not _pid_alive(pid)):
                for r in rows_by_tty[tty]:
                    if r.get("provider") == b.get("provider"):
                        if pid is None or age <= 10.0:
                            b["pid"] = r["pid"]
                            SPAWNED_RECENT_PIDS[r["pid"]] = now
                        break
        protected_pids = {b["pid"] for b in SPAWNED_BOUNDS if b.get("pid") is not None}
        protected_pids.update(SPAWNED_RECENT_PIDS)
        for b in SPAWNED_BOUNDS:
            if b.get("known_pids") is not None:
                b["known_pids"].update(protected_pids)
                if b.get("pid") is not None:
                    b["known_pids"] = None
        for b in sorted(SPAWNED_BOUNDS, key=lambda b: b.get("spawned_at", 0), reverse=True):
            age = now - b.get("spawned_at", 0)
            tty = b.get("tty")
            pid = b.get("pid")
            if pid is None and not tty and b.get("known_pids") is not None and age <= 30.0:
                candidates = [a for a in agents
                              if isinstance(a.get("pid"), int) and not isinstance(a["pid"], bool)
                              and a["pid"] > 0 and a.get("process") is not False
                              and a["pid"] not in protected_pids
                              and a["pid"] not in b["known_pids"]
                              and a.get("provider") == b.get("provider")
                              and a.get("cwd") and os.path.realpath(a["cwd"]) == b.get("cwd")]
                if candidates:
                    candidate = max(candidates, key=lambda a: a["pid"])
                    claimed_pid = candidate["pid"]
                    ambiguous = len(candidates) > 1 or any(
                        other is not b and other.get("pid") is None and not other.get("tty")
                        and other.get("known_pids") is not None
                        and claimed_pid not in other["known_pids"]
                        and other.get("provider") == b.get("provider") and other.get("cwd") == b.get("cwd")
                        for other in SPAWNED_BOUNDS)
                    if len(candidates) > 1:
                        cutoff = b.get("guard_cutoff", b["spawned_at"])
                        candidate_pids = {a["pid"] for a in candidates}
                        for other in SPAWNED_BOUNDS:
                            if (other.get("pid") is None and not other.get("tty")
                                    and other.get("known_pids") is not None
                                    and candidate_pids - other["known_pids"]
                                    and other.get("provider") == b.get("provider") and other.get("cwd") == b.get("cwd")):
                                other["guard_cutoff"] = max(other.get("guard_cutoff", other["spawned_at"]), cutoff)
                                other["ambiguous"] = True
                    ambiguous = ambiguous or b.get("ambiguous", False)
                    protected_pids.add(claimed_pid)
                    SPAWNED_RECENT_PIDS[claimed_pid] = now
                    for pending in SPAWNED_BOUNDS:
                        if pending.get("known_pids") is not None:
                            pending["known_pids"].add(claimed_pid)
                    active_bounds.append(dict(b, pid=claimed_pid, tty=candidate.get("tty"), known_pids=None,
                                              title=(os.path.basename(b["cwd"].rstrip(os.sep)) or b["provider"]) if ambiguous else b["title"],
                                              model=None if ambiguous else b["model"]))
                    continue
            if pid is None:
                if age > 30.0:
                    continue
            elif age > 4.0 and not _pid_alive(pid):
                continue
            active_bounds.append(b)
        SPAWNED_BOUNDS[:] = active_bounds
        bounds_snapshot = list(active_bounds)
    if not bounds_snapshot:
        return agents

    satisfied_ids = set()
    for agent in agents:
        matched = None
        for b in bounds_snapshot:
            if b.get("provider") != agent.get("provider"):
                continue
            bpid = b.get("pid")
            if bpid is not None:
                if agent.get("pid") == bpid:
                    matched = b
                    break
            elif agent.get("tty") and b.get("tty") == agent.get("tty"):
                matched = b
                break
        if not matched:
            continue
        cutoff = matched.get("guard_cutoff", matched.get("spawned_at", 0)) - 2.0
        if agent.get("session"):
            if _session_predates(agent.get("provider"), agent.get("session"), cutoff):
                agent["session"] = None
                agent["title"] = matched.get("title") or agent.get("title")
                if matched.get("model") and not agent.get("_spawned_model"):
                    agent["_spawned_model"] = matched["model"]
            else:
                satisfied_ids.add(id(matched))
                continue
        if not agent.get("session") and (now - matched.get("spawned_at", 0)) < 45.0:
            agent["_starting"] = True
    if satisfied_ids:
        with SPAWNED_AGENTS_LOCK:
            SPAWNED_BOUNDS[:] = [b for b in SPAWNED_BOUNDS if id(b) not in satisfied_ids]
    return agents


def _pid_alive(pid):
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def merge_spawned_agents(agents, ps_rows=None):
    """Include recently spawned agents immediately and suppress recently closed PIDs."""
    now = time.time()
    with CLOSED_PIDS_LOCK:
        for pid, ts in list(CLOSED_PIDS.items()):
            if now - ts > CLOSED_PID_TTL:
                del CLOSED_PIDS[pid]
        closed = set(CLOSED_PIDS.keys())
    if closed:
        agents = [a for a in agents if a.get("pid") not in closed]
    present_pids = {a.get("pid") for a in agents}
    present_ttys = {a.get("tty") for a in agents if a.get("tty")}
    rows_by_tty = {}
    for r in ps_rows or ():
        if r.get("tty"):
            rows_by_tty.setdefault(r["tty"], []).append(r)

    additions = []
    with SPAWNED_AGENTS_LOCK:
        survivors = []
        for entry in SPAWNED_AGENTS:
            age = now - entry.get("spawned_at", 0)
            if age > SPAWNED_AGENT_TTL:
                continue
            tty = entry.get("tty")
            pid = entry.get("pid")
            # Match a real provider process spawned on the same tty if its PID differs from pane_pid.
            if tty and tty in rows_by_tty:
                for r in rows_by_tty[tty]:
                    if r.get("provider") == entry.get("provider"):
                        pid = r["pid"]
                        entry["pid"] = pid
                        break
            if pid in present_pids or (tty and tty in present_ttys):
                continue
            if age > 4.0 and pid and pid > 0 and not _pid_alive(pid):
                continue
            survivors.append(entry)
            agent = {
                "pid": pid,
                "ppid": 0,
                "provider": entry["provider"],
                "tty": tty,
                "cwd": entry["cwd"],
                "command": entry.get("command", ""),
                "title": entry.get("title") or os.path.basename(entry["cwd"].rstrip(os.sep)) or entry["provider"],
                "session": None,
                "host": entry.get("host"),
                "tmux": entry.get("tmux"),
                "rex_block": entry.get("rex_block"),
                "rex_server": entry.get("rex_server"),
                "etime": "00:01",
                "_spawned_model": entry.get("model"),
            }
            if agent["provider"] == "claude":
                agent["session"] = newest_claude_session(agent["command"], agent["cwd"])
            elif agent["provider"] == "codex":
                agent["session"] = newest_codex_session(agent["command"], agent["cwd"])
            elif agent["provider"] == "opencode":
                agent["session"] = newest_opencode_session(agent["command"], agent["cwd"])
            additions.append(agent)
        SPAWNED_AGENTS[:] = survivors
    return _apply_spawned_session_guards(agents + additions, ps_rows=ps_rows, now=now)


TERMINAL_RUNNER_SCRIPT = (
    "import base64,json,os,sys;"
    "d,a=json.loads(base64.b64decode(sys.argv[1]));"
    "os.chdir(d);os.execvp(a[0],a)"
)


def terminal_runner_command(cwd, argv, python=None):
    """A shell command that decodes [cwd, argv] and execs it without shell interpolation.

    `-I` keeps Python from importing a module out of whatever directory Terminal.app happens
    to start in, which would otherwise let a checkout shadow `base64` or `json`.
    """
    py = python or sys.executable or "/usr/bin/python3"
    payload = base64.b64encode(json.dumps([cwd, argv]).encode("utf-8")).decode("ascii")
    return f"exec {shlex.quote(py)} -I -c {shlex.quote(TERMINAL_RUNNER_SCRIPT)} {shlex.quote(payload)}"


def spawn_session(provider, cwd, model=None, prompt=None, host=None):
    """Launch an allowlisted coding agent session in a validated directory.

    Returns (result_dict, error_message, status_code).
    """
    if not isinstance(provider, str) or provider not in LAUNCHABLE_PROVIDER_MAP:
        return None, "unsupported provider", 400
    binary = find_provider_binary(provider)
    if not binary:
        return None, f"{LAUNCHABLE_PROVIDER_MAP[provider]['label']} is not installed on this Mac", 422
    if not isinstance(cwd, str) or not cwd.strip() or any(ord(c) < 32 for c in cwd):
        return None, "invalid directory", 400
    try:
        resolved_cwd = os.path.realpath(os.path.expanduser(cwd.strip()))
    except OSError:
        return None, "invalid directory", 400
    if not os.path.isdir(resolved_cwd):
        return None, "directory does not exist", 400
    if model is not None:
        if not isinstance(model, str):
            return None, "invalid model", 400
        model = model.strip() or None
        if model and not SAFE_MODEL_RE.fullmatch(model):
            return None, "invalid model name", 400
    if prompt is not None:
        if not isinstance(prompt, str) or any(
            (ord(ch) < 32 and ch not in "\n\r\t") or ord(ch) == 127
            for ch in prompt
        ):
            return None, "invalid prompt", 400
        prompt = prompt.strip() or None
        if prompt and len(prompt) > MAX_SEND_CHARS:
            return None, "prompt too long", 413

    hosts = discover_launch_hosts()
    if not hosts:
        return None, "no supported terminal launcher available (install tmux or Rex)", 422
    host_ids = [h["id"] for h in hosts]
    chosen_host = host if isinstance(host, str) and host in host_ids else host_ids[0]

    argv = build_provider_command(provider, binary, model=model, prompt=prompt)
    # Check UTF-8 encoding and byte size before consuming a rate-limit slot (unpaired surrogates
    # would raise UnicodeEncodeError, and multibyte prompts can exceed tmux's imsg byte cap).
    try:
        encoded_bytes = sum(len(arg.encode("utf-8")) + 1 for arg in argv) + len(resolved_cwd.encode("utf-8"))
    except UnicodeEncodeError:
        return None, "invalid UTF-8 encoding in launch parameters", 400
    if chosen_host == "tmux" and encoded_bytes > MAX_TMUX_CMD_BYTES:
        return None, "prompt is too large in UTF-8 bytes for tmux launch", 413

    known_pids = None
    if chosen_host in ("iterm", "terminal", "ghostty", "rex"):
        existing = shell(["/bin/ps", "-axo", "pid="], timeout=3)
        if not existing or not existing.split() or not all(pid.isdigit() for pid in existing.split()):
            return None, "could not read existing processes; try again", 503
        known_pids = {int(pid) for pid in existing.split()}

    if not _check_spawn_rate_limit():
        return None, "too many sessions started recently; wait a moment and try again", 429

    spawned_at = time.time()
    prompt_forwarded = bool(prompt and provider in ("claude", "codex", "opencode", "antigravity"))
    title = (prompt[:44] + "…" if prompt and len(prompt) > 45 else prompt) or os.path.basename(resolved_cwd.rstrip(os.sep)) or provider
    session_tag = f"toki-{provider}-{secrets.token_hex(3)}"

    spawned_pid = None
    spawned_tty = None
    tmux_meta = None
    rex_block = None
    host_bundle = None

    if chosen_host == "tmux":
        tmux = tmux_binary()
        if not tmux:
            return None, "tmux not found", 422
        sh = _login_shell()
        cmd = [
            tmux, "new-session", "-d", "-P",
            "-F", "#{pane_id}\t#{pane_tty}\t#{pane_pid}\t#{socket_path}",
            "-s", session_tag, "-c", resolved_cwd,
            "--", sh, "-ilc", 'exec "$@"', "_", *argv,
        ]
        out = shell(cmd, timeout=8)
        if not out:
            return None, "could not start tmux session", 500
        cols = out.strip().splitlines()[0].split("\t")
        if len(cols) >= 3:
            pane_id = cols[0].strip()
            raw_tty = cols[1].strip()
            spawned_tty = raw_tty.replace("/dev/", "", 1) if raw_tty.startswith("/dev/") else raw_tty
            try:
                spawned_pid = int(cols[2].strip())
            except ValueError:
                spawned_pid = None
            sock = cols[3].strip() if len(cols) >= 4 else ""
            if sock.startswith("/") and re.fullmatch(r"%[0-9]+", pane_id):
                tmux_meta = {"socket": sock, "pane": pane_id}
    elif chosen_host == "rex":
        rex = rex_binary()
        if not rex:
            return None, "Rex not found", 422
        # Prefer `rex run` so the new agent opens as a window in the user's active Rex session
        # (visible in Rex and directly addressable via `-b <block>`). Fall back to `rex new`
        # only when no Rex session exists yet.
        run_cmd = [rex, "run", "-c", resolved_cwd, "--interactive", "--focus=false",
                   "--label", session_tag, "--json", "--", *argv]
        out = shell(run_cmd, timeout=10)
        if not out:
            new_cmd = [rex, "new", session_tag, "-c", resolved_cwd, "--interactive", "--json", "--", *argv]
            out = shell(new_cmd, timeout=10)
        if not out:
            return None, "could not start Rex session", 500
        host_bundle = REX_BUNDLE_ID
        rex_session = None
        try:
            parsed = json.loads(out)
            if isinstance(parsed, dict):
                rex_session = parsed.get("session_id")
                blk = None
                block_ids = parsed.get("block_ids")
                if isinstance(block_ids, list) and block_ids:
                    blk = block_ids[0]
                if not blk:
                    wins = parsed.get("initial_windows")
                    if isinstance(wins, list) and wins and isinstance(wins[0], dict):
                        wblocks = wins[0].get("block_ids")
                        if isinstance(wblocks, list) and wblocks:
                            blk = wblocks[0]
                if not blk:
                    blk = parsed.get("block_id") or parsed.get("block")
                if isinstance(blk, str) and safe_rex_block(blk):
                    rex_block = blk
        except ValueError:
            pass
        if rex_block:
            base = rex_base_cmd(rex)
            call_args = ["block", "call"]
            if isinstance(rex_session, str) and rex_session:
                call_args.extend(["-s", rex_session])
            call_args.extend(["-b", rex_block, "process"])
            for attempt in range(4):
                proc_out = shell(base + call_args, timeout=5)
                if proc_out:
                    try:
                        proc = json.loads(proc_out)
                        if isinstance(proc, dict):
                            for key in ("foreground", "child"):
                                ent = proc.get(key)
                                if isinstance(ent, dict) and isinstance(ent.get("pid"), int) and ent["pid"] > 0:
                                    spawned_pid = ent["pid"]
                                    break
                    except ValueError:
                        pass
                if spawned_pid:
                    break
                if attempt < 3:
                    time.sleep(0.15)
            if spawned_pid:
                tty_out = shell(["/bin/ps", "-p", str(spawned_pid), "-o", "tty="], timeout=3)
                raw_tty = (tty_out or "").strip()
                if raw_tty and raw_tty not in ("??", "?", "-"):
                    spawned_tty = raw_tty.replace("/dev/", "", 1) if raw_tty.startswith("/dev/") else raw_tty
    elif chosen_host == "ghostty":
        sh = _login_shell()
        shell_cmd = shlex.join([sh, "-ilc", 'exec "$@"', "_", *argv])
        # Ghostty 1.3.1's terminal object exposes id/name/working directory, not tty; fall back to
        # id of t so the script succeeds cleanly after creating the tab instead of erroring 500.
        term_out = osascript_out(
            f'tell application id "{GHOSTTY_BUNDLE_ID}"\n'
            f'  set cfg to new surface configuration\n'
            f'  set initial working directory of cfg to {applescript_str(resolved_cwd)}\n'
            f'  set command of cfg to {applescript_str(shell_cmd)}\n'
            f'  if (count of windows) = 0 then\n'
            f'    set w to new window with configuration cfg\n'
            f'    set t to focused terminal of selected tab of w\n'
            f'  else\n'
            f'    set tb to new tab in front window with configuration cfg\n'
            f'    set t to focused terminal of tb\n'
            f'  end if\n'
            f'  try\n'
            f'    return tty of t\n'
            f'  on error\n'
            f'    return id of t\n'
            f'  end try\n'
            f'end tell'
        )
        if term_out is None:
            return None, "could not open Ghostty tab", 500
        host_bundle = GHOSTTY_BUNDLE_ID
        raw_out = term_out.strip()
        if raw_out and safe_tty(raw_out) and (raw_out.startswith("/dev/") or raw_out.startswith("tty")):
            spawned_tty = raw_out.replace("/dev/", "", 1) if raw_out.startswith("/dev/") else raw_out
            ps_out = shell(["/bin/ps", "-t", spawned_tty, "-o", "pid="], timeout=3)
            pids = [int(p) for p in (ps_out or "").split() if p.isdigit()]
            if pids:
                spawned_pid = pids[-1]
    elif chosen_host == "iterm":
        sh = _login_shell()
        # iTerm2 splits profile `command` into argv and applies backslash unescaping on it, so pass
        # [cwd, argv] as pure ASCII base64 (zero backslashes/quotes/escapes) decoded inside the
        # login shell before os.chdir + os.execvp.
        py = sys.executable or "/usr/bin/python3"
        payload = base64.b64encode(json.dumps([resolved_cwd, argv]).encode("utf-8")).decode("ascii")
        runner = (
            f'exec {shlex.quote(py)} -I -c '
            f'{shlex.quote(TERMINAL_RUNNER_SCRIPT)} '
            '"$1"'
        )
        shell_cmd = shlex.join([sh, "-ilc", runner, "_", payload])
        ok = osascript(
            f'tell application id "{ITERM_BUNDLE_ID}"\n'
            f'  if (count of windows) = 0 then\n'
            f'    create window with default profile command {applescript_str(shell_cmd)}\n'
            f'  else\n'
            f'    tell current window to create tab with default profile command {applescript_str(shell_cmd)}\n'
            f'  end if\n'
            f'end tell'
        )
        if not ok:
            return None, "could not open iTerm2 tab", 500
        host_bundle = ITERM_BUNDLE_ID
    elif chosen_host == "terminal":
        # Terminal.app `do script` writes text straight into an interactive PTY, so encode
        # [cwd, argv] as pure ASCII base64 rather than typing raw prompt bytes into the shell.
        shell_cmd = terminal_runner_command(resolved_cwd, argv)
        ok = osascript(
            f'tell application id "{TERMINAL_BUNDLE_ID}"\n'
            f'  do script {applescript_str(shell_cmd)}\n'
            f'end tell'
        )
        if not ok:
            return None, "could not open Terminal window", 500
        host_bundle = TERMINAL_BUNDLE_ID

    if spawned_pid or spawned_tty or known_pids is not None:
        _register_spawned_agent({
            "pid": spawned_pid or -int(secrets.randbelow(899999) + 100000),
            "provider": provider,
            "cwd": resolved_cwd,
            "tty": spawned_tty,
            "host": host_bundle,
            "tmux": tmux_meta,
            "rex_block": rex_block,
            "rex_server": None,
            "title": title,
            "command": " ".join(argv),
            "model": model,
            "spawned_at": spawned_at,
            "known_pids": known_pids,
        })

    print("refresh_agents=1", flush=True)
    return {
        "ok": True,
        "pid": spawned_pid,
        "tty": spawned_tty,
        "provider": provider,
        "cwd": resolved_cwd,
        "display": display_path(resolved_cwd),
        "host": chosen_host,
        "model": model,
        "promptForwarded": prompt_forwarded,
    }, None, 200


HOST_DISPLAY_NAMES = {
    ITERM_BUNDLE_ID: "iTerm",
    GHOSTTY_BUNDLE_ID: "Ghostty",
    REX_BUNDLE_ID: "Rex",
    TERMINAL_BUNDLE_ID: "Terminal",
    "dev.zed.Zed": "Zed",
    "com.t3tools.t3code": "T3 Code",
    "com.microsoft.VSCode": "VS Code",
    "com.microsoft.VSCodeInsiders": "VS Code Insiders",
    "com.todesktop.230313mzl4w4u92": "Cursor",
    "com.github.wez.wezterm": "WezTerm",
    "net.kovidgoyal.kitty": "kitty",
    "org.alacritty": "Alacritty",
    "dev.warp.Warp-Stable": "Warp",
    "com.openai.chat": "ChatGPT",
    "com.openai.codex": "Codex app",
    "com.anthropic.claudefordesktop": "Claude app",
}


def terminal_label(agent):
    """Short human-readable terminal/host label for the mobile session drawer."""
    host_name = agent.get("host_name") or HOST_DISPLAY_NAMES.get(agent.get("host"))
    if agent.get("tmux"):
        return f"tmux · {host_name}" if host_name else "tmux"
    if host_name:
        return host_name
    if agent.get("t3"):
        return "T3 Code"
    if agent.get("rex_block"):
        return "Rex"
    tty = agent.get("tty")
    if safe_tty(tty):
        if tmux_pane_for_tty(tty)[1]:
            return "tmux"
        if rex_env_for_pid(agent.get("pid"))[0]:
            return "Rex"
    return None


def close_identity(pid, provider, command):
    """Opaque digest of the exact process command the user confirmed closing."""
    raw = f"{pid}\0{provider or ''}\0{(command or '').strip()}".encode("utf-8", "replace")
    return hashlib.sha256(raw).hexdigest()[:24]


_CODEX_VALUE_FLAGS = frozenset({
    "-c", "--config",
    "--enable", "--disable",
    "--remote", "--remote-auth-token-env",
    "-i", "--image",
    "-m", "--model",
    "--local-provider",
    "-p", "--profile",
    "-s", "--sandbox",
    "-C", "--cd", "--cwd",
    "--add-dir",
    "-a", "--ask-for-approval", "--approval-mode",
    "--color",
})
_CODEX_SPACED_VALUE_FLAGS = frozenset({
    "-c", "--config",
    "-C", "--cd", "--cwd", "--add-dir",
    "-i", "--image",
    "-p", "--profile",
    "--remote",
})
_CODEX_VARIADIC_FLAGS = frozenset({"-i", "--image"})
_CODEX_BOOL_FLAGS = frozenset({
    "--strict-config",
    "--oss",
    "--approve-for-me",
    "--dangerously-bypass-approvals-and-sandbox",
    "--dangerously-bypass-hook-trust",
    "--worktree",
    "--search",
    "--no-alt-screen",
    "--no-daemon",
    "--full-auto",
    "--yolo",
    "-h", "--help",
    "-V", "--version",
})
_LIBC = None


def _process_argv(pid):
    """Best-effort read of exact OS argv for `pid` to preserve argument boundaries containing spaces."""
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
        return None
    if sys.platform == "darwin":
        global _LIBC
        try:
            if _LIBC is None:
                lib_path = ctypes.util.find_library("c")
                if not lib_path:
                    return None
                _LIBC = ctypes.CDLL(lib_path)
            mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN=1, KERN_PROCARGS2=49
            size = ctypes.c_size_t(0)
            if _LIBC.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0 or size.value < 4:
                return None
            buf = ctypes.create_string_buffer(size.value)
            if _LIBC.sysctl(mib, 3, buf, ctypes.byref(size), None, 0) != 0 or size.value < 4:
                return None
            raw = buf.raw[:size.value]
            argc = struct.unpack("i", raw[:4])[0]
            if argc <= 0 or argc > 4096:
                return None
            rest = raw[4:]
            pos = rest.find(b"\x00")
            if pos == -1:
                return None
            while pos < len(rest) and rest[pos] == 0:
                pos += 1
            args = []
            for _ in range(argc):
                end = rest.find(b"\x00", pos)
                if end == -1:
                    break
                args.append(rest[pos:end].decode("utf-8", "replace"))
                pos = end + 1
            return args or None
        except Exception:
            return None
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            raw = f.read()
        parts = [p.decode("utf-8", "replace") for p in raw.split(b"\x00") if p]
        return parts or None
    except OSError:
        return None


def _matching_process_argv(pid, command):
    """Return exact live argv for `pid` only when it matches `command` (avoids stale/synthetic PIDs)."""
    argv = _process_argv(pid)
    if not argv:
        return None
    cmd = (command or "").strip()
    if cmd and " ".join(argv).strip() != cmd:
        return None
    return argv


def _has_bare_app_server_before_sep(tokens):
    for t in tokens:
        if t == "--":
            return False
        if t.lower() == "app-server":
            return True
    return False


def _ambiguous_codex_value(flag, rest, exact_argv):
    if not _has_bare_app_server_before_sep(rest):
        return False
    if flag in _CODEX_VARIADIC_FLAGS:
        return True
    return not exact_argv and flag in _CODEX_SPACED_VALUE_FLAGS


def _codex_subcommand(parts, exact_argv=False):
    """Return the Codex CLI subcommand (first positional token before `--`), or None."""
    if not parts:
        return None
    exe = os.path.basename(parts[0]).lower()
    if exe == "codex" or exe.startswith("codex-"):
        args = parts[1:]
    elif exe in ("node", "bun"):
        idx = 1
        while idx < len(parts) and parts[idx].startswith("--") and parts[idx] != "--":
            idx += 1
        if idx >= len(parts):
            return None
        script = parts[idx].lower()
        if "/@openai/codex/" not in script and os.path.basename(script) not in ("codex", "codex.js", "codex.mjs", "codex.cjs"):
            return None
        args = parts[idx + 1:]
    elif not exact_argv and parts[0].startswith("/") and not os.path.isfile(parts[0]):
        args = None
        for idx in range(1, len(parts)):
            if parts[idx].startswith("-"):
                break
            base = os.path.basename(parts[idx]).lower()
            if base == "codex" or base.startswith("codex-"):
                args = parts[idx + 1:]
                break
        if args is None:
            return None
    else:
        return None
    i = 0
    while i < len(args):
        tok = args[i]
        if tok == "--":
            return None
        if tok.startswith("-") and tok != "-":
            if "=" in tok:
                flag = tok.partition("=")[0]
                i += 1
                if _ambiguous_codex_value(flag, args[i:], exact_argv):
                    return "app-server"
                continue
            if tok in _CODEX_VALUE_FLAGS:
                i += 2
                if _ambiguous_codex_value(tok, args[i:], exact_argv):
                    return "app-server"
                continue
            if tok in _CODEX_BOOL_FLAGS:
                i += 1
                continue
            if not tok.startswith("--") and len(tok) > 2 and tok[:2] in _CODEX_VALUE_FLAGS:
                i += 1
                if _ambiguous_codex_value(tok[:2], args[i:], exact_argv):
                    return "app-server"
                continue
            i += 1
            if _has_bare_app_server_before_sep(args[i:]):
                return "app-server"
            continue
        return tok.lower()
    return None


def _is_app_managed_backend(command, argv=None):
    """True for shared desktop-app backends (Codex/ChatGPT app-server, Zed external agents).

    Identifies the actual Codex subcommand (using exact `argv` when available, or failing closed on
    ambiguous flattened `ps` flags before `--`), and checks only the executable (or node/bun
    entrypoint) path for `.app/Contents/` or `/zed/external_agents/` so ordinary user arguments
    mentioning those strings never match.
    """
    if argv:
        if _codex_subcommand(argv, exact_argv=True) == "app-server":
            return True
        first_arg = argv[0].lower()
        if ".app/contents/" in first_arg or "/zed/external_agents/" in first_arg:
            return True
        if os.path.basename(first_arg) in ("node", "bun") and len(argv) > 1:
            idx = 1
            while idx < len(argv) and argv[idx].startswith("--") and argv[idx] != "--":
                idx += 1
            if idx < len(argv):
                script = argv[idx].lower()
                if ".app/contents/" in script or "/zed/external_agents/" in script:
                    return True
        return False
    cmd = (command or "").strip()
    if not cmd:
        return False
    parts = cmd.split()
    if _codex_subcommand(parts, exact_argv=False) == "app-server":
        return True
    first = parts[0].lower()
    if ".app/contents/" in first or "/zed/external_agents/" in first:
        return True
    lowered = cmd.lower()
    # Handle macOS executable paths containing spaces (e.g. "Application Support/Zed/external_agents/..."
    # or "/Applications/My App.app/Contents/MacOS/codex") without matching prompt arguments.
    if lowered.startswith("/") and not os.path.isfile(parts[0]):
        for marker in (".app/contents/", "/zed/external_agents/"):
            idx = lowered.find(marker)
            if idx != -1:
                prefix = lowered[:idx]
                if " -" not in prefix and " /" not in prefix:
                    return True
    if os.path.basename(first) in ("node", "bun") and len(parts) > 1:
        rest = lowered[len(first):].lstrip()
        if rest.startswith("/"):
            for marker in (".app/contents/", "/zed/external_agents/"):
                idx = rest.find(marker)
                if idx != -1 and " -" not in rest[:idx] and " /" not in rest[:idx]:
                    return True
    return False


def agent_can_close(agent):
    """True for standalone OS agent processes; false for processless threads and app-managed backends."""
    pid = agent.get("pid")
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
        return False
    if agent.get("process") is False:
        return False
    cmd = agent.get("command")
    if _is_app_managed_backend(cmd, argv=_matching_process_argv(pid, cmd)):
        return False
    return True


def close_session(pid, close_token=None, require_token=False):
    """Safely terminate a standalone agent process and close its pane/block/tab when possible."""
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
        return None, "invalid session id", 400
    if require_token and close_token is None:
        return None, "closeToken required", 400
    if close_token is not None and (not isinstance(close_token, str) or not re.fullmatch(r"[0-9a-f]{24}", close_token)):
        return None, "invalid close token", 400
    agent = next((a for a in discover_agents() if a.get("pid") == pid), None)
    if not agent:
        return None, "agent gone", 410
    if not agent_can_close(agent):
        return None, "this session is managed by its host app and cannot be closed individually", 422

    # Confirm the live process command still matches the exact row the phone confirmed
    # before closing any pane, block, or sending SIGTERM.
    if close_token is not None:
        cmd_out = shell(["/bin/ps", "-p", str(pid), "-o", "command="], timeout=3)
        live_cmd = (cmd_out or "").strip()
        live_argv = _matching_process_argv(pid, live_cmd)
        if not live_cmd or _is_app_managed_backend(live_cmd, argv=live_argv) or provider_of(live_cmd) != agent.get("provider"):
            return None, "agent process already changed or exited", 410
        expected_live = close_identity(pid, agent.get("provider"), live_cmd)
        if not secrets.compare_digest(expected_live, close_token):
            return None, "agent process already changed or exited", 410

    closed = False
    how = "sigterm"
    tty = agent.get("tty")
    explicit_tmux = bool(agent.get("tmux"))

    # 1. Close tmux pane cleanly when agent runs inside tmux.
    tmux, socket, pane = resolve_tmux_route(tty, tmux_route=agent.get("tmux")) if safe_tty(tty) else (None, None, None)
    if tmux and pane:
        if shell(tmux_cmd(tmux, socket, "kill-pane", "-t", pane), timeout=5) is not None:
            closed = True
            how = "tmux"

    # 2. Close Rex block cleanly when agent runs in bare Rex (never when inside an explicit tmux
    #    route, or a failed tmux kill-pane would close the outer Rex terminal with other panes).
    if not closed and not explicit_tmux and (agent.get("host") == REX_BUNDLE_ID or agent.get("rex_block")):
        rex, block, server = rex_target_for_agent(
            tty=tty, pid=pid, rex_block=agent.get("rex_block"), rex_server=agent.get("rex_server")
        )
        if rex and block:
            if shell(rex_base_cmd(rex, server) + ["block", "close", "-b", block], timeout=6) is not None:
                closed = True
                how = "rex"

    # 3. Close Ghostty terminal cleanly when agent runs in bare Ghostty.
    if not closed and not explicit_tmux and agent.get("host") == GHOSTTY_BUNDLE_ID and safe_tty(tty):
        dev = tty if tty.startswith("/dev/") else f"/dev/{tty}"
        ok = osascript(
            f'if application id "{GHOSTTY_BUNDLE_ID}" is running then\n'
            f'  tell application id "{GHOSTTY_BUNDLE_ID}"\n'
            f'    repeat with t in terminals\n'
            f'      if tty of t is "{dev}" then\n'
            f'        close t\n'
            f'        return\n'
            f'      end if\n'
            f'    end repeat\n'
            f'  end tell\n'
            f'end if\n'
            f'error "tty not found"'
        )
        if ok:
            closed = True
            how = "ghostty"

    # 4. Fallback: verify PID still belongs to the same standalone provider before sending SIGTERM.
    if not closed:
        cmd_out = shell(["/bin/ps", "-p", str(pid), "-o", "command="], timeout=3)
        current_cmd = (cmd_out or "").strip()
        current_argv = _matching_process_argv(pid, current_cmd)
        if not current_cmd or _is_app_managed_backend(current_cmd, argv=current_argv) or provider_of(current_cmd) != agent.get("provider"):
            return None, "agent process already changed or exited", 410
        if close_token is not None:
            expected_current = close_identity(pid, agent.get("provider"), current_cmd)
            if not secrets.compare_digest(expected_current, close_token):
                return None, "agent process already changed or exited", 410
        try:
            os.kill(pid, signal.SIGTERM)
            closed = True
            how = "sigterm"
        except ProcessLookupError:
            closed = True
            how = "gone"
        except OSError as exc:
            return None, f"could not stop session: {exc}", 500

    with SPAWNED_AGENTS_LOCK:
        SPAWNED_AGENTS[:] = [e for e in SPAWNED_AGENTS if e.get("pid") != pid]
        SPAWNED_BOUNDS[:] = [b for b in SPAWNED_BOUNDS if b.get("pid") != pid]
    with CLOSED_PIDS_LOCK:
        CLOSED_PIDS[pid] = time.time()
    print("refresh_agents=1", flush=True)
    return {"ok": True, "pid": pid, "how": how}, None, 200


_IGNORE_WALK_DIRS = {".git", "node_modules", ".build", "dist", "build", "__pycache__", ".venv", "venv", ".next", "DerivedData"}


def workspace_files(cwd, query="", limit=20):
    """Return up to `limit` relative workspace paths matching `query` for @file autocomplete."""
    if not cwd or not os.path.isdir(cwd):
        return []
    files = []
    try:
        out = subprocess.check_output(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
            stderr=subprocess.DEVNULL, cwd=cwd, text=True, encoding="utf-8", errors="replace", timeout=3,
        )
        files = [name for name in out.split("\0") if name]
    except Exception:
        base_depth = cwd.rstrip(os.sep).count(os.sep)
        for root_dir, dirs, filenames in os.walk(cwd):
            dirs[:] = [d for d in sorted(dirs) if d not in _IGNORE_WALK_DIRS and not d.startswith(".")]
            depth = root_dir.rstrip(os.sep).count(os.sep) - base_depth
            if depth >= 3:
                dirs[:] = []
            rel_dir = os.path.relpath(root_dir, cwd)
            for fn in sorted(filenames):
                if fn.startswith("."):
                    continue
                files.append(fn if rel_dir == "." else os.path.join(rel_dir, fn))
                if len(files) >= 500:
                    break
            if len(files) >= 500:
                break

    q = (query or "").strip().lower()
    if not q:
        return files[:limit]

    scored = []
    for path in files:
        low = path.lower()
        base = os.path.basename(low)
        if base.startswith(q):
            rank = (0, len(base), len(path))
        elif q in base:
            rank = (1, base.index(q), len(path))
        elif q in low:
            rank = (2, low.index(q), len(path))
        else:
            # Subsequence match (e.g. "appjs" -> "webui/app.js")
            it = iter(low)
            if all(ch in it for ch in q):
                rank = (3, len(path), len(base))
            else:
                continue
        scored.append((rank, path))
    scored.sort(key=lambda item: item[0])
    return [path for _, path in scored[:limit]]


def send_sequence(tty, items, host=None, pid=None, rex_block=None, rex_server=None, tmux_route=None):
    """Deliver an ordered run of keystrokes -- named keys (Enter/Tab/arrows/Esc) and single
    characters typed as-is -- to answer a picker. Stops at the first failure so a half-delivered
    answer does not keep going. Returns (ok, how).

    The delivery route is resolved once for the whole run and handed to every send_input call:
    `tmux list-panes` and Rex block lookup are subprocesses, and without this a long walkthrough
    would rediscover the route on every key -- whichever route it turns out to be.
    """
    if not safe_tty(tty):
        return False, "unsafe tty"
    extra = {}
    if tmux_route:
        route = resolve_tmux_route(tty, tmux_route=tmux_route)
        extra["tmux_route"] = tmux_route
    else:
        route = tmux_pane_for_tty(tty)
        if not route[1] and (host == REX_BUNDLE_ID or rex_block is not None or pid is not None):
            if host in (None, REX_BUNDLE_ID):
                rex_target = rex_target_for_agent(tty=tty, pid=pid, rex_block=rex_block, rex_server=rex_server)
                if rex_target and rex_target[1]:
                    extra["rex_target"] = rex_target
    how = "sequence"
    for i, item in enumerate(items):
        if i:
            time.sleep(SEQ_KEY_DELAY)
        if item in NAMED_KEYS:
            ok, how = send_input(tty, key=item, route=route, host=host, **extra)
        else:
            ok, how = send_input(tty, text=item, raw=True, route=route, host=host, **extra)
        if not ok:
            return False, how
    return True, how


def image_extension(data):
    """The file extension for an image's bytes, or None if they are not a known image type. The
    type is sniffed from the content, never a declared header, so only real images reach disk."""
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "png"
    if data[:3] == b"\xff\xd8\xff":
        return "jpg"
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return "gif"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "webp"
    if data[4:8] == b"ftyp" and data[8:12] in (
        b"heic", b"heix", b"heim", b"heis", b"hevc", b"hevx", b"hevm", b"hevs", b"mif1", b"msf1"
    ):
        return "heic"
    return None


def decode_image_payload(value):
    """The bytes behind an uploaded image field -- a data: URL or a bare base64 string -- or None if
    it is malformed or larger than the image cap. The encoded length is checked before decoding so
    an oversized payload is rejected without being expanded into memory."""
    if not isinstance(value, str) or not value:
        return None
    if value.startswith("data:"):
        if "," not in value:
            return None
        value = value.split(",", 1)[1]
    b64 = value
    if len(b64) > MAX_UPLOAD_BODY_BYTES:
        return None
    try:
        data = base64.b64decode(b64, validate=True)
    except (binascii.Error, ValueError):
        return None
    if not data or len(data) > MAX_IMAGE_BYTES:
        return None
    return data


def prune_uploads(now=None, reserve=0):
    """Keep the uploads folder bounded, by age and by total size. Anything past its TTL goes; then,
    if what remains plus `reserve` (the image about to be written) exceeds the aggregate cap, the
    oldest survivors are evicted until it fits. Run under UPLOAD_LOCK so it stays bounded under the
    concurrent uploads a threaded server allows."""
    now = time.time() if now is None else now
    try:
        names = os.listdir(UPLOAD_DIR)
    except OSError:
        return
    survivors = []
    for name in names:
        path = os.path.join(UPLOAD_DIR, name)
        try:
            st = os.stat(path)
        except OSError:
            continue
        if now - st.st_mtime > UPLOAD_TTL:
            try:
                os.remove(path)
            except OSError:
                pass
        else:
            survivors.append((st.st_mtime, st.st_size, path))
    total = sum(size for _, size, _ in survivors)
    for _, size, path in sorted(survivors):  # oldest first
        if total + reserve <= MAX_UPLOAD_DIR_BYTES:
            break
        try:
            os.remove(path)
            total -= size
        except OSError:
            pass


def save_upload(data):
    """Write validated image bytes to the uploads folder under a generated name and return the
    absolute path, or None if the bytes are not an image or cannot be written. The name is the
    server's own, so nothing a caller sends can escape the folder."""
    ext = image_extension(data)
    if not ext:
        return None
    path = os.path.join(UPLOAD_DIR, f"{int(time.time())}-{secrets.token_hex(6)}.{ext}")
    # Prune and write atomically so concurrent uploads cannot each pass the directory cap.
    with UPLOAD_LOCK:
        try:
            os.makedirs(UPLOAD_DIR, exist_ok=True)
            prune_uploads(reserve=len(data))
            # Create as 0600 immediately; chmod after writing would expose a readable window.
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(data)
        except OSError:
            return None
    return path


def new_pairing_code():
    return f"{secrets.randbelow(1_000_000):06d}"


def device_name(user_agent):
    """A label a person can recognise their own phone by, from the User-Agent.

    This is a convenience for telling two paired devices apart in Toki's list, not an identity: a
    client writes its own User-Agent and can claim anything. What actually distinguishes a session
    is the id minted at pairing, which the device never sees and cannot influence.
    """
    ua = user_agent or ""
    if "iPhone" in ua:
        kind = "iPhone"
    elif "iPad" in ua:
        kind = "iPad"
    elif "Android" in ua:
        kind = "Android device"
    elif "Macintosh" in ua or "Mac OS X" in ua:
        kind = "Mac"
    elif "Windows" in ua:
        kind = "Windows PC"
    elif "Linux" in ua:
        kind = "Linux device"
    else:
        kind = "Device"
    # Order matters: Chrome and Edge both claim Safari, Edge also claims Chrome.
    for token, browser in (("Edg/", "Edge"), ("CriOS", "Chrome"), ("Chrome/", "Chrome"),
                           ("FxiOS", "Firefox"), ("Firefox/", "Firefox"), ("Safari/", "Safari")):
        if token in ua:
            return f"{kind} ({browser})"
    return kind


def parse_forwarded_for(forwarded_for):
    """Parse X-Forwarded-For strictly. Returns (client_ip_or_none, is_valid)."""
    if isinstance(forwarded_for, (list, tuple)):
        values = [v for v in forwarded_for if v is not None]
        if not values:
            return None, True
        if any(not str(v).strip() for v in values):
            return None, False
        raw = ",".join(str(v) for v in values)
    else:
        raw = (forwarded_for or "").strip()
        if not raw:
            return None, True
    hops = []
    for part in raw.split(","):
        token = part.strip()
        if not token or "%" in token:
            return None, False
        try:
            addr = ipaddress.ip_address(token)
        except ValueError:
            return None, False
        if getattr(addr, "ipv4_mapped", None):
            addr = addr.ipv4_mapped
        hops.append(addr)
    for addr in reversed(hops):
        if not addr.is_loopback:
            return str(addr), True
    return str(hops[-1]), True


def client_ip(peer, forwarded_for):
    """The device's address, and whether it is really a proxy standing in for one.

    `tailscale serve` and `cloudflared` both dial us from 127.0.0.1, so the peer address says
    nothing about the phone behind them. They forward the original address instead; trust that
    header only when the peer is loopback, or any caller could spoof its own address and defeat
    the rate limiting keyed on it.
    """
    try:
        direct = ipaddress.ip_address(peer)
    except ValueError:
        return peer, False
    if getattr(direct, "ipv4_mapped", None):
        direct = direct.ipv4_mapped
    if not direct.is_loopback:
        return peer, False
    forwarded, valid = parse_forwarded_for(forwarded_for)
    if not valid or forwarded is None:
        return peer, True
    return forwarded, False


def int_param(q, name, default=0, allow_negative=False):
    """An integer query parameter, or the default when it is missing or malformed.

    Synthetic T3 Code / Zed rows use negative PIDs, so callers that look up an agent pass
    allow_negative=True. Offsets stay non-negative.
    """
    try:
        value = int(q.get(name, [""])[0])
    except (TypeError, ValueError, IndexError):
        return default
    if allow_negative:
        return value
    return value if value >= 0 else default


TOKEN = secrets.token_urlsafe(24)
PAIRING_CODE = new_pairing_code()
PAIRING_CODE_TTL = 2 * 60
HOSTED_ORIGIN = "https://rc.toki.aashutosh.dev"
SESSION_TTL = 12 * 60 * 60
SESSION_TTL_CHOICES = (60 * 60, 12 * 60 * 60, 24 * 60 * 60, 2 * 24 * 60 * 60)
PAIRING_WINDOW = 60
PAIRING_MAX_FAILURES = 5
MAX_BODY_BYTES = 256 * 1024
HEADER_READ_TIMEOUT = 10
# A slow upload must not hold one of the two upload slots indefinitely. The socket timeout
# catches a stalled read; this deadline catches a client that keeps trickling bytes.
BODY_READ_TIMEOUT = 30
# Bound terminal injection independently of the general request-body cap.
MAX_SEND_CHARS = 8_000
# The mirrored picker only needs the tail of what is on screen; keep the payload small.
MAX_SCREEN_LINES = 80
MAX_SCREEN_CHARS = 8_000
# Base64 adds roughly 33%, so the upload-body cap exceeds the decoded-image cap.
MAX_IMAGE_BYTES = 12 * 1024 * 1024
MAX_UPLOAD_BODY_BYTES = 17 * 1024 * 1024
UPLOAD_DIR = os.path.join(HOME, ".toki", "remote-uploads")
UPLOAD_TTL = 24 * 60 * 60
MAX_UPLOAD_DIR_BYTES = 256 * 1024 * 1024
UPLOAD_LOCK = threading.Lock()
# Each upload buffers its body and decoded image; bound concurrent memory use.
UPLOAD_SLOTS = threading.BoundedSemaphore(2)
UPLOAD_SLOT_TIMEOUT = 30
# Pairing is cheap once the code is known, so bound session-table growth.
MAX_SESSIONS = 32
CSP = (
    "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
    # blob: is the attach preview's object URL, which Safari does not treat as 'self'.
    "img-src 'self' data: blob:; connect-src 'self'; worker-src 'self'; manifest-src 'self'; "
    "base-uri 'none'; form-action 'self'; object-src 'none'; frame-ancestors 'none'"
)
SESSIONS = {}
PAIRING_FAILURES = {}
AUTH_LOCK = threading.Lock()

# Some modes require a wildcard bind: Tailscale reaches the port directly while its proxy and
# Cloudflare dial over loopback. Enforce reachability per request. "loopback" forbids relayed
# clients; "tunnel" explicitly permits Cloudflare's relay.
ACCESS_POLICIES = ("loopback", "tunnel", "tailnet", "private", "any")
ACCESS_POLICY = "private"
# Custom-mode Host values; standard local, IP, Tailscale and Cloudflare hosts are implicit.
ALLOWED_HOSTS = set()

TAILNET_NET = ipaddress.ip_network("100.64.0.0/10")
PRIVATE_NETS = (
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
    ipaddress.ip_network("169.254.0.0/16"),
    TAILNET_NET,
)


def peer_allowed(ip, policy=None):
    """Whether a client at this address may reach the API under the given Host setting."""
    policy = ACCESS_POLICY if policy is None else policy
    if policy == "any":
        return True
    try:
        addr = ipaddress.ip_address(ip)
    except ValueError:
        return False
    if getattr(addr, "ipv4_mapped", None):
        addr = addr.ipv4_mapped
    # Both tailscale serve and cloudflared dial from loopback.
    if addr.is_loopback:
        return True
    if policy in ("loopback", "tunnel"):
        return False
    if policy == "tailnet":
        return addr in TAILNET_NET
    return any(addr in net for net in PRIVATE_NETS)


def request_allowed(peer, forwarded_for, policy=None):
    """The peer check, extended through a proxy that dialled us from loopback.

    Accepting every loopback peer is not enough on its own. `tailscale serve` and Tailscale Funnel
    both arrive as 127.0.0.1, but Funnel is fronting the public internet, so a tailnet-only setting
    would have admitted the whole world through it. Any other reverse proxy on this Mac pointed at
    port 8765 does the same. When the proxy tells us who it is relaying for, hold that address to
    the same policy.

    Only from a loopback peer: a direct caller writes its own headers, and believing one would let
    it claim any address it likes. The Cloudflare Tunnel mode is exempt, because fronting a public
    address is the entire point of choosing it; Localhost is not, because "this Mac only" has to
    mean that even when something on this Mac is relaying for someone else.
    """
    policy = ACCESS_POLICY if policy is None else policy
    if not peer_allowed(peer, policy):
        return False
    if policy in ("any", "tunnel"):
        return True
    try:
        direct = ipaddress.ip_address(peer)
    except ValueError:
        return False
    if getattr(direct, "ipv4_mapped", None):
        direct = direct.ipv4_mapped
    if not direct.is_loopback:
        return True
    forwarded, valid = parse_forwarded_for(forwarded_for)
    if not valid:
        return False
    if forwarded is None:
        return True
    return peer_allowed(forwarded, policy)


def split_host(host_header):
    """Hostname from a Host header, minus the port and any brackets around an IPv6 literal."""
    host = (host_header or "").strip()
    if host.startswith("["):
        return host[1:].split("]", 1)[0]
    return host.rsplit(":", 1)[0] if host.count(":") == 1 else host


def host_allowed(host_header, extra=None):
    """Whether this Host is one we are legitimately reachable at.

    A name resolves to whatever its owner says it does, so a page on attacker.example can point
    that name at this Mac and have the browser treat the result as same-origin (DNS rebinding),
    slipping past the origin check below. Answering only to the addresses Toki actually hands out
    closes that: an attacker cannot make a browser send a Host it does not control.
    """
    host = split_host(host_header).lower().rstrip(".")
    if not host:
        return False
    if host in ("localhost", "localhost.localdomain"):
        return True
    try:
        ipaddress.ip_address(host)
        return True
    except ValueError:
        pass
    if host.endswith(".ts.net") or host.endswith(".trycloudflare.com"):
        return True
    return host in (ALLOWED_HOSTS if extra is None else extra)


def _authority_parts(raw, default_port):
    """(host, port) for an authority, with the scheme's default port filled in.

    Comparing text would treat `mac.ts.net` and `mac.ts.net:443` as different even though a
    browser sends the same origin for both. Parsing the port makes the comparison semantic.
    """
    text = (raw or "").strip().lower()
    if not text:
        return None
    has_port = False
    if text.startswith("["):
        end = text.find("]")
        if end == -1:
            return None
        host = text[1:end].rstrip(".")
        rest = text[end + 1:]
        if rest.startswith(":"):
            has_port = True
            port_text = rest[1:]
        elif rest:
            return None
        else:
            port_text = ""
    else:
        host = text
        port_text = ""
        if text.count(":") == 1:
            has_port = True
            host, port_text = text.rsplit(":", 1)
        elif text.count(":") > 1:
            # A bare IPv6 literal is ambiguous in a Host header; require brackets.
            return None
        host = host.rstrip(".")
    if not host:
        return None
    if has_port:
        # `isdigit()` accepts non-ASCII digits that `int()` then rejects, and an
        # unbounded digit string can raise on newer Pythons. Keep this to ASCII and
        # a port-sized length before converting.
        if not port_text.isascii() or not port_text.isdigit() or len(port_text) > 5:
            return None
        port = int(port_text)
        if not 0 < port <= 65535:
            return None
    else:
        port = default_port
    return host, port


def origin_allowed(origin, host_header, expected_scheme=None):
    """Whether a browser at this Origin may make a state-changing call.

    No Origin at all means a non-browser client (curl, a native app), which no website can forge
    on a user's behalf. Everything else must be either the hosted UI or the page we served.
    """
    if not origin:
        return True
    if origin == HOSTED_ORIGIN:
        return True
    try:
        parsed = urlparse(origin)
    except ValueError:
        return False
    scheme = (parsed.scheme or "").lower()
    if scheme not in ("http", "https"):
        return False
    if expected_scheme is not None and scheme != expected_scheme.lower():
        return False
    if parsed.username or parsed.password or parsed.params or parsed.query or parsed.fragment:
        return False
    if parsed.path not in ("", "/"):
        return False
    default_port = 443 if scheme == "https" else 80
    origin_parts = _authority_parts(parsed.netloc, default_port)
    host_parts = _authority_parts(host_header, default_port)
    return origin_parts is not None and origin_parts == host_parts

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
WEBUI_DIR = os.path.join(_SCRIPT_DIR, "webui")
if not os.path.isdir(WEBUI_DIR):
    # `swift run` flattens processed resources beside the script.
    WEBUI_DIR = _SCRIPT_DIR


# Device management stays on Toki's stdin/stdout pipe, outside the phone's HTTP surface.

_last_published = None
# Serialize snapshot-and-print so a timer cannot republish pre-revocation state. Lock order is
# PUBLISH_LOCK then AUTH_LOCK.
PUBLISH_LOCK = threading.Lock()


def device_list():
    now = time.time()
    with AUTH_LOCK:
        for token in [t for t, d in SESSIONS.items() if d["expires"] <= now]:
            del SESSIONS[token]
        return sorted(
            (
                {
                    "id": d["id"],
                    "name": d["name"],
                    "ip": d["ip"],
                    "proxied": d["proxied"],
                    "paired": int(d["paired"]),
                    "seen": int(d["seen"]),
                    "expires": int(d["expires"]),
                }
                for d in SESSIONS.values()
            ),
            key=lambda d: d["paired"],
        )


def publish_devices(force=False):
    """Emit the device list when it has changed, for Toki to display."""
    global _last_published
    with PUBLISH_LOCK:
        payload = json.dumps({"devices": device_list()}, sort_keys=True)
        if payload == _last_published and not force:
            return
        _last_published = payload
        print("devices=" + payload, flush=True)


def revoke_device(device_id):
    """Drop the session with this id. Its next request fails auth and the phone returns to pairing."""
    with AUTH_LOCK:
        for token, entry in list(SESSIONS.items()):
            if entry["id"] == device_id:
                del SESSIONS[token]
                return True
    return False


def watch_devices():
    # Polling changes last-seen and expiry can pass without another event.
    while True:
        time.sleep(5)
        publish_devices()


def rotate_pairing_code():
    global PAIRING_CODE
    while True:
        time.sleep(PAIRING_CODE_TTL)
        with AUTH_LOCK:
            PAIRING_CODE = new_pairing_code()
            code = PAIRING_CODE
        print(f"pairing_code={code}", flush=True)


class RequestReader(io.RawIOBase):
    """Apply one deadline across the request line and all header reads."""

    def __init__(self, connection):
        super().__init__()
        self.connection = connection
        self.deadline = time.monotonic() + HEADER_READ_TIMEOUT

    def readable(self):
        return True

    def readinto(self, buffer):
        if self.deadline is not None:
            remaining = self.deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("request headers timed out")
            self.connection.settimeout(remaining)
        return self.connection.recv_into(buffer)

    def headers_finished(self):
        self.deadline = None
        self.connection.settimeout(BODY_READ_TIMEOUT)


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.rfile.close()
        self.rfile = io.BufferedReader(RequestReader(self.connection))

    def parse_request(self):
        try:
            return super().parse_request()
        finally:
            self.rfile.raw.headers_finished()

    def log_message(self, *a):
        pass

    def _cors(self):
        # CORS varies by request origin, so caches must not reuse another origin's response.
        self.send_header("Vary", "Origin")
        if self.headers.get("Origin") == HOSTED_ORIGIN:
            self.send_header("Access-Control-Allow-Origin", HOSTED_ORIGIN)

    def _secure(self, document=False):
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        if document:
            self.send_header("Content-Security-Policy", CSP)
            self.send_header("X-Frame-Options", "DENY")
            # Connect URLs carry the token; keep them out of browser and edge caches.
            self.send_header("Cache-Control", "no-store")

    def _forwarded_for_values(self):
        get_all = getattr(self.headers, "get_all", None)
        if callable(get_all):
            vals = get_all("X-Forwarded-For")
            return vals if vals else None
        val = self.headers.get("X-Forwarded-For")
        return [val] if val is not None else None

    def _has_proxy_headers(self):
        return any(
            self.headers.get(name) is not None
            for name in ("X-Forwarded-Proto", "X-Forwarded-Host", "Forwarded", "CF-Connecting-IP", "Via")
        )

    def _loopback_peer(self):
        try:
            addr = ipaddress.ip_address(self.client_address[0])
        except ValueError:
            return False
        if getattr(addr, "ipv4_mapped", None):
            addr = addr.ipv4_mapped
        return addr.is_loopback

    def _loopback_host(self):
        host = split_host(self.headers.get("Host")).lower().rstrip(".")
        if not host:
            return False
        if host in ("localhost", "localhost.localdomain"):
            return True
        try:
            addr = ipaddress.ip_address(host)
        except ValueError:
            return False
        if getattr(addr, "ipv4_mapped", None):
            addr = addr.ipv4_mapped
        return addr.is_loopback

    def _gate(self):
        """Reject the request unless the peer and the Host it asked for are both permitted."""
        xff = self._forwarded_for_values()
        if ACCESS_POLICY not in ("any", "tunnel"):
            if xff is not None:
                forwarded, valid = parse_forwarded_for(xff)
                if not valid or forwarded is None:
                    self._json({"error": "not reachable from this network"}, 403)
                    return False
            elif self._has_proxy_headers():
                self._json({"error": "not reachable from this network"}, 403)
                return False
            elif self._loopback_peer() and not self._loopback_host():
                # A loopback peer asking for a remote Host is a proxy that did not identify
                # the client. Direct localhost access still arrives with a loopback Host.
                self._json({"error": "not reachable from this network"}, 403)
                return False
        if not request_allowed(self.client_address[0], xff):
            self._json({"error": "not reachable from this network"}, 403)
            return False
        if not host_allowed(self.headers.get("Host")):
            self._json({"error": "unrecognised host"}, 421)
            return False
        return True

    def _read_body(self, max_bytes=MAX_BODY_BYTES):
        try:
            length = int(self.headers.get("Content-Length", 0))
        except (TypeError, ValueError):
            return None
        if length < 0 or length > max_bytes:
            return None
        deadline = time.monotonic() + BODY_READ_TIMEOUT
        chunks = []
        remaining = length
        # read1() returns after a single raw read; a plain read(n) loops internally until it has
        # n bytes, so the deadline check below would only run once for the whole body.
        read_once = getattr(self.rfile, "read1", None) or self.rfile.read
        try:
            while remaining > 0:
                left = deadline - time.monotonic()
                if left <= 0:
                    return None
                # The socket timeout only measures inactivity, so bound each read by what is
                # left of the deadline as well.
                try:
                    self.connection.settimeout(left)
                    chunk = read_once(min(remaining, 64 * 1024))
                except OSError:
                    return None
                if not chunk:
                    return None
                chunks.append(chunk)
                remaining -= len(chunk)
        finally:
            try:
                self.connection.settimeout(BODY_READ_TIMEOUT)
            except OSError:
                pass
        return b"".join(chunks)

    def _json(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self._secure()
        self._cors()
        self.end_headers()
        self.wfile.write(body)

    def _presented_token(self, q):
        """Session token from the Authorization header, falling back to the query string.

        The header is preferred because a query string is the one part of a request that gets
        written down elsewhere: browser history on the phone, and the request line in any proxy
        log between the two -- including Cloudflare's, on the tunnel path. Query tokens stay
        supported so an opened connect link still authenticates before the app takes over.
        """
        auth = self.headers.get("Authorization", "")
        if auth.startswith("Bearer "):
            return auth[7:].strip()
        return q.get("token", [""])[0]

    def _authed(self, q):
        candidate = self._presented_token(q)
        if not candidate:
            return False
        now = time.time()
        ip, _ = client_ip(self.client_address[0], self._forwarded_for_values())
        with AUTH_LOCK:
            for token in [t for t, d in SESSIONS.items() if d["expires"] <= now]:
                del SESSIONS[token]
            # Compare every live token in constant time rather than exposing dict lookup timing.
            match = next(
                (d for t, d in SESSIONS.items() if secrets.compare_digest(candidate, t)),
                None,
            )
            if match is None:
                return False
            match["seen"] = now
            match["ip"] = ip
            return True

    def _effective_scheme(self):
        try:
            direct = ipaddress.ip_address(self.client_address[0])
        except ValueError:
            return "http"
        if getattr(direct, "ipv4_mapped", None):
            direct = direct.ipv4_mapped
        if direct.is_loopback:
            get_all = getattr(self.headers, "get_all", None)
            raw_protos = get_all("X-Forwarded-Proto") if callable(get_all) else (
                [self.headers.get("X-Forwarded-Proto")] if self.headers.get("X-Forwarded-Proto") is not None else []
            )
            protos = [p.strip().lower() for val in (raw_protos or []) for p in str(val).split(",") if p.strip()]
            if protos:
                last = protos[-1]
                return last if last in ("http", "https") else "invalid"
            host = split_host(self.headers.get("Host")).lower().rstrip(".")
            if host.endswith(".trycloudflare.com"):
                return "https"
        return "http"

    def _pair(self, q):
        if not origin_allowed(
            self.headers.get("Origin"),
            self.headers.get("Host"),
            expected_scheme=self._effective_scheme(),
        ):
            return self._json({"error": "cross-origin request not allowed"}, 403)
        link_token = q.get("token", [""])[0]
        if not secrets.compare_digest(link_token, TOKEN):
            return self._json({"error": "bad link token"}, 403)

        raw = self._read_body()
        if raw is None:
            return self._json({"error": "request too large"}, 413)
        try:
            body = json.loads(raw)
        except ValueError:
            return self._json({"error": "bad json"}, 400)
        if not isinstance(body, dict):
            return self._json({"error": "bad json"}, 400)
        code = str(body.get("code", "")).replace(" ", "")
        client = self.client_address[0]
        now = time.time()

        with AUTH_LOCK:
            # Key failures by direct peer, not a spoofable forwarded address. Proxied phones share
            # a bucket (a limited DoS risk), but attacker-chosen keys would permit unlimited guesses.
            # Prune every expired bucket so unique peers cannot grow the table forever.
            for address in [a for a, tries in PAIRING_FAILURES.items()
                            if not any(t > now - PAIRING_WINDOW for t in tries)]:
                del PAIRING_FAILURES[address]
            recent = [
                attempt for attempt in PAIRING_FAILURES.get(client, [])
                if attempt > now - PAIRING_WINDOW
            ]
            if len(recent) >= PAIRING_MAX_FAILURES:
                PAIRING_FAILURES[client] = recent
                return self._json({"error": "too many attempts; try again shortly"}, 429)
            if not secrets.compare_digest(code, PAIRING_CODE):
                recent.append(now)
                PAIRING_FAILURES[client] = recent
                return self._json({"error": "incorrect verification code"}, 403)

            PAIRING_FAILURES.pop(client, None)
            for token, _ in sorted(SESSIONS.items(), key=lambda item: item[1]["expires"]):
                if len(SESSIONS) < MAX_SESSIONS:
                    break
                del SESSIONS[token]
            session_token = secrets.token_urlsafe(32)
            ip, via_proxy = client_ip(client, self._forwarded_for_values())
            SESSIONS[session_token] = {
                "id": secrets.token_hex(4),
                "name": device_name(self.headers.get("User-Agent")),
                "ip": ip,
                "proxied": via_proxy,
                "paired": now,
                "seen": now,
                "expires": now + SESSION_TTL,
            }
        publish_devices()

        return self._json({"token": session_token, "expiresIn": SESSION_TTL})

    def _static(self, name, ctype):
        try:
            with open(os.path.join(WEBUI_DIR, name), "rb") as f:
                body = f.read()
        except OSError:
            return self._json({"error": "not found"}, 404)
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self._secure(document=True)
        self.end_headers()
        self.wfile.write(body)

    def do_OPTIONS(self):
        if not self._gate():
            return
        url = urlparse(self.path)
        requested_method = self.headers.get("Access-Control-Request-Method")
        if (
            not url.path.startswith("/api/")
            or self.headers.get("Origin") != HOSTED_ORIGIN
            or requested_method not in ("GET", "POST")
        ):
            return self._json({"error": "cross-origin request not allowed"}, 403)

        self.send_response(204)
        self._cors()
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type")
        self.send_header("Access-Control-Max-Age", "600")
        self.end_headers()

    def do_GET(self):
        if not self._gate():
            return
        url = urlparse(self.path)
        q = parse_qs(url.query)
        if url.path in ("/", "/index.html"):
            return self._static("index.html", "text/html; charset=utf-8")
        if url.path == "/app.js":
            return self._static("app.js", "application/javascript; charset=utf-8")
        if url.path == "/markdown.js":
            return self._static("markdown.js", "application/javascript; charset=utf-8")
        if url.path == "/favicon.svg":
            return self._static("favicon.svg", "image/svg+xml")
        if url.path == "/styles.css":
            return self._static("styles.css", "text/css; charset=utf-8")
        if url.path == "/manifest.webmanifest":
            return self._static("manifest.webmanifest", "application/manifest+json")
        if url.path == "/sw.js":
            return self._static("sw.js", "application/javascript; charset=utf-8")
        if url.path == "/jsqr.js":
            return self._static("jsqr.js", "application/javascript; charset=utf-8")
        if url.path in ("/icon-192.png", "/icon-512.png", "/apple-touch-icon.png"):
            return self._static(url.path.lstrip("/"), "image/png")
        if not self._authed(q):
            return self._json({"error": "bad token"}, 403)
        if url.path == "/api/agents":
            result = []
            agents = discover_agents()
            for agent in agents:
                agent["_writable"] = agent_is_writable(agent)
            agents.sort(key=agent_order, reverse=True)
            for a in agents:
                att = None
                if a["session"]:
                    if a["provider"] == "claude":
                        att = claude_attention(a["session"])
                    elif a["provider"] in ("codex", "sarvam"):
                        att = codex_attention(a["session"])
                    elif a["provider"] == "antigravity":
                        att = agy_attention(a["session"])
                    elif a["provider"] == "opencode":
                        att = opencode_attention(a["session"])
                    # fx has no attention parser yet; leave it None rather than misreading it
                    # through opencode's, which expects a session id and not a transcript path.

                branch = None
                worktree = None
                if a["cwd"]:
                    branch_out = shell(
                        ["git", "rev-parse", "--abbrev-ref", "HEAD"],
                        timeout=3, cwd=a["cwd"],
                    )
                    if branch_out:
                        branch = branch_out.strip() or None
                    wt_out = shell(
                        ["git", "rev-parse", "--show-toplevel"],
                        timeout=3, cwd=a["cwd"],
                    )
                    if wt_out:
                        worktree = display_path(wt_out.strip())

                result.append({
                    "pid": a["pid"], "tty": a["tty"], "cwd": a["cwd"],
                    "path": display_path(a["cwd"]),
                    "branch": branch,
                    "worktree": worktree,
                    "provider": a["provider"],
                    "title": a.get("title") or chat_title(a["provider"], a["session"], a["cwd"]),
                    "attention": att,
                    "model": model_of(a) or a.get("_spawned_model"),
                    "writable": a["_writable"],
                    "machine": machine_name(),
                    "t3": a.get("t3"),
                    # Lets newer hosted UIs hide uploads when connected to an older server.
                    "uploads": True,
                    # Signals /api/screen support so older servers do not expose model control.
                    "screen": True,
                    "keys": list(NAMED_KEYS),
                    "files": True,
                    "spawn": True,
                    "terminal": terminal_label(a),
                    "close": agent_can_close(a),
                    "closeToken": close_identity(a["pid"], a["provider"], a.get("command")) if agent_can_close(a) else None,
                    "starting": bool(a.get("_starting")),
                })
            self._json(result)
        elif url.path == "/api/spawn/options":
            active = discover_agents()
            resp = {
                "providers": discover_launchable_providers(active),
                "hosts": discover_launch_hosts(),
                "projects": discover_recent_projects(active),
                "home": HOME,
                "homeDisplay": display_path(HOME),
            }
            dir_param = (q.get("dir") or [""])[0]
            if dir_param:
                listing = list_subdirectories(dir_param)
                if listing is None:
                    return self._json({"error": "directory not found"}, 404)
                resp["browse"] = listing
            self._json(resp)
        elif url.path == "/api/files":
            pid = int_param(q, "pid", allow_negative=True)
            query = (q.get("q") or [""])[0][:120]
            agent = next((a for a in discover_agents() if a["pid"] == pid), None)
            if not agent or not agent.get("cwd"):
                return self._json({"files": []})
            self._json({"files": workspace_files(agent["cwd"], query)})
        elif url.path == "/api/screen":
            pid = int_param(q, "pid", allow_negative=True)
            agent = next((a for a in discover_agents() if a["pid"] == pid), None)
            if not agent:
                return self._json({"error": "agent gone"}, 410)
            if not agent_is_writable(agent):
                return self._json({"error": "This session has no readable terminal route."}, 422)
            text = capture_screen(
                agent["tty"],
                host=agent.get("host"),
                pid=agent.get("pid"),
                rex_block=agent.get("rex_block"),
                rex_server=agent.get("rex_server"),
                tmux_route=agent.get("tmux"),
            )
            if text is None:
                return self._json({"ok": False, "error": NO_TERMINAL_ROUTE})
            self._json({"ok": True, "text": text})
        elif url.path == "/api/usage":
            self._json(current_usage())
        elif url.path == "/api/transcript":
            pid = int_param(q, "pid", allow_negative=True)
            offset = int_param(q, "offset")
            agent = next((a for a in discover_agents() if a["pid"] == pid), None)
            session = transcript_id(agent)
            if not agent or not agent["session"]:
                return self._json({"entries": [], "offset": offset, "session": session})
            if agent["provider"] == "opencode":
                entries = opencode_entries(agent["session"])
                if offset > len(entries):  # session changed under us
                    return self._json({"entries": [], "offset": 0, "reset": True, "session": session})
                shown = initial_transcript_window(entries) if offset == 0 else entries[offset:]
                return self._json({"entries": shown, "offset": len(entries), "session": session})
            try:
                size = os.path.getsize(agent["session"])
            except OSError:
                size = 0
            if offset > size:  # session file rotated/replaced
                return self._json({"entries": [], "offset": 0, "reset": True, "session": session})
            parse = TRANSCRIPT_PARSERS.get(agent["provider"], parse_codex_transcript)
            entries, new_offset = parse(agent["session"], offset)
            if offset == 0:
                entries = initial_transcript_window(entries)
            self._json({"entries": entries, "offset": new_offset, "session": session})
        else:
            self._json({"error": "not found"}, 404)

    def _reset(self):
        """Ask Toki to redeem a banked rate-limit reset. Only an account Toki has published as
        having one is accepted, so a stale or invented id can never spend a credit."""
        raw = self._read_body()
        if raw is None:
            return self._json({"error": "request too large"}, 413)
        try:
            body = json.loads(raw)
        except ValueError:
            return self._json({"error": "bad json"}, 400)
        account_id = body.get("id") if isinstance(body, dict) else None
        if not reset_is_redeemable(account_id):
            return self._json({"error": "no reset available for that account"}, 409)
        print("reset=" + account_id, flush=True)
        self._json({"ok": True})

    def _open(self):
        raw = self._read_body()
        if raw is None:
            return self._json({"error": "request too large"}, 413)
        try:
            body = json.loads(raw)
        except ValueError:
            return self._json({"error": "bad json"}, 400)
        pid = body.get("pid") if isinstance(body, dict) else None
        if not open_is_allowed(pid):
            return self._json({"error": "this session cannot be opened"}, 409)
        print(f"open={pid}", flush=True)
        self._json({"ok": True})

    def _close(self):
        raw = self._read_body()
        if raw is None:
            return self._json({"error": "request too large"}, 413)
        try:
            body = json.loads(raw)
        except ValueError:
            return self._json({"error": "bad json"}, 400)
        if not isinstance(body, dict):
            return self._json({"error": "bad json"}, 400)
        result, err, code = close_session(
            body.get("pid"),
            close_token=body.get("closeToken"),
            require_token=True,
        )
        if err:
            return self._json({"error": err}, code)
        self._json(result, 200)

    def _spawn(self):
        raw = self._read_body()
        if raw is None:
            return self._json({"error": "request too large"}, 413)
        try:
            body = json.loads(raw)
        except ValueError:
            return self._json({"error": "bad json"}, 400)
        if not isinstance(body, dict):
            return self._json({"error": "bad json"}, 400)
        result, err, code = spawn_session(
            provider=body.get("provider"),
            cwd=body.get("cwd"),
            model=body.get("model"),
            prompt=body.get("prompt"),
            host=body.get("host"),
        )
        if err:
            return self._json({"error": err}, code)
        self._json(result, 200)

    def _upload(self):
        """Save an attached image on the Mac and hand its path back, for a reply to reference so the
        agent can read the picture. Only a paired device reaches here, and only bytes that sniff as a
        real image are written. A semaphore bounds how many large bodies are buffered at once."""
        if not UPLOAD_SLOTS.acquire(timeout=UPLOAD_SLOT_TIMEOUT):
            return self._json({"error": "too many uploads in progress"}, 503)
        try:
            return self._upload_locked()
        finally:
            UPLOAD_SLOTS.release()

    def _upload_locked(self):
        raw = self._read_body(MAX_UPLOAD_BODY_BYTES)
        if raw is None:
            return self._json({"error": "image too large"}, 413)
        try:
            body = json.loads(raw)
        except ValueError:
            return self._json({"error": "bad json"}, 400)
        if not isinstance(body, dict):
            return self._json({"error": "bad json"}, 400)
        data = decode_image_payload(body.get("image"))
        if data is None or not image_extension(data):
            return self._json({"error": "not a supported image, or too large"}, 415)
        path = save_upload(data)
        if not path:
            return self._json({"error": "could not save image"}, 500)
        self._json({"path": path}, 200)

    def do_POST(self):
        if not self._gate():
            return
        url = urlparse(self.path)
        q = parse_qs(url.query)
        if url.path == "/api/pair":
            return self._pair(q)
        if not self._authed(q):
            return self._json({"error": "bad token"}, 403)
        if url.path not in ("/api/send", "/api/upload", "/api/reset", "/api/open", "/api/spawn", "/api/close"):
            return self._json({"error": "not found"}, 404)
        # Simple POSTs skip CORS preflight; still bind state changes to an allowed origin.
        if not origin_allowed(
            self.headers.get("Origin"),
            self.headers.get("Host"),
            expected_scheme=self._effective_scheme(),
        ):
            return self._json({"error": "cross-origin request not allowed"}, 403)
        if url.path == "/api/upload":
            return self._upload()
        if url.path == "/api/reset":
            return self._reset()
        if url.path == "/api/open":
            return self._open()
        if url.path == "/api/spawn":
            return self._spawn()
        if url.path == "/api/close":
            return self._close()
        raw = self._read_body()
        if raw is None:
            return self._json({"error": "request too large"}, 413)
        try:
            body = json.loads(raw)
        except ValueError:
            return self._json({"error": "bad json"}, 400)
        if not isinstance(body, dict):
            return self._json({"error": "bad json"}, 400)
        # Validate before discovery shells out to ps and lsof.
        key = body.get("key")
        text = body.get("text")
        keys = body.get("keys")
        if key not in (None,) + NAMED_KEYS:
            return self._json({"error": "unknown key"}, 400)
        if keys is not None:
            if key is not None or text is not None or body.get("raw") is not None:
                return self._json({"error": "keys cannot be combined with key/text/raw"}, 400)
            if not isinstance(keys, list) or not keys or len(keys) > MAX_SEQ_KEYS:
                return self._json({"error": "bad key sequence"}, 400)
            if not all(isinstance(k, str) and (k in NAMED_KEYS or len(k) == 1) for k in keys):
                return self._json({"error": "bad key in sequence"}, 400)
        elif not key and not (isinstance(text, str) and text):
            return self._json({"error": "nothing to send"}, 400)
        if isinstance(text, str) and len(text) > MAX_SEND_CHARS:
            return self._json({"error": "message too long"}, 413)
        agent = next((a for a in discover_agents() if a["pid"] == body.get("pid")), None)
        if not agent:
            return self._json({"error": "agent gone"}, 410)
        if not agent_is_writable(agent):
            return self._json({"error": "This session has no writable terminal route."}, 422)
        if keys is not None:
            ok, how = send_sequence(
                agent["tty"],
                keys,
                host=agent.get("host"),
                pid=agent.get("pid"),
                rex_block=agent.get("rex_block"),
                rex_server=agent.get("rex_server"),
                tmux_route=agent.get("tmux"),
            )
        else:
            raw = bool(body.get("raw")) and text is not None and len(text) == 1
            ok, how = send_input(
                agent["tty"],
                text=text,
                key=key,
                raw=raw,
                host=agent.get("host"),
                pid=agent.get("pid"),
                rex_block=agent.get("rex_block"),
                rex_server=agent.get("rex_server"),
                tmux_route=agent.get("tmux"),
            )
        self._json({"ok": ok, "how": how}, 200 if ok else 502)


class RemoteControlHTTPServer(ThreadingHTTPServer):
    """Threading server that binds without a reverse DNS lookup.

    HTTPServer.server_bind() resolves the address it just bound with getfqdn(), and on a network
    whose DNS does not answer -- a captive portal, a hotel, a CI runner -- that call can sit there
    for many seconds. It happens before anything is served or printed, so Toki sees a server that
    launched and then went quiet, with no token and no error to show. Nothing here uses the name.
    """

    daemon_threads = True
    request_queue_size = 32
    max_active_connections = 32

    def __init__(self, *args, **kwargs):
        self.active_connections = threading.BoundedSemaphore(self.max_active_connections)
        super().__init__(*args, **kwargs)

    def verify_request(self, request, client_address):
        # Proxy routes still need their HTTP headers checked inside the handler.
        return peer_allowed(client_address[0])

    def process_request(self, request, client_address):
        if not self.active_connections.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.active_connections.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.active_connections.release()

    def get_request(self):
        request, client_address = super().get_request()
        # The handler also applies absolute header and body deadlines.
        request.settimeout(BODY_READ_TIMEOUT)
        return request, client_address

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


def local_ipv4s():
    """All usable IPv4 addresses, Tailscale (100.64/10) first."""
    out = None
    for cmd in (["/sbin/ifconfig"], ["/usr/sbin/ifconfig"], ["ifconfig"], ["ip", "-4", "addr"]):
        out = shell(cmd)
        if out:
            break
    if not out:
        return []
    ips = re.findall(r"inet (\d+\.\d+\.\d+\.\d+)", out)
    ips = [ip for ip in ips if not ip.startswith("127.")]
    def is_tailscale(ip):
        a, b = int(ip.split(".")[0]), int(ip.split(".")[1])
        return a == 100 and 64 <= b <= 127
    return sorted(set(ips), key=lambda ip: (not is_tailscale(ip), ip))


def main():
    global CANONICAL_AGENTS, CANONICAL_AGENTS_AT, SESSION_TTL, ACCESS_POLICY, ALLOWED_HOSTS
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--access", choices=ACCESS_POLICIES, default=ACCESS_POLICY,
                    help="which peers may reach the API: loopback, tailnet, private, or any")
    ap.add_argument("--allow-host", action="append", default=[],
                    help="an extra Host header value to answer to (repeatable)")
    ap.add_argument("--session-ttl", type=int, choices=SESSION_TTL_CHOICES, default=SESSION_TTL)
    ap.add_argument("--agent-snapshot-stdin", action="store_true")
    ap.add_argument("--no-qr", action="store_true")
    args = ap.parse_args()
    SESSION_TTL = args.session_ttl
    ACCESS_POLICY = args.access
    ALLOWED_HOSTS = {h.strip().lower().rstrip(".") for h in args.allow_host if h.strip()}
    if args.agent_snapshot_stdin:
        CANONICAL_AGENTS = []
        CANONICAL_AGENTS_AT = time.time()
        threading.Thread(target=read_control_messages, daemon=True).start()
        threading.Thread(target=watch_devices, daemon=True).start()
    server = RemoteControlHTTPServer((args.bind, args.port), Handler)

    ips = [ip for ip in local_ipv4s() if peer_allowed(ip)]
    print(f"toki-remote prototype (access={ACCESS_POLICY}, bind={args.bind})\n")
    urls = [f"http://{ip}:{args.port}/?token={TOKEN}" for ip in ips]
    for u in urls:
        print("   " + u)
    print(f"   http://localhost:{args.port}/?token={TOKEN}\n")
    print(f"pairing_code={PAIRING_CODE}", flush=True)
    listening_info = json.dumps({"bind": args.bind, "port": server.server_address[1], "access": ACCESS_POLICY})
    print(f"listening={listening_info}", flush=True)
    threading.Thread(target=rotate_pairing_code, daemon=True).start()
    warm_agy_models_async()
    if urls and not args.no_qr:
        print("Scan with your phone (uses the first address above):\n")
        print(qr_terminal(urls[0]))
        print()
    print("If the phone can't connect: allow python3 in System Settings → Network")
    print("→ Firewall → Options, make sure both devices share the Wi-Fi/tailnet,")
    print("and prefer the Tailscale (100.x) address when you have one. Ctrl-C stops.")
    server.serve_forever()


if __name__ == "__main__":
    main()
