import base64
import collections
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import threading
import time
import unittest
from unittest import mock


SCRIPT = Path(__file__).parents[1] / "Sources" / "Toki" / "Resources" / "toki_remote.py"
SPEC = importlib.util.spec_from_file_location("toki_remote", SCRIPT)
toki_remote = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(toki_remote)


class RemoteControlTitleTests(unittest.TestCase):
    def setUp(self):
        toki_remote._title_cache.clear()

    def test_recommended_plugins_message_is_not_user_text(self):
        text = "<recommended_plugins>\n- Example plugin\n</recommended_plugins>"
        self.assertIsNone(toki_remote.clean_user_text(text))

    def test_agents_instructions_are_not_user_text(self):
        text = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\n@RTK.md\n</INSTRUCTIONS>"
        self.assertIsNone(toki_remote.clean_user_text(text))

    def test_codex_file_envelope_keeps_only_the_actual_request(self):
        text = (
            "# Files mentioned by the user:\n\n"
            "## screenshot.png\n\n"
            "## My request for Codex:\n"
            "Fix the duplicate chat names"
        )
        self.assertEqual(
            toki_remote.clean_user_text(text),
            "Fix the duplicate chat names",
        )

    def test_codex_title_skips_recommended_plugins_message(self):
        entries = [
            {
                "type": "response_item",
                "payload": {
                    "type": "message",
                    "role": "user",
                    "content": [{"type": "input_text", "text": "<recommended_plugins>noise</recommended_plugins>"}],
                },
            },
            {
                "type": "response_item",
                "payload": {
                    "type": "message",
                    "role": "user",
                    "content": [{"type": "input_text", "text": "Fix the remote control title"}],
                },
            },
        ]
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as transcript:
            for entry in entries:
                transcript.write(json.dumps(entry) + "\n")
            transcript.flush()
            self.assertEqual(
                toki_remote.chat_title("codex", transcript.name, "/tmp/toki"),
                "Fix the remote control title",
            )

    def test_claude_title_rejects_harness_generated_ai_title(self):
        entries = [
            {"aiTitle": "<recommended_plugins> noise"},
            {
                "type": "user",
                "message": {
                    "content": "Use the actual request",
                },
            },
        ]
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as transcript:
            for entry in entries:
                transcript.write(json.dumps(entry) + "\n")
            transcript.flush()
            self.assertEqual(
                toki_remote.chat_title("claude", transcript.name, "/tmp/toki"),
                "Use the actual request",
            )


class RemoteControlPairingTests(unittest.TestCase):
    def test_pairing_code_rotation_interval_is_two_minutes(self):
        self.assertEqual(toki_remote.PAIRING_CODE_TTL, 2 * 60)

    def test_pairing_code_is_always_six_digits(self):
        with mock.patch.object(toki_remote.secrets, "randbelow", return_value=42):
            self.assertEqual(toki_remote.new_pairing_code(), "000042")


class RemoteControlAccessPolicyTests(unittest.TestCase):
    def test_loopback_reaches_every_policy(self):
        # tailscale serve and cloudflared both dial 127.0.0.1, so no policy may exclude it.
        for policy in toki_remote.ACCESS_POLICIES:
            self.assertTrue(toki_remote.peer_allowed("127.0.0.1", policy), policy)

    def test_localhost_policy_excludes_the_local_network(self):
        self.assertFalse(toki_remote.peer_allowed("192.168.1.20", "loopback"))
        self.assertFalse(toki_remote.peer_allowed("100.101.102.103", "loopback"))

    def test_tailnet_policy_admits_only_the_tailnet(self):
        self.assertTrue(toki_remote.peer_allowed("100.101.102.103", "tailnet"))
        # The whole point: choosing Tailscale must not leave the port open to the cafe Wi-Fi.
        self.assertFalse(toki_remote.peer_allowed("192.168.1.20", "tailnet"))
        self.assertFalse(toki_remote.peer_allowed("8.8.8.8", "tailnet"))

    def test_private_policy_admits_lan_and_tailnet_but_not_the_internet(self):
        for ip in ("192.168.1.20", "10.1.2.3", "172.16.5.5", "100.101.102.103"):
            self.assertTrue(toki_remote.peer_allowed(ip, "private"), ip)
        self.assertFalse(toki_remote.peer_allowed("8.8.8.8", "private"))

    def test_ipv4_mapped_address_is_judged_as_ipv4(self):
        self.assertFalse(toki_remote.peer_allowed("::ffff:192.168.1.20", "tailnet"))
        self.assertTrue(toki_remote.peer_allowed("::ffff:100.101.102.103", "tailnet"))

    def test_a_proxy_cannot_smuggle_the_public_internet_into_the_tailnet(self):
        # Tailscale Funnel and `tailscale serve` both arrive as 127.0.0.1, but Funnel is fronting
        # the public internet. Accepting every loopback peer would admit the world through it.
        self.assertFalse(
            toki_remote.request_allowed("127.0.0.1", "203.0.113.9", "tailnet")
        )
        self.assertTrue(
            toki_remote.request_allowed("127.0.0.1", "100.101.102.103", "tailnet")
        )
        # A LAN address is not the tailnet either, however it reaches us.
        self.assertFalse(
            toki_remote.request_allowed("127.0.0.1", "192.168.1.20", "tailnet")
        )

    def test_a_proxy_with_nothing_to_declare_is_still_accepted(self):
        # No forwarded address means nothing to judge; refusing here would break `tailscale serve`.
        self.assertTrue(toki_remote.request_allowed("127.0.0.1", None, "tailnet"))
        self.assertTrue(toki_remote.request_allowed("127.0.0.1", "", "tailnet"))

    def test_the_tunnel_mode_is_deliberately_exempt(self):
        # Fronting a public address is the whole point of choosing Cloudflare Tunnel.
        self.assertTrue(toki_remote.request_allowed("127.0.0.1", "203.0.113.9", "tunnel"))

    def test_localhost_means_this_mac_even_through_a_relay(self):
        # Localhost and the tunnel both only ever see loopback peers, but they promise different
        # things. Something on this Mac relaying a stranger in breaks "this Mac only".
        self.assertFalse(toki_remote.request_allowed("127.0.0.1", "203.0.113.9", "loopback"))
        self.assertFalse(toki_remote.request_allowed("127.0.0.1", "192.168.1.20", "loopback"))
        self.assertFalse(toki_remote.request_allowed("127.0.0.1", "100.101.102.103", "loopback"))
        # A browser on this Mac, relayed or not, is still this Mac.
        self.assertTrue(toki_remote.request_allowed("127.0.0.1", "127.0.0.1", "loopback"))
        self.assertTrue(toki_remote.request_allowed("127.0.0.1", None, "loopback"))

    def test_a_direct_caller_cannot_talk_its_way_in_with_a_header(self):
        # Believing a non-loopback peer's own header would let it claim any address it likes.
        self.assertFalse(
            toki_remote.request_allowed("203.0.113.9", "100.101.102.103", "tailnet")
        )
        self.assertTrue(
            toki_remote.request_allowed("100.101.102.103", "203.0.113.9", "tailnet")
        )

    def test_unparseable_peer_is_refused_unless_the_policy_is_open(self):
        self.assertFalse(toki_remote.peer_allowed("not-an-address", "tailnet"))
        self.assertTrue(toki_remote.peer_allowed("not-an-address", "any"))


class RemoteControlHostAndOriginTests(unittest.TestCase):
    def test_addresses_toki_hands_out_are_accepted(self):
        for host in ("localhost:8765", "127.0.0.1:8765", "100.101.102.103:8765",
                     "mac.tail1234.ts.net", "abc-def.trycloudflare.com"):
            self.assertTrue(toki_remote.host_allowed(host, set()), host)

    def test_a_name_the_attacker_owns_is_rejected(self):
        # DNS rebinding: attacker.example resolves to this Mac, so the browser calls us with that
        # Host and treats the reply as same-origin. Answering only to our own names stops it.
        self.assertFalse(toki_remote.host_allowed("attacker.example", set()))
        self.assertFalse(toki_remote.host_allowed("mac.ts.net.attacker.example", set()))
        self.assertFalse(toki_remote.host_allowed("", set()))

    def test_a_custom_host_is_accepted_once_named(self):
        self.assertFalse(toki_remote.host_allowed("mac.internal", set()))
        self.assertTrue(toki_remote.host_allowed("mac.internal:8765", {"mac.internal"}))

    def test_the_hosted_ui_and_our_own_page_may_post(self):
        self.assertTrue(toki_remote.origin_allowed(toki_remote.HOSTED_ORIGIN, "mac.ts.net"))
        self.assertTrue(toki_remote.origin_allowed("https://mac.ts.net", "mac.ts.net"))
        self.assertTrue(toki_remote.origin_allowed("http://127.0.0.1:8765", "127.0.0.1:8765"))

    def test_a_custom_port_must_match_between_host_and_origin(self):
        self.assertTrue(toki_remote.origin_allowed("https://mac.ts.net:8766", "mac.ts.net:8766"))
        self.assertFalse(toki_remote.origin_allowed("https://mac.ts.net:8765", "mac.ts.net:8766"))
        self.assertFalse(toki_remote.origin_allowed("https://mac.ts.net", "mac.ts.net:8766"))

    def test_any_other_page_may_not_post(self):
        self.assertFalse(toki_remote.origin_allowed("https://evil.example", "mac.ts.net"))
        self.assertFalse(toki_remote.origin_allowed("null", "mac.ts.net"))

    def test_a_request_with_no_origin_is_not_a_browser_and_is_allowed(self):
        self.assertTrue(toki_remote.origin_allowed(None, "mac.ts.net"))
        self.assertTrue(toki_remote.origin_allowed("", "mac.ts.net"))


class RemoteControlDeviceRegistryTests(unittest.TestCase):
    def setUp(self):
        toki_remote.SESSIONS.clear()

    tearDown = setUp

    def test_a_device_is_named_from_what_its_browser_reports(self):
        iphone = ("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
                  "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")
        self.assertEqual(toki_remote.device_name(iphone), "iPhone (Safari)")
        # Chrome and Edge both claim Safari in their User-Agent, so order decides correctness.
        chrome = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                  "(KHTML, like Gecko) Chrome/120.0 Safari/537.36")
        self.assertEqual(toki_remote.device_name(chrome), "Mac (Chrome)")
        self.assertEqual(toki_remote.device_name(""), "Device")

    def test_a_proxy_is_not_reported_as_the_device(self):
        # tailscale serve and cloudflared dial us from loopback and forward the real address.
        self.assertEqual(toki_remote.client_ip("127.0.0.1", "100.64.1.2"), ("100.64.1.2", False))
        # No forwarded address to fall back on, so say it is a proxy rather than claim loopback.
        self.assertEqual(toki_remote.client_ip("127.0.0.1", None), ("127.0.0.1", True))

    def test_a_direct_peer_cannot_spoof_its_own_address(self):
        # Trusting the header from a non-loopback peer would let a caller pick which rate-limit
        # bucket it lands in.
        self.assertEqual(
            toki_remote.client_ip("192.168.1.20", "10.0.0.1"), ("192.168.1.20", False)
        )

    def test_a_garbled_forwarded_address_is_not_believed(self):
        self.assertEqual(toki_remote.client_ip("127.0.0.1", "not-an-ip"), ("127.0.0.1", True))

    def test_the_published_list_never_carries_a_session_token(self):
        toki_remote.SESSIONS["super-secret-token"] = {
            "id": "a1b2c3d4", "name": "iPhone (Safari)", "ip": "100.64.1.2", "proxied": False,
            "paired": 1000.0, "seen": 1200.4, "expires": time.time() + 600,
        }
        listed = toki_remote.device_list()
        self.assertEqual(len(listed), 1)
        self.assertNotIn("super-secret-token", json.dumps(listed))
        self.assertEqual(listed[0]["id"], "a1b2c3d4")
        self.assertEqual(listed[0]["seen"], 1200)

    def test_an_expired_session_drops_off_the_list(self):
        toki_remote.SESSIONS["stale"] = {
            "id": "dead", "name": "iPad", "ip": "100.64.1.3", "proxied": False,
            "paired": 0.0, "seen": 0.0, "expires": time.time() - 1,
        }
        self.assertEqual(toki_remote.device_list(), [])

    def test_revoking_removes_exactly_one_device(self):
        for token, ident in (("t1", "keep0001"), ("t2", "drop0002")):
            toki_remote.SESSIONS[token] = {
                "id": ident, "name": "iPhone", "ip": "100.64.1.2", "proxied": False,
                "paired": 1000.0, "seen": 1000.0, "expires": time.time() + 600,
            }
        self.assertTrue(toki_remote.revoke_device("drop0002"))
        self.assertEqual([d["id"] for d in toki_remote.device_list()], ["keep0001"])
        # A second revoke of the same id is a no-op rather than an error.
        self.assertFalse(toki_remote.revoke_device("drop0002"))


class RemoteControlInputBoundsTests(unittest.TestCase):
    def test_malformed_numbers_fall_back_instead_of_raising(self):
        self.assertEqual(toki_remote.int_param({"pid": ["abc"]}, "pid"), 0)
        self.assertEqual(toki_remote.int_param({}, "offset"), 0)
        self.assertEqual(toki_remote.int_param({"offset": ["-5"]}, "offset"), 0)
        self.assertEqual(toki_remote.int_param({"pid": ["4242"]}, "pid"), 4242)

    def test_a_reply_is_bounded_well_below_the_body_cap(self):
        self.assertLess(toki_remote.MAX_SEND_CHARS, toki_remote.MAX_BODY_BYTES)

    def test_a_newline_survives_applescript_quoting(self):
        # A raw newline is a compile error inside an AppleScript literal, which lost the message.
        quoted = toki_remote.applescript_str("first\nsecond")
        self.assertEqual(quoted, '"first\\nsecond"')
        self.assertNotIn("\n", quoted)

    def test_quotes_and_backslashes_cannot_end_the_literal(self):
        self.assertEqual(toki_remote.applescript_str('a"b\\c'), '"a\\"b\\\\c"')


class RemoteControlAgentDiscoveryTests(unittest.TestCase):
    def test_agents_resolving_to_same_session_are_collapsed(self):
        agents = [
            {"pid": 10, "provider": "codex", "session": "/tmp/session.jsonl", "tty": None},
            {"pid": 11, "provider": "codex", "session": "/tmp/session.jsonl", "tty": "ttys001"},
            {"pid": 12, "provider": "codex", "session": "/tmp/other.jsonl", "tty": "ttys002"},
        ]
        result = toki_remote.dedupe_agents(agents)
        self.assertEqual([agent["pid"] for agent in result], [11, 12])

    def test_canonical_snapshot_filters_process_discovery(self):
        processes = [
            {"pid": 10, "ppid": 1, "provider": "codex", "command": "codex", "tty": None},
            {"pid": 11, "ppid": 1, "provider": "codex", "command": "codex", "tty": None},
        ]
        snapshot = [
            {
                "pid": 11,
                "provider": "codex",
                "cwd": None,
                "title": "The actual session",
                "tty": None,
                "host": "com.mitchellh.ghostty",
            }
        ]
        with mock.patch.object(
            toki_remote,
            "newest_codex_session",
            return_value="/tmp/session.jsonl",
        ):
            result = toki_remote.agents_from_snapshot(processes, snapshot)
        self.assertEqual([agent["pid"] for agent in result], [11])
        self.assertEqual(result[0]["title"], "The actual session")
        self.assertEqual(result[0]["host"], "com.mitchellh.ghostty")

    def test_non_terminal_agent_is_read_only(self):
        self.assertFalse(toki_remote.agent_is_writable({"tty": None}))
        self.assertTrue(toki_remote.agent_is_writable({"tty": "ttys001"}))

    def test_editor_terminal_is_writable_only_through_tmux(self):
        agent = {"tty": "ttys001", "host": "com.todesktop.230313mzl4w4u92"}
        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)):
            self.assertFalse(toki_remote.agent_is_writable(agent))
        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=("tmux", "%1")):
            self.assertTrue(toki_remote.agent_is_writable(agent))

    def test_sarvam_cli_is_classified_narrowly(self):
        self.assertEqual(toki_remote.provider_of("/Users/me/.local/bin/sarvam-code"), "sarvam")
        self.assertIsNone(toki_remote.provider_of("node /tmp/sarvam-helper.js"))

    def test_opencode_server_is_not_an_agent(self):
        self.assertIsNone(toki_remote.provider_of("/Users/me/.opencode/bin/opencode serve --service"))
        self.assertIsNone(toki_remote.provider_of("opencode web"))
        self.assertEqual(toki_remote.provider_of("/Users/me/.opencode/bin/opencode"), "opencode")

    def test_sarvam_session_resolves_from_its_own_home(self):
        with tempfile.TemporaryDirectory() as sarvam_home:
            session = os.path.join(sarvam_home, "rollout-1.jsonl")
            with open(session, "w") as f:
                f.write(json.dumps({
                    "type": "session_meta",
                    "payload": {"id": "abc", "cwd": "/tmp/project"},
                }) + "\n")
            with mock.patch.object(toki_remote, "SARVAM_SESSIONS", sarvam_home):
                self.assertEqual(
                    toki_remote.newest_sarvam_session("sarvam-code", "/tmp/project"),
                    session,
                )

    def test_sarvam_transcript_reads_through_the_codex_parser(self):
        self.assertIs(
            toki_remote.TRANSCRIPT_PARSERS["sarvam"],
            toki_remote.parse_codex_transcript,
        )


class ZedAgentTests(unittest.TestCase):
    ZED_SERVER = (
        "/opt/homebrew/bin/node /Users/me/Library/Application Support/Zed/external_agents/"
        "claude-code-acp/0.12.6/node_modules/@zed-industries/claude-code-acp/dist/index.js"
    )

    def test_zed_agent_server_is_classified_as_zed(self):
        self.assertEqual(toki_remote.provider_of(self.ZED_SERVER), "zed")

    def test_zed_wins_over_the_cli_bundled_inside_it(self):
        command = (
            "/usr/bin/node /Users/me/Library/Application Support/Zed/external_agents/registry/"
            "codex-acp/v_1/node_modules/@openai/codex/dist/cli.js"
        )
        self.assertEqual(toki_remote.provider_of(command), "zed")

    def test_a_lookalike_is_not_a_zed_agent(self):
        self.assertIsNone(toki_remote.provider_of("node /tmp/zed-helper.js"))
        self.assertIsNone(toki_remote.provider_of("/Applications/Zed.app/Contents/MacOS/zed"))

    def test_zed_agent_has_no_writable_route(self):
        self.assertFalse(toki_remote.agent_is_writable({"provider": "zed", "tty": None}))

    def test_processless_agent_survives_the_canonical_snapshot(self):
        snapshot = [
            {
                "pid": -42,
                "provider": "zed",
                "cwd": "/Users/me/git/toki",
                "title": "Fix the parser",
                "tty": None,
                "host": "dev.zed.Zed",
                "process": False,
            },
            {"pid": 99, "provider": "codex", "cwd": None, "title": "Gone", "tty": None},
        ]
        result = toki_remote.agents_from_snapshot([], snapshot)
        self.assertEqual([agent["pid"] for agent in result], [-42])
        self.assertEqual(result[0]["title"], "Fix the parser")
        self.assertIsNone(result[0]["session"])

    def test_processless_row_never_borrows_the_newest_transcript_in_its_folder(self):
        snapshot = [{"pid": -7, "provider": "codex", "cwd": "/Users/me/app", "title": "Older chat",
                     "tty": None, "host": "com.t3tools.t3code", "process": False}]
        with mock.patch.object(toki_remote, "newest_codex_session", return_value="/tmp/newer.jsonl") as guess:
            result = toki_remote.agents_from_snapshot([], snapshot)
        self.assertIsNone(result[0]["session"])
        guess.assert_not_called()

    def test_thread_rows_are_read_from_every_installed_channel(self):
        rows = "\x1f".join(["Claude Code", "Fix the parser", "2026-09-08T10:00:00Z", "/Users/me/git/toki"])
        with mock.patch.object(toki_remote, "zed_databases", return_value=["/tmp/db.sqlite"]), \
             mock.patch.object(toki_remote, "shell", return_value=rows + "\n"):
            threads = toki_remote.zed_threads()
        self.assertEqual(len(threads), 1)
        self.assertEqual(threads[0]["agent"], "Claude Code")
        self.assertEqual(threads[0]["cwd"], "/Users/me/git/toki")

    def test_title_comes_from_the_thread_zed_recorded_for_the_folder(self):
        threads = [
            {"agent": "", "title": "Newest here", "updated": "2026-09-08T10:00:00Z", "cwd": "/tmp/a"},
            {"agent": "Claude Code", "title": "", "updated": "2026-09-08T09:00:00Z", "cwd": "/tmp/b"},
        ]
        with mock.patch.object(toki_remote, "zed_threads", return_value=threads):
            self.assertEqual(toki_remote.chat_title("zed", None, "/tmp/a"), "Newest here")
            # No title yet, so the agent Zed named it after stands in.
            self.assertEqual(toki_remote.chat_title("zed", None, "/tmp/b"), "Claude Code")
            # Nothing recorded for this folder: fall back to the folder itself.
            self.assertEqual(toki_remote.chat_title("zed", None, "/tmp/c"), "c")


class RemoteControlCodexAttentionTests(unittest.TestCase):
    def _transcript(self, payloads):
        f = tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False)
        self.addCleanup(os.unlink, f.name)
        for payload in payloads:
            f.write(json.dumps({"type": "response_item", "payload": payload}) + "\n")
        f.close()
        quiet = time.time() - 60
        os.utime(f.name, (quiet, quiet))
        return f.name

    def test_pending_wait_is_a_running_command_not_an_approval(self):
        path = self._transcript([{
            "type": "function_call", "name": "wait", "call_id": "c1",
            "arguments": '{"cell_id":"190","yield_time_ms":25000,"max_tokens":100}',
        }])
        self.assertIsNone(toki_remote.codex_attention(path))

    def test_pending_exec_approval_shows_its_command(self):
        path = self._transcript([{
            "type": "custom_tool_call", "name": "exec", "call_id": "c2",
            "input": "pnpm test --filter members\n",
        }])
        attention = toki_remote.codex_attention(path)
        self.assertEqual(attention["prompt"], "Approve: pnpm test --filter members?")

    SARVAM_ASK = {
        "type": "function_call", "name": "request_user_input", "call_id": "c3",
        "arguments": json.dumps({"questions": [{
            "id": "widget_color", "header": "Color",
            "question": "Which color should the widget be?",
            "options": [
                {"label": "Red", "description": "The widget will use a red color."},
                {"label": "Blue", "description": "The widget will use a blue color."},
            ],
        }]}),
    }

    def test_pending_request_user_input_is_a_question_not_an_approval(self):
        path = self._transcript([self.SARVAM_ASK])
        attention = toki_remote.codex_attention(path)
        self.assertEqual(attention["kind"], "question")
        self.assertEqual(attention["prompt"], "Which color should the widget be?")
        self.assertEqual(attention["options"], ["Red", "Blue"])
        self.assertEqual(attention["questions"][0]["header"], "Color")
        self.assertFalse(attention["questions"][0]["multi"])

    def test_an_answered_request_clears_the_question(self):
        path = self._transcript([self.SARVAM_ASK, {
            "type": "function_call_output", "call_id": "c3",
            "output": '{"answers":{"widget_color":{"answers":["Blue"]}}}',
        }])
        self.assertIsNone(toki_remote.codex_attention(path))

    def test_a_question_outlives_a_never_approval_policy(self):
        # `never` silences approvals because the CLI answers them itself; a question has no
        # such answerer, so the turn is genuinely blocked and the phone must still say so.
        f = tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False)
        self.addCleanup(os.unlink, f.name)
        f.write(json.dumps({"type": "turn_context",
                            "payload": {"approval_policy": "never"}}) + "\n")
        f.write(json.dumps({"type": "response_item", "payload": self.SARVAM_ASK}) + "\n")
        f.close()
        quiet = time.time() - 60
        os.utime(f.name, (quiet, quiet))
        attention = toki_remote.codex_attention(f.name)
        self.assertEqual(attention["kind"], "question")

    def test_the_transcript_row_reads_as_the_question_not_raw_json(self):
        path = self._transcript([self.SARVAM_ASK])
        entries, _ = toki_remote.parse_codex_transcript(path, 0)
        self.assertEqual(entries[-1]["text"], "Which color should the widget be?")
        self.assertEqual(len(entries[-1]["questions"]), 1)

    def test_dict_arguments_read_as_pairs_not_raw_json(self):
        name, summary = toki_remote.codex_call_summary({
            "type": "function_call", "name": "wait",
            "arguments": '{"cell_id":"190","yield_time_ms":25000,"max_tokens":100}',
        })
        self.assertEqual(name, "wait")
        self.assertEqual(summary, "cell_id=190 yield_time_ms=25000 max_tokens=100")


class RemoteControlClaudeAttentionTests(unittest.TestCase):
    def _transcript(self, records):
        f = tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False)
        self.addCleanup(os.unlink, f.name)
        for record in records:
            f.write(json.dumps(record) + "\n")
        f.close()
        quiet = time.time() - 60
        os.utime(f.name, (quiet, quiet))
        return f.name

    BASH_CALL = {"type": "assistant", "message": {"content": [
        {"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "ls"}},
    ]}}

    def test_pending_bash_asks_for_permission_in_default_mode(self):
        path = self._transcript([self.BASH_CALL])
        self.assertEqual(toki_remote.claude_attention(path)["prompt"], "Allow Bash?")

    def test_bypass_mode_never_asks_for_permission(self):
        path = self._transcript([
            {"type": "user", "permissionMode": "bypassPermissions", "message": {"content": "hi"}},
            self.BASH_CALL,
        ])
        self.assertIsNone(toki_remote.claude_attention(path))


class RemoteControlClaudeSessionTests(unittest.TestCase):
    def test_project_dir_turns_every_non_alphanumeric_character_into_a_dash(self):
        with mock.patch.object(toki_remote, "HOME", "/home"):
            self.assertEqual(
                toki_remote.claude_project_dir("/Users/x/proj"),
                "/home/.claude/projects/-Users-x-proj",
            )
            self.assertEqual(
                toki_remote.claude_project_dir("/Users/x/.t3/worktrees/go/main"),
                "/home/.claude/projects/-Users-x--t3-worktrees-go-main",
            )

    def test_project_folder_name_matches_claude_code_for_emoji_and_long_paths(self):
        self.assertEqual(toki_remote.claude_project_folder_name("/tmp/\U0001F680"), "-tmp---")
        self.assertEqual(toki_remote.claude_project_folder_name("/tmp/" + "a" * 195), "-tmp-" + "a" * 195)
        self.assertEqual(toki_remote.claude_project_folder_name("/tmp/" + "a" * 196), "-tmp-" + "a" * 195 + "-r0traf")
        self.assertTrue(toki_remote.claude_project_folder_name("/Users/x/" + "b" * 300 + "/\u00e9\U0001F680").endswith("bbbbbb-sz4ru"))

    def test_session_id_joined_with_an_equals_sign_names_the_transcript(self):
        with tempfile.TemporaryDirectory() as home, mock.patch.object(toki_remote, "HOME", home):
            cwd = "/Users/someone/Code/app"
            project = toki_remote.claude_project_dir(cwd)
            os.makedirs(project)
            session_id = "bbbbbbbb-1111-2222-3333-444444444444"
            named = os.path.join(project, session_id + ".jsonl")
            for path in (named, os.path.join(project, "newer.jsonl")):
                open(path, "w").close()
            old = time.time() - 3600
            os.utime(named, (old, old))
            command = f"claude --input-format stream-json --session-id={session_id}"
            self.assertEqual(toki_remote.newest_claude_session(command, cwd), named)


class RemoteControlAgentOrderTests(unittest.TestCase):
    def order(self, agents):
        with mock.patch.object(toki_remote, "agent_recency", lambda a: a["recency"]):
            return [a["pid"] for a in sorted(agents, key=toki_remote.agent_order, reverse=True)]

    def test_writable_agents_come_before_read_only_ones(self):
        agents = [
            {"pid": 1, "tty": None, "recency": 900},        # read-only, but the most recent
            {"pid": 2, "tty": "ttys001", "recency": 100},
            {"pid": 3, "tty": None, "recency": 800},
            {"pid": 4, "tty": "ttys002", "recency": 200},
        ]
        self.assertEqual(self.order(agents), [4, 2, 1, 3])

    def test_recency_still_orders_within_each_group(self):
        agents = [
            {"pid": 1, "tty": "ttys001", "recency": 100},
            {"pid": 2, "tty": "ttys002", "recency": 300},
            {"pid": 3, "tty": "ttys003", "recency": 200},
        ]
        self.assertEqual(self.order(agents), [2, 3, 1])


class RemoteControlTranscriptIdTests(unittest.TestCase):
    def test_two_transcripts_have_different_ids(self):
        with tempfile.NamedTemporaryFile(suffix=".jsonl") as first, \
             tempfile.NamedTemporaryFile(suffix=".jsonl") as second:
            a = toki_remote.transcript_id({"session": first.name})
            b = toki_remote.transcript_id({"session": second.name})
            self.assertNotEqual(a, b)

    def test_id_is_stable_while_the_file_grows(self):
        # The point of using the inode: /clear has to be detectable even when the new transcript
        # overtakes the old offset between polls, which size comparisons miss.
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as transcript:
            before = toki_remote.transcript_id({"session": transcript.name})
            transcript.write("x" * 4096)
            transcript.flush()
            self.assertEqual(toki_remote.transcript_id({"session": transcript.name}), before)

    def test_an_id_survives_a_session_that_is_not_a_file(self):
        # OpenCode's "session" is a database id, not a path, and already identifies itself.
        self.assertEqual(toki_remote.transcript_id({"session": "ses_abc123"}), "ses_abc123")

    def test_no_agent_and_no_session_have_no_id(self):
        self.assertEqual(toki_remote.transcript_id(None), "")
        self.assertEqual(toki_remote.transcript_id({"session": None}), "")


class RemoteControlDisplayPathTests(unittest.TestCase):
    def test_home_is_collapsed_to_a_tilde(self):
        with mock.patch.object(toki_remote, "HOME", "/Users/someone"):
            self.assertEqual(toki_remote.display_path("/Users/someone/Git/toki"), "~/Git/toki")
            self.assertEqual(toki_remote.display_path("/Users/someone"), "~")

    def test_path_outside_home_is_left_alone(self):
        with mock.patch.object(toki_remote, "HOME", "/Users/someone"):
            self.assertEqual(toki_remote.display_path("/opt/work/api"), "/opt/work/api")

    def test_a_sibling_home_is_not_mistaken_for_yours(self):
        # "/Users/someone2" starts with "/Users/someone" but is a different account's folder.
        with mock.patch.object(toki_remote, "HOME", "/Users/someone"):
            self.assertEqual(toki_remote.display_path("/Users/someone2/Git"), "/Users/someone2/Git")

    def test_an_agent_with_no_folder_has_no_path(self):
        self.assertEqual(toki_remote.display_path(None), "")
        self.assertEqual(toki_remote.display_path(""), "")


class ClaudeToolEntryTests(unittest.TestCase):
    """What a tool call sends to the phone: enough to follow it, never its output."""

    def _entries(self, lines):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as handle:
            for line in lines:
                handle.write(json.dumps(line) + "\n")
            path = handle.name
        entries, _ = toki_remote.parse_claude_transcript(path, 0)
        return entries

    def test_a_call_carries_its_id_time_and_what_it_is_doing(self):
        entries = self._entries([{
            "type": "assistant",
            "timestamp": "2026-08-11T10:00:00.000Z",
            "message": {"content": [{
                "type": "tool_use", "id": "tu_1", "name": "Bash",
                "input": {"description": "List files", "command": "ls -la /tmp"},
            }]},
        }])
        call = next(e for e in entries if e["role"] == "tool")
        self.assertEqual(call["id"], "tu_1")
        self.assertEqual(call["ts"], "2026-08-11T10:00:00.000Z")
        # The summary picks the description; the detail is what is actually being run.
        self.assertEqual(call["text"], "List files")
        self.assertEqual(call["detail"], "ls -la /tmp")

    def test_a_result_reports_completion_and_failure_but_never_its_output(self):
        entries = self._entries([{
            "type": "user",
            "timestamp": "2026-08-11T10:00:04.000Z",
            "message": {"content": [{
                "type": "tool_result", "tool_use_id": "tu_1", "is_error": True,
                "content": "SECRET_TOKEN=hunter2 leaked all over stdout",
            }]},
        }])
        resolved = next(e for e in entries if e["role"] == "resolved")
        self.assertEqual(resolved["id"], "tu_1")
        self.assertEqual(resolved["ts"], "2026-08-11T10:00:04.000Z")
        self.assertTrue(resolved["failed"])
        # Tool output is where file contents and command output live; none of it leaves the Mac.
        self.assertNotIn("hunter2", json.dumps(resolved))

    def test_detail_does_not_repeat_the_summary(self):
        self.assertEqual(toki_remote.claude_tool_detail("Bash", {"command": "ls"}), "")
        self.assertEqual(
            toki_remote.claude_tool_detail("Grep", {"pattern": "todo", "path": "src"}),
            "src",
        )

    def test_detail_is_bounded(self):
        detail = toki_remote.claude_tool_detail("Bash", {"description": "x", "command": "y" * 900})
        self.assertLessEqual(len(detail), 240)


class UsageSnapshotTests(unittest.TestCase):
    """Usage reaches the phone over the same pipe as agents, and ages the same way."""

    def setUp(self):
        toki_remote.USAGE_SNAPSHOT = []
        toki_remote.USAGE_SNAPSHOT_AT = 0.0

    def test_nothing_published_yet_is_waiting_not_empty(self):
        # An empty list and "the Mac has not told us yet" are different things to draw.
        result = toki_remote.current_usage()
        self.assertTrue(result["waiting"])
        self.assertFalse(result["stale"])
        self.assertEqual(result["accounts"], [])

    def test_a_fresh_publish_is_served_verbatim(self):
        toki_remote.USAGE_SNAPSHOT = [{"id": "claude-code", "name": "Claude Code", "remaining": 0.42}]
        toki_remote.USAGE_SNAPSHOT_AT = time.time()
        result = toki_remote.current_usage()
        self.assertFalse(result["stale"])
        self.assertFalse(result["waiting"])
        self.assertEqual(result["accounts"][0]["remaining"], 0.42)

    def test_a_reading_the_mac_stopped_refreshing_is_marked_stale(self):
        # Worse than no reading, because it looks current: the phone is told so it can say so.
        toki_remote.USAGE_SNAPSHOT = [{"id": "codex", "name": "Codex", "remaining": 0.9}]
        toki_remote.USAGE_SNAPSHOT_AT = time.time() - toki_remote.CANONICAL_MAX_AGE - 1
        self.assertTrue(toki_remote.current_usage()["stale"])


class T3OpenTests(unittest.TestCase):
    """The phone may only ask the Mac to open a chat for an agent Toki says runs in T3 Code."""

    LINK = "t3code://threads/env-1/thread-1"

    def setUp(self):
        self.original_agents = toki_remote.CANONICAL_AGENTS
        toki_remote.CANONICAL_AGENTS = [
            {"pid": 10, "provider": "claude", "t3": {"link": self.LINK, "mobile": ["Android"]}},
            {"pid": 11, "provider": "claude", "t3": None},
            {"pid": 12, "provider": "codex"},
        ]

    def tearDown(self):
        toki_remote.CANONICAL_AGENTS = self.original_agents

    def snapshot_with(self, t3):
        processes = [{"pid": 10, "ppid": 1, "provider": "claude", "command": "claude", "tty": None}]
        snapshot = [{"pid": 10, "provider": "claude", "cwd": None, "title": "t", "tty": None,
                     "host": None, "session": "/tmp/session.jsonl", "t3": t3}]
        return toki_remote.agents_from_snapshot(processes, snapshot)[0]

    def test_the_t3_link_and_phone_systems_ride_along_with_the_agent(self):
        agent = self.snapshot_with({"link": self.LINK, "mobile": ["Android", "iOS"]})
        self.assertEqual(agent["t3"], {"link": self.LINK, "mobile": ["Android", "iOS"]})

    def test_an_agent_without_t3_data_has_none(self):
        self.assertIsNone(self.snapshot_with(None)["t3"])

    def test_a_link_that_is_not_a_t3_chat_is_dropped(self):
        for link in ("https://example.com/", "javascript:alert(1)", "t3code://other/x", 7, None):
            self.assertIsNone(self.snapshot_with({"link": link, "mobile": []})["t3"])

    def test_an_oversized_link_is_dropped(self):
        link = toki_remote.T3_LINK_PREFIX + "x" * toki_remote.T3_LINK_MAX_CHARS
        self.assertIsNone(self.snapshot_with({"link": link, "mobile": []})["t3"])

    def test_malformed_t3_payloads_are_dropped(self):
        for raw in ("t3code://threads/a/b", ["link"], 5, {"link": self.LINK}, {"link": self.LINK, "mobile": "iOS"}):
            self.assertIsNone(self.snapshot_with(raw)["t3"])

    def test_phone_systems_keep_only_short_strings_and_at_most_eight(self):
        mobile = ["Android", 5, None, "x" * 100] + ["iOS"] * 10
        agent = self.snapshot_with({"link": self.LINK, "mobile": mobile})
        self.assertEqual(agent["t3"]["mobile"], ["Android"] + ["iOS"] * 7)

    def test_a_published_t3_agent_can_be_opened(self):
        self.assertTrue(toki_remote.open_is_allowed(10))

    def test_an_agent_without_t3_cannot_be_opened(self):
        self.assertFalse(toki_remote.open_is_allowed(11))
        self.assertFalse(toki_remote.open_is_allowed(12))

    def test_an_unknown_process_cannot_be_opened(self):
        self.assertFalse(toki_remote.open_is_allowed(999))

    def test_only_a_real_integer_pid_is_accepted(self):
        for candidate in (None, "10", 10.0, True, [10], {"pid": 10}):
            self.assertFalse(toki_remote.open_is_allowed(candidate))

    def test_nothing_can_be_opened_before_toki_has_published_agents(self):
        toki_remote.CANONICAL_AGENTS = None
        self.assertFalse(toki_remote.open_is_allowed(10))


class ResetRedemptionTests(unittest.TestCase):
    """A reset is a limited credit, so the phone may only spend one Toki has actually published."""

    def setUp(self):
        toki_remote.USAGE_SNAPSHOT = [
            {"id": "claude-1-me@example.com", "name": "Claude Code", "remaining": 0.4, "resets": 1},
            {"id": "codex", "name": "Codex", "remaining": 0.9},
        ]
        toki_remote.USAGE_SNAPSHOT_AT = time.time()

    def test_an_account_holding_a_reset_is_redeemable(self):
        self.assertTrue(toki_remote.reset_is_redeemable("claude-1-me@example.com"))

    def test_an_account_without_one_is_refused(self):
        # Otherwise the phone could spend a credit the Mac never said was there.
        self.assertFalse(toki_remote.reset_is_redeemable("codex"))

    def test_an_unknown_account_is_refused(self):
        self.assertFalse(toki_remote.reset_is_redeemable("not-an-account"))

    def test_a_zero_count_is_refused(self):
        toki_remote.USAGE_SNAPSHOT = [{"id": "claude", "resets": 0}]
        self.assertFalse(toki_remote.reset_is_redeemable("claude"))

    def test_a_missing_or_malformed_id_is_refused(self):
        for candidate in (None, "", 7, [], {"id": "claude"}):
            self.assertFalse(toki_remote.reset_is_redeemable(candidate))

    def test_an_id_carrying_a_newline_cannot_forge_a_line_back_to_toki(self):
        # The channel to Toki is line-based; a newline would let a request inject its own line.
        forged = "claude-1-me@example.com\ndevices=[]"
        toki_remote.USAGE_SNAPSHOT = [{"id": forged, "resets": 1}]
        self.assertFalse(toki_remote.reset_is_redeemable(forged))
        self.assertFalse(toki_remote.reset_is_redeemable("claude\rreset=codex"))

    def test_an_absurdly_long_id_is_refused(self):
        toki_remote.USAGE_SNAPSHOT = [{"id": "x" * 300, "resets": 1}]
        self.assertFalse(toki_remote.reset_is_redeemable("x" * 300))


class InitialTranscriptWindowTests(unittest.TestCase):
    def test_a_call_that_finished_before_the_transcript_opened_carries_its_completion(self):
        # The tool finished before the client opened the transcript, so its `resolved` must ride
        # along in the first payload, or the row is stuck `running`.
        entries = [
            {"role": "user", "text": "hi"},
            {"role": "tool", "tool": "Read", "id": "t1"},
            {"role": "resolved", "id": "t1"},
            {"role": "assistant", "text": "done"},
        ]
        shown = toki_remote.initial_transcript_window(entries)
        self.assertIn({"role": "resolved", "id": "t1"}, shown)

    def test_meta_is_dropped_from_the_first_payload(self):
        entries = [
            {"role": "meta", "mode": "default"},
            {"role": "user", "text": "hi"},
        ]
        shown = toki_remote.initial_transcript_window(entries)
        self.assertEqual([e["role"] for e in shown], ["user"])

    def test_only_the_last_visible_messages_are_kept_but_their_resolutions_survive(self):
        entries = []
        for i in range(70):
            entries.append({"role": "user", "text": str(i)})
        entries.append({"role": "tool", "tool": "Read", "id": "last"})
        entries.append({"role": "resolved", "id": "last"})
        shown = toki_remote.initial_transcript_window(entries, limit=60)
        visible = [e for e in shown if e["role"] in ("user", "assistant", "tool")]
        self.assertEqual(len(visible), 60)
        self.assertIn({"role": "resolved", "id": "last"}, shown)


class QuestionExtractionTests(unittest.TestCase):
    def test_normalizes_claude_askuserquestion_with_multiselect(self):
        inp = {
            "questions": [
                {
                    "question": "Which APIs?",
                    "header": "External APIs",
                    "multiSelect": True,
                    "options": [
                        {"label": "Open Food Facts", "description": "no key"},
                        {"label": "USDA", "description": ""},
                    ],
                }
            ]
        }
        qs = toki_remote.extract_questions("AskUserQuestion", inp)
        self.assertEqual(len(qs), 1)
        self.assertTrue(qs[0]["multi"])
        self.assertEqual(qs[0]["header"], "External APIs")
        self.assertEqual([o["label"] for o in qs[0]["options"]], ["Open Food Facts", "USDA"])
        self.assertEqual(qs[0]["options"][0]["description"], "no key")

    def test_extract_questions_ignores_other_tools(self):
        self.assertIsNone(toki_remote.extract_questions("Bash", {"questions": [{"question": "x"}]}))

    def test_opencode_question_tool_reads_multiple_flag(self):
        pdata = json.dumps({
            "type": "tool",
            "tool": "question",
            "state": {
                "status": "running",
                "input": {
                    "questions": [
                        {"question": "Pick some", "header": "MVP", "multiple": True,
                         "options": [{"label": "A"}, {"label": "B"}]},
                        {"question": "Pick one", "header": "Next", "multiple": False,
                         "options": [{"label": "C"}, {"label": "D"}]},
                    ]
                },
            },
        })
        qs = toki_remote.opencode_questions(pdata)
        self.assertEqual([q["multi"] for q in qs], [True, False])
        self.assertEqual(qs[0]["header"], "MVP")

    def test_question_attention_keeps_first_labels_for_older_clients(self):
        qs = toki_remote.normalize_questions(
            [{"question": "Q", "options": [{"label": "One"}, {"label": "Two"}], "multiple": True}],
            "multiple",
        )
        att = toki_remote.question_attention(qs)
        self.assertEqual(att["kind"], "question")
        self.assertEqual(att["prompt"], "Q")
        self.assertEqual(att["options"], ["One", "Two"])
        self.assertEqual(att["questions"], qs)

    def test_string_options_still_normalize(self):
        qs = toki_remote.normalize_questions([{"question": "Q", "options": ["One", "Two"]}], "multiSelect")
        self.assertEqual([o["label"] for o in qs[0]["options"]], ["One", "Two"])
        self.assertFalse(qs[0]["multi"])


class GhosttyRemoteControlTests(unittest.TestCase):
    def test_text_targets_the_exact_normalized_tty(self):
        scripts = []
        with mock.patch.object(toki_remote, "osascript", lambda source: scripts.append(source) or True):
            self.assertTrue(toki_remote.ghostty_write("ttys007", text='hello "Ghostty"'))
        self.assertIn('if tty of t is "/dev/ttys007"', scripts[0])
        self.assertIn('input text "hello \\"Ghostty\\"" to t', scripts[0])

    def test_named_keys_use_ghostty_key_identifiers(self):
        expected = {
            "enter": "enter", "esc": "escape", "up": "arrowUp",
            "down": "arrowDown", "tab": "tab",
        }
        for toki_key, ghostty_key in expected.items():
            scripts = []
            with mock.patch.object(toki_remote, "osascript", lambda source: scripts.append(source) or True):
                self.assertTrue(toki_remote.ghostty_write("/dev/ttys007", key=toki_key))
            self.assertIn(f'send key "{ghostty_key}" to t', scripts[0])

    def test_ghostty_text_is_submitted_without_probing_iterm(self):
        calls = []
        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)), \
                mock.patch.object(toki_remote, "iterm_write") as iterm, \
                mock.patch.object(toki_remote, "ghostty_write", side_effect=lambda tty, text=None, key=None: calls.append((text, key)) or True), \
                mock.patch.object(toki_remote.time, "sleep", lambda *_: None):
            ok, how = toki_remote.send_input(
                "ttys007", text="hello", host=toki_remote.GHOSTTY_BUNDLE_ID,
            )
        self.assertTrue(ok)
        self.assertEqual(how, "ghostty")
        self.assertEqual(calls, [("hello", None), (None, "enter")])
        iterm.assert_not_called()

    def test_screen_capture_uses_accessibility_without_clipboard_actions(self):
        scripts = []
        with mock.patch.object(toki_remote, "osascript_out", lambda source: scripts.append(source) or "one\ntwo\n"):
            self.assertEqual(toki_remote.ghostty_read("ttys007"), "one\ntwo\n")
        self.assertIn('focus t', scripts[0])
        self.assertIn('attribute "AXValue"', scripts[0])
        self.assertNotIn("clipboard", scripts[0].lower())
        self.assertNotIn("write_screen_file", scripts[0])

    def test_host_directs_screen_capture_to_ghostty_only(self):
        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)), \
                mock.patch.object(toki_remote, "ghostty_read", return_value="screen\n"), \
                mock.patch.object(toki_remote, "iterm_read") as iterm, \
                mock.patch.object(toki_remote, "terminal_read") as terminal:
            self.assertEqual(
                toki_remote.capture_screen("ttys007", host=toki_remote.GHOSTTY_BUNDLE_ID),
                "screen",
            )
        iterm.assert_not_called()
        terminal.assert_not_called()

    def test_unknown_host_does_not_probe_other_terminal_apps(self):
        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)), \
                mock.patch.object(toki_remote, "iterm_read") as iterm, \
                mock.patch.object(toki_remote, "ghostty_read") as ghostty, \
                mock.patch.object(toki_remote, "terminal_read") as terminal:
            self.assertIsNone(toki_remote.capture_screen("ttys007", host="com.microsoft.VSCode"))
        iterm.assert_not_called()
        ghostty.assert_not_called()
        terminal.assert_not_called()


class RexRemoteControlTests(unittest.TestCase):
    BLOCK = "block:01a22155-9ff7-79eb-9d17-87e13f3572ca"
    SERVER = "unix:///Users/me/Library/Application%20Support/rex/server.sock"

    def test_rex_agent_is_writable(self):
        self.assertTrue(toki_remote.agent_is_writable({
            "tty": "ttys006", "host": toki_remote.REX_BUNDLE_ID,
        }))

    def test_canonical_snapshot_carries_rex_block_and_server(self):
        processes = [
            {"pid": 21, "ppid": 1, "provider": "codex", "command": "codex", "tty": "ttys006"},
        ]
        snapshot = [{
            "pid": 21, "provider": "codex", "cwd": None, "title": "Rex chat",
            "tty": "ttys006", "host": toki_remote.REX_BUNDLE_ID,
            "rexBlock": self.BLOCK, "rexServer": self.SERVER,
        }]
        with mock.patch.object(toki_remote, "newest_codex_session", return_value="/tmp/session.jsonl"):
            result = toki_remote.agents_from_snapshot(processes, snapshot)
        self.assertEqual(result[0]["rex_block"], self.BLOCK)
        self.assertEqual(result[0]["rex_server"], self.SERVER)

    def test_tmux_snapshot_preserves_socket_paths_with_spaces(self):
        route = {"socket": "/private/tmp/tmux-501/work socket", "pane": "%7"}
        processes = [{"pid": 21, "ppid": 1, "provider": "codex", "command": "codex", "tty": "ttys006"}]
        snapshot = [{
            "pid": 21, "provider": "codex", "tty": "ttys006",
            "host": toki_remote.REX_BUNDLE_ID, "tmux": route,
            "rexBlock": self.BLOCK, "rexServer": self.SERVER,
        }]
        with mock.patch.object(toki_remote, "newest_codex_session", return_value="/tmp/session.jsonl"):
            agent = toki_remote.agents_from_snapshot(processes, snapshot)[0]
        self.assertEqual(agent["tmux"], route)
        self.assertIsNone(agent["rex_block"])
        self.assertIsNone(agent["rex_server"])
        for socket in ("relative/socket", "--flag", "/tmp/socket\x00suffix", "/tmp/socket\n"):
            self.assertIsNone(toki_remote.sanitised_tmux({"socket": socket, "pane": "%7"}))

    def test_parse_rex_env_prefers_tail_env_and_validates(self):
        argv = "agy -i REX_BLOCK=block:from-argv"
        ps_out = f"{argv} PATH=/usr/bin REX_BLOCK={self.BLOCK} REX_SERVER={self.SERVER}"
        self.assertEqual(toki_remote.parse_rex_env(ps_out, argv), (self.BLOCK, self.SERVER))
        # When macOS hides env (ps -E == ps) or env omits REX_BLOCK, argv prompt text is ignored.
        self.assertEqual(toki_remote.parse_rex_env(argv, argv), (None, None))
        self.assertEqual(toki_remote.parse_rex_env(f"{argv} PATH=/usr/bin", argv), (None, None))
        self.assertEqual(toki_remote.parse_rex_env("claude REX_BLOCK=../bad", "claude"), (None, None))
        self.assertEqual(
            toki_remote.parse_rex_env(f"claude REX_BLOCK={self.BLOCK} REX_SERVER=--bad", "claude"),
            (self.BLOCK, None),
        )

    def test_text_is_sent_via_stdin_with_autostart_disabled(self):
        calls = []

        def fake_shell(cmd, timeout=5, input_text=None):
            calls.append((cmd, input_text))
            return ""

        with mock.patch.object(toki_remote, "shell", fake_shell):
            ok = toki_remote.rex_write(
                "ttys006", text="--dash hello",
                target=("/path/to/rex", self.BLOCK, self.SERVER),
            )
        self.assertTrue(ok)
        self.assertEqual(calls, [(
            ["/path/to/rex", "--autostart=false", "-S", self.SERVER, "send", "-b", self.BLOCK],
            "--dash hello",
        )])

    def test_named_keys_use_rex_send_key_identifiers(self):
        expected = {"enter": "enter", "esc": "escape", "up": "up", "down": "down", "tab": "tab"}
        for toki_key, rex_key in expected.items():
            calls = []
            with mock.patch.object(toki_remote, "shell", lambda cmd, timeout=5, input_text=None: calls.append(cmd) or ""):
                self.assertTrue(toki_remote.rex_write(
                    "ttys006", key=toki_key, target=("/path/to/rex", self.BLOCK, None),
                ))
            self.assertEqual(calls[0], ["/path/to/rex", "--autostart=false", "send-key", "-b", self.BLOCK, rex_key])

    def test_rex_text_is_submitted_without_probing_other_terminals(self):
        calls = []
        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)), \
                mock.patch.object(toki_remote, "rex_binary", return_value="/path/to/rex"), \
                mock.patch.object(toki_remote, "iterm_write") as iterm, \
                mock.patch.object(toki_remote, "ghostty_write") as ghostty, \
                mock.patch.object(toki_remote, "rex_write", side_effect=lambda tty, text=None, key=None, target=None: calls.append((text, key, target)) or True), \
                mock.patch.object(toki_remote.time, "sleep", lambda *_: None):
            ok, how = toki_remote.send_input(
                "ttys006", text="hello", host=toki_remote.REX_BUNDLE_ID,
                rex_block=self.BLOCK, rex_server=self.SERVER,
            )
        self.assertTrue(ok)
        self.assertEqual(how, "rex")
        self.assertEqual(calls, [
            ("hello", None, ("/path/to/rex", self.BLOCK, self.SERVER)),
            (None, "enter", ("/path/to/rex", self.BLOCK, self.SERVER)),
        ])
        iterm.assert_not_called()
        ghostty.assert_not_called()

    def test_tmux_inside_rex_prefers_tmux(self):
        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=("/opt/homebrew/bin/tmux", "%2")), \
                mock.patch.object(toki_remote, "send_tmux_input", return_value=True) as send_tmux, \
                mock.patch.object(toki_remote, "send_rex_input") as send_rex:
            ok, how = toki_remote.send_input(
                "ttys006", key="enter", host=toki_remote.REX_BUNDLE_ID, rex_block=self.BLOCK,
            )
        self.assertTrue(ok)
        self.assertEqual(how, "tmux")
        send_tmux.assert_called_once()
        send_rex.assert_not_called()

    def test_custom_socket_tmux_inside_rex_targets_socket_and_never_falls_back_to_rex(self):
        tmux_route = {"socket": "/private/tmp/tmux-501/work", "pane": "%7"}
        calls = []

        def fake_shell(cmd, timeout=5, input_text=None):
            calls.append(cmd)
            return "pane output\n"

        with mock.patch.object(toki_remote, "tmux_binary", return_value="/opt/homebrew/bin/tmux"), \
                mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)), \
                mock.patch.object(toki_remote, "shell", fake_shell), \
                mock.patch.object(toki_remote, "send_rex_input") as send_rex, \
                mock.patch.object(toki_remote, "rex_read") as rex_read, \
                mock.patch.object(toki_remote.time, "sleep", lambda *_: None):
            ok, how = toki_remote.send_input(
                "ttys006", text="hello", host=toki_remote.REX_BUNDLE_ID,
                rex_block=self.BLOCK, tmux_route=tmux_route,
            )
            screen = toki_remote.capture_screen(
                "ttys006", host=toki_remote.REX_BUNDLE_ID,
                rex_block=self.BLOCK, tmux_route=tmux_route,
            )
        self.assertTrue(ok)
        self.assertEqual(how, "tmux")
        self.assertEqual(screen, "pane output")
        self.assertEqual(calls, [
            ["/opt/homebrew/bin/tmux", "-S", "/private/tmp/tmux-501/work", "send-keys", "-t", "%7", "-l", "--", "hello"],
            ["/opt/homebrew/bin/tmux", "-S", "/private/tmp/tmux-501/work", "send-keys", "-t", "%7", "Enter"],
            ["/opt/homebrew/bin/tmux", "-S", "/private/tmp/tmux-501/work", "capture-pane", "-e", "-p", "-t", "%7"],
        ])
        send_rex.assert_not_called()
        rex_read.assert_not_called()

        # Even if tmux binary is unavailable, a known tmux agent never falls back to Rex.
        with mock.patch.object(toki_remote, "tmux_binary", return_value=None), \
                mock.patch.object(toki_remote, "send_rex_input") as send_rex, \
                mock.patch.object(toki_remote, "rex_read") as rex_read:
            ok, _ = toki_remote.send_input(
                "ttys006", key="enter", host=toki_remote.REX_BUNDLE_ID,
                rex_block=self.BLOCK, tmux_route=tmux_route,
            )
            screen = toki_remote.capture_screen(
                "ttys006", host=toki_remote.REX_BUNDLE_ID,
                rex_block=self.BLOCK, tmux_route=tmux_route,
            )
        self.assertFalse(ok)
        self.assertIsNone(screen)
        send_rex.assert_not_called()
        rex_read.assert_not_called()

    def test_rex_screen_capture_uses_vt_and_trims_osc_trailing_lines(self):
        vt_output = "\x1b[32mmodel-a\x1b[0m\n\x1b]8;;file:///tmp/a\x1b\\\x1b]8;;\x1b\\   \n"
        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)), \
                mock.patch.object(toki_remote, "rex_binary", return_value="/path/to/rex"), \
                mock.patch.object(toki_remote, "shell", return_value=vt_output) as sh, \
                mock.patch.object(toki_remote, "iterm_read") as iterm, \
                mock.patch.object(toki_remote, "ghostty_read") as ghostty, \
                mock.patch.object(toki_remote, "terminal_read") as terminal:
            screen = toki_remote.capture_screen(
                "ttys006", host=toki_remote.REX_BUNDLE_ID, rex_block=self.BLOCK,
            )
        self.assertEqual(screen, "\x1b[32mmodel-a\x1b[0m")
        sh.assert_called_once_with(
            ["/path/to/rex", "--autostart=false", "capture", "-b", self.BLOCK, "--trim", "--format=vt"],
            timeout=6,
        )
        iterm.assert_not_called()
        ghostty.assert_not_called()
        terminal.assert_not_called()

    def test_rex_sequence_resolves_target_once_and_reuses_it(self):
        lookups = []
        targets = []

        def fake_target(tty=None, pid=None, rex_block=None, rex_server=None):
            lookups.append((tty, pid, rex_block))
            return ("/path/to/rex", self.BLOCK, None)

        def fake_rex_write(tty, text=None, key=None, target=None):
            targets.append((text, key, target))
            return True

        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)), \
                mock.patch.object(toki_remote, "rex_target_for_agent", fake_target), \
                mock.patch.object(toki_remote, "rex_write", fake_rex_write), \
                mock.patch.object(toki_remote.time, "sleep", lambda *_: None):
            ok, how = toki_remote.send_sequence(
                "ttys006", ["1", "down", "enter"],
                host=toki_remote.REX_BUNDLE_ID, pid=42, rex_block=self.BLOCK,
            )
        self.assertTrue(ok)
        self.assertEqual(how, "rex")
        self.assertEqual(len(lookups), 1)
        self.assertEqual(len(targets), 3)

    def test_rex_target_falls_back_to_cli_process_inspection_when_env_hidden(self):
        responses = {
            ("/path/to/rex", "--autostart=false", "ls", "--json"): json.dumps({
                "sessions": [{"session_id": "session:1"}],
            }),
            ("/path/to/rex", "--autostart=false", "block", "ls", "-s", "session:1", "--json"): json.dumps({
                "blocks": [{"block_id": self.BLOCK, "creator_name": "com.superlogical.terminal"}],
            }),
            ("/path/to/rex", "--autostart=false", "block", "call", "-s", "session:1", "-b", self.BLOCK, "process"): json.dumps({
                "child": {"pid": 100},
                "foreground": {"pid": 555},
                "ancestors": [{"pid": 101}],
            }),
        }
        with mock.patch.object(toki_remote, "rex_binary", return_value="/path/to/rex"), \
                mock.patch.object(toki_remote, "rex_env_for_pid", return_value=(None, None)), \
                mock.patch.object(toki_remote, "shell", side_effect=lambda cmd, timeout=5, input_text=None: responses.get(tuple(cmd))):
            self.assertEqual(
                toki_remote.rex_target_for_agent(tty="ttys009", pid=555),
                ("/path/to/rex", self.BLOCK, None),
            )


class SendSequenceTests(unittest.TestCase):
    def test_sequence_delivers_named_keys_and_characters_in_order(self):
        calls = []

        def fake_send_input(tty, text=None, key=None, raw=False, route=None, host=None):
            calls.append((text, key, raw))
            return True, "iterm"

        with mock.patch.object(toki_remote, "tmux_pane_for_tty", lambda tty: (None, None)), \
                mock.patch.object(toki_remote, "send_input", fake_send_input), \
                mock.patch.object(toki_remote.time, "sleep", lambda *_: None):
            ok, how = toki_remote.send_sequence("ttys000", ["1", "enter", "down"])
        self.assertTrue(ok)
        self.assertEqual(how, "iterm")
        self.assertEqual(calls, [("1", None, True), (None, "enter", False), (None, "down", False)])

    def test_sequence_stops_at_first_failure(self):
        calls = []

        def fake_send_input(tty, text=None, key=None, raw=False, route=None, host=None):
            calls.append(key or text)
            return (False, "iterm") if (key or text) == "enter" else (True, "iterm")

        with mock.patch.object(toki_remote, "tmux_pane_for_tty", lambda tty: (None, None)), \
                mock.patch.object(toki_remote, "send_input", fake_send_input), \
                mock.patch.object(toki_remote.time, "sleep", lambda *_: None):
            ok, _ = toki_remote.send_sequence("ttys000", ["1", "enter", "down"])
        self.assertFalse(ok)
        self.assertEqual(calls, ["1", "enter"])

    def test_sequence_resolves_the_route_once_and_reuses_it(self):
        # The route is discovered a single time and handed to every send_input, so no key repeats
        # `tmux list-panes` -- whichever route it turns out to be.
        lookups = []

        def fake_pane(tty):
            lookups.append(tty)
            return ("/opt/homebrew/bin/tmux", "%3")

        routes = []

        def fake_send_input(tty, text=None, key=None, raw=False, route=None, host=None):
            routes.append(route)
            return True, "tmux"

        with mock.patch.object(toki_remote, "tmux_pane_for_tty", fake_pane), \
                mock.patch.object(toki_remote, "send_input", fake_send_input), \
                mock.patch.object(toki_remote.time, "sleep", lambda *_: None):
            ok, _ = toki_remote.send_sequence("ttys000", ["1", "enter"])
        self.assertTrue(ok)
        self.assertEqual(lookups, ["ttys000"])  # discovered exactly once
        self.assertEqual(routes, [("/opt/homebrew/bin/tmux", "%3"), ("/opt/homebrew/bin/tmux", "%3")])

    def test_sequence_rejects_an_unsafe_tty(self):
        ok, how = toki_remote.send_sequence("../etc/passwd", ["1"])
        self.assertFalse(ok)
        self.assertEqual(how, "unsafe tty")


_PNG_1x1 = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
)


class ImageUploadTests(unittest.TestCase):
    def test_csp_allows_blob_previews(self):
        self.assertIn("blob:", toki_remote.CSP)

    def test_sniffs_known_image_types(self):
        self.assertEqual(toki_remote.image_extension(_PNG_1x1), "png")
        self.assertEqual(toki_remote.image_extension(b"\xff\xd8\xff\xe0\x00\x10JFIF"), "jpg")
        self.assertEqual(toki_remote.image_extension(b"GIF89a....."), "gif")
        self.assertEqual(toki_remote.image_extension(b"RIFF\x00\x00\x00\x00WEBPVP8 "), "webp")

    def test_rejects_non_image_bytes(self):
        self.assertIsNone(toki_remote.image_extension(b"#!/bin/sh\nrm -rf /"))
        self.assertIsNone(toki_remote.image_extension(b"%PDF-1.4"))

    def test_decodes_data_url_and_bare_base64(self):
        as_data_url = "data:image/png;base64," + base64.b64encode(_PNG_1x1).decode()
        self.assertEqual(toki_remote.decode_image_payload(as_data_url), _PNG_1x1)
        self.assertEqual(toki_remote.decode_image_payload(base64.b64encode(_PNG_1x1).decode()), _PNG_1x1)

    def test_rejects_malformed_or_oversized_payloads(self):
        self.assertIsNone(toki_remote.decode_image_payload("not base64 @@@"))
        self.assertIsNone(toki_remote.decode_image_payload(""))
        self.assertIsNone(toki_remote.decode_image_payload(None))
        # A data: URL with no comma has no payload and must not raise.
        self.assertIsNone(toki_remote.decode_image_payload("data:image/png;base64"))
        self.assertIsNone(toki_remote.decode_image_payload([1, 2, 3]))
        with mock.patch.object(toki_remote, "MAX_IMAGE_BYTES", 4):
            self.assertIsNone(toki_remote.decode_image_payload(base64.b64encode(_PNG_1x1).decode()))

    def test_saves_only_images_and_stays_inside_the_folder(self):
        with tempfile.TemporaryDirectory() as d:
            with mock.patch.object(toki_remote, "UPLOAD_DIR", d):
                path = toki_remote.save_upload(_PNG_1x1)
                self.assertIsNotNone(path)
                self.assertEqual(os.path.dirname(path), d)
                self.assertTrue(path.endswith(".png"))
                self.assertTrue(os.path.exists(path))
                self.assertIsNone(toki_remote.save_upload(b"definitely not an image"))

    def test_prune_drops_only_expired_uploads(self):
        with tempfile.TemporaryDirectory() as d:
            fresh = os.path.join(d, "fresh.png")
            old = os.path.join(d, "old.png")
            for p in (fresh, old):
                with open(p, "wb") as f:
                    f.write(_PNG_1x1)
            stale = time.time() - toki_remote.UPLOAD_TTL - 10
            os.utime(old, (stale, stale))
            with mock.patch.object(toki_remote, "UPLOAD_DIR", d):
                toki_remote.prune_uploads()
            self.assertTrue(os.path.exists(fresh))
            self.assertFalse(os.path.exists(old))

    def test_prune_evicts_oldest_when_over_the_aggregate_cap(self):
        with tempfile.TemporaryDirectory() as d:
            # Three in-TTL files of 100 bytes each (total 300); a 150-byte cap must evict the two
            # oldest, leaving only the newest.
            paths = []
            base = time.time()
            for i in range(3):
                p = os.path.join(d, f"f{i}.png")
                with open(p, "wb") as f:
                    f.write(b"x" * 100)
                os.utime(p, (base + i, base + i))  # f0 oldest, f2 newest
                paths.append(p)
            with mock.patch.object(toki_remote, "UPLOAD_DIR", d), \
                    mock.patch.object(toki_remote, "MAX_UPLOAD_DIR_BYTES", 150):
                toki_remote.prune_uploads(now=base + 3)
            self.assertFalse(os.path.exists(paths[0]))
            self.assertFalse(os.path.exists(paths[1]))
            self.assertTrue(os.path.exists(paths[2]))  # newest survives, total now under cap

    def test_prune_reserves_room_for_the_incoming_image(self):
        with tempfile.TemporaryDirectory() as d:
            # Two 100-byte files (total 200) under a 250 cap: nothing is over the cap yet, but making
            # room for a 100-byte incoming image (200 + 100 > 250) must evict the oldest.
            base = time.time()
            keep = os.path.join(d, "keep.png")
            drop = os.path.join(d, "drop.png")
            for i, p in enumerate((drop, keep)):  # drop older than keep
                with open(p, "wb") as f:
                    f.write(b"x" * 100)
                os.utime(p, (base + i, base + i))
            with mock.patch.object(toki_remote, "UPLOAD_DIR", d), \
                    mock.patch.object(toki_remote, "MAX_UPLOAD_DIR_BYTES", 250):
                toki_remote.prune_uploads(now=base + 2, reserve=100)
            self.assertFalse(os.path.exists(drop))
            self.assertTrue(os.path.exists(keep))


class MachineNameTests(unittest.TestCase):
    def setUp(self):
        toki_remote._machine_name = None

    def tearDown(self):
        toki_remote._machine_name = None

    def test_prefers_computer_name(self):
        with mock.patch.object(toki_remote, "shell", lambda cmd, timeout=5: "Minato\n"):
            self.assertEqual(toki_remote.machine_name(), "Minato")

    def test_falls_back_to_node_name_without_local_suffix(self):
        Uname = collections.namedtuple("Uname", "sysname nodename release version machine")
        with mock.patch.object(toki_remote, "shell", lambda cmd, timeout=5: None), \
                mock.patch.object(toki_remote.os, "uname",
                                  lambda: Uname("Darwin", "minato.local", "", "", "")):
            self.assertEqual(toki_remote.machine_name(), "minato")

    def test_defaults_when_nothing_is_available(self):
        Uname = collections.namedtuple("Uname", "sysname nodename release version machine")
        with mock.patch.object(toki_remote, "shell", lambda cmd, timeout=5: None), \
                mock.patch.object(toki_remote.os, "uname",
                                  lambda: Uname("Darwin", "", "", "", "")):
            self.assertEqual(toki_remote.machine_name(), "Mac")

    def test_is_cached_after_first_resolution(self):
        calls = []

        def once(cmd, timeout=5):
            calls.append(cmd)
            return "Minato"

        with mock.patch.object(toki_remote, "shell", once):
            toki_remote.machine_name()
            toki_remote.machine_name()
        self.assertEqual(len(calls), 1)


class ModelExtractionTests(unittest.TestCase):
    def setUp(self):
        toki_remote._model_stream.clear()

    def test_claude_ignores_synthetic_model_records(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            self.addCleanup(os.unlink, f.name)
            f.write(json.dumps({"type": "assistant", "message": {"model": "claude-opus-5-5"}}) + "\n")
            f.write(json.dumps({"type": "assistant", "message": {"model": "<synthetic>"}}) + "\n")
            path = f.name
        self.assertEqual(toki_remote.model_of({"provider": "claude", "session": path}), "claude-opus-5-5")

    def test_antigravity_prefers_planner_response_model_from_transcript(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            self.addCleanup(os.unlink, f.name)
            f.write(json.dumps({"type": "USER_INPUT", "content": "hi"}) + "\n")
            f.write(json.dumps({"type": "PLANNER_RESPONSE", "model": "gemini-4-neon-high", "content": "ok"}) + "\n")
            path = f.name
        self.assertEqual(toki_remote.agy_model(path), "gemini-4-neon-high")

    def test_antigravity_gen_metadata_fallback_takes_last_model_not_subagent_config(self):
        import sqlite3

        with tempfile.TemporaryDirectory() as home:
            cid = "34e003e5-112a-4086-a004-6bebde670a8b"
            logs_dir = os.path.join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs")
            conv_dir = os.path.join(home, ".gemini", "antigravity-cli", "conversations")
            os.makedirs(logs_dir)
            os.makedirs(conv_dir)
            transcript = os.path.join(logs_dir, "transcript_full.jsonl")
            open(transcript, "w").close()
            db = os.path.join(conv_dir, cid + ".db")
            con = sqlite3.connect(db)
            con.execute("CREATE TABLE gen_metadata (idx INTEGER, data BLOB)")
            blob = b"flash_lite\x15gemini-3.5-flash-lite\x10pro\x1egemini-4-hydrogen-tiered-xhigh\x00\rgemini-4-neon"
            con.execute("INSERT INTO gen_metadata VALUES (1, ?)", (blob,))
            con.commit()
            con.close()
            with mock.patch.object(toki_remote, "HOME", home):
                self.assertEqual(toki_remote.agy_model(transcript), "gemini-4-neon")

    def test_antigravity_gen_metadata_handles_unexpected_types_and_corrupt_db(self):
        import sqlite3

        with tempfile.TemporaryDirectory() as home:
            conv_dir = os.path.join(home, ".gemini", "antigravity-cli", "conversations")
            os.makedirs(conv_dir)

            def make_case(cid, value=None, corrupt=False):
                logs_dir = os.path.join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs")
                os.makedirs(logs_dir)
                transcript = os.path.join(logs_dir, "transcript_full.jsonl")
                open(transcript, "w").close()
                db = os.path.join(conv_dir, cid + ".db")
                if corrupt:
                    with open(db, "wb") as f:
                        f.write(b"not a valid sqlite database")
                else:
                    con = sqlite3.connect(db)
                    con.execute("CREATE TABLE gen_metadata (idx INTEGER, data)")
                    con.execute("INSERT INTO gen_metadata VALUES (1, ?)", (value,))
                    con.commit()
                    con.close()
                return transcript

            int_transcript = make_case("cid-int", 12345)
            float_transcript = make_case("cid-float", 3.14)
            null_transcript = make_case("cid-null", None)
            corrupt_transcript = make_case("cid-corrupt", corrupt=True)
            text_transcript = make_case("cid-text", "header gemini-3.5-flash-lite active gemini-4-neon-high")
            blob_transcript = make_case("cid-blob", b"\x00\xffgemini-4-neon")

            with mock.patch.object(toki_remote, "HOME", home):
                self.assertIsNone(toki_remote.agy_model(int_transcript))
                self.assertIsNone(toki_remote.agy_model(float_transcript))
                self.assertIsNone(toki_remote.agy_model(null_transcript))
                self.assertIsNone(toki_remote.agy_model(corrupt_transcript))
                self.assertEqual(toki_remote.agy_model(text_transcript), "gemini-4-neon-high")
                self.assertEqual(toki_remote.agy_model(blob_transcript), "gemini-4-neon")

            # Non-dict and deeply-nested JSONL lines must never crash model extraction.
            nondict_logs = os.path.join(home, ".gemini", "antigravity-cli", "brain", "cid-nondict", ".system_generated", "logs")
            os.makedirs(nondict_logs)
            nondict_transcript = os.path.join(nondict_logs, "transcript.jsonl")
            with open(nondict_transcript, "w") as f:
                f.write('[1, 2, 3]\n"plain string"\n42\n' + ("[" * 2000) + "0" + ("]" * 2000) + "\n")
            with mock.patch.object(toki_remote, "HOME", home):
                self.assertIsNone(toki_remote.agy_model(nondict_transcript))
            with open(nondict_transcript, "a") as f:
                f.write(json.dumps({"type": "PLANNER_RESPONSE", "model": "gemini-4-neon-recovered"}) + "\n")
            with mock.patch.object(toki_remote, "HOME", home):
                self.assertEqual(toki_remote.agy_model(nondict_transcript), "gemini-4-neon-recovered")


class ExtendedMobileBackendTests(unittest.TestCase):
    def setUp(self):
        with toki_remote.SPAWNED_AGENTS_LOCK:
            toki_remote.SPAWNED_AGENTS.clear()
            toki_remote.SPAWNED_BOUNDS.clear()
            toki_remote.SPAWNED_RECENT_PIDS.clear()
        with toki_remote.SPAWN_RATE_LOCK:
            toki_remote.SPAWN_TIMESTAMPS.clear()
        with toki_remote.AGY_MODELS_LOCK:
            toki_remote.AGY_MODELS_CACHE["at"] = 0.0
            toki_remote.AGY_MODELS_CACHE["models"] = []
            toki_remote.AGY_MODELS_CACHE["fetching"] = False

    def test_ctrl_c_and_shift_tab_mapped_for_all_backends(self):
        for key in ("ctrl_c", "shift_tab"):
            self.assertIn(key, toki_remote.NAMED_KEYS)
            self.assertIn(key, toki_remote.TMUX_KEYS)
            self.assertIn(key, toki_remote.ITERM_KEYS)
            self.assertIn(key, toki_remote.GHOSTTY_RAW_KEYS)
            self.assertIn(key, toki_remote.REX_KEYS)

    def test_slow_rex_discovery_accepts_the_transcript_created_during_launch(self):
        with tempfile.TemporaryDirectory() as d:
            transcript = Path(d) / "own.jsonl"
            now = [time.time()]
            def fake_shell(cmd, **kwargs):
                if cmd == ["/bin/ps", "-axo", "pid="]:
                    return "11\n"
                if "run" in cmd:
                    transcript.write_text('{"type":"user"}\n')
                    return json.dumps({"block_ids": ["block:01a2235f-2ede-7737-ba33-954d4da6ddc5"]})
                if "process" in cmd:
                    now[0] += 4
                    return json.dumps({"foreground": {"pid": 5867}})
                return "ttys012\n"
            with mock.patch.object(toki_remote, "find_provider_binary", return_value="/mock/codex"), \
                 mock.patch.object(toki_remote, "discover_launch_hosts", return_value=[{"id": "rex"}]), \
                 mock.patch.object(toki_remote, "rex_binary", return_value="/mock/rex"), \
                 mock.patch.object(toki_remote, "shell", side_effect=fake_shell), \
                 mock.patch.object(toki_remote.time, "time", side_effect=lambda: now[0]), \
                 mock.patch.object(toki_remote, "_pid_alive", return_value=True):
                result, error, status = toki_remote.spawn_session("codex", d, host="rex")
                self.assertEqual(status, 200, error)
                row = {"pid": result["pid"], "provider": "codex", "cwd": d,
                       "tty": "ttys012", "session": str(transcript)}
                guarded = toki_remote._apply_spawned_session_guards([row], now=now[0] + 60)
                self.assertEqual(guarded[0]["session"], str(transcript))
                self.assertEqual(toki_remote.SPAWNED_BOUNDS, [])

    def test_pidless_launches_guard_new_agents_but_not_existing_or_other_workspaces(self):
        for host in ("iterm", "terminal", "ghostty"):
            with self.subTest(host=host), tempfile.TemporaryDirectory() as d:
                toki_remote.SPAWNED_BOUNDS.clear()
                toki_remote.SPAWNED_RECENT_PIDS.clear()
                toki_remote.SPAWNED_AGENTS.clear()
                with mock.patch.object(toki_remote, "find_provider_binary", return_value="/mock/claude"), \
                     mock.patch.object(toki_remote, "discover_launch_hosts", return_value=[{"id": host}]), \
                     mock.patch.object(toki_remote, "shell", return_value="11\n12\n"), \
                     mock.patch.object(toki_remote, "osascript", return_value=True), \
                     mock.patch.object(toki_remote, "osascript_out", return_value="terminal-id"), \
                     mock.patch.object(toki_remote, "_pid_alive", return_value=True):
                    result, error, status = toki_remote.spawn_session("claude", d, host=host)
                    self.assertEqual(status, 200, error)
                    self.assertIsNone(result["pid"])
                    old = {"pid": 11, "provider": "claude", "cwd": d, "session": "old"}
                    new = {"pid": 21, "provider": "claude", "cwd": d, "session": "old"}
                    other = {"pid": 22, "provider": "claude", "cwd": d + "-other", "session": "other"}
                    with mock.patch.object(toki_remote, "_session_predates", return_value=True):
                        guarded = toki_remote._apply_spawned_session_guards([old, new, other])
                        self.assertEqual(guarded[0]["session"], "old")
                        self.assertIsNone(guarded[1]["session"])
                        self.assertEqual(guarded[2]["session"], "other")
                        later = dict(new, session="old")
                        self.assertIsNone(toki_remote._apply_spawned_session_guards([later], now=time.time() + 60)[0]["session"])
                    with mock.patch.object(toki_remote, "_session_predates", return_value=False):
                        fresh = dict(new, session="own")
                        self.assertEqual(toki_remote._apply_spawned_session_guards([fresh])[0]["session"], "own")
                        self.assertEqual(toki_remote.SPAWNED_BOUNDS, [])

    def test_claude_project_reader_skips_nonobject_and_deep_records(self):
        with tempfile.TemporaryDirectory() as d:
            transcript = Path(d) / "history.jsonl"
            transcript.write_text('[1,2]\nnull\n' + '[' * 2000 + '0' + ']' * 2000 + '\n' + json.dumps({"cwd": d}) + '\n')
            self.assertEqual(toki_remote._claude_session_cwd(transcript), d)

    def test_pending_launch_guards_wait_for_discovery_and_do_not_rebind_claimed_pids(self):
        with tempfile.TemporaryDirectory() as d:
            cwd = os.path.realpath(d)
            for timestamp in (100, 100):
                toki_remote._register_spawned_agent({
                    "pid": None, "provider": "claude", "cwd": cwd, "tty": None,
                    "spawned_at": timestamp, "known_pids": {11},
                })
            self.assertEqual(toki_remote.SPAWNED_AGENTS, [], "unknown launchers must not create fake selectable rows")
            self.assertEqual(toki_remote._apply_spawned_session_guards([], now=106), [])
            self.assertEqual(len(toki_remote.SPAWNED_BOUNDS), 2)
            rows = [{"pid": pid, "provider": "claude", "cwd": cwd, "session": "own"} for pid in (21, 22)]
            with mock.patch.object(toki_remote, "_pid_alive", return_value=True), \
                 mock.patch.object(toki_remote, "_session_predates", side_effect=lambda provider, session, cutoff: cutoff > 102):
                for now in (106, 107):
                    guarded = toki_remote._apply_spawned_session_guards([dict(row) for row in rows], now=now)
                    self.assertEqual([a["session"] for a in guarded], ["own", "own"])
            self.assertEqual(toki_remote.SPAWNED_BOUNDS, [], "both launches must be consumed without orphan guards")

    def test_satisfied_explicit_launch_cannot_be_claimed_by_pending_guard(self):
        for use_tty in (False, True):
            with self.subTest(use_tty=use_tty), tempfile.TemporaryDirectory() as d:
                toki_remote.SPAWNED_BOUNDS.clear()
                toki_remote.SPAWNED_RECENT_PIDS.clear()
                cwd = os.path.realpath(d)
                toki_remote._register_spawned_agent(dict(pid=None, tty=None, provider="claude",
                    cwd=cwd, spawned_at=100, known_pids={11}))
                toki_remote._register_spawned_agent(dict(pid=None if use_tty else 21,
                    tty="ttys001" if use_tty else None, provider="claude", cwd=cwd, spawned_at=102))
                row = dict(pid=21, tty="ttys001", provider="claude", cwd=cwd, session="own")
                with mock.patch.object(toki_remote, "_pid_alive", return_value=True), mock.patch.object(toki_remote, "_session_predates", return_value=False):
                    toki_remote._apply_spawned_session_guards([dict(row)], ps_rows=[row], now=103)
                with mock.patch.object(toki_remote, "_session_predates", return_value=True):
                    result = toki_remote._apply_spawned_session_guards([dict(row)], now=104)
                self.assertEqual(result[0]["session"], "own")
                self.assertEqual(len(toki_remote.SPAWNED_BOUNDS), 1)
                self.assertIsNone(toki_remote.SPAWNED_BOUNDS[0]["pid"])

    def test_delayed_registration_excludes_a_satisfied_explicit_launch(self):
        with tempfile.TemporaryDirectory() as d:
            cwd = os.path.realpath(d)
            with mock.patch.object(toki_remote.time, "time", return_value=102):
                toki_remote._register_spawned_agent(dict(pid=21, tty=None, provider="claude", cwd=cwd, spawned_at=102))
            row = dict(pid=21, provider="claude", cwd=cwd, session="own")
            with mock.patch.object(toki_remote, "_session_predates", return_value=False):
                toki_remote._apply_spawned_session_guards([dict(row)], now=103)
            self.assertEqual(toki_remote.SPAWNED_BOUNDS, [])
            with mock.patch.object(toki_remote.time, "time", return_value=104):
                toki_remote._register_spawned_agent(dict(pid=None, tty=None, provider="claude", cwd=cwd,
                    spawned_at=100, known_pids={11}))
            with mock.patch.object(toki_remote, "_session_predates", return_value=True):
                result = toki_remote._apply_spawned_session_guards([dict(row)], now=105)
            self.assertEqual(result[0]["session"], "own")
            self.assertIsNone(toki_remote.SPAWNED_BOUNDS[0]["pid"])

    def test_unambiguous_pending_launch_keeps_metadata_and_releases_pid_snapshot(self):
        toki_remote._register_spawned_agent(dict(pid=None, tty=None, provider="claude", cwd="/",
            title="my prompt", model="model-x", spawned_at=100, known_pids={11}))
        rows = [dict(pid=True, provider="claude", cwd="/", session="old"),
                dict(pid=99, process=False, provider="claude", cwd="/", session="old"),
                dict(pid=21, provider="claude", cwd="/", session="old")]
        with mock.patch.object(toki_remote, "_session_predates", return_value=True):
            result = toki_remote._apply_spawned_session_guards(rows, now=101)
        self.assertEqual(result[0]["session"], "old")
        self.assertEqual(result[1]["session"], "old")
        self.assertEqual(result[2]["title"], "my prompt")
        self.assertEqual(result[2]["_spawned_model"], "model-x")
        self.assertIsNone(toki_remote.SPAWNED_BOUNDS[0]["known_pids"])

    def test_codex_project_reader_skips_malformed_records(self):
        with tempfile.TemporaryDirectory() as d:
            transcript = Path(d) / "history.jsonl"
            transcript.write_text('[1]\n' + '[' * 2000 + '0' + ']' * 2000 + '\n' +
                json.dumps({"type": "session_meta", "payload": [1]}) + '\n' +
                json.dumps({"type": "session_meta", "payload": {"cwd": d}}) + '\n')
            self.assertEqual(toki_remote.codex_session_cwd(str(transcript)), d)

    def test_workspace_files_real_git_names(self):
        import shutil
        import subprocess
        if not shutil.which("git"):
            self.skipTest("git unavailable")
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(["git", "init", "-q", d], check=True)
            names = ["café.js", 'say"hello.js', "two\nlines.js"]
            for name in names:
                (Path(d) / name).write_text("")
            self.assertEqual(set(toki_remote.workspace_files(d)), set(names))

    def test_later_pidless_launch_does_not_inherit_an_earlier_launch_cutoff(self):
        with tempfile.TemporaryDirectory() as d:
            cwd = os.path.realpath(d)
            for timestamp, known in ((100, {11}), (110, {11, 21})):
                toki_remote._register_spawned_agent({
                    "pid": None, "provider": "claude", "cwd": cwd, "tty": None,
                    "spawned_at": timestamp, "known_pids": known,
                })
            rows = [{"pid": pid, "provider": "claude", "cwd": cwd, "session": "A"} for pid in (21, 22)]
            with mock.patch.object(toki_remote, "_pid_alive", return_value=True), \
                 mock.patch.object(toki_remote, "_session_predates", side_effect=lambda provider, session, cutoff: 101 < cutoff):
                guarded = toki_remote._apply_spawned_session_guards(rows, now=111)
                self.assertEqual(guarded[0]["session"], "A")
                self.assertIsNone(guarded[1]["session"], "B must not show A's transcript")

    def test_ambiguous_launches_use_newest_cutoff_without_orphan_guards(self):
        with tempfile.TemporaryDirectory() as d:
            cwd = os.path.realpath(d)
            for timestamp in (100, 110):
                toki_remote._register_spawned_agent(dict(pid=None, tty=None, provider="claude", cwd=cwd,
                    spawned_at=timestamp, known_pids={11}, title="prompt", model="model-x"))
            rows = [dict(pid=pid, provider="claude", cwd=cwd, session="old") for pid in (21, 22)]
            with mock.patch.object(toki_remote, "_session_predates", side_effect=lambda provider, session, cutoff: 101 < cutoff):
                result = toki_remote._apply_spawned_session_guards(rows, now=111)
            self.assertEqual([a["session"] for a in result], [None, None])
            self.assertEqual({b["pid"] for b in toki_remote.SPAWNED_BOUNDS}, {21, 22})
            self.assertTrue(all(b["model"] is None for b in toki_remote.SPAWNED_BOUNDS))

    def test_pidless_launcher_does_not_start_if_process_snapshot_fails(self):
        with tempfile.TemporaryDirectory() as d:
            with mock.patch.object(toki_remote, "find_provider_binary", return_value="/mock/claude"), \
                 mock.patch.object(toki_remote, "discover_launch_hosts", return_value=[{"id": "terminal"}]), \
                 mock.patch.object(toki_remote, "shell", return_value=None), \
                 mock.patch.object(toki_remote, "osascript") as launch:
                result, error, status = toki_remote.spawn_session("claude", d, host="terminal")
            self.assertEqual(status, 503)
            launch.assert_not_called()
            self.assertEqual(toki_remote.SPAWNED_BOUNDS, [])

    def test_workspace_files_preserves_git_paths_with_unicode_quotes_and_newlines(self):
        with tempfile.TemporaryDirectory() as d:
            paths = ["café.js", 'say"hello.js', "two\nlines.js"]
            def fake_git(cmd, **kwargs):
                self.assertIn("-z", cmd)
                return "\0".join(paths) + "\0"
            with mock.patch.object(toki_remote.subprocess, "check_output", side_effect=fake_git):
                self.assertEqual(toki_remote.workspace_files(d), paths)

    def test_ghostty_sends_ctrl_c_and_shift_tab_to_the_session(self):
        captured = []
        with mock.patch.object(toki_remote, "osascript", side_effect=lambda src: (captured.append(src), True)[1]):
            self.assertTrue(toki_remote.ghostty_write("ttys001", key="ctrl_c"))
            self.assertIn("input text (character id 3) to t", captured[-1])
            self.assertTrue(toki_remote.ghostty_write("ttys001", key="shift_tab"))
            self.assertIn('"[Z") to t', captured[-1])

    def test_terminal_app_requires_a_targeted_tmux_route_for_replies(self):
        tty = "ttys001"
        host = toki_remote.TERMINAL_BUNDLE_ID
        agent = {"tty": tty, "host": host}
        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)), \
             mock.patch.object(toki_remote, "osascript") as script:
            self.assertFalse(toki_remote.agent_is_writable(agent))
            self.assertFalse(toki_remote.send_input(tty, key="enter", host=host)[0])
            script.assert_not_called()

        with mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=("tmux", "%1")), \
             mock.patch.object(toki_remote, "send_tmux_input", return_value=True) as send:
            self.assertTrue(toki_remote.agent_is_writable(agent))
            self.assertEqual(toki_remote.send_input(tty, key="enter", host=host), (True, "tmux"))
            send.assert_called_once_with("tmux", "%1", None, "enter", False)

    def test_claude_edit_tool_emits_capped_diff_and_timestamps(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            self.addCleanup(os.unlink, f.name)
            ts = "2026-11-28T10:00:00Z"
            f.write(json.dumps({
                "type": "user", "timestamp": ts,
                "message": {"content": "Fix styles"},
            }) + "\n")
            f.write(json.dumps({
                "type": "assistant", "timestamp": ts,
                "message": {"content": [
                    {"type": "text", "text": "Updating styles."},
                    {"type": "tool_use", "id": "tu_1", "name": "Edit", "input": {
                        "file_path": "/tmp/styles.css",
                        "old_string": "color: red;",
                        "new_string": "color: blue;\n" * 60,
                    }},
                ]},
            }) + "\n")
            path = f.name
        entries, _ = toki_remote.parse_claude_transcript(path, 0)
        self.assertEqual(entries[0]["ts"], ts)
        self.assertEqual(entries[1]["ts"], ts)
        tool = entries[2]
        self.assertEqual(tool["tool"], "Edit")
        self.assertEqual(tool["diff"]["old"], "color: red;")
        self.assertTrue(tool["diff"]["new"].endswith("\n…"))
        self.assertLessEqual(len(tool["diff"]["new"].splitlines()), toki_remote.MAX_DIFF_LINES + 1)

        # Permission attention keeps exact "Allow Edit?" prompt while attaching diff and detail.
        with mock.patch.object(toki_remote, "quiet_enough", return_value=True):
            att = toki_remote.claude_attention(path)
        self.assertEqual(att["prompt"], "Allow Edit?")
        self.assertEqual(att["detail"], "/tmp/styles.css")
        self.assertEqual(att["diff"]["old"], "color: red;")

    def test_build_provider_command_uses_verified_flags_without_shell_interpolation(self):
        self.assertEqual(
            toki_remote.build_provider_command("claude", "/bin/claude", model="sonnet", prompt="-fix; rm -rf /"),
            ["/bin/claude", "--model", "sonnet", "--", "-fix; rm -rf /"],
        )
        self.assertEqual(
            toki_remote.build_provider_command("codex", "/bin/codex", model="gpt-5.4", prompt="check tests"),
            ["/bin/codex", "-m", "gpt-5.4", "--", "check tests"],
        )
        self.assertEqual(
            toki_remote.build_provider_command("opencode", "/bin/opencode", model="ignored", prompt="-hello"),
            ["/bin/opencode", "--prompt=-hello"],
        )
        self.assertEqual(
            toki_remote.build_provider_command("antigravity", "/bin/agy", model="gemini-4-neon-high", prompt="-check"),
            ["/bin/agy", "--model", "gemini-4-neon-high", "--prompt-interactive=-check"],
        )

    def test_agy_model_discovery_parses_cli_output_caches_and_falls_back_to_dbs(self):
        sample = (
            "\r\x1b[2K⠋ Fetching available models...\r\x1b[2K"
            "gemini-4-neon-high\tGemini 4 Neon (High)\n"
            "claude-opus-4-6-thinking   Claude Opus 4.6 (Thinking)\n"
            "gemini-4-neon-high\tGemini 4 Neon (High)\n"
            "Header without double space\n"
        )
        self.assertEqual(
            toki_remote.parse_agy_models_output(sample),
            ["gemini-4-neon-high", "claude-opus-4-6-thinking"],
        )

        calls = []
        with mock.patch.object(toki_remote, "find_provider_binary", return_value="/bin/agy"), \
             mock.patch.object(toki_remote, "shell", side_effect=lambda cmd, timeout=5: (calls.append(cmd), sample)[1]):
            first = toki_remote.discover_agy_models(blocking=True)
            second = toki_remote.discover_agy_models()
        self.assertEqual(first, ["gemini-4-neon-high", "claude-opus-4-6-thinking"])
        self.assertEqual(second, first)
        self.assertEqual(len(calls), 1)

        # When `agy models` fails offline, fall back to recently updated local conversation DBs.
        with toki_remote.AGY_MODELS_LOCK:
            toki_remote.AGY_MODELS_CACHE["at"] = 0.0
            toki_remote.AGY_MODELS_CACHE["models"] = []
            toki_remote.AGY_MODELS_CACHE["fetching"] = False
        with tempfile.TemporaryDirectory() as home:
            conv_dir = os.path.join(home, ".gemini", "antigravity-cli", "conversations")
            os.makedirs(conv_dir)
            open(os.path.join(conv_dir, "cid-1.db"), "wb").close()
            with mock.patch.object(toki_remote, "HOME", home), \
                 mock.patch.object(toki_remote, "find_provider_binary", return_value="/bin/agy"), \
                 mock.patch.object(toki_remote, "shell", return_value=None), \
                 mock.patch.object(toki_remote, "agy_model", return_value="gemini-4-neon"):
                fallback = toki_remote.discover_agy_models(blocking=True)
        self.assertEqual(fallback, ["gemini-4-neon"])

    def test_spawn_session_rejects_unlisted_provider_bad_model_and_missing_dir(self):
        for bad_provider in ("bash", ["claude"], {"id": "claude"}, 123, None):
            res, err, code = toki_remote.spawn_session(bad_provider, "/tmp")
            self.assertIsNone(res)
            self.assertEqual(code, 400)
            self.assertIn("provider", err)

        with mock.patch.object(toki_remote, "find_provider_binary", return_value="/bin/claude"):
            res, err, code = toki_remote.spawn_session("claude", "/nonexistent/toki/path/xyz")
            self.assertIsNone(res)
            self.assertEqual(code, 400)

            res, err, code = toki_remote.spawn_session("claude", "/tmp", model="--evil flag")
            self.assertIsNone(res)
            self.assertEqual(code, 400)

            # Long multibyte prompt exceeding tmux byte cap returns 413 without using a rate-limit slot.
            with mock.patch.object(toki_remote, "tmux_binary", return_value="/opt/homebrew/bin/tmux"), \
                 mock.patch.object(toki_remote, "rex_binary", return_value=None):
                res, err, code = toki_remote.spawn_session("claude", "/tmp", prompt="あ" * 4500, host="tmux")
                self.assertIsNone(res)
                self.assertEqual(code, 413)
                with toki_remote.SPAWN_RATE_LOCK:
                    self.assertEqual(len(toki_remote.SPAWN_TIMESTAMPS), 0)

                # Unpaired UTF-16 surrogate in JSON prompt returns 400 cleanly instead of crashing.
                res, err, code = toki_remote.spawn_session("claude", "/tmp", prompt="bad \ud800 surrogate", host="tmux")
                self.assertIsNone(res)
                self.assertEqual(code, 400)
                with toki_remote.SPAWN_RATE_LOCK:
                    self.assertEqual(len(toki_remote.SPAWN_TIMESTAMPS), 0)

                # Embedded NUL byte in prompt returns 400 cleanly without using a rate-limit slot.
                res, err, code = toki_remote.spawn_session("claude", "/tmp", prompt="bad\x00prompt", host="tmux")
                self.assertIsNone(res)
                self.assertEqual(code, 400)
                with toki_remote.SPAWN_RATE_LOCK:
                    self.assertEqual(len(toki_remote.SPAWN_TIMESTAMPS), 0)

    def test_spawn_session_via_tmux_registers_overlay_and_rate_limits(self):
        with tempfile.TemporaryDirectory() as d:
            tmux_cmds = []
            def fake_shell(cmd, timeout=5, input_text=None):
                tmux_cmds.append(cmd)
                return "%9\t/dev/ttys042\t4242\t/private/tmp/tmux-501/default\n"

            with mock.patch.object(toki_remote, "find_provider_binary", return_value="/usr/local/bin/claude"), \
                 mock.patch.object(toki_remote, "tmux_binary", return_value="/opt/homebrew/bin/tmux"), \
                 mock.patch.object(toki_remote, "rex_binary", return_value=None), \
                 mock.patch.object(toki_remote, "shell", side_effect=fake_shell):
                res, err, code = toki_remote.spawn_session(
                    "claude", d, model="sonnet", prompt="Inspect layout", host="tmux"
                )
            self.assertIsNone(err)
            self.assertEqual(code, 200)
            self.assertEqual(res["pid"], 4242)
            self.assertEqual(res["tty"], "ttys042")
            self.assertEqual(res["host"], "tmux")
            self.assertTrue(res["promptForwarded"])
            # Positional args ensure zero shell interpolation.
            self.assertIn('exec "$@"', tmux_cmds[0])
            self.assertEqual(tmux_cmds[0][-5:], ["/usr/local/bin/claude", "--model", "sonnet", "--", "Inspect layout"])

            merged = toki_remote.merge_spawned_agents([], [])
            self.assertEqual(len(merged), 1)
            self.assertEqual(merged[0]["pid"], 4242)
            self.assertEqual(merged[0]["tmux"], {"socket": "/private/tmp/tmux-501/default", "pane": "%9"})
            self.assertEqual(merged[0]["_spawned_model"], "sonnet")

            # Enforce spawn rate limit (4 more allowed -> 5 total, 6th returns 429).
            for _ in range(4):
                self.assertTrue(toki_remote._check_spawn_rate_limit())
            self.assertFalse(toki_remote._check_spawn_rate_limit())

    def test_spawn_session_via_rex_uses_rex_run_and_resolves_block_pid_and_tty(self):
        with tempfile.TemporaryDirectory() as d:
            seen_cmds = []
            def fake_shell(cmd, timeout=5, input_text=None):
                seen_cmds.append(cmd)
                if cmd == ["/bin/ps", "-axo", "pid="]:
                    return "11\n"
                if "run" in cmd:
                    return json.dumps({
                        "window_id": "window:01a2235f-2ef1-787b-a2d9-de9fdb3651b5",
                        "block_ids": ["block:01a2235f-2ede-7737-ba33-954d4da6ddc5"],
                        "revision": 34,
                    })
                if "process" in cmd:
                    return json.dumps({"foreground": {"pid": 5867, "name": "codex"}})
                if cmd[0] == "/bin/ps":
                    return "ttys012\n"
                return None

            with mock.patch.object(toki_remote, "find_provider_binary", return_value="/opt/homebrew/bin/codex"), \
                 mock.patch.object(toki_remote, "tmux_binary", return_value=None), \
                 mock.patch.object(toki_remote, "rex_binary", return_value="/usr/local/bin/rex"), \
                 mock.patch.object(toki_remote, "shell", side_effect=fake_shell):
                res, err, code = toki_remote.spawn_session("codex", d, model="gpt-5.4", host="rex")

            self.assertIsNone(err)
            self.assertEqual(code, 200)
            self.assertEqual(res["host"], "rex")
            self.assertEqual(res["pid"], 5867)
            self.assertIn("run", seen_cmds[1])
            merged = toki_remote.merge_spawned_agents([], [])
            self.assertEqual(len(merged), 1)
            self.assertEqual(merged[0]["pid"], 5867)
            self.assertEqual(merged[0]["tty"], "ttys012")
            self.assertEqual(merged[0]["rex_block"], "block:01a2235f-2ede-7737-ba33-954d4da6ddc5")
            self.assertEqual(merged[0]["host"], toki_remote.REX_BUNDLE_ID)

    def test_spawn_session_via_ghostty_uses_surface_configuration_and_reads_tty(self):
        with tempfile.TemporaryDirectory() as d:
            scripts = []
            def fake_osascript_out(src):
                scripts.append(src)
                return "/dev/ttys019\n"

            with mock.patch.object(toki_remote, "find_provider_binary", return_value="/usr/local/bin/claude"), \
                 mock.patch.object(toki_remote, "tmux_binary", return_value=None), \
                 mock.patch.object(toki_remote, "rex_binary", return_value=None), \
                 mock.patch.object(toki_remote.os.path, "isdir", side_effect=lambda p: True), \
                 mock.patch.object(toki_remote.sys, "platform", "darwin"), \
                 mock.patch.object(toki_remote, "osascript_out", side_effect=fake_osascript_out), \
                 mock.patch.object(toki_remote, "shell", return_value="7711\n"):
                res, err, code = toki_remote.spawn_session("claude", d, model="sonnet", host="ghostty")

            self.assertIsNone(err)
            self.assertEqual(code, 200)
            self.assertEqual(res["host"], "ghostty")
            self.assertEqual(res["pid"], 7711)
            self.assertIn("new surface configuration", scripts[0])
            self.assertIn("initial working directory", scripts[0])
            self.assertIn("return id of t", scripts[0])

            # Ghostty 1.3.1 returns terminal id (no tty property) — still succeeds cleanly with pid=None.
            with mock.patch.object(toki_remote, "find_provider_binary", return_value="/usr/local/bin/claude"), \
                 mock.patch.object(toki_remote, "tmux_binary", return_value=None), \
                 mock.patch.object(toki_remote, "rex_binary", return_value=None), \
                 mock.patch.object(toki_remote.os.path, "isdir", side_effect=lambda p: True), \
                 mock.patch.object(toki_remote.sys, "platform", "darwin"), \
                 mock.patch.object(toki_remote, "osascript_out", return_value="8f3a-ghostty-term-id\n"):
                res2, err2, code2 = toki_remote.spawn_session("claude", d, model="sonnet", host="ghostty")
            self.assertIsNone(err2)
            self.assertEqual(code2, 200)
            self.assertIsNone(res2["pid"])

            # iTerm2 passes base64 payload with zero backslashes so iTerm escape parsing cannot mangle \t or \n.
            iterm_scripts = []
            tricky_prompt = r"Match C:\new\tab\n and 'quotes' $HOME"
            with mock.patch.object(toki_remote, "find_provider_binary", return_value="/usr/local/bin/claude"), \
                 mock.patch.object(toki_remote, "tmux_binary", return_value=None), \
                 mock.patch.object(toki_remote, "rex_binary", return_value=None), \
                 mock.patch.object(toki_remote.os.path, "isdir", side_effect=lambda p: p != "/Applications/Ghostty.app"), \
                 mock.patch.object(toki_remote.sys, "platform", "darwin"), \
                 mock.patch.object(toki_remote, "osascript", side_effect=lambda src: (iterm_scripts.append(src), True)[1]):
                res3, err3, code3 = toki_remote.spawn_session("claude", d, model="sonnet", prompt=tricky_prompt, host="iterm")
            self.assertIsNone(err3)
            self.assertEqual(code3, 200)
            self.assertIn("base64.b64decode", iterm_scripts[0])
            self.assertNotIn(r"\t", iterm_scripts[0])
            self.assertNotIn(r"\n", iterm_scripts[0])

    def test_close_session_handles_tmux_rex_readonly_process_and_rejects_thread_store(self):
        with toki_remote.CLOSED_PIDS_LOCK:
            toki_remote.CLOSED_PIDS.clear()

        res, err, code = toki_remote.close_session(-42)
        self.assertIsNone(res)
        self.assertEqual(code, 400)

        thread_row = {"pid": 9001, "provider": "zed", "tty": None, "host": None, "process": False}
        with mock.patch.object(toki_remote, "discover_agents", return_value=[thread_row]):
            res, err, code = toki_remote.close_session(9001)
            self.assertIsNone(res)
            self.assertEqual(code, 422)

        # Shared desktop app backends (any `app-server` subcommand, `.app/Contents/`, and Zed external
        # agents) cannot be closed individually, while a normal CLI whose prompt merely mentions them stays closable.
        codex_app = {"pid": 9004, "provider": "codex", "tty": None, "host": "com.openai.chat",
                     "command": "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex app-server"}
        codex_pkg_daemon = {"pid": 9008, "provider": "codex", "tty": None, "host": "com.openai.codex",
                            "command": "/Users/me/.codex/packages/app-server-daemon/releases/1.0/bin/codex app-server --listen unix:///tmp/codex.sock"}
        node_in_app = {"pid": 9009, "provider": "claude", "tty": None, "host": "com.anthropic.claudefordesktop",
                       "command": "/usr/local/bin/node /Applications/Claude.app/Contents/Resources/server.js"}
        zed_ext = {"pid": 9005, "provider": "zed", "tty": None, "host": "dev.zed.Zed",
                   "command": "/Users/me/Library/Application Support/Zed/external_agents/claude/bin/agent"}
        cli_with_app_prompt = {"pid": 9007, "provider": "claude", "tty": "ttys007",
                               "command": "claude -- Inspect /Applications/Foo.app/Contents/Info.plist app-server"}
        self.assertFalse(toki_remote.agent_can_close(codex_app))
        self.assertFalse(toki_remote.agent_can_close(codex_pkg_daemon))
        self.assertFalse(toki_remote.agent_can_close(node_in_app))
        self.assertFalse(toki_remote.agent_can_close(zed_ext))
        self.assertTrue(toki_remote.agent_can_close(cli_with_app_prompt))
        with mock.patch.object(toki_remote, "discover_agents", return_value=[codex_app]):
            res, err, code = toki_remote.close_session(9004)
            self.assertIsNone(res)
            self.assertEqual(code, 422)

        # Non-ASCII or malformed close_token returns 400 (never TypeError from compare_digest).
        for bad_tok in ("not-hex", "é" * 24, "0123456789abcdef"):
            res, err, code = toki_remote.close_session(9003, close_token=bad_tok)
            self.assertIsNone(res)
            self.assertEqual(code, 400)

        # Even if discover_agents still had the old command, close_token is verified strictly against live ps.
        stale_token = toki_remote.close_identity(9003, "codex", "/opt/homebrew/bin/codex")
        stale_row = {"pid": 9003, "provider": "codex", "tty": None, "command": "/opt/homebrew/bin/codex"}
        with mock.patch.object(toki_remote, "discover_agents", return_value=[stale_row]), \
             mock.patch.object(toki_remote, "shell", return_value="/opt/homebrew/bin/codex --recycled\n"):
            res, err, code = toki_remote.close_session(9003, close_token=stale_token)
        self.assertIsNone(res)
        self.assertEqual(code, 410)

        # Agent in tmux inside Rex: if tmux kill-pane fails, must NOT fall through to `rex block close`.
        tmux_in_rex = {
            "pid": 9006, "provider": "claude", "tty": "ttys006",
            "host": toki_remote.REX_BUNDLE_ID,
            "tmux": {"socket": "/tmp/tmux-501/default", "pane": "%7"},
            "command": "/usr/local/bin/claude",
        }
        seen_tmux_rex = []
        def fake_tmux_rex_shell(cmd, timeout=5, input_text=None):
            seen_tmux_rex.append(cmd)
            if "kill-pane" in cmd:
                return None  # simulate tmux kill-pane failure
            if cmd[0] == "/bin/ps":
                return "/usr/local/bin/claude\n"
            return ""
        with mock.patch.object(toki_remote, "discover_agents", return_value=[tmux_in_rex]), \
             mock.patch.object(toki_remote, "tmux_binary", return_value="/opt/homebrew/bin/tmux"), \
             mock.patch.object(toki_remote, "rex_target_for_agent") as rex_mock, \
             mock.patch.object(toki_remote, "shell", side_effect=fake_tmux_rex_shell), \
             mock.patch.object(toki_remote.os, "kill") as kill_mock:
            res, err, code = toki_remote.close_session(9006)
        self.assertIsNone(err)
        self.assertEqual(code, 200)
        self.assertEqual(res["how"], "sigterm")
        rex_mock.assert_not_called()
        kill_mock.assert_called_once_with(9006, toki_remote.signal.SIGTERM)

        # Close token mismatch (e.g., recycled PID with a different command) is rejected.
        ro_proc = {"pid": 9003, "provider": "codex", "tty": None, "host": "com.todesktop.230313mzl4w4u92",
                   "command": "/opt/homebrew/bin/codex"}
        with mock.patch.object(toki_remote, "discover_agents", return_value=[ro_proc]), \
             mock.patch.object(toki_remote, "shell", return_value="/opt/homebrew/bin/codex --different\n"):
            res, err, code = toki_remote.close_session(9003, close_token="deadbeef0000000000000000")
        self.assertIsNone(res)
        self.assertEqual(code, 410)

        # A read-only standalone OS process (e.g., Codex CLI in Cursor) can be safely terminated.
        valid_token = toki_remote.close_identity(9003, "codex", "/opt/homebrew/bin/codex")
        with mock.patch.object(toki_remote, "discover_agents", return_value=[ro_proc]), \
             mock.patch.object(toki_remote, "shell", return_value="/opt/homebrew/bin/codex\n"), \
             mock.patch.object(toki_remote.os, "kill") as kill_mock:
            res, err, code = toki_remote.close_session(9003, close_token=valid_token)
        self.assertIsNone(err)
        self.assertEqual(code, 200)
        self.assertEqual(res["how"], "sigterm")
        kill_mock.assert_called_once_with(9003, toki_remote.signal.SIGTERM)

        self.assertEqual(toki_remote.terminal_label({"host": toki_remote.REX_BUNDLE_ID}), "Rex")
        self.assertEqual(toki_remote.terminal_label({"host": toki_remote.GHOSTTY_BUNDLE_ID}), "Ghostty")
        self.assertEqual(toki_remote.terminal_label({"tmux": {"socket": "/tmp/s", "pane": "%1"}, "host_name": "Rex"}), "tmux · Rex")
        self.assertEqual(toki_remote.terminal_label({"host": "com.todesktop.230313mzl4w4u92"}), "Cursor")

        rex_agent = {"pid": 9002, "provider": "codex", "tty": "ttys005", "host": toki_remote.REX_BUNDLE_ID,
                     "rex_block": "block:01a2235f-2ede-7737-ba33-954d4da6ddc5"}
        seen = []
        with mock.patch.object(toki_remote, "discover_agents", return_value=[rex_agent]), \
             mock.patch.object(toki_remote, "tmux_pane_for_tty", return_value=(None, None)), \
             mock.patch.object(toki_remote, "rex_binary", return_value="/usr/local/bin/rex"), \
             mock.patch.object(toki_remote, "shell", side_effect=lambda cmd, timeout=5, input_text=None: (seen.append(cmd), "")[1]):
            res, err, code = toki_remote.close_session(9002)
        self.assertIsNone(err)
        self.assertEqual(code, 200)
        self.assertEqual(res["how"], "rex")
        self.assertIn("close", seen[0])
        self.assertEqual(toki_remote.merge_spawned_agents([rex_agent], []), [])

    def test_agy_session_distinguishes_colocated_pids_via_open_handles(self):
        cid_a = "2953773b-834b-4afc-a13a-cafe99e08af8"
        cid_b = "93fcb84a-cb27-4656-ab34-433c381befff"
        lsof_a = f"p38855\nf14\nn/Users/pupa/.gemini/antigravity-cli/brain/{cid_a}\nf16\nn/Users/pupa/.gemini/antigravity-cli/conversations/{cid_a}.db\n"
        lsof_b = f"p86223\nf130\nn/Users/pupa/.gemini/antigravity-cli/brain/{cid_b}\n"
        self.assertEqual(toki_remote.parse_agy_conversation_id(lsof_a), cid_a)
        self.assertEqual(toki_remote.parse_agy_conversation_id(lsof_b), cid_b)

        with tempfile.TemporaryDirectory() as home:
            for cid in (cid_a, cid_b):
                logs = os.path.join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs")
                os.makedirs(logs)
                open(os.path.join(logs, "transcript_full.jsonl"), "w").close()
            with mock.patch.object(toki_remote.os.path, "expanduser", return_value=os.path.join(home, ".gemini", "antigravity-cli")), \
                 mock.patch.object(toki_remote, "agy_conversation_id_for_pid", side_effect=lambda p: cid_a if p == 38855 else cid_b):
                path_a = toki_remote.newest_agy_session("/Users/pupa/projects/toki", pid=38855)
                path_b = toki_remote.newest_agy_session("/Users/pupa/projects/toki", pid=86223)
            self.assertIn(cid_a, path_a)
            self.assertIn(cid_b, path_b)
            self.assertNotEqual(path_a, path_b)

            # When lsof resolves a cid whose transcript doesn't exist yet, return None rather than
            # falling through to another co-located session's transcript in history.jsonl.
            cid_new = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
            with open(os.path.join(home, ".gemini", "antigravity-cli", "history.jsonl"), "w") as hf:
                hf.write(json.dumps({"workspace": "/Users/pupa/projects/toki", "conversationId": cid_a, "timestamp": 100}) + "\n")
            with mock.patch.object(toki_remote.os.path, "expanduser", return_value=os.path.join(home, ".gemini", "antigravity-cli")), \
                 mock.patch.object(toki_remote, "agy_conversation_id_for_pid", return_value=cid_new):
                self.assertIsNone(toki_remote.newest_agy_session("/Users/pupa/projects/toki", pid=99999))

    def test_parse_agy_transcript_extracts_tool_summaries_params_and_edit_diffs(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            self.addCleanup(os.unlink, f.name)
            f.write(json.dumps({
                "type": "PLANNER_RESPONSE",
                "created_at": "2026-11-29T00:05:00Z",
                "content": "Inspecting files.",
                "tool_calls": [
                    {"name": "read_file", "args": {"Path": "/tmp/foo.swift", "StartLine": 10, "EndLine": 40}},
                    {"name": "run_command", "args": {"CommandLine": "swift test", "toolSummary": "Run Swift tests", "WaitMsBeforeAsync": 5000}},
                    {"name": "edit_file", "args": {"Path": "/tmp/foo.swift", "Target": "let a = 1", "Replacement": "let a = 2"}},
                ],
            }) + "\n")
            path = f.name
        entries, _ = toki_remote.parse_agy_transcript(path, 0)
        tools = [e for e in entries if e["role"] == "tool"]
        self.assertEqual(len(tools), 3)
        self.assertEqual(tools[0]["text"], "/tmp/foo.swift")
        self.assertIn("L10–40", tools[0]["detail"])
        self.assertEqual(tools[1]["text"], "Run Swift tests")
        self.assertEqual(tools[1]["detail"], "swift test")
        self.assertTrue(any(k == "CommandLine" for k, _ in tools[1]["params"]))
        self.assertEqual(tools[2]["diff"]["old"], "let a = 1")
        self.assertEqual(tools[2]["diff"]["new"], "let a = 2")

    def test_list_subdirectories_and_workspace_files(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, "alpha"))
            os.makedirs(os.path.join(d, ".hidden"))
            os.makedirs(os.path.join(d, "src"))
            with open(os.path.join(d, "src", "app.js"), "w") as f:
                f.write("console.log(1)\n")
            with open(os.path.join(d, "README.md"), "w") as f:
                f.write("# hi\n")

            listing = toki_remote.list_subdirectories(d)
            self.assertEqual([x["name"] for x in listing["dirs"]], ["alpha", "src"])
            self.assertIsNone(toki_remote.list_subdirectories(os.path.join(d, "missing")))

            files = toki_remote.workspace_files(d, "app")
            self.assertEqual(files, [os.path.join("src", "app.js")])

    def test_spawned_session_ignores_preexisting_transcript_and_marks_starting(self):
        with tempfile.TemporaryDirectory() as d:
            old_file = os.path.join(d, "old.jsonl")
            with open(old_file, "w") as f:
                f.write('{"type":"user","message":{"content":"previous session"}}\n')
            old_ts = time.time() - 600
            os.utime(old_file, (old_ts, old_ts))

            spawned_at = time.time()
            toki_remote._register_spawned_agent({
                "pid": 8181,
                "provider": "claude",
                "tty": "ttys081",
                "cwd": d,
                "command": "/usr/local/bin/claude",
                "title": "myproj",
                "model": "sonnet",
                "host": "com.googlecode.iterm2",
                "spawned_at": spawned_at,
            })

            # Simulate Swift's snapshot picking up the spawned PID but falling back to the older transcript.
            snapshot_agent = [{
                "pid": 8181, "ppid": 1, "provider": "claude", "tty": "ttys081",
                "cwd": d, "command": "/usr/local/bin/claude",
                "title": "Previous Old Chat", "session": old_file,
            }]
            with mock.patch.object(toki_remote, "_session_predates", return_value=True):
                guarded = toki_remote.merge_spawned_agents(snapshot_agent, [])
            self.assertEqual(len(guarded), 1)
            self.assertIsNone(guarded[0]["session"])
            self.assertEqual(guarded[0]["title"], "myproj")
            self.assertTrue(guarded[0].get("_starting"))

            # Once the CLI writes its own brand-new transcript, it is accepted immediately.
            new_file = os.path.join(d, "new.jsonl")
            with open(new_file, "w") as f:
                f.write('{"type":"user","message":{"content":"fresh session"}}\n')
            snapshot_agent[0]["session"] = new_file
            snapshot_agent[0]["title"] = "Fresh Chat"
            snapshot_agent[0].pop("_starting", None)
            guarded2 = toki_remote.merge_spawned_agents(snapshot_agent, [])
            self.assertEqual(guarded2[0]["session"], new_file)
            self.assertEqual(guarded2[0]["title"], "Fresh Chat")
            self.assertFalse(guarded2[0].get("_starting", False))
            # Bound is cleared immediately once the session writes its own transcript.
            with toki_remote.SPAWNED_AGENTS_LOCK:
                self.assertEqual(len(toki_remote.SPAWNED_BOUNDS), 0)

            # A live idle spawned process keeps its bound past 5 minutes; once it exits, the bound
            # drops immediately so a new process on a reused TTY is not affected.
            t0 = time.time() - 600
            toki_remote._register_spawned_agent({
                "pid": 8282, "provider": "claude", "tty": "ttys082", "cwd": d,
                "command": "/usr/local/bin/claude", "title": "idleproj", "spawned_at": t0,
            })
            idle_agent = [{"pid": 8282, "ppid": 1, "provider": "claude", "tty": "ttys082",
                           "cwd": d, "command": "/usr/local/bin/claude", "title": "Old", "session": old_file}]
            with mock.patch.object(toki_remote, "_pid_alive", return_value=True), \
                 mock.patch.object(toki_remote, "_session_predates", return_value=True):
                res_alive = toki_remote._apply_spawned_session_guards(idle_agent, [], now=t0 + 600)
            self.assertIsNone(res_alive[0]["session"])
            self.assertEqual(res_alive[0]["title"], "idleproj")

            reused_tty_agent = [{"pid": 8383, "ppid": 1, "provider": "claude", "tty": "ttys082",
                                 "cwd": d, "command": "/usr/local/bin/claude", "title": "Resumed", "session": old_file}]
            with mock.patch.object(toki_remote, "_pid_alive", return_value=False):
                res_reused = toki_remote._apply_spawned_session_guards(reused_tty_agent, [], now=t0 + 610)
            self.assertEqual(res_reused[0]["session"], old_file)
            with toki_remote.SPAWNED_AGENTS_LOCK:
                self.assertEqual(len(toki_remote.SPAWNED_BOUNDS), 0)

    def test_app_managed_backend_identifies_actual_codex_subcommand(self):
        # Standalone sessions mentioning `app-server` in ordinary args or flag values stay closable.
        standalone_cmds = [
            ("codex", "codex fix app-server crash"),
            ("codex", "codex -m o3 --search explain app-server"),
            ("codex", "codex --cd app-server"),
            ("codex", "codex -C app-server"),
            ("codex", "codex -p app-server"),
            ("codex", "codex -i app-server"),
            ("codex", "codex -- app-server"),
            ("codex", "codex -c model=o3 -- app-server"),
            ("codex", "codex exec debug app-server"),
            ("codex", "/Users/me/Application Support/JetBrains/codex fix app-server"),
            ("codex", "/usr/local/bin/node /opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js fix app-server"),
            ("claude", "claude app-server"),
            ("claude", "claude --model sonnet explain app-server"),
        ]
        with mock.patch.object(toki_remote, "_process_argv", return_value=None):
            for idx, (provider, cmd) in enumerate(standalone_cmds, start=9100):
                row = {"pid": idx, "provider": provider, "tty": "ttys009", "command": cmd}
                self.assertTrue(toki_remote.agent_can_close(row), f"expected closable: {cmd}")

        # Genuine `app-server` invocations (and ambiguous flattened values before `app-server` when
        # exact argv is unavailable) stay protected on both discovery and the live SIGTERM fallback.
        backend_cmds = [
            "codex app-server",
            "codex -c model=o3 --enable unified_exec --no-daemon app-server --listen unix:///tmp/codex.sock",
            "codex --config=model=o3 -cfoo=bar app-server --stdio",
            'codex -c foo = "bar" app-server --listen stdio://',
            'codex -c a=["x", "y"] app-server',
            "codex -c developer_instructions=be helpful app-server",
            "codex --config=developer_instructions=be helpful app-server",
            "codex --cd My Project app-server",
            "codex --cd /tmp dir app-server",
            "codex --cd=My Project app-server",
            "codex --remote unix:///tmp/my dir/codex.sock app-server",
            "codex --future-flag val app-server",
            "codex -i a.png b.png app-server",
            "codex --image=a.png b.png app-server",
            "/Users/me/Application Support/JetBrains/codex app-server",
            "/opt/homebrew/bin/codex-aarch64-apple-darwin -s read-only -a never app-server",
            "/usr/local/bin/node /opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js -c a=b app-server --stdio",
            "/usr/local/bin/node --no-warnings /opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js app-server",
        ]
        with mock.patch.object(toki_remote, "_process_argv", return_value=None):
            for idx, cmd in enumerate(backend_cmds, start=9200):
                row = {"pid": idx, "provider": "codex", "tty": None, "command": cmd}
                self.assertFalse(toki_remote.agent_can_close(row), f"expected protected: {cmd}")
                with mock.patch.object(toki_remote, "discover_agents", return_value=[row]):
                    res, err, code = toki_remote.close_session(idx)
                    self.assertIsNone(res)
                    self.assertEqual(code, 422)

            # Fallback close path before SIGTERM must also reject ambiguous flattened app-server commands.
            for live_cmd in (
                "codex --cd My Project app-server",
                "codex --cd /tmp dir app-server",
                "codex -c developer_instructions=be helpful app-server",
            ):
                stale_row = {"pid": 9299, "provider": "codex", "tty": None, "command": "/opt/homebrew/bin/codex"}
                with mock.patch.object(toki_remote, "discover_agents", return_value=[stale_row]), \
                     mock.patch.object(toki_remote, "shell", return_value=live_cmd + "\n"), \
                     mock.patch.object(toki_remote.os, "kill") as kill_mock:
                    res, err, code = toki_remote.close_session(9299)
                self.assertIsNone(res)
                self.assertEqual(code, 410)
                kill_mock.assert_not_called()

        # When exact OS argv is available (e.g. macOS KERN_PROCARGS2), argument boundaries containing
        # spaces are preserved precisely for both protected backends and standalone sessions.
        for idx, argv in enumerate([
            ["codex", "-c", 'shell_environment_policy.inherit = "all"', "app-server", "--stdio"],
            ["codex", "--cd", "My Project", "app-server"],
            ["codex", "-c", "developer_instructions=be helpful", "app-server"],
        ], start=9301):
            row = {"pid": idx, "provider": "codex", "tty": None, "command": " ".join(argv)}
            with mock.patch.object(toki_remote, "_process_argv", return_value=argv):
                self.assertFalse(toki_remote.agent_can_close(row), f"expected protected argv: {argv}")

        for idx, argv in enumerate([
            ["codex", "--cd", "/Users/me/My Project", "fix app-server crash"],
            ["codex", "-c", "model=o3", "--search", "explain", "app-server"],
            ["codex", "-c", "developer_instructions=be helpful", "fix", "app-server"],
        ], start=9311):
            row = {"pid": idx, "provider": "codex", "tty": "ttys009", "command": " ".join(argv)}
            with mock.patch.object(toki_remote, "_process_argv", return_value=argv):
                self.assertTrue(toki_remote.agent_can_close(row), f"expected closable argv: {argv}")

    def test_spawn_options_endpoint_survives_malformed_agy_metadata(self):
        import sqlite3

        with tempfile.TemporaryDirectory() as home:
            conv_dir = os.path.join(home, ".gemini", "antigravity-cli", "conversations")
            os.makedirs(conv_dir)

            bad_cid = "bad-conv-id"
            bad_logs = os.path.join(home, ".gemini", "antigravity-cli", "brain", bad_cid, ".system_generated", "logs")
            os.makedirs(bad_logs)
            bad_transcript = os.path.join(bad_logs, "transcript.jsonl")
            with open(bad_transcript, "w") as f:
                f.write('[1, 2]\n"not-a-dict"\n')
            con = sqlite3.connect(os.path.join(conv_dir, bad_cid + ".db"))
            con.execute("CREATE TABLE gen_metadata (idx INTEGER, data)")
            con.execute("INSERT INTO gen_metadata VALUES (1, ?)", (98765,))
            con.commit()
            con.close()

            good_cid = "good-conv-id"
            con = sqlite3.connect(os.path.join(conv_dir, good_cid + ".db"))
            con.execute("CREATE TABLE gen_metadata (idx INTEGER, data BLOB)")
            con.execute("INSERT INTO gen_metadata VALUES (1, ?)", (b"pro\x00gemini-4-neon-valid",))
            con.commit()
            con.close()

            active_agents = [
                {"pid": 7777, "provider": "antigravity", "session": bad_transcript, "cwd": home},
            ]
            captured = {}
            handler = toki_remote.Handler.__new__(toki_remote.Handler)
            handler.path = "/api/spawn/options"
            handler.headers = {"Host": "127.0.0.1:8765"}
            handler.client_address = ("127.0.0.1", 54321)
            handler._gate = lambda: True
            handler._authed = lambda q: True
            handler._json = lambda obj, code=200: captured.update(obj=obj, code=code)

            def fake_binary(provider_id):
                return f"/usr/local/bin/{provider_id}" if provider_id in ("claude", "codex", "antigravity") else None

            with mock.patch.object(toki_remote, "HOME", home), \
                 mock.patch.object(toki_remote, "discover_agents", return_value=active_agents), \
                 mock.patch.object(toki_remote, "find_provider_binary", side_effect=fake_binary), \
                 mock.patch.object(toki_remote, "discover_launch_hosts", return_value=[{"id": "tmux", "label": "tmux", "background": True}]), \
                 mock.patch.object(toki_remote, "warm_agy_models_async"), \
                 mock.patch.object(toki_remote, "codex_recent_files", return_value=[]), \
                 mock.patch.object(toki_remote, "opencode_query", return_value=[]):
                handler.do_GET()

            self.assertEqual(captured["code"], 200)
            by_id = {p["id"]: p for p in captured["obj"]["providers"]}
            self.assertEqual(set(by_id.keys()), {"claude", "codex", "antigravity"})
            self.assertIn("gemini-4-neon-valid", by_id["antigravity"]["models"])


class RemoteControlHardeningTests(unittest.TestCase):
    def setUp(self):
        with toki_remote.SPAWN_RATE_LOCK:
            toki_remote.SPAWN_TIMESTAMPS.clear()

    def test_malformed_and_spoofed_xff_hops_are_rejected(self):
        for bad in ("garbage", "garbage, 203.0.113.5", ", 100.64.0.1", "100.64.0.1, "):
            for policy in ("loopback", "tailnet", "private"):
                self.assertFalse(toki_remote.request_allowed("127.0.0.1", bad, policy), (bad, policy))
        # Rightmost untrusted hop wins when an appending proxy relays a spoofed header.
        self.assertFalse(toki_remote.request_allowed("127.0.0.1", "100.64.0.1, 203.0.113.5", "tailnet"))
        self.assertFalse(toki_remote.request_allowed("127.0.0.1", "203.0.113.5, 127.0.0.1", "tailnet"))
        self.assertTrue(toki_remote.request_allowed("127.0.0.1", "100.64.0.1, 127.0.0.1", "tailnet"))
        # Tunnel mode remains exempt by design.
        self.assertTrue(toki_remote.request_allowed("127.0.0.1", "garbage", "tunnel"))

    def test_terminal_spawn_uses_base64_and_rejects_control_chars(self):
        with tempfile.TemporaryDirectory() as d:
            canon_d = os.path.realpath(d)
            with mock.patch.object(toki_remote, "find_provider_binary", return_value="/usr/local/bin/claude"), \
                 mock.patch.object(toki_remote, "tmux_binary", return_value=None), \
                 mock.patch.object(toki_remote, "rex_binary", return_value=None), \
                 mock.patch.object(toki_remote.os.path, "isdir", side_effect=lambda p: p in (d, canon_d, "/System/Applications/Utilities/Terminal.app")), \
                 mock.patch.object(toki_remote.sys, "platform", "darwin"):
                res, err, code = toki_remote.spawn_session("claude", d, prompt="hi\x03id", host="terminal")
                self.assertIsNone(res)
                self.assertEqual(err, "invalid prompt")
                self.assertEqual(code, 400)
                with toki_remote.SPAWN_RATE_LOCK:
                    self.assertEqual(len(toki_remote.SPAWN_TIMESTAMPS), 0)

                scripts = []
                with mock.patch.object(toki_remote, "osascript", side_effect=lambda src: (scripts.append(src), True)[1]), \
                     mock.patch.object(toki_remote, "shell", return_value="11\n"):
                    res, err, code = toki_remote.spawn_session("claude", d, prompt="line1\n\tquote ' \" $HOME", host="terminal")
                self.assertIsNone(err)
                self.assertEqual(code, 200)
                self.assertIn("base64.b64decode", scripts[0])
                self.assertNotIn("$HOME", scripts[0])

    def test_send_tmux_input_passes_end_of_options_before_leading_hyphen(self):
        seen = []
        with mock.patch.object(toki_remote, "shell", side_effect=lambda cmd, timeout=5, input_text=None: (seen.append(cmd), "")[1]), \
             mock.patch.object(toki_remote.time, "sleep"):
            ok = toki_remote.send_tmux_input("/opt/homebrew/bin/tmux", "%1", "- [ ] check", None, raw=False)
        self.assertTrue(ok)
        self.assertEqual(seen[0][-3:], ["-l", "--", "- [ ] check"])

    def test_origin_allowed_enforces_scheme_and_authority(self):
        self.assertFalse(toki_remote.origin_allowed("javascript://mac.ts.net", "mac.ts.net"))
        self.assertFalse(toki_remote.origin_allowed("https://mac.ts.net/path", "mac.ts.net"))
        self.assertFalse(toki_remote.origin_allowed("https://user@mac.ts.net", "mac.ts.net"))
        self.assertFalse(toki_remote.origin_allowed("http://mac.ts.net", "mac.ts.net", expected_scheme="https"))
        self.assertTrue(toki_remote.origin_allowed("https://mac.ts.net", "mac.ts.net", expected_scheme="https"))

    def test_http_close_requires_close_token_and_rejects_recycled_pid(self):
        handler = toki_remote.Handler.__new__(toki_remote.Handler)
        captured = {}
        handler._read_body = lambda: json.dumps({"pid": 9003}).encode()
        handler._json = lambda obj, code=200: captured.update(obj=obj, code=code)
        handler._close()
        self.assertEqual(captured["code"], 400)
        self.assertIn("closeToken", captured["obj"]["error"])

        ro_proc = {"pid": 9003, "provider": "codex", "tty": None, "command": "/opt/homebrew/bin/codex"}
        tok = toki_remote.close_identity(9003, "codex", "/opt/homebrew/bin/codex")
        captured.clear()
        handler._read_body = lambda: json.dumps({"pid": 9003, "closeToken": tok}).encode()
        with mock.patch.object(toki_remote, "discover_agents", return_value=[ro_proc]), \
             mock.patch.object(toki_remote, "shell", return_value="/opt/homebrew/bin/codex --other\n"):
            handler._close()
        self.assertEqual(captured["code"], 410)

        captured.clear()
        handler._read_body = lambda: json.dumps({"pid": 9003, "closeToken": tok}).encode()
        with mock.patch.object(toki_remote, "discover_agents", return_value=[ro_proc]), \
             mock.patch.object(toki_remote, "shell", return_value="/opt/homebrew/bin/codex\n"), \
             mock.patch.object(toki_remote.os, "kill") as kill_mock:
            handler._close()
        self.assertEqual(captured["code"], 200)
        self.assertEqual(captured["obj"], {"ok": True, "pid": 9003, "how": "sigterm"})
        kill_mock.assert_called_once_with(9003, toki_remote.signal.SIGTERM)

    def test_handler_gate_handles_repeated_empty_and_proxy_headers(self):
        from email.message import Message

        def make_handler(headers_list, peer="127.0.0.1"):
            h = toki_remote.Handler.__new__(toki_remote.Handler)
            msg = Message()
            for k, v in headers_list:
                msg[k] = v
            h.headers = msg
            h.client_address = (peer, 50000)
            captured = {}
            h._json = lambda obj, code=200: captured.update(obj=obj, code=code)
            return h, captured

        with mock.patch.object(toki_remote, "ACCESS_POLICY", "tailnet"):
            # Repeated X-Forwarded-For headers: rightmost public hop fails tailnet.
            h1, c1 = make_handler([("Host", "mac.ts.net"), ("X-Forwarded-For", "100.64.0.1"), ("X-Forwarded-For", "203.0.113.5")])
            self.assertFalse(h1._gate())
            self.assertEqual(c1["code"], 403)

            # Present but empty/whitespace X-Forwarded-For on wire fails closed for loopback and non-loopback peers.
            for peer in ("127.0.0.1", "100.64.0.1"):
                for empty_val in ("", "   "):
                    h2, c2 = make_handler([("Host", "mac.ts.net"), ("X-Forwarded-For", empty_val)], peer=peer)
                    self.assertFalse(h2._gate())
                    self.assertEqual(c2["code"], 403)

            # Proxy marker header without X-Forwarded-For fails closed.
            h3, c3 = make_handler([("Host", "mac.ts.net"), ("X-Forwarded-Proto", "https")])
            self.assertFalse(h3._gate())
            self.assertEqual(c3["code"], 403)

            # Direct localhost without proxy markers stays allowed.
            h4, c4 = make_handler([("Host", "localhost:8765")])
            self.assertTrue(h4._gate())

            # A loopback proxy that omits X-Forwarded-For but asks for a remote Host fails closed.
            h5, c5 = make_handler([("Host", "mac.ts.net")])
            self.assertFalse(h5._gate())
            self.assertEqual(c5["code"], 403)

            # IPv6 zone IDs are not accepted in X-Forwarded-For.
            h6, c6 = make_handler([("Host", "mac.ts.net"), ("X-Forwarded-For", "fe80::1%en0")])
            self.assertFalse(h6._gate())
            self.assertEqual(c6["code"], 403)

            # IPv4-mapped IPv6 loopback Host is still direct localhost.
            h7, c7 = make_handler([("Host", "[::ffff:7f00:1]:8765")])
            self.assertTrue(h7._gate())

    def test_authority_parts_rejects_malformed_ports(self):
        self.assertEqual(toki_remote._authority_parts("mac.ts.net", 443), ("mac.ts.net", 443))
        self.assertEqual(toki_remote._authority_parts("mac.ts.net:443", 443), ("mac.ts.net", 443))
        self.assertEqual(toki_remote._authority_parts("[::1]:8765", 80), ("::1", 8765))
        self.assertIsNone(toki_remote._authority_parts("mac.ts.net:", 443))
        self.assertIsNone(toki_remote._authority_parts("mac.ts.net:⁴⁴³", 443))
        self.assertIsNone(toki_remote._authority_parts("mac.ts.net:999999999999", 443))
        self.assertIsNone(toki_remote._authority_parts("mac.ts.net:0", 443))
        self.assertIsNone(toki_remote._authority_parts("mac.ts.net:65536", 443))

    def test_int_param_allows_negative_pids_only_when_requested(self):
        q = {"pid": ["-123"], "offset": ["-4"]}
        self.assertEqual(toki_remote.int_param(q, "pid", allow_negative=True), -123)
        self.assertEqual(toki_remote.int_param(q, "pid"), 0)
        self.assertEqual(toki_remote.int_param(q, "offset"), 0)

    def test_send_rejects_non_object_json(self):
        handler = toki_remote.Handler.__new__(toki_remote.Handler)
        handler.path = "/api/send"
        handler.headers = {}
        handler.client_address = ("127.0.0.1", 50000)
        captured = {}
        handler._gate = lambda: True
        handler._authed = lambda q: True
        handler._read_body = lambda: b"[]"
        handler._json = lambda obj, code=200: captured.update(obj=obj, code=code)
        handler.do_POST()
        self.assertEqual(captured["code"], 400)
        self.assertEqual(captured["obj"]["error"], "bad json")

    def test_pair_rejects_non_object_json(self):
        handler = toki_remote.Handler.__new__(toki_remote.Handler)
        handler.headers = {}
        handler.client_address = ("127.0.0.1", 50000)
        captured = {}
        handler._read_body = lambda: b"[]"
        handler._json = lambda obj, code=200: captured.update(obj=obj, code=code)
        handler._pair({"token": [toki_remote.TOKEN]})
        self.assertEqual(captured["code"], 400)
        self.assertEqual(captured["obj"]["error"], "bad json")

    def test_handler_origin_scheme_matrix(self):
        from email.message import Message

        def post_status(headers_list, peer="127.0.0.1"):
            h = toki_remote.Handler.__new__(toki_remote.Handler)
            msg = Message()
            for k, v in headers_list:
                msg[k] = v
            h.headers = msg
            h.client_address = (peer, 50000)
            h.path = "/api/open"
            captured = {}
            h._json = lambda obj, code=200: captured.update(obj=obj, code=code)
            h._gate = lambda: True
            h._authed = lambda q: True
            h._open = lambda: captured.update(obj={"ok": True}, code=200)
            h.do_POST()
            return captured["code"]

        # HTTPS Tailscale Serve sends X-Forwarded-Proto: https -> rejects http Origin, accepts https.
        self.assertEqual(post_status([("Host", "mac.ts.net"), ("X-Forwarded-Proto", "https"), ("Origin", "http://mac.ts.net")]), 403)
        self.assertEqual(post_status([("Host", "mac.ts.net"), ("X-Forwarded-Proto", "https"), ("Origin", "https://mac.ts.net")]), 200)
        # Plain HTTP Tailscale Serve omits X-Forwarded-Proto -> allows http Origin, rejects https Origin.
        self.assertEqual(post_status([("Host", "mac.ts.net:8765"), ("Origin", "http://mac.ts.net:8765")]), 200)
        self.assertEqual(post_status([("Host", "mac.ts.net:8765"), ("Origin", "https://mac.ts.net:8765")]), 403)
        # Cloudflare Quick Tunnel is always HTTPS.
        self.assertEqual(post_status([("Host", "abc.trycloudflare.com"), ("Origin", "http://abc.trycloudflare.com")]), 403)
        self.assertEqual(post_status([("Host", "abc.trycloudflare.com"), ("Origin", "https://abc.trycloudflare.com")]), 200)
        # Direct localhost is HTTP only.
        self.assertEqual(post_status([("Host", "localhost:8765"), ("Origin", "https://localhost:8765")]), 403)
        self.assertEqual(post_status([("Host", "localhost:8765"), ("Origin", "http://localhost:8765")]), 200)
        # A proxy that preserves the default port in Host still matches an Origin that omits it.
        self.assertEqual(post_status([("Host", "mac.ts.net:443"), ("X-Forwarded-Proto", "https"), ("Origin", "https://mac.ts.net")]), 200)
        self.assertEqual(post_status([("Host", "mac.ts.net"), ("X-Forwarded-Proto", "https"), ("Origin", "https://mac.ts.net:443")]), 200)
        # Bracketed IPv6 literals compare by host and port.
        self.assertEqual(post_status([("Host", "[::1]:8765"), ("Origin", "http://[::1]:8765")]), 200)

    def test_terminal_runner_quotes_cwd_and_argv(self):
        import subprocess
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            argv = ["/bin/echo", "hello world", "quote'\"", "unicode-✓", "line\nbreak"]
            command = toki_remote.terminal_runner_command(tmp, argv)
            self.assertIn(" -I ", command)
            result = subprocess.run(
                ["/bin/sh", "-c", command],
                capture_output=True,
                text=True,
                timeout=10,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "hello world quote'\" unicode-✓ line\nbreak\n")

    def test_close_session_rechecks_token_before_sigterm_fallback(self):
        pid = 9004
        command = "/opt/homebrew/bin/codex"
        token = toki_remote.close_identity(pid, "codex", command)
        agent = {"pid": pid, "provider": "codex", "tty": None, "command": command}
        with mock.patch.object(toki_remote, "discover_agents", return_value=[agent]), \
             mock.patch.object(toki_remote, "shell", side_effect=[command + "\n", command + " --changed\n"]), \
             mock.patch.object(toki_remote.os, "kill") as kill_mock:
            result, err, code = toki_remote.close_session(pid, close_token=token, require_token=True)
        self.assertIsNone(result)
        self.assertEqual(code, 410)
        kill_mock.assert_not_called()


class BodyReadDeadlineTests(unittest.TestCase):
    """The socket timeout measures inactivity, so a buffered read could outlive the deadline."""

    def _handler(self, length):
        import socket

        left, right = socket.socketpair()
        self.addCleanup(left.close)
        self.addCleanup(right.close)
        handler = toki_remote.Handler.__new__(toki_remote.Handler)
        handler.headers = {"Content-Length": str(length)}
        handler.connection = left
        handler.rfile = left.makefile("rb")
        self.addCleanup(handler.rfile.close)
        return handler, right

    def _trickle(self, sock, total, interval):
        import threading

        stop = threading.Event()

        def run():
            try:
                for _ in range(total):
                    if stop.is_set():
                        return
                    sock.sendall(b"x")
                    time.sleep(interval)
            except OSError:
                pass

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        self.addCleanup(stop.set)

    def test_slow_trickle_is_cut_off_at_the_deadline(self):
        # 100 bytes at 20 ms apart takes two seconds, far past a 0.25 s deadline.
        handler, writer = self._handler(100)
        self._trickle(writer, 100, 0.02)
        started = time.monotonic()
        with mock.patch.object(toki_remote, "BODY_READ_TIMEOUT", 0.25):
            body = handler._read_body()
        elapsed = time.monotonic() - started
        self.assertIsNone(body)
        self.assertLess(elapsed, 1.5, "the upload slot was held past the deadline")

    def test_an_upload_inside_the_deadline_still_completes(self):
        handler, writer = self._handler(40)
        self._trickle(writer, 40, 0.01)
        with mock.patch.object(toki_remote, "BODY_READ_TIMEOUT", 5):
            body = handler._read_body()
        self.assertEqual(body, b"x" * 40)


class ConnectionLimitTests(unittest.TestCase):
    def test_request_reader_shares_one_deadline_until_body_reads_begin(self):
        connection = mock.Mock()
        connection.recv_into.return_value = 1
        with mock.patch.object(toki_remote.time, "monotonic", side_effect=[0, 2, 7, 10]):
            reader = toki_remote.RequestReader(connection)
            buffer = bytearray(1)
            self.assertEqual(reader.readinto(buffer), 1)
            connection.settimeout.assert_called_with(8)
            self.assertEqual(reader.readinto(buffer), 1)
            connection.settimeout.assert_called_with(3)
            with self.assertRaises(TimeoutError):
                reader.readinto(buffer)
            reader.headers_finished()
            connection.settimeout.assert_called_with(toki_remote.BODY_READ_TIMEOUT)
            self.assertEqual(reader.readinto(buffer), 1)

    def test_worker_slot_is_reused_when_a_request_finishes(self):
        server = object.__new__(toki_remote.RemoteControlHTTPServer)
        server.active_connections = threading.BoundedSemaphore(1)
        server.shutdown_request = mock.Mock()
        peer = ("127.0.0.1", 0)
        with mock.patch.object(toki_remote.ThreadingHTTPServer, "process_request") as start, \
             mock.patch.object(toki_remote.ThreadingHTTPServer, "process_request_thread"):
            server.process_request("first", peer)
            server.process_request("over-capacity", peer)
            server.shutdown_request.assert_called_once_with("over-capacity")
            start.assert_called_once_with("first", peer)
            server.process_request_thread("first", peer)
            server.process_request("next", peer)
            start.assert_called_with("next", peer)


if __name__ == "__main__":
    unittest.main()
