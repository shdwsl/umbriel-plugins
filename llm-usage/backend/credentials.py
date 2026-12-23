"""Credential parsing and local OpenCode export helpers.

Ported 1:1 from kde-ai-usage-widget/src/credentials.cpp.
"""

from __future__ import annotations

import base64
import json
import shutil
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Mapping, Optional

MAX_EXPORT_BYTES = 1024 * 1024
PI_AUTH_PATH = Path.home() / ".pi" / "agent" / "auth.json"
OPENCODE_AUTH_PATHS = (
    Path.home() / ".local" / "share" / "opencode" / "auth.json",
    Path.home() / ".config" / "opencode" / "auth.json",
)


@dataclass(frozen=True)
class Credentials:
    access: str = ""
    refresh: str = ""
    account_id: str = ""
    identity: str = ""
    expires_at: int = 0

    @property
    def valid(self) -> bool:
        return bool(self.access)


def _safe_header(value: str) -> bool:
    return "\r" not in value and "\n" not in value and "\x00" not in value


def jwt_claims(token: str) -> dict[str, Any]:
    parts = token.split(".")
    if len(parts) != 3:
        return {}
    payload_b64 = parts[1]
    padding = "=" * ((4 - len(payload_b64) % 4) % 4)
    try:
        decoded = base64.urlsafe_b64decode(payload_b64 + padding)
        parsed = json.loads(decoded.decode("utf-8"))
        return parsed if isinstance(parsed, dict) else {}
    except Exception:
        return {}


def _account_from_claims(claims: Mapping[str, Any]) -> str:
    auth_obj = claims.get("https://api.openai.com/auth")
    if isinstance(auth_obj, dict):
        val = auth_obj.get("chatgpt_account_id")
        if isinstance(val, str):
            return val
    return ""


def credentials_from_token_response(response: Mapping[str, Any]) -> Credentials:
    access = str(response.get("access_token") or "")
    refresh = str(response.get("refresh_token") or "")
    access_claims = jwt_claims(access)
    id_token = str(response.get("id_token") or "")
    account_id = _account_from_claims(jwt_claims(id_token))
    if not account_id:
        account_id = _account_from_claims(access_claims)
    if not account_id:
        account_id = str(response.get("widget_account_id") or "")

    expires_at = 0
    raw_exp = access_claims.get("exp")
    if isinstance(raw_exp, (int, float)):
        expires_at = int(raw_exp)
    if expires_at == 0:
        raw_widget_exp = response.get("widget_expires_at")
        if isinstance(raw_widget_exp, (int, float)):
            expires_at = int(raw_widget_exp)
    if expires_at == 0:
        raw_expires_in = response.get("expires_in")
        if isinstance(raw_expires_in, (int, float)):
            expires_at = int(time.time()) + int(raw_expires_in)

    if not _safe_header(access) or not _safe_header(account_id):
        return Credentials()
    return Credentials(
        access=access,
        refresh=refresh,
        account_id=account_id,
        identity=account_id,
        expires_at=expires_at,
    )


def credentials_from_opencode_export(data: bytes) -> Credentials:
    try:
        doc = json.loads(data.decode("utf-8"))
    except Exception:
        return Credentials()
    if not isinstance(doc, list):
        return Credentials()
    for entry in doc:
        if not isinstance(entry, dict):
            continue
        if entry.get("integrationID") != "openai" or not entry.get("active"):
            continue
        value = entry.get("value")
        if not isinstance(value, dict) or value.get("type") != "oauth":
            return Credentials()
        access = str(value.get("access") or "")
        claims = jwt_claims(access)
        account_id = str(value.get("accountId") or "")
        if not account_id:
            metadata = value.get("metadata")
            if isinstance(metadata, dict):
                account_id = str(metadata.get("accountId") or "")
        if not account_id:
            account_id = _account_from_claims(claims)
        identity = str(entry.get("id") or account_id)
        expires_at = 0
        raw_exp = claims.get("exp")
        if isinstance(raw_exp, (int, float)):
            expires_at = int(raw_exp)
        if expires_at == 0:
            raw_expires = value.get("expires")
            if isinstance(raw_expires, (int, float)):
                expires_at = int(raw_expires) // 1000
        if not _safe_header(access) or not _safe_header(account_id):
            return Credentials()
        # Deliberately do not retain the shared refresh token.
        return Credentials(
            access=access,
            refresh="",
            account_id=account_id,
            identity=identity,
            expires_at=expires_at,
        )
    return Credentials()


def credentials_from_pi_auth(data: bytes) -> Credentials:
    """Parse Codex/OpenAI OAuth credentials from ~/.pi/agent/auth.json."""
    try:
        doc = json.loads(data.decode("utf-8"))
    except Exception:
        return Credentials()
    if not isinstance(doc, dict):
        return Credentials()
    for provider_key in ("openai-codex", "openai"):
        entry = doc.get(provider_key)
        if not isinstance(entry, dict):
            continue
        if entry.get("type") != "oauth":
            continue
        access = str(entry.get("access") or "")
        if not access:
            continue
        claims = jwt_claims(access)
        account_id = str(entry.get("accountId") or "")
        if not account_id:
            account_id = _account_from_claims(claims)
        identity = account_id or provider_key
        expires_at = 0
        raw_exp = claims.get("exp")
        if isinstance(raw_exp, (int, float)):
            expires_at = int(raw_exp)
        if expires_at == 0:
            raw_expires = entry.get("expires")
            if isinstance(raw_expires, (int, float)):
                expires_at = int(raw_expires) // 1000
        if not _safe_header(access) or not _safe_header(account_id):
            return Credentials()
        # Deliberately do not retain pi's shared refresh token.
        return Credentials(
            access=access,
            refresh="",
            account_id=account_id,
            identity=identity,
            expires_at=expires_at,
        )
    return Credentials()


def load_pi_codex_credentials(path: Optional[Path] = None) -> tuple[Credentials, str]:
    auth_path = path or PI_AUTH_PATH
    if not auth_path.is_file():
        return Credentials(), "Файл ~/.pi/agent/auth.json не найден. Выполните вход в pi."
    try:
        raw = auth_path.read_bytes()
    except OSError:
        return Credentials(), "Не удалось прочитать ~/.pi/agent/auth.json."
    if len(raw) > MAX_EXPORT_BYTES:
        return Credentials(), "Файл ~/.pi/agent/auth.json слишком большой."
    creds = credentials_from_pi_auth(raw)
    if not creds.valid:
        return Credentials(), "Нет активной OAuth-сессии OpenAI в pi (~/.pi/agent/auth.json)."
    return creds, ""


def is_valid_api_key(key: str) -> bool:
    if not key or not _safe_header(key):
        return False
    return all(0x21 <= ord(ch) <= 0x7E for ch in key)


def synthetic_api_key_from_export(data: bytes) -> str:
    try:
        doc = json.loads(data.decode("utf-8"))
    except Exception:
        return ""
    if not isinstance(doc, list):
        return ""
    for entry in doc:
        if not isinstance(entry, dict):
            continue
        integration = entry.get("integrationID")
        if integration not in ("synthetic", "synthetic.new") or not entry.get("active"):
            continue
        value = entry.get("value")
        if not isinstance(value, dict) or value.get("type") != "key":
            continue
        key = str(value.get("key") or "").strip()
        if is_valid_api_key(key):
            return key
    return ""


def _extract_token_from_auth_entry(entry: Any) -> str:
    if isinstance(entry, str):
        token = entry.strip()
        return token if is_valid_api_key(token) else ""
    if not isinstance(entry, Mapping):
        return ""
    entry_type = str(entry.get("type") or "").strip().lower()
    if entry_type == "oauth":
        token = str(entry.get("access") or "").strip()
    elif entry_type in ("", "key", "api", "api_key"):
        token = str(entry.get("key") or entry.get("apiKey") or entry.get("token") or "").strip()
    else:
        token = ""
    return token if is_valid_api_key(token) else ""


def opencode_go_api_key_from_auth_json(data: bytes) -> str:
    """Extract OpenCode Go API key from pi or OpenCode auth.json."""
    try:
        doc = json.loads(data.decode("utf-8"))
    except Exception:
        return ""
    if not isinstance(doc, dict):
        return ""
    for provider_key in ("opencode-go", "opencode"):
        token = _extract_token_from_auth_entry(doc.get(provider_key))
        if token:
            return token
    return ""


def opencode_go_api_key_from_export(data: bytes) -> str:
    """Extract OpenCode Go API key from `opencode auth export` JSON output."""
    try:
        doc = json.loads(data.decode("utf-8"))
    except Exception:
        return ""
    if not isinstance(doc, list):
        return ""
    for target in ("opencode-go", "opencode"):
        for entry in doc:
            if not isinstance(entry, dict):
                continue
            if entry.get("integrationID") != target or not entry.get("active"):
                continue
            token = _extract_token_from_auth_entry(entry.get("value"))
            if token:
                return token
    return ""


def load_opencode_go_local_key(paths: Optional[tuple[Path, ...]] = None) -> str:
    """Discover OpenCode Go API key from pi and OpenCode local auth.json files."""
    candidates = paths if paths is not None else (PI_AUTH_PATH, *OPENCODE_AUTH_PATHS)
    for auth_path in candidates:
        if not auth_path.is_file():
            continue
        try:
            raw = auth_path.read_bytes()
        except OSError:
            continue
        if len(raw) > MAX_EXPORT_BYTES:
            continue
        key = opencode_go_api_key_from_auth_json(raw)
        if key:
            return key
    return ""


def export_opencode(integration: str, timeout: float = 15.0) -> tuple[Optional[bytes], str]:
    executable = shutil.which("opencode")
    if not executable:
        if integration == "synthetic":
            return None, "Команда opencode не найдена. Synthetic использует OpenCode."
        return None, "Команда opencode не найдена. Проверьте установку OpenCode."
    try:
        proc = subprocess.run(
            [executable, "auth", "export", integration],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return None, "Тайм-аут экспорта OpenCode."
    except OSError:
        return None, "Не удалось запустить экспорт OpenCode."

    if proc.returncode != 0 or len(proc.stdout) > MAX_EXPORT_BYTES:
        if integration == "synthetic":
            return None, "Экспорт сессии Synthetic из OpenCode не удался. Проверьте вход."
        return None, "Экспорт сессии OpenCode не удался. Проверьте вход."
    return proc.stdout, ""
