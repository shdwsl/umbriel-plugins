"""Unit tests for the proxy-only backend, transport, and provider parsers."""

from __future__ import annotations

import base64
import hashlib
import json
import socket
import ssl
import struct
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

from backend.credentials import (
    credentials_from_opencode_export,
    credentials_from_pi_auth,
    is_valid_api_key,
    load_opencode_go_local_key,
    opencode_go_api_key_from_auth_json,
    opencode_go_api_key_from_export,
    synthetic_api_key_from_export,
)
from backend.providers import (
    format_usd,
    is_google_usage_payload,
    is_opencode_go_usage_payload,
    is_openrouter_credits_payload,
    is_synthetic_quota_payload,
    parse_codex,
    parse_google,
    parse_opencode_go,
    parse_openrouter,
    parse_synthetic,
)
from backend.proxy_settings import ProxySettings
from backend.transport import ProxyTransport, allowed_destination
from backend.usage_runner import (
    OPENCODE_GO_KEY_ENTRY,
    handle_clear_opencode_go_key,
    handle_save_opencode_go_key,
)


def _make_self_signed_cert(tmp_dir: Path) -> tuple[Path, Path]:
    cert_path = tmp_dir / "cert.pem"
    key_path = tmp_dir / "key.pem"
    subprocess.run(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-keyout",
            str(key_path),
            "-out",
            str(cert_path),
            "-days",
            "1",
            "-nodes",
            "-subj",
            "/CN=chatgpt.com",
            "-addext",
            "subjectAltName=DNS:chatgpt.com,DNS:api.synthetic.new,DNS:openrouter.ai",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return cert_path, key_path


class ProxySettingsTests(unittest.TestCase):
    def test_validation(self) -> None:
        self.assertEqual(ProxySettings("http", "127.0.0.1", 8080).validation_error(), "")
        self.assertEqual(ProxySettings("socks5", "proxy.local", 1080, "alice").validation_error(), "")
        self.assertNotEqual(ProxySettings("ftp", "127.0.0.1", 8080).validation_error(), "")
        self.assertNotEqual(ProxySettings("http", "http://127.0.0.1", 8080).validation_error(), "")
        self.assertNotEqual(ProxySettings("http", "127.0.0.1", 0).validation_error(), "")
        self.assertNotEqual(ProxySettings("http", "127.0.0.1", 70000).validation_error(), "")
        self.assertNotEqual(ProxySettings("http", "127.0.0.1", 8080, "bad\nuser").validation_error(), "")

    def test_password_key_matches_qt_compact_json(self) -> None:
        ps = ProxySettings("socks5", "Proxy.Local", 1080, "user1")
        expected_raw = b'["socks5","proxy.local",1080,"user1"]'
        expected = "proxy-" + hashlib.sha256(expected_raw).hexdigest()
        self.assertEqual(ps.password_key(), expected)

    def test_proxy_url_encoding(self) -> None:
        ps = ProxySettings("http", "127.0.0.1", 8080, "u@1")
        self.assertEqual(ps.proxy_url("p:w/d"), "http://u%401:p%3Aw%2Fd@127.0.0.1:8080")
        ps6 = ProxySettings("socks5", "::1", 1080)
        self.assertEqual(ps6.proxy_url(""), "socks5://[::1]:1080")


class TransportPolicyTests(unittest.TestCase):
    def test_allowed_destinations(self) -> None:
        self.assertTrue(allowed_destination("https://chatgpt.com/backend-api/wham/usage"))
        self.assertTrue(allowed_destination("https://api.synthetic.new/v2/quotas"))
        self.assertTrue(allowed_destination("https://opencode.ai/inference/go/v1/usage"))
        self.assertTrue(allowed_destination("https://openrouter.ai/api/v1/credits"))
        self.assertTrue(
            allowed_destination("https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")
        )
        self.assertFalse(allowed_destination("http://chatgpt.com/backend-api/wham/usage"))
        self.assertFalse(allowed_destination("https://chatgpt.com:8443/backend-api/wham/usage"))
        self.assertFalse(allowed_destination("https://example.com/backend-api/wham/usage"))
        self.assertFalse(allowed_destination("https://chatgpt.com/backend-api/wham/usage#frag"))
        self.assertFalse(allowed_destination("https://user@chatgpt.com/backend-api/wham/usage"))

    def test_unconfigured_transport_is_blocked(self) -> None:
        transport = ProxyTransport()
        resp = transport.send("https://chatgpt.com/backend-api/wham/usage")
        self.assertEqual(resp.status, 0)
        self.assertIn("Запрос заблокирован", resp.error)


class MockProxyTransportTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.cert_path, self.key_path = _make_self_signed_cert(Path(self._tmp.name))
        self.server_ssl = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.server_ssl.load_cert_chain(certfile=str(self.cert_path), keyfile=str(self.key_path))
        self.client_ssl = ssl.create_default_context(cafile=str(self.cert_path))

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_http_connect_tunnel_auth_and_redirect_block(self) -> None:
        seen_connect: list[str] = []
        response_plan = [
            b"HTTP/1.1 200 OK\r\nContent-Length: 15\r\n\r\n{\"ok\":true,   }",
            b"HTTP/1.1 302 Found\r\nLocation: https://evil.example/\r\nContent-Length: 0\r\n\r\n",
        ]

        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", 0))
        port = srv.getsockname()[1]
        srv.listen(5)

        def serve() -> None:
            for planned in response_plan:
                conn, _ = srv.accept()
                try:
                    data = b""
                    while b"\r\n\r\n" not in data:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        data += chunk
                    seen_connect.append(data.decode("latin-1"))
                    conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                    tls_conn = self.server_ssl.wrap_socket(conn, server_side=True)
                    try:
                        tls_conn.recv(4096)
                        tls_conn.sendall(planned)
                    finally:
                        tls_conn.close()
                finally:
                    conn.close()

        thread = threading.Thread(target=serve, daemon=True)
        thread.start()

        transport = ProxyTransport(ssl_context=self.client_ssl, timeout=5.0)
        self.assertTrue(
            transport.configure(ProxySettings("http", "127.0.0.1", port, "alice"), "secret")
        )

        # 1. Valid 200 through CONNECT with Basic auth
        r1 = transport.send("https://chatgpt.com/backend-api/wham/usage")
        self.assertEqual(r1.error, "")
        self.assertEqual(r1.status, 200)
        self.assertTrue(seen_connect[0].startswith("CONNECT chatgpt.com:443 HTTP/1.1"))
        expected_auth = base64.b64encode(b"alice:secret").decode("ascii")
        self.assertIn(f"Proxy-Authorization: Basic {expected_auth}", seen_connect[0])

        # 2. 302 redirect must be blocked
        r2 = transport.send("https://chatgpt.com/backend-api/wham/usage")
        self.assertEqual(r2.status, 302)
        self.assertIn("Перенаправление заблокировано", r2.error)

        thread.join(timeout=3.0)
        srv.close()

    def test_socks5_uses_remote_dns_atyp_domain(self) -> None:
        captured: dict[str, object] = {}

        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", 0))
        port = srv.getsockname()[1]
        srv.listen(2)

        def serve() -> None:
            conn, _ = srv.accept()
            try:
                ver, nmethods = conn.recv(2)
                methods = conn.recv(nmethods)
                captured["methods"] = list(methods)
                # Choose username/password auth (0x02)
                conn.sendall(bytes([0x05, 0x02]))
                auth_ver = conn.recv(1)[0]
                ulen = conn.recv(1)[0]
                user = conn.recv(ulen).decode("utf-8")
                plen = conn.recv(1)[0]
                pwd = conn.recv(plen).decode("utf-8")
                captured["auth"] = (auth_ver, user, pwd)
                conn.sendall(bytes([0x01, 0x00]))

                # CONNECT request
                head = conn.recv(4)
                captured["atyp"] = head[3]
                dlen = conn.recv(1)[0]
                domain = conn.recv(dlen).decode("ascii")
                target_port = struct.unpack("!H", conn.recv(2))[0]
                captured["target"] = (domain, target_port)
                # Reply OK with 127.0.0.1:0
                conn.sendall(bytes([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0]))

                tls_conn = self.server_ssl.wrap_socket(conn, server_side=True)
                try:
                    tls_conn.recv(4096)
                    tls_conn.sendall(
                        b'HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n{"ok":true}'
                    )
                finally:
                    tls_conn.close()
            finally:
                conn.close()

        thread = threading.Thread(target=serve, daemon=True)
        thread.start()

        transport = ProxyTransport(ssl_context=self.client_ssl, timeout=5.0)
        self.assertTrue(
            transport.configure(ProxySettings("socks5", "127.0.0.1", port, "bob"), "pw")
        )
        resp = transport.send("https://api.synthetic.new/v2/quotas")
        self.assertEqual(resp.error, "")
        self.assertEqual(resp.status, 200)
        self.assertEqual(captured.get("auth"), (1, "bob", "pw"))
        self.assertEqual(captured.get("atyp"), 0x03)  # Domain name resolved on proxy!
        self.assertEqual(captured.get("target"), ("api.synthetic.new", 443))

        thread.join(timeout=3.0)
        srv.close()


class ProviderParsersTests(unittest.TestCase):
    def test_codex_parser(self) -> None:
        snap = parse_codex(
            {
                "plan_type": "plus",
                "rate_limit": {
                    "primary_window": {
                        "used_percent": 32.5,
                        "limit_window_seconds": 18000,
                        "reset_at": 1760000000,
                    },
                    "secondary_window": {
                        "used_percent": 10.0,
                        "limit_window_seconds": 604800,
                        "reset_at": 1760500000,
                    },
                },
            }
        )
        self.assertEqual(snap["plan"], "plus")
        self.assertEqual(len(snap["windows"]), 2)
        self.assertAlmostEqual(snap["windows"][0]["remaining"], 67.5)
        self.assertEqual(snap["windows"][0]["label"], "Codex · 5 ч")
        self.assertEqual(snap["windows"][1]["label"], "Codex · 7 дн.")

    def test_synthetic_v3_parser(self) -> None:
        payload = {
            "rollingFiveHourLimit": {
                "remaining": 75,
                "max": 100,
                "nextTickAt": "2026-12-12T18:00:00Z",
            },
            "planWeeklyLimit": {
                "percentRemaining": 84.4,
                "nextRegenAt": "2026-12-19T00:00:00Z",
            },
            "search": {
                "hourly": {
                    "limit": 20,
                    "requests": 5,
                    "renewsAt": "2026-12-12T18:30:00Z",
                }
            },
        }
        self.assertTrue(is_synthetic_quota_payload(payload))
        snap = parse_synthetic(payload)
        self.assertEqual(len(snap["windows"]), 3)
        self.assertAlmostEqual(snap["windows"][0]["remaining"], 75.0)
        self.assertAlmostEqual(snap["windows"][1]["remaining"], 84.4)
        self.assertAlmostEqual(snap["windows"][2]["remaining"], 75.0)

    def test_google_parser(self) -> None:
        payload = {
            "status": "SUCCESS",
            "command": {
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "buckets": [
                                {
                                    "id": "gemini-weekly",
                                    "window": "weekly",
                                    "remaining_fraction": 0.9,
                                    "reset_time": "2026-12-19T00:00:00Z",
                                },
                                {
                                    "id": "gemini-5h",
                                    "window": "5h",
                                    "remaining_fraction": 0.6,
                                    "reset_time": "1970-01-01T00:00:00Z",
                                },
                            ],
                        }
                    ]
                }
            },
        }
        self.assertTrue(is_google_usage_payload(payload))
        snap = parse_google(payload)
        self.assertEqual(len(snap["windows"]), 2)
        # 5h comes first
        self.assertEqual(snap["windows"][0]["id"], "google/gemini-5h")
        self.assertEqual(snap["windows"][0]["resetAt"], 0)  # epoch filtered out
        self.assertAlmostEqual(snap["windows"][0]["remaining"], 60.0)
        self.assertEqual(snap["windows"][1]["id"], "google/gemini-weekly")

    def test_opencode_go_parser(self) -> None:
        payload = {
            "usage": {
                "rolling": {
                    "status": "ok",
                    "percent": 30,
                    "resetsAt": "2026-12-23T15:00:00.000Z",
                },
                "weekly": {
                    "status": "rate-limited",
                    "percent": 100,
                    "resetsAt": "2026-12-28T00:00:00.000Z",
                },
                "monthly": {
                    "status": "ok",
                    "percent": 45.5,
                    "resetsAt": None,
                },
            }
        }
        self.assertTrue(is_opencode_go_usage_payload(payload))
        snap = parse_opencode_go(payload)
        self.assertEqual(snap["provider"], "opencode_go")
        self.assertEqual(snap["title"], "OpenCode Go")
        self.assertEqual(len(snap["windows"]), 3)
        self.assertEqual(snap["windows"][0]["id"], "opencode_go/rolling")
        self.assertEqual(snap["windows"][0]["label"], "5 ч")
        self.assertAlmostEqual(snap["windows"][0]["remaining"], 70.0)
        self.assertGreater(snap["windows"][0]["resetAt"], 0)
        self.assertEqual(snap["windows"][1]["id"], "opencode_go/weekly")
        self.assertAlmostEqual(snap["windows"][1]["remaining"], 0.0)
        self.assertEqual(snap["windows"][1]["detail"], "Лимит исчерпан")
        self.assertEqual(snap["windows"][2]["id"], "opencode_go/monthly")
        self.assertAlmostEqual(snap["windows"][2]["remaining"], 54.5)
        self.assertEqual(snap["windows"][2]["resetAt"], 0)

    def test_openrouter_parser(self) -> None:
        payload = {"data": {"total_credits": 20.0, "total_usage": 7.66}}
        self.assertTrue(is_openrouter_credits_payload(payload))
        snap = parse_openrouter(payload)
        self.assertEqual(len(snap["windows"]), 1)
        self.assertEqual(snap["windows"][0]["displayValue"], "$12.34")
        self.assertAlmostEqual(snap["windows"][0]["remaining"], 61.7)
        self.assertEqual(format_usd(0.004), "<$0.01")


class CredentialsTests(unittest.TestCase):
    def test_opencode_export_parsing(self) -> None:
        payload = json.dumps(
            [
                {
                    "integrationID": "openai",
                    "active": True,
                    "id": "acc-1",
                    "value": {
                        "type": "oauth",
                        "access": "tok.abc.sig",
                        "refresh": "secret-refresh",
                        "accountId": "chatgpt-acc-1",
                        "expires": 1800000000000,
                    },
                }
            ]
        ).encode("utf-8")
        creds = credentials_from_opencode_export(payload)
        self.assertTrue(creds.valid)
        self.assertEqual(creds.access, "tok.abc.sig")
        self.assertEqual(creds.refresh, "")  # refresh token deliberately not retained
        self.assertEqual(creds.account_id, "chatgpt-acc-1")

    def test_pi_auth_parsing(self) -> None:
        claims = base64.urlsafe_b64encode(
            json.dumps(
                {
                    "exp": 1800000000,
                    "https://api.openai.com/auth": {"chatgpt_account_id": "pi-acc-42"},
                }
            ).encode("utf-8")
        ).decode("ascii").rstrip("=")
        fake_jwt = f"hdr.{claims}.sig"
        payload = json.dumps(
            {
                "openai": {
                    "type": "oauth",
                    "access": fake_jwt,
                    "refresh": "secret-pi-refresh",
                    "expires": 1800000000000,
                }
            }
        ).encode("utf-8")
        creds = credentials_from_pi_auth(payload)
        self.assertTrue(creds.valid)
        self.assertEqual(creds.access, fake_jwt)
        self.assertEqual(creds.refresh, "")
        self.assertEqual(creds.account_id, "pi-acc-42")
        self.assertEqual(creds.expires_at, 1800000000)

    def test_synthetic_export_and_key_validation(self) -> None:
        payload = json.dumps(
            [
                {
                    "integrationID": "synthetic",
                    "active": True,
                    "value": {"type": "key", "key": "syn_test_123"},
                }
            ]
        ).encode("utf-8")
        self.assertEqual(synthetic_api_key_from_export(payload), "syn_test_123")
        self.assertTrue(is_valid_api_key("sk-or-v1-abc123"))
        self.assertFalse(is_valid_api_key("bad key with space"))

    def test_opencode_go_auth_json_and_export(self) -> None:
        auth_payload = json.dumps(
            {
                "opencode": {"type": "api", "key": "oc_sk_fallback"},
                "opencode-go": {"type": "api_key", "key": "oc_sk_go_primary"},
            }
        ).encode("utf-8")
        self.assertEqual(opencode_go_api_key_from_auth_json(auth_payload), "oc_sk_go_primary")

        export_payload = json.dumps(
            [
                {
                    "integrationID": "opencode-go",
                    "active": False,
                    "value": {"type": "key", "key": "oc_sk_inactive"},
                },
                {
                    "integrationID": "opencode",
                    "active": True,
                    "value": {"type": "key", "key": "oc_sk_active_fallback"},
                },
            ]
        ).encode("utf-8")
        self.assertEqual(opencode_go_api_key_from_export(export_payload), "oc_sk_active_fallback")

        with tempfile.TemporaryDirectory() as tmp:
            p1 = Path(tmp) / "missing.json"
            p2 = Path(tmp) / "auth.json"
            p2.write_bytes(auth_payload)
            self.assertEqual(load_opencode_go_local_key((p1, p2)), "oc_sk_go_primary")

    def test_opencode_go_key_handlers(self) -> None:
        class MemoryStore:
            def __init__(self) -> None:
                self.data: dict[str, str] = {}

            def read(self, key: str) -> str:
                return self.data.get(key, "")

            def write(self, key: str, value: str) -> bool:
                self.data[key] = value
                return True

        store = MemoryStore()
        bad = handle_save_opencode_go_key({"apiKey": "bad key"}, store)  # type: ignore[arg-type]
        self.assertFalse(bad["ok"])
        ok = handle_save_opencode_go_key({"apiKey": "oc_sk_valid_123"}, store)  # type: ignore[arg-type]
        self.assertTrue(ok["ok"])
        self.assertEqual(store.read(OPENCODE_GO_KEY_ENTRY), "oc_sk_valid_123")
        cleared = handle_clear_opencode_go_key(store)  # type: ignore[arg-type]
        self.assertTrue(cleared["ok"])
        self.assertEqual(store.read(OPENCODE_GO_KEY_ENTRY), "")


if __name__ == "__main__":
    unittest.main()
