"""Proxy settings validation, KWallet key derivation, and URL formatting.

Ported 1:1 from kde-ai-usage-widget/src/proxysettings.cpp to preserve exact
validation rules and KWallet key compatibility.
"""

from __future__ import annotations

import hashlib
import json
from dataclasses import dataclass
from typing import Any, Mapping
from urllib.parse import quote


@dataclass(frozen=True)
class ProxySettings:
    proxy_type: str
    host: str
    port: int
    username: str = ""

    @classmethod
    def from_mapping(cls, settings: Mapping[str, Any]) -> "ProxySettings":
        proxy_type = str(settings.get("proxy_type", settings.get("proxyType", "http")) or "http").strip()
        host = str(settings.get("proxy_host", settings.get("proxyHost", "")) or "").strip()
        raw_port = settings.get("proxy_port", settings.get("proxyPort", 0))
        try:
            port = int(raw_port)
        except (TypeError, ValueError):
            port = 0
        username = str(settings.get("proxy_username", settings.get("proxyUsername", "")) or "")
        return cls(proxy_type=proxy_type, host=host, port=port, username=username)

    def validation_error(self) -> str:
        if self.proxy_type not in ("http", "socks5"):
            return "Выберите HTTP или SOCKS5."
        if (
            not self.host
            or "://" in self.host
            or "/" in self.host
            or "@" in self.host
            or "?" in self.host
            or "#" in self.host
        ):
            return "Укажите имя или IP прокси без схемы, порта и пути."
        for ch in self.host:
            if ch.isspace() or ch == "\x00":
                return "Некорректный адрес прокси."
        if self.port < 1 or self.port > 65535:
            return "Порт прокси должен быть от 1 до 65535."
        if "\r" in self.username or "\n" in self.username or "\x00" in self.username:
            return "Некорректный логин прокси."
        return ""

    def password_key(self) -> str:
        # Matches QJsonDocument(QJsonArray{type, host.toLower(), port, username}).toJson(Compact)
        encoded = json.dumps(
            [self.proxy_type, self.host.lower(), self.port, self.username],
            separators=(",", ":"),
            ensure_ascii=False,
        ).encode("utf-8")
        return "proxy-" + hashlib.sha256(encoded).hexdigest()

    def proxy_url(self, password: str = "") -> str:
        scheme = "socks5" if self.proxy_type == "socks5" else "http"
        host_part = f"[{self.host}]" if ":" in self.host and not self.host.startswith("[") else self.host
        userinfo = ""
        if self.username:
            enc_user = quote(self.username, safe="")
            if password:
                enc_pass = quote(password, safe="")
                userinfo = f"{enc_user}:{enc_pass}@"
            else:
                userinfo = f"{enc_user}@"
        return f"{scheme}://{userinfo}{host_part}:{self.port}"
