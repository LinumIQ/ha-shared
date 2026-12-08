"""Tests of app/integration_api.py (DESIGN 7): the token file, the client
list, the access decision for /integration/ paths, the refusal, the payload's
common keys and the discovery announcer against a fake Supervisor.

Standard library only. Run from the repository root:

    python3 -m unittest discover -s app/tests -v

INTEGRATION_API_DIR=<folder> tests a copy instead (for example the one the
sync tool places in an app's panel folder).
"""
from __future__ import annotations

import asyncio
import ipaddress
import json
import logging
import os
import socket
import stat
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

MODULE_DIR = Path(os.environ.get("INTEGRATION_API_DIR") or Path(__file__).resolve().parents[1])
sys.path.insert(0, str(MODULE_DIR))

import integration_api as ia  # noqa: E402

TOKEN = "tok_" + "A1b2C3d4" * 5  # 44 characters of the URL-safe alphabet: a valid token
CORE = ("172.30.32.1", 40000)
INGRESS = ("172.30.32.2", 40000)
OTHER_APP = ("172.30.33.7", 40000)
LOOPBACK = ("127.0.0.1", 40000)
CLIENTS = ia.parse_clients(ia.DEFAULT_CLIENTS)


def scope(path=ia.STATUS_PATH, method="GET", client=CORE, auth: object = f"Bearer {TOKEN}",
          kind="http", extra_headers=()):
    headers = [(b"host", b"fdbe5e59-caddy-mtls:8099")]
    if isinstance(auth, (list, tuple)):
        headers += [(b"authorization", a.encode("latin-1")) for a in auth]
    elif auth is not None:
        headers.append((b"authorization", str(auth).encode("latin-1")))
    headers += list(extra_headers)
    return {"type": kind, "method": method, "path": path, "raw_path": path.encode("utf-8"),
            "client": client, "headers": headers}


def run_refuse(sc, decision):
    sent = []

    async def send(message):
        sent.append(message)

    asyncio.run(ia.refuse(sc, send, decision))
    return sent


class PathTests(unittest.TestCase):
    def test_normalize_path(self):
        self.assertEqual(ia.normalize_path("//integration/v1/status"), "/integration/v1/status")
        self.assertEqual(ia.normalize_path("///"), "/")
        self.assertEqual(ia.normalize_path("/a//b"), "/a//b")
        self.assertEqual(ia.normalize_path(""), "")

    def test_normalize_scope(self):
        sc = scope("//integration/v1/status")
        new = ia.normalize_scope(sc)
        self.assertEqual(new["path"], "/integration/v1/status")
        self.assertEqual(new["raw_path"], b"/integration/v1/status")
        self.assertEqual(sc["path"], "//integration/v1/status")  # the original is not changed
        plain = scope("/integration/v1/status")
        self.assertIs(ia.normalize_scope(plain), plain)
        # raw_path keeps its encoding; only the leading slashes go.
        sc = dict(scope("//%69ntegration"), raw_path=b"//%69ntegration")
        self.assertEqual(ia.normalize_scope(sc)["raw_path"], b"/%69ntegration")
        self.assertNotIn("raw_path", ia.normalize_scope({"type": "http", "path": "//x"}))

    def test_is_integration_path(self):
        for path in ("/integration/v1/status", "/integration/", "/integration", "//integration/v1/status",
                     "/integration/v1/status/", "/integration/x"):
            with self.subTest(path=path):
                self.assertTrue(ia.is_integration_path(path))
        for path in ("/", "/integrations", "/integrationx/v1", "/Integration/v1/status", "/_health",
                     "/static/../integration/v1/status", "/api/state", "integration/v1/status", ""):
            with self.subTest(path=path):
                self.assertFalse(ia.is_integration_path(path))

    def test_mark_and_passed_check(self):
        sc = scope()
        self.assertFalse(ia.passed_check(sc))
        self.assertTrue(ia.passed_check(ia.mark(sc, True)))
        self.assertFalse(ia.passed_check(ia.mark(sc, False)))
        self.assertFalse(ia.passed_check(ia.mark(sc, "yes")))  # only True itself
        self.assertFalse(ia.passed_check(dict(sc, **{ia.SCOPE_FLAG: 1})))
        self.assertNotIn(ia.SCOPE_FLAG, sc)


class TokenTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.path = self.dir / "integration_token"

    def tearDown(self):
        self.tmp.cleanup()

    def test_created_once_mode_0600_and_reused(self):
        with self.assertLogs("integration-api", level="DEBUG") as logs:
            token = ia.load_or_create_token(self.path)
        self.assertRegex(token, r"^[A-Za-z0-9_-]{43}$")
        self.assertEqual(self.path.read_text(), token)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        self.assertEqual(ia.load_or_create_token(self.path), token)
        self.assertEqual(ia.load_or_create_token(self.path), token)
        self.assertEqual(sorted(p.name for p in self.dir.iterdir()), ["integration_token"])
        self.assertNotIn(token, "\n".join(logs.output))

    def test_tokens_differ_between_installations(self):
        other = self.dir / "other"
        self.assertNotEqual(ia.load_or_create_token(self.path), ia.load_or_create_token(other))

    def test_damaged_or_empty_file_is_replaced(self):
        for content in (b"", b"   \n", b"short", b"x" * 300, b"has space " + b"a" * 40, b"\xff\xfe" + b"a" * 50,
                        b"tok\x00" + b"a" * 50, ("ä" * 50).encode("utf-8")):
            with self.subTest(content=content[:12]):
                self.path.write_bytes(content)
                os.chmod(self.path, 0o644)
                with self.assertLogs("integration-api", level="WARNING") as logs:
                    token = ia.load_or_create_token(self.path)
                self.assertRegex(token, r"^[A-Za-z0-9_-]{43}$")
                self.assertEqual(self.path.read_text(), token)
                self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
                self.assertIn("empty or damaged", "\n".join(logs.output))
                self.assertNotIn(token, "\n".join(logs.output))

    def test_valid_file_with_newline_is_kept_and_mode_fixed(self):
        self.path.write_text(TOKEN + "\n")
        os.chmod(self.path, 0o644)
        self.assertEqual(ia.load_or_create_token(self.path), TOKEN)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        self.assertEqual(self.path.read_text(), TOKEN + "\n")  # not rewritten

    def test_write_is_atomic(self):
        """A failure before the rename leaves the old file and no temporary
        file; the new file is complete or absent."""
        self.path.write_bytes(b"damaged")
        with mock.patch.object(ia.os, "replace", side_effect=OSError("disk full")), \
                self.assertLogs("integration-api", level="WARNING"):
            with self.assertRaises(OSError):
                ia.load_or_create_token(self.path)
        self.assertEqual(self.path.read_bytes(), b"damaged")
        self.assertEqual(sorted(p.name for p in self.dir.iterdir()), ["integration_token"])
        with mock.patch.object(ia.os, "replace", wraps=os.replace) as replace, \
                self.assertLogs("integration-api", level="WARNING"):
            token = ia.load_or_create_token(self.path)
        replace.assert_called_once()
        src, dst = replace.call_args[0]
        self.assertEqual(Path(dst), self.path)
        self.assertEqual(Path(src).parent, self.dir)
        self.assertTrue(Path(src).name.startswith(".integration_token."))
        self.assertEqual(self.path.read_text(), token)

    def test_unwritable_folder_raises(self):
        missing = self.dir / "no" / "such" / "integration_token"
        with self.assertRaises(OSError):
            ia.load_or_create_token(missing)

    def test_a_folder_at_the_path_raises_and_stays(self):
        """A folder is the one thing that is not replaced: the caller serves
        no integration API (503)."""
        self.path.mkdir()
        (self.path / "inside").write_text("x")
        # No "a new token replaces it" line: nothing is replaced. (assertRaises
        # inside, so that assertNoLogs sees the block end without an error.)
        with self.assertNoLogs("integration-api", level="WARNING"), self.assertRaises(OSError):
            ia.load_or_create_token(self.path)
        self.assertTrue(self.path.is_dir())
        self.assertEqual([p.name for p in self.path.iterdir()], ["inside"])
        self.assertEqual(sorted(p.name for p in self.dir.iterdir()), ["integration_token"])

    def test_symlink_is_never_followed_and_is_replaced(self):
        """A symbolic link - here to a file with a valid token elsewhere -
        is not used: a regular file with a new token replaces the link
        itself; the target keeps its contents and its mode."""
        elsewhere = tempfile.TemporaryDirectory()
        self.addCleanup(elsewhere.cleanup)
        target = Path(elsewhere.name) / "other_token"
        target.write_text(TOKEN)
        os.chmod(target, 0o644)
        self.path.symlink_to(target)
        with self.assertLogs("integration-api", level="WARNING") as logs:
            token = ia.load_or_create_token(self.path)
        self.assertNotEqual(token, TOKEN)
        self.assertRegex(token, r"^[A-Za-z0-9_-]{43}$")
        self.assertFalse(self.path.is_symlink())
        self.assertTrue(self.path.is_file())
        self.assertEqual(self.path.read_text(), token)
        self.assertEqual(stat.S_IMODE(self.path.lstat().st_mode), 0o600)
        self.assertEqual(target.read_text(), TOKEN)
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o644)
        self.assertIn("empty or damaged", "\n".join(logs.output))
        self.assertNotIn(TOKEN, "\n".join(logs.output))
        # A link to a folder and a dangling link: replaced the same way.
        for link_target in (Path(elsewhere.name), Path(elsewhere.name) / "missing"):
            with self.subTest(link_target=link_target.name):
                self.path.unlink()
                self.path.symlink_to(link_target)
                with self.assertLogs("integration-api", level="WARNING"):
                    token = ia.load_or_create_token(self.path)
                self.assertFalse(self.path.is_symlink())
                self.assertEqual(self.path.read_text(), token)
        self.assertEqual(sorted(p.name for p in Path(elsewhere.name).iterdir()), ["other_token"])

    def test_hard_link_is_not_used_and_is_replaced(self):
        """A hard link - the path and a file elsewhere on the same file
        system are one file with a valid token (O_NOFOLLOW does not see
        it) - is not used either: a regular file with a new token replaces
        the path's entry; the file elsewhere keeps its contents and its
        mode and is a file of its own again."""
        elsewhere = self.dir / "elsewhere"
        elsewhere.mkdir()
        target = elsewhere / "other_token"
        target.write_text(TOKEN)
        os.chmod(target, 0o644)
        os.link(target, self.path)
        self.assertEqual(self.path.stat().st_nlink, 2)
        with self.assertLogs("integration-api", level="WARNING") as logs:
            token = ia.load_or_create_token(self.path)
        self.assertNotEqual(token, TOKEN)
        self.assertRegex(token, r"^[A-Za-z0-9_-]{43}$")
        self.assertEqual(self.path.read_text(), token)
        info = self.path.lstat()
        self.assertTrue(stat.S_ISREG(info.st_mode))
        self.assertEqual((info.st_nlink, stat.S_IMODE(info.st_mode)), (1, 0o600))
        self.assertEqual(target.read_text(), TOKEN)
        self.assertEqual((target.stat().st_nlink, stat.S_IMODE(target.stat().st_mode)), (1, 0o644))
        self.assertIn("empty or damaged", "\n".join(logs.output))
        self.assertNotIn(TOKEN, "\n".join(logs.output))

    def test_fifo_is_not_waited_on_and_is_replaced(self):
        """A FIFO is not read (reading it would wait for a writer for ever):
        load_or_create_token returns at once and a regular file replaces it.
        Run in a thread, so that a regression fails by timeout instead of
        hanging the suite."""
        os.mkfifo(self.path, 0o600)
        result: dict = {}

        def load():
            try:
                with self.assertLogs("integration-api", level="WARNING"):
                    result["token"] = ia.load_or_create_token(self.path)
            except BaseException as exc:  # noqa: BLE001 - reported below
                result["error"] = exc

        thread = threading.Thread(target=load, daemon=True)
        thread.start()
        thread.join(5)
        if thread.is_alive():
            # Release the reader that waits for a writer, then fail.
            try:
                os.close(os.open(self.path, os.O_WRONLY | os.O_NONBLOCK))
            except OSError:
                pass
            thread.join(5)
            self.fail("load_or_create_token waited on a FIFO")
        self.assertNotIn("error", result)
        self.assertTrue(stat.S_ISREG(self.path.lstat().st_mode))
        self.assertEqual(self.path.read_text(), result["token"])
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)

    def test_only_a_regular_file_is_read(self):
        """A device (here: fstat reports a character device for a file that
        holds a valid token - creating a real one needs root) is not read
        and not used; a regular file replaces it."""
        self.path.write_text(TOKEN)
        os.chmod(self.path, 0o600)
        real_fstat = os.fstat

        def as_device(fd):
            return os.stat_result((stat.S_IFCHR | 0o600, *tuple(real_fstat(fd))[1:]))

        with mock.patch.object(ia.os, "fstat", side_effect=as_device) as fstat, \
                mock.patch.object(ia.os, "read", side_effect=AssertionError("read")), \
                self.assertLogs("integration-api", level="WARNING"):
            token = ia.load_or_create_token(self.path)
        fstat.assert_called()
        self.assertNotEqual(token, TOKEN)
        self.assertEqual(self.path.read_text(), token)

    def test_oversized_file_is_replaced(self):
        """At most TOKEN_FILE_MAX bytes: a valid token followed by more
        padding than that is damaged (and not read whole)."""
        self.assertEqual(ia.TOKEN_FILE_MAX, 1024)
        padding = ia.TOKEN_FILE_MAX - len(TOKEN)
        self.path.write_text(TOKEN + "\n" * padding)  # exactly the limit: kept
        os.chmod(self.path, 0o600)
        self.assertEqual(ia.load_or_create_token(self.path), TOKEN)
        for size in (ia.TOKEN_FILE_MAX + 1, 1 << 20):
            with self.subTest(size=size):
                self.path.write_text(TOKEN + "\n" * (size - len(TOKEN)))
                with mock.patch.object(ia.os, "read", wraps=os.read) as read, \
                        self.assertLogs("integration-api", level="WARNING"):
                    token = ia.load_or_create_token(self.path)
                self.assertNotEqual(token, TOKEN)
                self.assertEqual(self.path.read_text(), token)
                for call in read.call_args_list:
                    self.assertLessEqual(call.args[1], ia.TOKEN_FILE_MAX + 1)

    def test_mode_is_fixed_through_the_descriptor(self):
        """The mode of a kept file is set with fchmod on the descriptor that
        was read, never by path (a path can be swapped in between)."""
        self.path.write_text(TOKEN)
        os.chmod(self.path, 0o644)
        with mock.patch.object(ia.os, "chmod", side_effect=AssertionError("chmod by path")), \
                mock.patch.object(ia.os, "fchmod", wraps=os.fchmod) as fchmod:
            self.assertEqual(ia.load_or_create_token(self.path), TOKEN)
        fchmod.assert_called_once()
        self.assertEqual(fchmod.call_args[0][1], 0o600)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        # Already 0600: nothing to change.
        with mock.patch.object(ia.os, "fchmod", wraps=os.fchmod) as fchmod:
            self.assertEqual(ia.load_or_create_token(self.path), TOKEN)
        fchmod.assert_not_called()

    def test_token_file_from_env(self):
        self.assertEqual(ia.token_file_from_env({}), Path("/data/integration_token"))
        self.assertEqual(ia.token_file_from_env({"INTEGRATION_TOKEN_FILE": "/tmp/x"}), Path("/tmp/x"))


class ClientTests(unittest.TestCase):
    def test_parse_clients(self):
        nets = ia.parse_clients(" 172.30.32.1, 10.0.0.0/8 ,, ::1, fd0c:ac1e:2100::/48,192.168.1.5/24")
        self.assertEqual([str(n) for n in nets],
                         ["172.30.32.1/32", "10.0.0.0/8", "::1/128", "fd0c:ac1e:2100::/48", "192.168.1.0/24"])
        self.assertEqual(ia.parse_clients(""), [])
        self.assertEqual(ia.parse_clients(" , "), [])

    def test_invalid_entries_are_skipped_and_logged_sanitised(self):
        with self.assertLogs("integration-api", level="ERROR") as logs:
            nets = ia.parse_clients("homeassistant,172.30.32.1,300.1.1.1,bad\nline")
        self.assertEqual([str(n) for n in nets], ["172.30.32.1/32"])
        self.assertEqual(len(logs.output), 3)
        self.assertTrue(all("\n" not in line for line in logs.output))

    def test_clients_from_env(self):
        self.assertEqual([str(n) for n in ia.clients_from_env({})], ["172.30.32.1/32"])
        self.assertEqual([str(n) for n in ia.clients_from_env({"INTEGRATION_CLIENTS": "127.0.0.2"})],
                         ["127.0.0.2/32"])
        self.assertEqual(ia.clients_from_env({"INTEGRATION_CLIENTS": ""}), [])

    def test_peer_address(self):
        self.assertEqual(ia.peer_address({"client": ("172.30.32.1", 1)}), ipaddress.ip_address("172.30.32.1"))
        self.assertEqual(ia.peer_address({"client": ["::ffff:172.30.32.1", 1]}),
                         ipaddress.ip_address("172.30.32.1"))
        self.assertEqual(ia.peer_address({"client": ("fe80::1%eth0", 1)}), ipaddress.ip_address("fe80::1"))
        for client in (None, (), ("",), ("homeassistant", 1), (None, 1), (b"172.30.32.1", 1), 5):
            with self.subTest(client=client):
                self.assertIsNone(ia.peer_address({"client": client}))
        self.assertIsNone(ia.peer_address({}))

    def test_peer_allowed(self):
        self.assertTrue(ia.peer_allowed({"client": CORE}, CLIENTS))
        self.assertTrue(ia.peer_allowed({"client": ("::ffff:172.30.32.1", 1)}, CLIENTS))
        for client in (INGRESS, OTHER_APP, LOOPBACK, ("::1", 1), None):
            with self.subTest(client=client):
                self.assertFalse(ia.peer_allowed({"client": client}, CLIENTS))
        self.assertFalse(ia.peer_allowed({"client": CORE}, []))
        self.assertTrue(ia.peer_allowed({"client": ("10.1.2.3", 1)}, ia.parse_clients("10.0.0.0/8")))


class CheckTests(unittest.TestCase):
    """Every row of DESIGN 7.2's table for a path below /integration/."""

    def test_right_peer_right_token(self):
        for method in ("GET", "HEAD"):
            with self.subTest(method=method):
                decision = ia.check(scope(method=method), TOKEN, CLIENTS)
                self.assertTrue(decision.allowed)
                self.assertEqual(decision, ia.ALLOWED)

    def test_wrong_peer_is_403_whatever_else(self):
        for client in (INGRESS, OTHER_APP, LOOPBACK, None, ("garbage", 1)):
            for auth in (f"Bearer {TOKEN}", None, "Bearer wrong"):
                for path in (ia.STATUS_PATH, "/integration/unknown"):
                    with self.subTest(client=client, auth=auth, path=path):
                        decision = ia.check(scope(path=path, client=client, auth=auth), TOKEN, CLIENTS)
                        self.assertEqual(decision.status, 403)
                        self.assertEqual(decision.headers, ())

    def test_missing_or_wrong_token_is_401(self):
        for auth in (None, "", "Bearer", "Bearer ", "Bearer wrong", f"Basic {TOKEN}", f"Token {TOKEN}", TOKEN,
                     f"Bearer {TOKEN[:-1]}", f"Bearer {TOKEN}x", f"Bearer x{TOKEN}", f"Bearer {TOKEN.lower()}",
                     [f"Bearer {TOKEN}", f"Bearer {TOKEN}"], [f"Bearer {TOKEN}", "Bearer wrong"]):
            for path in (ia.STATUS_PATH, "/integration/unknown"):
                for method in ("GET", "POST"):
                    with self.subTest(auth=auth, path=path, method=method):
                        decision = ia.check(scope(path=path, method=method, auth=auth), TOKEN, CLIENTS)
                        self.assertEqual(decision.status, 401)
                        self.assertIn(("WWW-Authenticate", "Bearer"), decision.headers)

    def test_scheme_is_case_insensitive(self):
        for auth in (f"bearer {TOKEN}", f"BEARER {TOKEN}", f"Bearer   {TOKEN}  "):
            with self.subTest(auth=auth):
                self.assertTrue(ia.check(scope(auth=auth), TOKEN, CLIENTS).allowed)

    def test_comparison_is_constant_time(self):
        with mock.patch.object(ia.hmac, "compare_digest", wraps=ia.hmac.compare_digest) as cmp:
            ia.check(scope(auth="Bearer wrong"), TOKEN, CLIENTS)
        cmp.assert_called_once_with(b"wrong", TOKEN.encode())

    def test_no_server_token_serves_nothing(self):
        for auth in ("Bearer ", None, f"Bearer {TOKEN}"):
            with self.subTest(auth=auth):
                self.assertEqual(ia.check(scope(auth=auth), "", CLIENTS).status, 503)
        self.assertEqual(ia.check(scope(client=INGRESS), "", CLIENTS).status, 403)

    def test_unknown_path_is_404(self):
        for path in ("/integration", "/integration/", "/integration/v1/status/", "/integration/v2/status",
                     "/integration/v1/Status", "/integration/v1/status/x"):
            with self.subTest(path=path):
                self.assertEqual(ia.check(scope(path=path), TOKEN, CLIENTS).status, 404)
        # The path is taken after collapsing leading slashes.
        self.assertTrue(ia.check(scope(path="//integration/v1/status"), TOKEN, CLIENTS).allowed)
        # An app may serve more paths.
        self.assertTrue(ia.check(scope(path="/integration/v1/x"), TOKEN, CLIENTS,
                                 paths={"/integration/v1/x"}).allowed)

    def test_other_methods_are_405(self):
        for method in ("POST", "PUT", "PATCH", "DELETE", "OPTIONS", "TRACE", "get", None):
            with self.subTest(method=method):
                decision = ia.check(scope(method=method), TOKEN, CLIENTS)
                self.assertEqual(decision.status, 405)
                self.assertIn(("Allow", "GET, HEAD"), decision.headers)

    def test_websocket_is_refused(self):
        self.assertEqual(ia.check(scope(kind="websocket"), TOKEN, CLIENTS).status, 403)
        self.assertEqual(ia.check(dict(scope(), type="lifespan"), TOKEN, CLIENTS).status, 403)

    def test_decides_from_the_scope_only(self):
        """Host, X-Forwarded-For, X-Real-IP or Forwarded never make a peer."""
        forged = [(b"x-forwarded-for", b"172.30.32.1"), (b"x-real-ip", b"172.30.32.1"),
                  (b"forwarded", b"for=172.30.32.1"), (b"host", b"172.30.32.1")]
        self.assertEqual(ia.check(scope(client=INGRESS, extra_headers=forged), TOKEN, CLIENTS).status, 403)


class RefuseTests(unittest.TestCase):
    def test_refusal_is_short_text_with_headers_and_one_log_line(self):
        sc = scope(client=INGRESS, auth=f"Bearer {TOKEN}")
        with self.assertLogs("integration-api", level="WARNING") as logs:
            sent = run_refuse(sc, ia.FORBIDDEN)
        start, body = sent
        self.assertEqual(start["type"], "http.response.start")
        self.assertEqual(start["status"], 403)
        headers = dict(start["headers"])
        self.assertEqual(headers[b"content-type"], b"text/plain; charset=utf-8")
        self.assertEqual(headers[b"cache-control"], b"no-store")
        self.assertEqual(headers[b"content-length"], str(len(body["body"])).encode())
        self.assertEqual(body["body"], b"Forbidden.")
        self.assertEqual(len(logs.output), 1)
        self.assertIn("refused GET /integration/v1/status from 172.30.32.2 (403 Forbidden)", logs.output[0])
        self.assertNotIn(TOKEN, logs.output[0])

    def test_401_carries_www_authenticate(self):
        with self.assertLogs("integration-api", level="WARNING"):
            start, body = run_refuse(scope(auth="Bearer wrong-secret-value"), ia.UNAUTHORIZED)
        self.assertEqual(start["status"], 401)
        self.assertEqual(dict(start["headers"])[b"www-authenticate"], b"Bearer")
        self.assertEqual(body["body"], b"Unauthorized.")

    def test_405_carries_allow(self):
        with self.assertLogs("integration-api", level="WARNING"):
            start, _ = run_refuse(scope(method="POST"), ia.METHOD_NOT_ALLOWED)
        self.assertEqual(dict(start["headers"])[b"allow"], b"GET, HEAD")

    def test_head_has_no_body(self):
        with self.assertLogs("integration-api", level="WARNING"):
            start, body = run_refuse(scope(method="HEAD"), ia.UNAUTHORIZED)
        self.assertEqual(body["body"], b"")
        self.assertEqual(dict(start["headers"])[b"content-length"], b"13")

    def test_log_line_is_sanitised_and_has_no_header_value(self):
        sc = scope(path="/integration/\x1b[31mred\nnext line" + "x" * 500, method="G\rET",
                   client=("172.30.32.1\n", 1), auth="Bearer my-guess-at-the-token")
        with self.assertLogs("integration-api", level="WARNING") as logs:
            ia.log_refusal(sc, ia.UNAUTHORIZED)
        line = logs.records[0].getMessage()
        self.assertNotIn("\n", line)
        self.assertNotIn("\r", line)
        self.assertNotIn("\x1b", line)
        self.assertNotIn("my-guess", line)
        self.assertLess(len(line), 300)
        self.assertIn("...", line)

    def test_websocket_is_closed(self):
        with self.assertLogs("integration-api", level="WARNING"):
            sent = run_refuse(scope(kind="websocket"), ia.FORBIDDEN)
        self.assertEqual(sent, [{"type": "websocket.close", "code": 1008}])

    def test_503_is_logged_at_most_once_per_interval(self):
        """The integration polls every 30 s and gets 503 for as long as the
        app has no token: one line at once, then at most one per
        UNAVAILABLE_LOG_INTERVAL; every 503 is still answered, and other
        refusals (a 401 in between) keep their line per request."""
        self.assertEqual(ia.UNAVAILABLE_LOG_INTERVAL, 3600)
        clock = [5000.0]
        statuses = []

        def poll(decision=ia.UNAVAILABLE, times=1):
            for _ in range(times):
                statuses.append(run_refuse(scope(), decision)[0]["status"])
                clock[0] += 30

        with mock.patch.object(ia, "_clock", lambda: clock[0]), \
                mock.patch.object(ia, "_unavailable_logged_at", None), \
                self.assertLogs("integration-api", level="WARNING") as logs:
            poll(times=50)                      # 0 .. 1470 s: one line
            poll(ia.UNAUTHORIZED, times=2)      # two lines
            poll(times=50)                      # .. 3030 s: none
            clock[0] = 5000.0 + 3599
            poll()                              # just inside the interval: none
            clock[0] = 5000.0 + 3600
            poll(times=20)                      # one line, then quiet again
            self.assertIsNotNone(ia._unavailable_logged_at)
        self.assertEqual(statuses, [503] * 50 + [401] * 2 + [503] * 71)
        lines = [r.getMessage() for r in logs.records]
        self.assertEqual(len(lines), 4, lines)
        self.assertIn("(503 Integration API not available); further 503 refusals are logged at most once "
                      "per 1 h", lines[0])
        self.assertIn("(401 Unauthorized)", lines[1])
        self.assertIn("(401 Unauthorized)", lines[2])
        self.assertNotIn("further", lines[1])
        self.assertIn("(503 Integration API not available)", lines[3])

    def test_503_limit_is_shared_between_threads(self):
        """Many threads refusing at the same moment: still one line."""
        with mock.patch.object(ia, "_unavailable_logged_at", None), \
                self.assertLogs("integration-api", level="WARNING") as logs:
            threads = [threading.Thread(target=ia.log_refusal, args=(scope(), ia.UNAVAILABLE)) for _ in range(20)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join(5)
        self.assertEqual(len(logs.output), 1)


class PayloadTests(unittest.TestCase):
    def test_base_payload(self):
        self.assertEqual(ia.base_payload("caddy_mtls", False),
                         {"api": 1, "app": "caddy_mtls", "problem": False, "messages": []})
        self.assertIs(ia.base_payload("x", 1)["problem"], True)

    def test_messages_are_limited_and_sanitised(self):
        msgs = ["one\nline", "", "two", "one\nline", "x" * 500, "four", "five", "six", "seven"]
        out = ia.clean_messages(msgs)
        self.assertEqual(out[:2], ["one line", "two"])
        self.assertEqual(len(out), 5)
        self.assertEqual(len(out[2]), 200)
        self.assertTrue(out[2].endswith("..."))
        self.assertEqual(ia.clean_messages([f"key {TOKEN} leaked"], secrets=[TOKEN]), ["key <redacted> leaked"])

    def test_sanitize_text(self):
        self.assertEqual(ia.sanitize_text("a‮b\tc\x00d"), "a b c d")
        self.assertEqual(ia.sanitize_text(None), "None")
        self.assertEqual(ia.sanitize_text("abcdef", 5), "ab...")
        self.assertEqual(ia.sanitize_text("ab", 5, secrets=["ab", "x"]), "ab")  # too short to redact

    def test_a_secret_across_the_limit_leaves_nothing(self):
        """Redact first, then cut: a secret that straddles the limit leaves
        no part of itself (cutting first would keep its start and hide the
        rest from the redaction)."""
        grams = {TOKEN[i:i + 4] for i in range(len(TOKEN) - 3)}
        limit = 60
        for offset in range(limit - len(TOKEN) - 3, limit + 3):
            text = "#" * offset + TOKEN + " and more text after it"
            for out in (ia.sanitize_text(text, limit, [TOKEN]), ia.clean_messages([text], [TOKEN])[0]):
                with self.subTest(offset=offset, out=out):
                    self.assertFalse([g for g in grams if g in out], out)


# ---------------------------------------------------------------------------
# Announcer
# ---------------------------------------------------------------------------

class FakeSupervisor:
    """A local HTTP server that answers POST /discovery with scripted
    answers (status, JSON body) and records every request."""

    def __init__(self, answers=None, default=(200, {"result": "ok", "data": {"uuid": "abc123"}})):
        self.answers = list(answers or [])
        self.default = default
        self.requests: list[dict] = []
        self.done = threading.Event()
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                length = int(self.headers.get("Content-Length") or 0)
                fake.requests.append({
                    "path": self.path,
                    "headers": dict(self.headers.items()),
                    "body": self.rfile.read(length),
                })
                status, body, *extra = fake.answers.pop(0) if fake.answers else fake.default
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(status)
                for name, value in (extra[0] if extra else {}).items():
                    self.send_header(name, value)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                if 200 <= status < 300:
                    fake.done.set()

            do_GET = do_POST  # noqa: N815 - a redirect target answers GET too

            def log_message(self, *args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05},
                                       daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class RecordingStop(threading.Event):
    """A stop event whose wait() records the pause and returns at once."""

    def __init__(self):
        super().__init__()
        self.pauses: list[float] = []

    def wait(self, timeout=None):
        self.pauses.append(timeout)
        return self.is_set()


SUP_TOKEN = "supervisor-token-" + "9" * 30


class AnnouncerTests(unittest.TestCase):
    def setUp(self):
        self.fake = FakeSupervisor()
        self.addCleanup(self.fake.close)

    def start(self, **kwargs):
        kwargs.setdefault("supervisor_token", SUP_TOKEN)
        kwargs.setdefault("supervisor_url", self.fake.url)
        kwargs.setdefault("ready", lambda: True)
        kwargs.setdefault("host", "fdbe5e59-caddy-mtls")
        return ia.start_announcer("caddy_mtls", TOKEN, 8099, **kwargs)

    def join(self, thread):
        self.assertIsNotNone(thread)
        thread.join(10)
        self.assertFalse(thread.is_alive())

    def all_logs(self, logs):
        text = "\n".join(logs.output)
        self.assertNotIn(TOKEN, text)
        self.assertNotIn(SUP_TOKEN, text)
        return text

    def test_success_at_once(self):
        with self.assertLogs("integration-api", level="DEBUG") as logs:
            self.join(self.start())
        self.assertEqual(len(self.fake.requests), 1)
        req = self.fake.requests[0]
        self.assertEqual(req["path"], "/discovery")
        self.assertEqual(req["headers"]["Authorization"], f"Bearer {SUP_TOKEN}")
        self.assertEqual(req["headers"]["Content-Type"], "application/json")
        self.assertEqual(json.loads(req["body"]), {
            "service": "caddy_mtls",
            "config": {"host": "fdbe5e59-caddy-mtls", "port": 8099, "token": TOKEN, "api": 1},
        })
        text = self.all_logs(logs)
        self.assertEqual(len(logs.output), 1)
        self.assertIn("Announced to the Supervisor for discovery by the caddy_mtls integration "
                      "(host fdbe5e59-caddy-mtls, port 8099, message abc123)", text)

    def test_retries_with_growing_pause_then_stops(self):
        self.fake.answers = [
            (502, b"Bad Gateway"),
            (403, {"result": "error", "message": "Apps must list services they provide via discovery!"}),
            (400, {"result": "error", "message": f"bad value {TOKEN} and {SUP_TOKEN}"}),
            (500, b"not json"),
            (503, {}),
        ]
        stop = RecordingStop()
        with self.assertLogs("integration-api", level="DEBUG") as logs:
            self.join(self.start(stop=stop, first_delay=1.0, max_delay=4.0))
        self.assertEqual(len(self.fake.requests), 6)
        self.assertEqual(stop.pauses, [1.0, 2.0, 4.0, 4.0, 4.0])
        text = self.all_logs(logs)
        warnings = [r for r in logs.records if r.levelno == logging.WARNING]
        self.assertEqual(len(warnings), 5)
        self.assertIn("(attempt 1): HTTP 502. Next attempt in 1 s.", warnings[0].getMessage())
        self.assertIn("HTTP 403: Apps must list services", warnings[1].getMessage())
        self.assertIn("HTTP 400: bad value <redacted> and <redacted>", warnings[2].getMessage())
        self.assertIn("(attempt 5): HTTP 503. Next attempt in 4 s.", warnings[4].getMessage())
        self.assertEqual(len([r for r in logs.records if r.levelno == logging.INFO]), 1)
        self.assertIn("Announced", text)
        # Nothing after the success.
        self.assertTrue(self.fake.done.wait(1))
        self.assertEqual(len(self.fake.requests), 6)

    def test_result_error_in_a_200_is_a_failure(self):
        self.fake.answers = [(200, {"result": "error", "message": "nope"})]
        stop = RecordingStop()
        with self.assertLogs("integration-api", level="DEBUG") as logs:
            self.join(self.start(stop=stop))
        self.assertEqual(len(self.fake.requests), 2)
        self.assertIn("result error: nope", self.all_logs(logs))

    def test_non_json_success_counts(self):
        self.fake.default = (201, b"created")
        with self.assertLogs("integration-api", level="INFO") as logs:
            self.join(self.start())
        self.assertIn("(host fdbe5e59-caddy-mtls, port 8099).", self.all_logs(logs))

    def test_unreachable_supervisor_never_raises_and_stops_on_request(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            closed_url = f"http://127.0.0.1:{s.getsockname()[1]}"
        stop = threading.Event()
        with self.assertLogs("integration-api", level="WARNING") as logs:
            thread = self.start(supervisor_url=closed_url, stop=stop, first_delay=0.01, max_delay=0.02)
            deadline = threading.Event()
            for _ in range(500):
                if len(logs.output) >= 3:
                    break
                deadline.wait(0.01)
            self.assertTrue(thread.is_alive())
            stop.set()
            self.join(thread)
        self.assertGreaterEqual(len(logs.output), 3)
        self.assertIn("Connection refused", self.all_logs(logs))

    def test_does_nothing_without_supervisor_token(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("SUPERVISOR_TOKEN", None)
            self.assertIsNone(ia.start_announcer("caddy_mtls", TOKEN, supervisor_url=self.fake.url,
                                                 ready=lambda: True))
            self.assertIsNone(self.start(supervisor_token=""))
        with mock.patch.dict(os.environ, {"SUPERVISOR_TOKEN": SUP_TOKEN, "SUPERVISOR_URL": self.fake.url}):
            self.join(ia.start_announcer("caddy_mtls", TOKEN, ready=lambda: True))
        self.assertEqual(len(self.fake.requests), 1)
        self.assertEqual(self.fake.requests[0]["headers"]["Authorization"], f"Bearer {SUP_TOKEN}")

    def test_does_nothing_without_a_token(self):
        with self.assertLogs("integration-api", level="WARNING"):
            self.assertIsNone(ia.start_announcer("caddy_mtls", "", supervisor_token=SUP_TOKEN,
                                                 supervisor_url=self.fake.url, ready=lambda: True))
        self.assertEqual(self.fake.requests, [])

    def test_waits_until_ready(self):
        calls = []

        def ready():
            calls.append(len(self.fake.requests))
            return len(calls) >= 3

        stop = RecordingStop()
        with self.assertLogs("integration-api", level="INFO"):
            self.join(self.start(ready=ready, stop=stop))
        self.assertEqual(calls, [0, 0, 0])  # nothing sent before ready
        self.assertEqual(stop.pauses, [0.5, 0.5])
        self.assertEqual(len(self.fake.requests), 1)

    def test_default_ready_waits_for_the_port(self):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            port = listener.getsockname()[1]
            self.assertTrue(ia.port_open(port))
        self.assertFalse(ia.port_open(port))
        stop = RecordingStop()
        with self.assertLogs("integration-api", level="INFO"):
            self.join(ia.start_announcer("caddy_mtls", TOKEN, port, supervisor_token=SUP_TOKEN,
                                         supervisor_url=self.fake.url, ready_timeout=0.3, stop=stop))
        # Port closed: it gave up waiting after ready_timeout and announced all the same.
        self.assertIn(0.5, stop.pauses)
        self.assertEqual(json.loads(self.fake.requests[0]["body"])["config"]["port"], port)

    def test_a_broken_ready_probe_does_not_stop_it(self):
        def ready():
            raise RuntimeError("boom")

        with self.assertLogs("integration-api", level="INFO"):
            self.join(self.start(ready=ready))
        self.assertEqual(len(self.fake.requests), 1)

    def test_default_host_is_the_container_host_name(self):
        with self.assertLogs("integration-api", level="INFO"):
            self.join(self.start(host=None))
        self.assertEqual(json.loads(self.fake.requests[0]["body"])["config"]["host"], socket.gethostname())

    def test_no_redirect_and_no_proxy(self):
        """The Supervisor token goes to the Supervisor URL and nowhere else:
        a redirect is a failure, a proxy in the environment is not used."""
        other = FakeSupervisor()
        self.addCleanup(other.close)
        self.fake.answers = [(307, b"", {"Location": other.url + "/discovery"})]
        stop = RecordingStop()
        with mock.patch.dict(os.environ, {"http_proxy": other.url, "HTTP_PROXY": other.url,
                                          "no_proxy": "", "NO_PROXY": ""}):
            with self.assertLogs("integration-api", level="DEBUG") as logs:
                self.join(self.start(stop=stop))
        self.assertEqual(other.requests, [])
        self.assertEqual(len(self.fake.requests), 2)
        self.assertIn("HTTP 307", self.all_logs(logs))

    def test_redirects_are_never_followed(self):
        """301, 302 and 303 of a POST would be followed by urllib as a GET
        with the Authorization header; 307 and 308 not at all. Each is a
        failure, and the redirect target receives nothing."""
        target = FakeSupervisor()
        self.addCleanup(target.close)
        msg = ia.discovery_message("caddy_mtls", TOKEN, 8099, "h")
        for code in (301, 302, 303, 307, 308):
            with self.subTest(code=code):
                self.fake.answers = [(code, b"", {"Location": target.url + "/steal"})]
                ok, reason = ia.announce_once(msg, SUP_TOKEN, self.fake.url, timeout=5)
                self.assertFalse(ok)
                self.assertEqual(reason, f"HTTP {code}")
                self.assertEqual(target.requests, [])
        self.assertEqual(len(self.fake.requests), 5)

    def test_only_http_and_https_urls(self):
        """Any other Supervisor URL is refused before a request, with a fixed
        reason that does not repeat the URL; announce_once never raises."""
        msg = ia.discovery_message("caddy_mtls", TOKEN, 8099, "h")
        for url in ("data:,x", "data:text/plain;base64,eA==", "file:///etc/passwd", "ftp://127.0.0.1/x",
                    "not a url", "", "http://", "https://:80/", "//supervisor", "http://[::1", None, 5):
            with self.subTest(url=url), mock.patch.object(ia, "_opener",
                                                          side_effect=AssertionError("request sent")):
                self.assertEqual(ia.announce_once(msg, SUP_TOKEN, url), (False, ia.NOT_AN_HTTP_URL))
        self.assertNotIn("passwd", ia.NOT_AN_HTTP_URL)
        # HTTPS goes the same way as HTTP (here: nothing listens, a failure).
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            closed = s.getsockname()[1]
        ok, reason = ia.announce_once(msg, SUP_TOKEN, f"HTTPS://127.0.0.1:{closed}", timeout=5)
        self.assertFalse(ok)
        self.assertNotEqual(reason, ia.NOT_AN_HTTP_URL)
        self.assertEqual(self.fake.requests, [])

    def test_announce_once_never_raises(self):
        """Whatever goes wrong is (False, reason) - here a message that is not
        JSON-serialisable and an answer nested too deep for the parser."""
        bad = {"service": "caddy_mtls", "config": {"token": TOKEN, "x": object()}}
        ok, reason = ia.announce_once(bad, SUP_TOKEN, self.fake.url)
        self.assertFalse(ok)
        self.assertTrue(reason.startswith("TypeError"), reason)
        self.assertNotIn(TOKEN, reason)
        self.assertEqual(self.fake.requests, [])
        self.fake.answers = [(200, b"[" * 60000)]
        msg = ia.discovery_message("caddy_mtls", TOKEN, 8099, "h")
        self.assertEqual(ia.announce_once(msg, SUP_TOKEN, self.fake.url), (True, ""))

    def test_an_invalid_url_does_not_stop_the_announcer(self):
        stop = RecordingStop()
        calls = []

        def until_third_attempt(timeout=None):
            calls.append(timeout)
            if len(calls) >= 3:
                stop.set()
            return stop.is_set()

        stop.wait = until_third_attempt
        with self.assertLogs("integration-api", level="WARNING") as logs:
            self.join(self.start(supervisor_url="file:///etc/passwd", stop=stop))
        text = self.all_logs(logs)
        self.assertIn(ia.NOT_AN_HTTP_URL, text)
        self.assertNotIn("passwd", text)
        self.assertNotIn("stopped", text)
        self.assertEqual(self.fake.requests, [])

    def test_announce_once(self):
        msg = ia.discovery_message("caddy_mtls", TOKEN, 8099, "h")
        self.assertEqual(ia.announce_once(msg, SUP_TOKEN, self.fake.url + "/"), (True, "abc123"))
        self.assertEqual(self.fake.requests[0]["path"], "/discovery")


if __name__ == "__main__":
    unittest.main()
