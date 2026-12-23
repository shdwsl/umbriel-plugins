#!/usr/bin/env python3
"""CLI runner invoked by the Noctalia service to fetch AI usage via proxy ONLY.

Reads a JSON payload from stdin so secrets (proxy password, API keys) are never
passed in command-line arguments. Emits a single-line JSON result on stdout.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Mapping

from urllib.parse import urlencode

# Allow running both as `python3 backend/usage_runner.py` and `python3 -m backend.usage_runner`
if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from backend.credentials import (
    Credentials,
    credentials_from_token_response,
    export_opencode,
    is_valid_api_key,
    load_opencode_go_local_key,
    load_pi_codex_credentials,
    opencode_go_api_key_from_export,
    synthetic_api_key_from_export,
)
from backend.providers import (
    CODEX_USAGE_URL,
    GOOGLE_TEST_URL,
    OPENCODE_GO_USAGE_URL,
    OPENROUTER_USAGE_URL,
    SYNTHETIC_USAGE_URL,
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
from backend.secret_store import KWalletSecretStore, SecretStoreError
from backend.transport import ProxyTransport, response_error

OPENROUTER_KEY_ENTRY = "openrouter-api-key-v1"
OPENCODE_GO_KEY_ENTRY = "opencode-go-api-key-v1"
CODEX_TOKEN_ENTRY = "codex-device-tokens-v1-umbriel"
CODEX_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann"
CODEX_AUTH_BASE = "https://auth.openai.com"
CODEX_DEVICE_URL = "https://auth.openai.com/codex/device"
CODEX_REDIRECT_URI = "https://auth.openai.com/deviceauth/callback"
AGY_TIMEOUT_SECONDS = 90.0
AGY_MAX_BYTES = 1024 * 1024


def _parse_json_object(body: bytes) -> dict[str, Any]:
    try:
        parsed = json.loads(body.decode("utf-8"))
        return parsed if isinstance(parsed, dict) else {}
    except Exception:
        return {}


def _load_proxy(
    config: Mapping[str, Any], store: KWalletSecretStore
) -> tuple[ProxySettings | None, str, str]:
    proxy = ProxySettings.from_mapping(config)
    err = proxy.validation_error()
    if err:
        return None, "", err
    password = ""
    if proxy.username:
        try:
            password = store.read(proxy.password_key()) or ""
        except SecretStoreError:
            return None, "", "Не удалось открыть KWallet. Прямое подключение запрещено."
    return proxy, password, ""


def _save_codex_tokens(
    payload: Mapping[str, Any],
    store: KWalletSecretStore,
    old_refresh: str = "",
    old_account_id: str = "",
) -> tuple[Credentials | None, str]:
    persisted = dict(payload)
    if old_account_id and not persisted.get("widget_account_id"):
        persisted["widget_account_id"] = old_account_id
    if not persisted.get("refresh_token") and old_refresh:
        persisted["refresh_token"] = old_refresh
    creds = credentials_from_token_response(persisted)
    if not creds.valid or not creds.refresh or creds.expires_at <= 0:
        return None, "Ответ не содержит полной OAuth-сессии."
    persisted["expires_in"] = creds.expires_at - int(time.time())
    persisted["widget_expires_at"] = creds.expires_at
    try:
        saved = store.write(
            CODEX_TOKEN_ENTRY,
            json.dumps(persisted, separators=(",", ":"), ensure_ascii=False),
        )
    except SecretStoreError:
        return None, "Не удалось сохранить токены Codex в KWallet."
    if not saved:
        return None, "KWallet отклонил сохранение токенов Codex."
    return creds, ""


def _refresh_codex_token(
    transport: ProxyTransport, creds: Credentials, store: KWalletSecretStore
) -> tuple[Credentials | None, str]:
    if not creds.refresh:
        return None, "Нет refresh-токена. Выполните вход по коду заново."
    body = json.dumps(
        {
            "grant_type": "refresh_token",
            "client_id": CODEX_CLIENT_ID,
            "refresh_token": creds.refresh,
        },
        separators=(",", ":"),
    ).encode("utf-8")
    resp = transport.send(
        f"{CODEX_AUTH_BASE}/oauth/token",
        body=body,
        post=True,
        headers={"Content-Type": "application/json"},
    )
    err = response_error(resp)
    if err:
        return None, err
    return _save_codex_tokens(
        _parse_json_object(resp.body), store, creds.refresh, creds.account_id
    )


def _fetch_codex(
    proxy: ProxySettings, password: str, store: KWalletSecretStore
) -> dict[str, Any]:
    transport = ProxyTransport()
    if not transport.configure(proxy, password):
        return {
            "provider": "codex",
            "title": "Codex",
            "ok": False,
            "error": "Некорректные настройки прокси.",
        }

    # 1. Prefer independent device-login session stored in KWallet
    own_auth = False
    creds = Credentials()
    try:
        raw_stored = (store.read(CODEX_TOKEN_ENTRY) or "").strip()
    except SecretStoreError:
        raw_stored = ""

    if raw_stored:
        stored_obj = _parse_json_object(raw_stored.encode("utf-8"))
        creds = credentials_from_token_response(stored_obj)
        if creds.valid:
            own_auth = True
            if creds.expires_at > 0 and creds.expires_at <= int(time.time()) + 60:
                refreshed, ref_err = _refresh_codex_token(transport, creds, store)
                if ref_err or refreshed is None:
                    return {
                        "provider": "codex",
                        "title": "Codex",
                        "ok": False,
                        "error": ref_err or "Не удалось обновить токен Codex.",
                    }
                creds = refreshed

    # 2. Fallback to pi (~/.pi/agent/auth.json) if no own KWallet session
    if not creds.valid:
        pi_creds, _ = load_pi_codex_credentials()
        if pi_creds.valid:
            creds = pi_creds
        else:
            return {
                "provider": "codex",
                "title": "Codex",
                "ok": False,
                "error": "Войдите по коду в панели ключа (иконка ключа).",
            }

    def do_usage(active_creds: Credentials):
        headers = {"Authorization": f"Bearer {active_creds.access}"}
        if active_creds.account_id:
            headers["ChatGPT-Account-Id"] = active_creds.account_id
        return transport.send(CODEX_USAGE_URL, headers=headers)

    resp = do_usage(creds)
    if not resp.error and resp.status == 401 and own_auth and creds.refresh:
        refreshed, ref_err = _refresh_codex_token(transport, creds, store)
        if ref_err or refreshed is None:
            return {
                "provider": "codex",
                "title": "Codex",
                "ok": False,
                "error": ref_err or "Сессия истекла. Войдите по коду заново.",
            }
        resp = do_usage(refreshed)

    if not resp.error and resp.status == 401:
        return {
            "provider": "codex",
            "title": "Codex",
            "ok": False,
            "error": "Сессия истекла. Войдите по коду в панели ключа.",
        }
    err = response_error(resp)
    if err:
        return {"provider": "codex", "title": "Codex", "ok": False, "error": err}
    payload = _parse_json_object(resp.body)
    if not payload or "plan_type" not in payload:
        return {
            "provider": "codex",
            "title": "Codex",
            "ok": False,
            "error": "Неизвестный формат ответа Codex. Данные не обновлены.",
        }
    snapshot = parse_codex(payload)
    snapshot["ok"] = True
    snapshot["error"] = ""
    snapshot["message"] = (
        "Codex не вернул числовые лимиты для этого аккаунта." if not snapshot["windows"] else ""
    )
    snapshot["updatedAt"] = int(time.time())
    return snapshot


def _fetch_synthetic(proxy: ProxySettings, password: str) -> dict[str, Any]:
    raw, err = export_opencode("synthetic")
    if err or raw is None:
        return {"provider": "synthetic", "title": "Synthetic", "ok": False, "error": err}
    key = synthetic_api_key_from_export(raw)
    if not key:
        return {
            "provider": "synthetic",
            "title": "Synthetic",
            "ok": False,
            "error": "Нет активной сессии Synthetic в OpenCode. Выполните вход Synthetic в OpenCode.",
        }
    transport = ProxyTransport()
    if not transport.configure(proxy, password):
        return {
            "provider": "synthetic",
            "title": "Synthetic",
            "ok": False,
            "error": "Некорректные настройки прокси.",
        }
    resp = transport.send(SYNTHETIC_USAGE_URL, headers={"Authorization": f"Bearer {key}"})
    if not resp.error and resp.status in (401, 403):
        return {
            "provider": "synthetic",
            "title": "Synthetic",
            "ok": False,
            "error": "Ключ Synthetic отклонён. Обновите вход Synthetic в OpenCode.",
        }
    err = response_error(resp)
    if err:
        return {"provider": "synthetic", "title": "Synthetic", "ok": False, "error": err}
    payload = _parse_json_object(resp.body)
    if not payload or not is_synthetic_quota_payload(payload):
        return {
            "provider": "synthetic",
            "title": "Synthetic",
            "ok": False,
            "error": "Неизвестный формат ответа Synthetic. Данные не обновлены.",
        }
    snapshot = parse_synthetic(payload)
    snapshot["ok"] = True
    snapshot["error"] = ""
    snapshot["message"] = (
        "Synthetic не вернул числовые лимиты для этого аккаунта." if not snapshot["windows"] else ""
    )
    snapshot["updatedAt"] = int(time.time())
    return snapshot


def _fetch_google(proxy: ProxySettings, password: str) -> dict[str, Any]:
    # Never run agy without a valid proxy.
    if proxy.validation_error():
        return {
            "provider": "google",
            "title": "Google AI Pro",
            "ok": False,
            "error": "Запрос заблокирован: нужен настроенный прокси.",
        }
    executable = shutil.which("agy")
    if not executable:
        return {
            "provider": "google",
            "title": "Google AI Pro",
            "ok": False,
            "error": "Команда agy не найдена. Установите antigravity-cli и выполните вход.",
        }
    proxy_url = proxy.proxy_url(password)
    env = os.environ.copy()
    for name in (
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "GRPC_PROXY",
    ):
        env[name] = proxy_url
    env["GRPC_ENABLE_HTTP_PROXY"] = "1"
    env["NO_PROXY"] = "localhost,127.0.0.1,::1"
    env["no_proxy"] = "localhost,127.0.0.1,::1"
    env["BROWSER"] = "/bin/false"
    env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"

    try:
        proc = subprocess.run(
            [executable, "-p", "/usage", "--output-format", "json"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
            timeout=AGY_TIMEOUT_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return {
            "provider": "google",
            "title": "Google AI Pro",
            "ok": False,
            "error": "Тайм-аут agy (90 с). Проверьте доступность прокси.",
        }
    except OSError:
        return {
            "provider": "google",
            "title": "Google AI Pro",
            "ok": False,
            "error": "Не удалось запустить agy. Проверьте установку antigravity-cli.",
        }

    if proc.returncode != 0 or len(proc.stdout) > AGY_MAX_BYTES:
        return {
            "provider": "google",
            "title": "Google AI Pro",
            "ok": False,
            "error": "agy не смог получить лимиты. Проверьте вход в agy и доступность прокси.",
        }
    payload = _parse_json_object(proc.stdout)
    if not is_google_usage_payload(payload):
        return {
            "provider": "google",
            "title": "Google AI Pro",
            "ok": False,
            "error": "agy вернул неизвестный ответ. Запустите «agy» в терминале и войдите в Google.",
        }
    snapshot = parse_google(payload)
    snapshot["ok"] = True
    snapshot["error"] = ""
    snapshot["message"] = (
        "agy не вернул числовые лимиты для этого аккаунта." if not snapshot["windows"] else ""
    )
    snapshot["updatedAt"] = int(time.time())
    return snapshot


def _fetch_opencode_go(
    proxy: ProxySettings, password: str, store: KWalletSecretStore
) -> dict[str, Any]:
    key = ""
    try:
        stored = (store.read(OPENCODE_GO_KEY_ENTRY) or "").strip()
    except SecretStoreError:
        stored = ""

    if stored:
        if not is_valid_api_key(stored):
            return {
                "provider": "opencode_go",
                "title": "OpenCode Go",
                "ok": False,
                "error": "Сохранённый ключ OpenCode Go некорректен. Сохраните ключ заново.",
            }
        key = stored

    if not key:
        key = load_opencode_go_local_key()

    if not key and shutil.which("opencode"):
        for integration in ("opencode-go", "opencode"):
            raw, err = export_opencode(integration)
            if not err and raw is not None:
                key = opencode_go_api_key_from_export(raw)
                if key:
                    break

    if not key:
        return {
            "provider": "opencode_go",
            "title": "OpenCode Go",
            "ok": False,
            "error": "Ключ OpenCode Go не найден. Войдите в OpenCode/pi или сохраните API-ключ в панели настроек.",
        }

    transport = ProxyTransport()
    if not transport.configure(proxy, password):
        return {
            "provider": "opencode_go",
            "title": "OpenCode Go",
            "ok": False,
            "error": "Некорректные настройки прокси.",
        }
    resp = transport.send(OPENCODE_GO_USAGE_URL, headers={"Authorization": f"Bearer {key}"})
    if not resp.error and resp.status == 401:
        return {
            "provider": "opencode_go",
            "title": "OpenCode Go",
            "ok": False,
            "error": "Ключ OpenCode Go отклонён (HTTP 401). Проверьте API-ключ или вход в OpenCode.",
        }
    if not resp.error and resp.status == 403:
        return {
            "provider": "opencode_go",
            "title": "OpenCode Go",
            "ok": False,
            "error": "Доступ запрещён (HTTP 403). Проверьте активную подписку OpenCode Go.",
        }
    if not resp.error and resp.status == 404:
        return {
            "provider": "opencode_go",
            "title": "OpenCode Go",
            "ok": False,
            "error": "Лимиты OpenCode Go недоступны (HTTP 404). Проверьте подписку OpenCode Go.",
        }
    err = response_error(resp)
    if err:
        return {"provider": "opencode_go", "title": "OpenCode Go", "ok": False, "error": err}
    payload = _parse_json_object(resp.body)
    if not payload or not is_opencode_go_usage_payload(payload):
        return {
            "provider": "opencode_go",
            "title": "OpenCode Go",
            "ok": False,
            "error": "Неизвестный формат ответа OpenCode Go. Данные не обновлены.",
        }
    snapshot = parse_opencode_go(payload)
    snapshot["ok"] = True
    snapshot["error"] = ""
    snapshot["message"] = (
        "OpenCode Go не вернул числовые лимиты для этого аккаунта." if not snapshot["windows"] else ""
    )
    snapshot["updatedAt"] = int(time.time())
    return snapshot


def _fetch_openrouter(
    proxy: ProxySettings, password: str, store: KWalletSecretStore
) -> dict[str, Any]:
    try:
        key = (store.read(OPENROUTER_KEY_ENTRY) or "").strip()
    except SecretStoreError:
        return {
            "provider": "openrouter",
            "title": "OpenRouter",
            "ok": False,
            "error": "Не удалось прочитать ключ OpenRouter из KWallet.",
        }
    if not key:
        return {
            "provider": "openrouter",
            "title": "OpenRouter",
            "ok": False,
            "error": "API-ключ OpenRouter не задан. Сохраните Management Key в панели настроек.",
        }
    if not is_valid_api_key(key):
        return {
            "provider": "openrouter",
            "title": "OpenRouter",
            "ok": False,
            "error": "Сохранённый ключ OpenRouter некорректен. Сохраните ключ заново.",
        }
    transport = ProxyTransport()
    if not transport.configure(proxy, password):
        return {
            "provider": "openrouter",
            "title": "OpenRouter",
            "ok": False,
            "error": "Некорректные настройки прокси.",
        }
    resp = transport.send(OPENROUTER_USAGE_URL, headers={"Authorization": f"Bearer {key}"})
    if not resp.error and resp.status == 401:
        return {
            "provider": "openrouter",
            "title": "OpenRouter",
            "ok": False,
            "error": "Ключ OpenRouter отклонён (HTTP 401). Проверьте Management Key.",
        }
    if not resp.error and resp.status == 403:
        return {
            "provider": "openrouter",
            "title": "OpenRouter",
            "ok": False,
            "error": "Доступ запрещён (HTTP 403). Для /api/v1/credits требуется Management Key OpenRouter.",
        }
    err = response_error(resp)
    if err:
        return {"provider": "openrouter", "title": "OpenRouter", "ok": False, "error": err}
    payload = _parse_json_object(resp.body)
    if not payload or not is_openrouter_credits_payload(payload):
        return {
            "provider": "openrouter",
            "title": "OpenRouter",
            "ok": False,
            "error": "Неизвестный формат ответа OpenRouter. Данные не обновлены.",
        }
    snapshot = parse_openrouter(payload)
    snapshot["ok"] = True
    snapshot["error"] = ""
    snapshot["message"] = ""
    snapshot["updatedAt"] = int(time.time())
    return snapshot


def handle_fetch_all(request: Mapping[str, Any], store: KWalletSecretStore) -> dict[str, Any]:
    proxy, password, err = _load_proxy(request, store)
    if err or proxy is None:
        return {
            "ok": False,
            "proxyError": err,
            "providers": [],
            "updatedAt": int(time.time()),
        }

    enabled = request.get("providers")
    if not isinstance(enabled, list):
        enabled = ["codex", "synthetic", "google", "opencode_go", "openrouter"]
    order = [p for p in ("codex", "synthetic", "google", "opencode_go", "openrouter") if p in enabled]
    if not order:
        return {
            "ok": True,
            "proxyError": "",
            "providers": [],
            "updatedAt": int(time.time()),
        }

    def run_one(name: str) -> dict[str, Any]:
        if name == "codex":
            return _fetch_codex(proxy, password, store)
        if name == "synthetic":
            return _fetch_synthetic(proxy, password)
        if name == "google":
            return _fetch_google(proxy, password)
        if name == "opencode_go":
            return _fetch_opencode_go(proxy, password, store)
        if name == "openrouter":
            return _fetch_openrouter(proxy, password, store)
        return {"provider": name, "title": name, "ok": False, "error": "Неизвестный провайдер."}

    with ThreadPoolExecutor(max_workers=len(order)) as pool:
        results = list(pool.map(run_one, order))

    return {
        "ok": True,
        "proxyError": "",
        "proxyLabel": f"{proxy.proxy_type.upper()} {proxy.host}:{proxy.port}",
        "providers": results,
        "updatedAt": int(time.time()),
    }


def handle_test_proxy(request: Mapping[str, Any], store: KWalletSecretStore) -> dict[str, Any]:
    proxy, password, err = _load_proxy(request, store)
    if err or proxy is None:
        return {"ok": False, "message": err}

    target = str(request.get("target") or "codex")
    transport = ProxyTransport()
    if not transport.configure(proxy, password):
        return {"ok": False, "message": "Некорректные настройки прокси."}

    if target == "google":
        resp = transport.send(
            GOOGLE_TEST_URL,
            body=b"{}",
            post=True,
            headers={"Content-Type": "application/json"},
        )
        reached = not resp.error and resp.status > 0
        ok_msg = "Прокси работает: HTTPS-соединение с Google Cloud Code установлено."
    elif target == "synthetic":
        resp = transport.send(SYNTHETIC_USAGE_URL)
        reached = not resp.error and resp.status in (200, 401)
        ok_msg = "Прокси работает: HTTPS-соединение с Synthetic установлено."
    elif target == "opencode_go":
        resp = transport.send(OPENCODE_GO_USAGE_URL)
        reached = not resp.error and resp.status in (200, 401, 403)
        ok_msg = "Прокси работает: HTTPS-соединение с OpenCode Go установлено."
    elif target == "openrouter":
        resp = transport.send(OPENROUTER_USAGE_URL)
        reached = not resp.error and resp.status in (200, 401)
        ok_msg = "Прокси работает: HTTPS-соединение с OpenRouter установлено."
    else:
        resp = transport.send(CODEX_USAGE_URL)
        reached = not resp.error and resp.status in (200, 401)
        ok_msg = "Прокси работает: HTTPS-соединение с Codex установлено."

    if not reached:
        return {"ok": False, "message": response_error(resp)}
    return {"ok": True, "message": ok_msg}


def handle_save_proxy_password(
    request: Mapping[str, Any], store: KWalletSecretStore
) -> dict[str, Any]:
    proxy = ProxySettings.from_mapping(request)
    err = proxy.validation_error()
    if err:
        return {"ok": False, "message": err}
    password = str(request.get("password") or "")
    try:
        saved = store.write(proxy.password_key(), password)
    except SecretStoreError:
        return {"ok": False, "message": "Не удалось сохранить пароль в KWallet."}
    if not saved:
        return {"ok": False, "message": "KWallet отклонил сохранение пароля."}
    return {"ok": True, "message": "Пароль прокси сохранён в KWallet (KDE AI Usage)."}


def handle_save_openrouter_key(
    request: Mapping[str, Any], store: KWalletSecretStore
) -> dict[str, Any]:
    key = str(request.get("apiKey") or "").strip()
    if not is_valid_api_key(key):
        return {"ok": False, "message": "Некорректный формат API-ключа OpenRouter."}
    try:
        saved = store.write(OPENROUTER_KEY_ENTRY, key)
    except SecretStoreError:
        return {"ok": False, "message": "Не удалось сохранить ключ OpenRouter в KWallet."}
    if not saved:
        return {"ok": False, "message": "KWallet отклонил сохранение ключа."}
    return {"ok": True, "message": "Ключ OpenRouter сохранён в KWallet (KDE AI Usage)."}


def handle_codex_device_start(
    request: Mapping[str, Any], store: KWalletSecretStore
) -> dict[str, Any]:
    proxy, password, err = _load_proxy(request, store)
    if err or proxy is None:
        return {"ok": False, "message": err}
    transport = ProxyTransport()
    if not transport.configure(proxy, password):
        return {"ok": False, "message": "Некорректные настройки прокси."}
    body = json.dumps({"client_id": CODEX_CLIENT_ID}, separators=(",", ":")).encode("utf-8")
    resp = transport.send(
        f"{CODEX_AUTH_BASE}/api/accounts/deviceauth/usercode",
        body=body,
        post=True,
        headers={"Content-Type": "application/json"},
    )
    err = response_error(resp)
    if err:
        return {"ok": False, "message": err}
    payload = _parse_json_object(resp.body)
    user_code = str(payload.get("user_code") or payload.get("usercode") or "")
    device_id = str(payload.get("device_auth_id") or "")
    try:
        interval = int(payload.get("interval") or 5)
    except (TypeError, ValueError):
        interval = 5
    poll_seconds = max(5, min(60, interval))
    if not user_code or not device_id:
        return {"ok": False, "message": "Сервер не выдал код устройства."}
    return {
        "ok": True,
        "userCode": user_code,
        "deviceAuthId": device_id,
        "pollSeconds": poll_seconds,
        "url": CODEX_DEVICE_URL,
        "message": f"Откройте {CODEX_DEVICE_URL} в браузере с прокси и введите код. Действует 15 минут.",
    }


def handle_codex_device_poll(
    request: Mapping[str, Any], store: KWalletSecretStore
) -> dict[str, Any]:
    proxy, password, err = _load_proxy(request, store)
    if err or proxy is None:
        return {"ok": False, "pending": False, "message": err}
    device_id = str(request.get("deviceAuthId") or "")
    user_code = str(request.get("userCode") or "")
    if not device_id or not user_code:
        return {"ok": False, "pending": False, "message": "Нет данных для опроса кода."}
    transport = ProxyTransport()
    if not transport.configure(proxy, password):
        return {"ok": False, "pending": False, "message": "Некорректные настройки прокси."}
    body = json.dumps(
        {"device_auth_id": device_id, "user_code": user_code}, separators=(",", ":")
    ).encode("utf-8")
    resp = transport.send(
        f"{CODEX_AUTH_BASE}/api/accounts/deviceauth/token",
        body=body,
        post=True,
        headers={"Content-Type": "application/json"},
    )
    if not resp.error and resp.status in (403, 404):
        return {"ok": True, "pending": True, "message": ""}
    err = response_error(resp)
    if err:
        return {"ok": False, "pending": False, "message": err}
    payload = _parse_json_object(resp.body)
    code = str(payload.get("authorization_code") or "")
    verifier = str(payload.get("code_verifier") or "")
    if not code or not verifier:
        return {
            "ok": False,
            "pending": False,
            "message": "Сервер вернул некорректное подтверждение входа.",
        }
    form_body = urlencode(
        {
            "grant_type": "authorization_code",
            "client_id": CODEX_CLIENT_ID,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": CODEX_REDIRECT_URI,
        }
    ).encode("utf-8")
    token_resp = transport.send(
        f"{CODEX_AUTH_BASE}/oauth/token",
        body=form_body,
        post=True,
        headers={"Content-Type": "application/x-www-form-urlencoded"},
    )
    err = response_error(token_resp)
    if err:
        return {"ok": False, "pending": False, "message": err}
    creds, save_err = _save_codex_tokens(_parse_json_object(token_resp.body), store)
    if save_err or creds is None:
        return {"ok": False, "pending": False, "message": save_err}
    return {
        "ok": True,
        "pending": False,
        "message": "Вход в Codex выполнен и сохранён в KWallet.",
    }


def handle_codex_forget_login(store: KWalletSecretStore) -> dict[str, Any]:
    try:
        saved = store.write(CODEX_TOKEN_ENTRY, "")
    except SecretStoreError:
        return {"ok": False, "message": "Не удалось удалить сессию Codex из KWallet."}
    if not saved:
        return {"ok": False, "message": "KWallet отклонил удаление сессии Codex."}
    return {"ok": True, "message": "Локальная сессия Codex удалена из KWallet."}


def handle_clear_openrouter_key(store: KWalletSecretStore) -> dict[str, Any]:
    try:
        saved = store.write(OPENROUTER_KEY_ENTRY, "")
    except SecretStoreError:
        return {"ok": False, "message": "Не удалось удалить ключ OpenRouter из KWallet."}
    if not saved:
        return {"ok": False, "message": "KWallet отклонил удаление ключа."}
    return {"ok": True, "message": "Ключ OpenRouter удалён из KWallet."}


def handle_save_opencode_go_key(
    request: Mapping[str, Any], store: KWalletSecretStore
) -> dict[str, Any]:
    key = str(request.get("apiKey") or "").strip()
    if not is_valid_api_key(key):
        return {"ok": False, "message": "Некорректный формат API-ключа OpenCode Go."}
    try:
        saved = store.write(OPENCODE_GO_KEY_ENTRY, key)
    except SecretStoreError:
        return {"ok": False, "message": "Не удалось сохранить ключ OpenCode Go в KWallet."}
    if not saved:
        return {"ok": False, "message": "KWallet отклонил сохранение ключа."}
    return {"ok": True, "message": "Ключ OpenCode Go сохранён в KWallet (KDE AI Usage)."}


def handle_clear_opencode_go_key(store: KWalletSecretStore) -> dict[str, Any]:
    try:
        saved = store.write(OPENCODE_GO_KEY_ENTRY, "")
    except SecretStoreError:
        return {"ok": False, "message": "Не удалось удалить ключ OpenCode Go из KWallet."}
    if not saved:
        return {"ok": False, "message": "KWallet отклонил удаление ключа."}
    return {"ok": True, "message": "Ключ OpenCode Go удалён из KWallet."}


def main() -> int:
    try:
        raw_input = sys.stdin.read()
        request = json.loads(raw_input) if raw_input.strip() else {}
    except Exception:
        print(json.dumps({"ok": False, "message": "Некорректный входной JSON."}, ensure_ascii=False))
        return 1

    action = str(request.get("action") or "fetch_all")
    store = KWalletSecretStore()

    if action == "fetch_all":
        result = handle_fetch_all(request, store)
    elif action == "test_proxy":
        result = handle_test_proxy(request, store)
    elif action == "save_proxy_password":
        result = handle_save_proxy_password(request, store)
    elif action == "save_openrouter_key":
        result = handle_save_openrouter_key(request, store)
    elif action == "clear_openrouter_key":
        result = handle_clear_openrouter_key(store)
    elif action == "save_opencode_go_key":
        result = handle_save_opencode_go_key(request, store)
    elif action == "clear_opencode_go_key":
        result = handle_clear_opencode_go_key(store)
    elif action == "codex_device_start":
        result = handle_codex_device_start(request, store)
    elif action == "codex_device_poll":
        result = handle_codex_device_poll(request, store)
    elif action == "codex_forget_login":
        result = handle_codex_forget_login(store)
    else:
        result = {"ok": False, "message": f"Неизвестное действие: {action}"}

    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
