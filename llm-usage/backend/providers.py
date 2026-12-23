"""Usage snapshot parsers for Codex, Synthetic, Google AI Pro (agy), OpenCode Go, and OpenRouter.

Ported 1:1 from kde-ai-usage-widget/src/*provider.cpp, with OpenCode Go support added.
"""

from __future__ import annotations

import math
import time
from datetime import datetime, timezone
from typing import Any, Mapping, Optional

CODEX_USAGE_URL = "https://chatgpt.com/backend-api/wham/usage"
SYNTHETIC_USAGE_URL = "https://api.synthetic.new/v2/quotas"
OPENCODE_GO_USAGE_URL = "https://opencode.ai/inference/go/v1/usage"
GOOGLE_TEST_URL = "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"
OPENROUTER_USAGE_URL = "https://openrouter.ai/api/v1/credits"

EPOCH_2000 = 946684800


def _finite_number(value: Any) -> Optional[float]:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    f = float(value)
    return f if math.isfinite(f) else None


def _clamp(value: float, lo: float = 0.0, hi: float = 100.0) -> float:
    return max(lo, min(hi, value))


def _parse_iso_epoch(value: Any, min_epoch: int = 0) -> int:
    if not isinstance(value, str) or not value.strip():
        return 0
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return 0
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    epoch = int(dt.timestamp())
    if epoch < min_epoch:
        return 0
    return epoch


def _format_compact(value: float) -> str:
    if abs(value - round(value)) < 0.05:
        return str(int(round(value)))
    return f"{value:.10g}"


# ---------------------------------------------------------------------------
# Codex (ChatGPT subscription limits)
# ---------------------------------------------------------------------------

def _append_codex_windows(
    windows: list[dict[str, Any]],
    limit: Mapping[str, Any],
    feature: str,
    name: str,
) -> None:
    for key in ("primary_window", "secondary_window"):
        window = limit.get(key)
        if not isinstance(window, dict):
            continue
        used = _finite_number(window.get("used_percent"))
        if used is None:
            continue
        raw_seconds = window.get("limit_window_seconds")
        seconds = int(raw_seconds) if isinstance(raw_seconds, (int, float)) and not isinstance(raw_seconds, bool) else 0
        if seconds > 0 and seconds % 86400 == 0:
            duration = f"{seconds // 86400} дн."
        elif seconds > 0 and seconds % 3600 == 0:
            duration = f"{seconds // 3600} ч"
        elif seconds > 0:
            duration = f"{(seconds + 59) // 60} мин"
        else:
            duration = "Основной лимит" if key == "primary_window" else "Дополнительный лимит"

        raw_reset = window.get("reset_at")
        reset_at = int(raw_reset) if isinstance(raw_reset, (int, float)) and not isinstance(raw_reset, bool) and raw_reset > 0 else 0
        windows.append(
            {
                "id": f"{feature}/{key}",
                "feature": feature,
                "label": f"{name} · {duration}",
                "remaining": _clamp(100.0 - used),
                "displayValue": "",
                "windowSeconds": seconds,
                "resetAt": reset_at,
                "resetLabel": "Сброс",
                "resetIsFull": True,
                "hasReset": True,
                "detail": "",
            }
        )


def parse_codex(payload: Mapping[str, Any]) -> dict[str, Any]:
    plan = str(payload.get("plan_type") or "")
    windows: list[dict[str, Any]] = []
    rate_limit = payload.get("rate_limit")
    if isinstance(rate_limit, dict):
        _append_codex_windows(windows, rate_limit, "codex", "Codex")
    extra_list = payload.get("additional_rate_limits")
    if isinstance(extra_list, list):
        for extra in extra_list:
            if not isinstance(extra, dict):
                continue
            feature = str(extra.get("metered_feature") or "")
            if not feature:
                continue
            extra_limit = extra.get("rate_limit")
            if isinstance(extra_limit, dict):
                limit_name = str(extra.get("limit_name") or feature)
                _append_codex_windows(windows, extra_limit, feature, limit_name)
    return {"provider": "codex", "title": "Codex", "plan": plan, "windows": windows}


# ---------------------------------------------------------------------------
# Synthetic (synthetic.new)
# ---------------------------------------------------------------------------

def is_synthetic_quota_payload(payload: Mapping[str, Any]) -> bool:
    return any(
        key in payload
        for key in (
            "rollingFiveHourLimit",
            "weeklyTokenLimit",
            "planWeeklyLimit",
            "subscription",
            "search",
            "freeToolCalls",
        )
    )


def parse_synthetic(payload: Mapping[str, Any]) -> dict[str, Any]:
    windows: list[dict[str, Any]] = []
    v3 = False

    def add(
        win_id: str,
        label: str,
        remaining: float,
        window_seconds: int,
        reset_at: int,
        reset_label: str,
        detail: str,
        reset_is_full: bool = True,
    ) -> None:
        windows.append(
            {
                "id": win_id,
                "feature": "synthetic",
                "label": label,
                "remaining": _clamp(remaining),
                "displayValue": "",
                "windowSeconds": window_seconds,
                "resetAt": reset_at,
                "resetLabel": reset_label,
                "resetIsFull": reset_is_full,
                "hasReset": True,
                "detail": detail,
            }
        )

    rolling = payload.get("rollingFiveHourLimit")
    if isinstance(rolling, dict):
        rem = _finite_number(rolling.get("remaining"))
        mx = _finite_number(rolling.get("max"))
        if rem is not None and mx is not None and mx > 0:
            add(
                "synthetic/rolling_5h",
                "5 ч (запросы)",
                rem / mx * 100.0,
                5 * 3600,
                _parse_iso_epoch(rolling.get("nextTickAt")),
                "Пополнение",
                f"Осталось {_format_compact(max(0.0, rem))} из {_format_compact(mx)} запросов",
                reset_is_full=False,
            )
            v3 = True

    weekly = payload.get("planWeeklyLimit") if "planWeeklyLimit" in payload else payload.get("weeklyTokenLimit")
    if isinstance(weekly, dict):
        pct = _finite_number(weekly.get("percentRemaining"))
        if pct is not None:
            rounded = round(pct * 10.0) / 10.0
            add(
                "synthetic/weekly_tokens",
                "Неделя (токены)",
                pct,
                7 * 86400,
                _parse_iso_epoch(weekly.get("nextRegenAt")),
                "Пополнение",
                f"Осталось {_format_compact(rounded)}% недельного бюджета токенов",
                reset_is_full=False,
            )
            v3 = True

    search_obj = payload.get("search")
    if isinstance(search_obj, dict):
        hourly = search_obj.get("hourly")
        if isinstance(hourly, dict):
            lim = _finite_number(hourly.get("limit"))
            reqs = _finite_number(hourly.get("requests"))
            if lim is not None and lim > 0 and reqs is not None:
                rem = max(0.0, lim - reqs)
                add(
                    "synthetic/search_hourly",
                    "Поиск (час)",
                    rem / lim * 100.0,
                    3600,
                    _parse_iso_epoch(hourly.get("renewsAt")),
                    "Сброс",
                    f"Осталось {_format_compact(rem)} из {_format_compact(lim)} запросов",
                )

    if not v3:
        sub = payload.get("subscription")
        if isinstance(sub, dict):
            lim = _finite_number(sub.get("limit"))
            reqs = _finite_number(sub.get("requests"))
            if lim is not None and lim > 0 and reqs is not None:
                rem = max(0.0, lim - reqs)
                add(
                    "synthetic/subscription",
                    "Подписка",
                    rem / lim * 100.0,
                    0,
                    _parse_iso_epoch(sub.get("renewsAt")),
                    "Сброс",
                    f"Осталось {_format_compact(rem)} из {_format_compact(lim)} запросов",
                )
        free = payload.get("freeToolCalls")
        if isinstance(free, dict):
            lim = _finite_number(free.get("limit"))
            reqs = _finite_number(free.get("requests"))
            if lim is not None and lim > 0 and reqs is not None:
                rem = max(0.0, lim - reqs)
                add(
                    "synthetic/free_tool_calls",
                    "Бесплатные вызовы",
                    rem / lim * 100.0,
                    0,
                    _parse_iso_epoch(free.get("renewsAt")),
                    "Сброс",
                    f"Осталось {_format_compact(rem)} из {_format_compact(lim)} вызовов",
                )

    return {"provider": "synthetic", "title": "Synthetic", "plan": "", "windows": windows}


# ---------------------------------------------------------------------------
# Google AI Pro (Antigravity CLI `agy`)
# ---------------------------------------------------------------------------

def is_google_usage_payload(payload: Mapping[str, Any]) -> bool:
    if payload.get("status") != "SUCCESS":
        return False
    cmd = payload.get("command")
    if not isinstance(cmd, dict):
        return False
    data = cmd.get("data")
    if not isinstance(data, dict):
        return False
    return isinstance(data.get("groups"), list)


def _google_window_seconds(window: str) -> int:
    key = window.strip().lower()
    if key in ("5h", "five_hour", "five-hour"):
        return 5 * 3600
    if key in ("weekly", "week", "7d", "168h"):
        return 7 * 86400
    return 0


def _google_window_title(window: str, fallback: str) -> str:
    secs = _google_window_seconds(window)
    if secs == 5 * 3600:
        return "5 ч"
    if secs == 7 * 86400:
        return "Неделя"
    return fallback


def _google_feature_label(group_name: str, bucket_id: str) -> str:
    lower = group_name.lower()
    if "gemini" in lower:
        return "Gemini"
    if "claude" in lower or "gpt" in lower:
        return "Claude + GPT"
    prefix = bucket_id.split("-", 1)[0].lower()
    if prefix == "gemini":
        return "Gemini"
    if prefix == "3p":
        return "Claude + GPT"
    return group_name.strip()


def parse_google(payload: Mapping[str, Any]) -> dict[str, Any]:
    windows: list[dict[str, Any]] = []
    if not is_google_usage_payload(payload):
        return {"provider": "google", "title": "Google AI Pro", "plan": "Google AI (agy)", "windows": windows}

    groups = payload["command"]["data"]["groups"]
    for group in groups:
        if not isinstance(group, dict):
            continue
        group_name = str(group.get("name") or "")
        buckets = group.get("buckets")
        if not isinstance(buckets, list):
            continue
        for pass_num in (1, 2):
            for bucket in buckets:
                if not isinstance(bucket, dict):
                    continue
                window_str = str(bucket.get("window") or "")
                secs = _google_window_seconds(window_str)
                five_hour = secs == 5 * 3600
                if (pass_num == 1) != five_hour:
                    continue
                rem_frac = _finite_number(bucket.get("remaining_fraction"))
                if rem_frac is None:
                    continue
                bucket_id = str(bucket.get("id") or "")
                label_prefix = _google_feature_label(group_name, bucket_id)
                title = _google_window_title(window_str, str(bucket.get("name") or ""))
                windows.append(
                    {
                        "id": f"google/{bucket_id or 'bucket'}",
                        "feature": "google",
                        "label": f"{label_prefix} · {title}",
                        "remaining": _clamp(rem_frac * 100.0),
                        "displayValue": "",
                        "windowSeconds": secs,
                        "resetAt": _parse_iso_epoch(bucket.get("reset_time"), min_epoch=EPOCH_2000),
                        "resetLabel": "Сброс",
                        "resetIsFull": True,
                        "hasReset": True,
                        "detail": str(bucket.get("description") or ""),
                    }
                )
    return {"provider": "google", "title": "Google AI Pro", "plan": "Google AI (agy)", "windows": windows}


# ---------------------------------------------------------------------------
# OpenCode Go
# ---------------------------------------------------------------------------

def _opencode_go_usage_container(payload: Mapping[str, Any]) -> Mapping[str, Any]:
    usage = payload.get("usage")
    return usage if isinstance(usage, Mapping) else payload


def is_opencode_go_usage_payload(payload: Mapping[str, Any]) -> bool:
    container = _opencode_go_usage_container(payload)
    return any(isinstance(container.get(key), Mapping) for key in ("rolling", "weekly", "monthly"))


def parse_opencode_go(payload: Mapping[str, Any]) -> dict[str, Any]:
    windows: list[dict[str, Any]] = []
    container = _opencode_go_usage_container(payload)
    specs = (
        ("rolling", "opencode_go/rolling", "5 ч", 5 * 3600),
        ("weekly", "opencode_go/weekly", "Неделя", 7 * 86400),
        ("monthly", "opencode_go/monthly", "Месяц", 30 * 86400),
    )
    for key, win_id, label, window_seconds in specs:
        entry = container.get(key)
        if not isinstance(entry, Mapping):
            continue
        status = str(entry.get("status") or "").strip().lower()
        used = _finite_number(entry.get("percent"))
        if used is None:
            used = _finite_number(entry.get("usagePercent"))
        if used is None and status == "rate-limited":
            used = 100.0
        if used is None:
            continue

        reset_at = _parse_iso_epoch(entry.get("resetsAt"), min_epoch=EPOCH_2000)
        if reset_at == 0:
            reset_at = _parse_iso_epoch(entry.get("resets_at"), min_epoch=EPOCH_2000)
        if reset_at == 0:
            reset_in_sec = _finite_number(entry.get("resetInSec"))
            if reset_in_sec is not None and reset_in_sec > 0:
                reset_at = int(time.time()) + int(reset_in_sec)

        windows.append(
            {
                "id": win_id,
                "feature": "opencode_go",
                "label": label,
                "remaining": _clamp(100.0 - used),
                "displayValue": "",
                "windowSeconds": window_seconds,
                "resetAt": reset_at,
                "resetLabel": "Сброс",
                "resetIsFull": True,
                "hasReset": True,
                "detail": "Лимит исчерпан" if status == "rate-limited" else "",
            }
        )

    return {"provider": "opencode_go", "title": "OpenCode Go", "plan": "Go", "windows": windows}


# ---------------------------------------------------------------------------
# OpenRouter
# ---------------------------------------------------------------------------

def format_usd(amount: float) -> str:
    if not math.isfinite(amount):
        return "$0.00"
    if 0.0 < amount < 0.01:
        return "<$0.01"
    if -0.005 < amount < 0.0:
        return "$0.00"
    if amount < 0.0:
        return f"-${-amount:.2f}"
    return f"${amount:.2f}"


def _extract_openrouter_credits(payload: Mapping[str, Any]) -> Optional[tuple[float, float]]:
    data = payload.get("data")
    if not isinstance(data, dict):
        return None
    total_credits = _finite_number(data.get("total_credits"))
    total_usage = _finite_number(data.get("total_usage"))
    if total_credits is None or total_usage is None or total_credits < 0.0 or total_usage < 0.0:
        return None
    return total_credits, total_usage


def is_openrouter_credits_payload(payload: Mapping[str, Any]) -> bool:
    return _extract_openrouter_credits(payload) is not None


def parse_openrouter(payload: Mapping[str, Any]) -> dict[str, Any]:
    extracted = _extract_openrouter_credits(payload)
    windows: list[dict[str, Any]] = []
    if extracted is not None:
        total_credits, total_usage = extracted
        balance = total_credits - total_usage
        remaining_pct = _clamp(balance / total_credits * 100.0) if total_credits > 0.0 else 0.0
        detail = f"Потрачено {format_usd(total_usage)} из {format_usd(total_credits)}"
        if total_credits > 0.0:
            pct_text = "<1%" if 0.0 < remaining_pct < 1.0 else f"{int(math.floor(remaining_pct))}%"
            detail += f" (осталось {pct_text})"
        windows.append(
            {
                "id": "openrouter/credits",
                "feature": "openrouter",
                "label": "Остаток кредитов",
                "remaining": remaining_pct,
                "displayValue": format_usd(balance),
                "windowSeconds": 0,
                "resetAt": 0,
                "resetLabel": "",
                "resetIsFull": False,
                "hasReset": False,
                "detail": detail,
            }
        )
    return {"provider": "openrouter", "title": "OpenRouter", "plan": "Кредиты", "windows": windows}
