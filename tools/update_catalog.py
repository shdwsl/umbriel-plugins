#!/usr/bin/env python3
"""Generate catalog.toml from the top-level plugin manifests."""

from __future__ import annotations

import argparse
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CATALOG = ROOT / "catalog.toml"
OLDEST_SUPPORTED_PLUGIN_API = 3
REQUIRED = ("id", "name", "version", "author", "plugin_api")
OPTIONAL_STRINGS = ("license", "icon", "description")
OPTIONAL_ARRAYS = ("tags", "dependencies")


def git_output(*args: str) -> str:
    return subprocess.run(
        ["git", *args], cwd=ROOT, capture_output=True, text=True, check=True
    ).stdout


def commit_time(path: Path, *args: str) -> int | None:
    output = git_output(
        "log", "-1", *args, "--format=%ct", "--", str(path.relative_to(ROOT))
    ).strip()
    return int(output) if output else None


def plugin_history(directory: str) -> list[tuple[str, int, dict]]:
    history = []
    revisions = git_output(
        "log", "--format=%H %ct", "--", f"{directory}/plugin.toml"
    ).splitlines()
    for line in revisions:
        revision, _, timestamp = line.partition(" ")
        try:
            manifest = tomllib.loads(
                git_output("show", f"{revision}:{directory}/plugin.toml")
            )
        except (subprocess.CalledProcessError, tomllib.TOMLDecodeError):
            continue
        history.append((revision, int(timestamp), manifest))
    return history


def release_times(history: list[tuple[str, int, dict]]) -> dict[str, int]:
    times: dict[str, int] = {}
    for _, timestamp, manifest in reversed(history):
        version = manifest.get("version")
        if isinstance(version, str) and version:
            times.setdefault(version, timestamp)
    return times


def older_releases(
    history: list[tuple[str, int, dict]], tip_api: int, released: dict[str, int]
) -> list[dict]:
    """Return the newest revision for each successively lower API level."""
    releases = []
    lowest_api = tip_api
    for revision, _, manifest in history:
        if lowest_api <= OLDEST_SUPPORTED_PLUGIN_API:
            break
        api = manifest.get("plugin_api")
        version = manifest.get("version")
        if (
            not isinstance(api, int)
            or isinstance(api, bool)
            or api >= lowest_api
            or api < OLDEST_SUPPORTED_PLUGIN_API
            or not isinstance(version, str)
            or not version
        ):
            continue
        releases.append(
            {
                "plugin_api": api,
                "version": version,
                "rev": revision,
                "updated_at": released[version],
            }
        )
        lowest_api = api
    return releases


def load_manifest(path: Path) -> dict:
    with path.open("rb") as handle:
        source = tomllib.load(handle)

    missing = [field for field in REQUIRED if field not in source]
    if missing:
        raise ValueError(f"{path.relative_to(ROOT)} is missing: {', '.join(missing)}")

    directory = path.parent.name
    plugin_id = source["id"]
    if not isinstance(plugin_id, str) or plugin_id.count("/") != 1:
        raise ValueError(f"{path.relative_to(ROOT)} has an invalid id")
    author, plugin_name = plugin_id.split("/")
    if plugin_name != directory:
        raise ValueError(
            f"{path.relative_to(ROOT)}: id {plugin_id!r} requires directory {plugin_name!r}"
        )
    if source["author"] != author:
        raise ValueError(f"{path.relative_to(ROOT)}: author must match the id prefix")

    api = source["plugin_api"]
    if not isinstance(api, int) or isinstance(api, bool) or api <= 0:
        raise ValueError(f"{path.relative_to(ROOT)}: plugin_api must be a positive integer")

    result = {field: source[field] for field in REQUIRED}
    for field in OPTIONAL_STRINGS:
        if field in source:
            if not isinstance(source[field], str):
                raise ValueError(f"{path.relative_to(ROOT)}: {field} must be a string")
            result[field] = source[field]
    for field in OPTIONAL_ARRAYS:
        if field in source:
            values = source[field]
            if not isinstance(values, list) or not all(isinstance(v, str) for v in values):
                raise ValueError(f"{path.relative_to(ROOT)}: {field} must contain strings")
            result[field] = values
    if "deprecated" in source:
        if not isinstance(source["deprecated"], bool):
            raise ValueError(f"{path.relative_to(ROOT)}: deprecated must be a boolean")
        result["deprecated"] = source["deprecated"]

    history = plugin_history(directory)
    released = release_times(history)
    touched = commit_time(path) or int(path.stat().st_mtime)
    result["updated_at"] = released.get(source["version"], touched)
    result["added_at"] = commit_time(path, "--diff-filter=A") or touched
    result["releases"] = older_releases(history, api, released)
    return result


def toml_string(value: str) -> str:
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def toml_value(value: object) -> str:
    if isinstance(value, str):
        return toml_string(value)
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, list):
        return "[" + ", ".join(toml_string(item) for item in value) + "]"
    raise TypeError(f"Unsupported TOML value: {value!r}")


def render(plugins: list[dict]) -> str:
    lines = [
        "# Generated by tools/update_catalog.py; do not edit manually.",
        "# Commit this file: Noctalia reads it when scanning this plugin source.",
        "",
    ]
    fields = (
        "id", "name", "version", "updated_at", "added_at", "author",
        "license", "icon", "description", "deprecated", "plugin_api",
        "tags", "dependencies",
    )
    for plugin in plugins:
        lines.append("[[plugin]]")
        for field in fields:
            if field in plugin:
                lines.append(f"{field} = {toml_value(plugin[field])}")
        for release in plugin["releases"]:
            lines.extend(["", "[[plugin.release]]"])
            for field in ("plugin_api", "version", "updated_at", "rev"):
                lines.append(f"{field} = {toml_value(release[field])}")
        lines.append("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if catalog.toml is stale")
    args = parser.parse_args()

    paths = sorted(ROOT.glob("*/plugin.toml"))
    if not paths:
        raise ValueError("no top-level plugin.toml files found")
    plugins = [load_manifest(path) for path in paths]
    content = render(plugins)

    if args.check:
        if not CATALOG.exists() or CATALOG.read_text(encoding="utf-8") != content:
            print("error: catalog.toml is stale; run python3 tools/update_catalog.py", file=sys.stderr)
            return 1
        print(f"catalog.toml is up to date ({len(plugins)} plugins).")
    else:
        CATALOG.write_text(content, encoding="utf-8")
        print(f"Updated catalog.toml with {len(plugins)} plugins.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"error: {error}", file=sys.stderr)
        raise SystemExit(1)
