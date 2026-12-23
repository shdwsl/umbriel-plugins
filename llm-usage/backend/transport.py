"""Strict proxy-only HTTPS transport.

Ported from kde-ai-usage-widget/src/transport.cpp:
- Never uses system proxy discovery or environment proxy variables.
- Never falls back to a direct connection.
- Supports HTTP CONNECT (with optional Basic auth) and SOCKS5 (RFC 1928 with
  ATYP=0x03 domain name resolution on the proxy, plus RFC 1929 auth).
- Enforces an explicit HTTPS destination allowlist.
- Rejects all HTTP redirects (3xx).
- Enforces TLS certificate verification, 30s timeout, and 1 MiB response cap.
- Never includes tokens, keys, or server bodies in error messages.
"""

from __future__ import annotations

import base64
import http.client
import socket
import ssl
import struct
from dataclasses import dataclass
from typing import Mapping, Optional
from urllib.parse import urlparse

from .proxy_settings import ProxySettings

MAX_RESPONSE_BYTES = 1024 * 1024
DEFAULT_TIMEOUT_SECONDS = 30.0
USER_AGENT = "umbriel-llm-usage/0.1"

ALLOWED_ENDPOINTS: frozenset[tuple[str, str]] = frozenset(
    {
        ("chatgpt.com", "/backend-api/wham/usage"),
        ("api.synthetic.new", "/v2/quotas"),
        ("opencode.ai", "/inference/go/v1/usage"),
        ("openrouter.ai", "/api/v1/credits"),
        ("daily-cloudcode-pa.googleapis.com", "/v1internal:loadCodeAssist"),
        ("auth.openai.com", "/oauth/token"),
        ("auth.openai.com", "/api/accounts/deviceauth/usercode"),
        ("auth.openai.com", "/api/accounts/deviceauth/token"),
    }
)


class ProxyAuthError(Exception):
    """Raised when the proxy rejects authentication (HTTP 407 or SOCKS5 auth fail)."""


class ProxyConnectError(Exception):
    """Raised when tunneling through the proxy fails."""


@dataclass(frozen=True)
class Response:
    status: int = 0
    body: bytes = b""
    error: str = ""


def allowed_destination(url: str) -> bool:
    try:
        parsed = urlparse(url)
    except ValueError:
        return False
    if parsed.scheme != "https":
        return False
    if not parsed.hostname:
        return False
    try:
        port = parsed.port
    except ValueError:
        return False
    if port is not None and port != 443:
        return False
    if parsed.username is not None or parsed.password is not None:
        return False
    if parsed.fragment:
        return False
    return (parsed.hostname.lower(), parsed.path) in ALLOWED_ENDPOINTS


def response_error(response: Response) -> str:
    if response.error:
        return response.error
    if 200 <= response.status < 300:
        return ""
    if response.status == 401:
        return "Сессия истекла. Обновите вход в OpenCode или войдите отдельно."
    if response.status == 403:
        return "Доступ запрещён (HTTP 403). Проверьте подписку и доступ через прокси."
    if response.status == 407:
        return "Прокси отклонил авторизацию."
    if response.status == 429:
        return "Слишком много запросов. Подождите до следующего обновления."
    return f"Ошибка сервера: HTTP {response.status}."


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ProxyConnectError("Proxy closed connection unexpectedly.")
        buf.extend(chunk)
    return bytes(buf)


def _open_http_connect_tunnel(
    proxy: ProxySettings,
    password: str,
    target_host: str,
    target_port: int,
    timeout: float,
) -> socket.socket:
    sock = socket.create_connection((proxy.host, proxy.port), timeout=timeout)
    try:
        sock.settimeout(timeout)
        authority = f"{target_host}:{target_port}"
        lines = [
            f"CONNECT {authority} HTTP/1.1",
            f"Host: {authority}",
            "Proxy-Connection: Keep-Alive",
        ]
        if proxy.username:
            raw_creds = f"{proxy.username}:{password}".encode("utf-8")
            b64 = base64.b64encode(raw_creds).decode("ascii")
            lines.append(f"Proxy-Authorization: Basic {b64}")
        req = ("\r\n".join(lines) + "\r\n\r\n").encode("ascii")
        sock.sendall(req)

        # Read HTTP status line and headers up to \r\n\r\n (cap at 64 KiB)
        header_buf = bytearray()
        while b"\r\n\r\n" not in header_buf:
            chunk = sock.recv(4096)
            if not chunk:
                raise ProxyConnectError("Proxy closed connection during CONNECT.")
            header_buf.extend(chunk)
            if len(header_buf) > 65536:
                raise ProxyConnectError("Proxy CONNECT response headers too large.")

        status_line = bytes(header_buf.split(b"\r\n", 1)[0]).decode("latin-1", errors="replace")
        parts = status_line.split(" ", 2)
        if len(parts) < 2 or not parts[1].isdigit():
            raise ProxyConnectError("Invalid proxy CONNECT response.")
        status_code = int(parts[1])
        if status_code == 407:
            raise ProxyAuthError("Proxy authentication required.")
        if status_code < 200 or status_code >= 300:
            raise ProxyConnectError(f"Proxy CONNECT failed with HTTP {status_code}.")
        return sock
    except Exception:
        sock.close()
        raise


def _open_socks5_tunnel(
    proxy: ProxySettings,
    password: str,
    target_host: str,
    target_port: int,
    timeout: float,
) -> socket.socket:
    sock = socket.create_connection((proxy.host, proxy.port), timeout=timeout)
    try:
        sock.settimeout(timeout)
        # Greeting: version 5, auth methods
        if proxy.username:
            methods = bytes([0x00, 0x02])  # No-auth or username/password
        else:
            methods = bytes([0x00])
        sock.sendall(bytes([0x05, len(methods)]) + methods)

        ver, chosen = _recv_exact(sock, 2)
        if ver != 0x05:
            raise ProxyConnectError("Invalid SOCKS5 greeting response.")
        if chosen == 0xFF:
            raise ProxyAuthError("SOCKS5 proxy rejected authentication methods.")

        if chosen == 0x02:
            if not proxy.username:
                raise ProxyAuthError("SOCKS5 proxy requires authentication.")
            u_bytes = proxy.username.encode("utf-8")
            p_bytes = password.encode("utf-8")
            if len(u_bytes) > 255 or len(p_bytes) > 255:
                raise ProxyAuthError("SOCKS5 credentials too long.")
            sock.sendall(bytes([0x01, len(u_bytes)]) + u_bytes + bytes([len(p_bytes)]) + p_bytes)
            auth_ver, auth_status = _recv_exact(sock, 2)
            if auth_ver != 0x01 or auth_status != 0x00:
                raise ProxyAuthError("SOCKS5 authentication failed.")
        elif chosen != 0x00:
            raise ProxyConnectError("Unsupported SOCKS5 auth method.")

        # CONNECT request with ATYP=0x03 (DOMAINNAME) so DNS is resolved at the proxy!
        host_bytes = target_host.encode("idna")
        if len(host_bytes) > 255:
            raise ProxyConnectError("Target hostname too long.")
        req = (
            bytes([0x05, 0x01, 0x00, 0x03, len(host_bytes)])
            + host_bytes
            + struct.pack("!H", target_port)
        )
        sock.sendall(req)

        rep_ver, rep_code, _rsv, atyp = _recv_exact(sock, 4)
        if rep_ver != 0x05:
            raise ProxyConnectError("Invalid SOCKS5 reply version.")
        if rep_code != 0x00:
            raise ProxyConnectError(f"SOCKS5 CONNECT failed with code {rep_code}.")

        # Drain BND.ADDR and BND.PORT
        if atyp == 0x01:  # IPv4
            _recv_exact(sock, 4 + 2)
        elif atyp == 0x04:  # IPv6
            _recv_exact(sock, 16 + 2)
        elif atyp == 0x03:  # Domain
            addr_len = _recv_exact(sock, 1)[0]
            _recv_exact(sock, addr_len + 2)
        else:
            raise ProxyConnectError("Invalid SOCKS5 reply address type.")

        return sock
    except Exception:
        sock.close()
        raise


class ProxyTransport:
    """Single proxy-only HTTPS client. Never connects directly."""

    def __init__(
        self,
        ssl_context: Optional[ssl.SSLContext] = None,
        timeout: float = DEFAULT_TIMEOUT_SECONDS,
        allow_all_for_tests: bool = False,
    ) -> None:
        self._proxy: Optional[ProxySettings] = None
        self._password: str = ""
        self._ssl_context = ssl_context or ssl.create_default_context()
        self._timeout = timeout
        self._allow_all_for_tests = allow_all_for_tests

    def configure(self, settings: ProxySettings, password: str = "") -> bool:
        self.clear()
        if settings.validation_error():
            return False
        self._proxy = settings
        self._password = password
        return True

    def clear(self) -> None:
        self._proxy = None
        self._password = ""

    def send(
        self,
        url: str,
        body: bytes = b"",
        post: bool = False,
        headers: Optional[Mapping[str, str]] = None,
    ) -> Response:
        if self._proxy is None or (not self._allow_all_for_tests and not allowed_destination(url)):
            return Response(
                status=0,
                body=b"",
                error="Запрос заблокирован: нужен прокси и разрешённый HTTPS endpoint.",
            )

        parsed = urlparse(url)
        target_host = parsed.hostname or ""
        target_port = parsed.port or 443
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"

        raw_sock: Optional[socket.socket] = None
        tls_sock: Optional[ssl.SSLSocket] = None
        try:
            if self._proxy.proxy_type == "socks5":
                raw_sock = _open_socks5_tunnel(
                    self._proxy, self._password, target_host, target_port, self._timeout
                )
            else:
                raw_sock = _open_http_connect_tunnel(
                    self._proxy, self._password, target_host, target_port, self._timeout
                )

            tls_sock = self._ssl_context.wrap_socket(raw_sock, server_hostname=target_host)
            tls_sock.settimeout(self._timeout)

            conn = http.client.HTTPSConnection(target_host, target_port, timeout=self._timeout)
            conn.sock = tls_sock

            req_headers = {
                "Accept": "application/json",
                "User-Agent": USER_AGENT,
                "Connection": "close",
            }
            if headers:
                req_headers.update(headers)

            method = "POST" if post else "GET"
            conn.request(method, path, body=body if post else None, headers=req_headers)
            http_resp = conn.getresponse()
            status = http_resp.status

            # Read up to MAX_RESPONSE_BYTES + 1 to detect oversized responses cleanly.
            chunks = bytearray()
            oversized = False
            while True:
                chunk = http_resp.read(65536)
                if not chunk:
                    break
                chunks.extend(chunk)
                if len(chunks) > MAX_RESPONSE_BYTES:
                    oversized = True
                    break

            conn.close()
            if oversized:
                return Response(status=status, body=b"", error="Слишком большой ответ сервера.")
            if 300 <= status < 400:
                return Response(
                    status=status,
                    body=b"",
                    error="Перенаправление заблокировано для защиты авторизации.",
                )
            return Response(status=status, body=bytes(chunks), error="")
        except ProxyAuthError:
            return Response(status=407, body=b"", error="Прокси отклонил авторизацию.")
        except (ProxyConnectError, ssl.SSLError, OSError, http.client.HTTPException):
            return Response(
                status=0,
                body=b"",
                error="Не удалось подключиться через прокси (сеть, TLS или тайм-аут).",
            )
        finally:
            if tls_sock is not None:
                try:
                    tls_sock.close()
                except OSError:
                    pass
            elif raw_sock is not None:
                try:
                    raw_sock.close()
                except OSError:
                    pass
