#!/usr/bin/env python3
"""Apply a host-controlled, read-only personal profile overlay into the container home.

When `/seed/personal-profile` is absent or empty (e.g. throwaway `orca-sandbox` or an
unconfigured `orca-personal`), this script is a clean no-op and exits 0. When populated,
it validates all profile files up front before mutating any destination file:

  1. Filter `~/github/jl-agent-kit` skills, plugins, and `AGENTS.md` per `manifest.json`
     and prune stale symlinks/plugin entries removed from the allowlist.
  2. Write `~/.gemini/config/mcp_config.json` from `agy/mcp_config.json` (0600).
  3. Merge `opencode/mcp.json` into `~/.config/opencode/opencode.json` without clobbering
     auto-discovered Ollama `provider` entries, `model`, or synced `plugins`.
  4. Seed files from `credentials/` into `~/.config/personal-mcp/` (0700 dirs, 0600 files)
     without clobbering existing refreshed tokens unless `RESEED_PERSONAL_CREDENTIALS=1`.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any

VALID_MANIFEST_KEYS = frozenset({"skills", "plugins", "rules"})
VALID_RULES_MODES = frozenset({"inherit", "override", "append"})
IGNORED_FILENAMES = frozenset({".DS_Store"})
STATE_REL_PATH = Path(".config") / "orca-sandbox" / "personal-profile-state.json"
DEFAULT_OPENCODE_SCHEMA = "https://opencode.ai/config.json"


class ProfileError(ValueError):
    """Raised when a host personal profile fails validation."""


@dataclass(frozen=True)
class Manifest:
    skills: str | list[str]
    plugins: str | list[str]
    rules: str


@dataclass(frozen=True)
class ValidatedProfile:
    manifest: Manifest
    rules_content: str | None
    agy_mcp: dict[str, Any] | None
    opencode_mcp_present: bool
    opencode_mcp_servers: dict[str, Any] | None
    existing_opencode_cfg: dict[str, Any] | None
    credential_files: list[tuple[Path, Path]]  # (source_path, relative_dest_path)


def _expand_tilde(value: str, home: Path) -> str:
    home_str = str(home)
    if value == "~":
        return home_str
    if value.startswith("~/"):
        return f"{home_str}{value[1:]}"
    return value


def _is_under(path: Path, parent: Path) -> bool:
    try:
        path.resolve(strict=False).relative_to(parent.resolve(strict=False))
        return True
    except ValueError:
        return False


def _is_safe_name(name: object) -> bool:
    if not isinstance(name, str) or not name:
        return False
    if name.startswith(".") or "/" in name or "\\" in name or ".." in name:
        return False
    return True


def _load_json_object(path: Path, label: str) -> dict[str, Any]:
    try:
        raw = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise ProfileError(f"Failed to read {label} ({path}): {exc}") from exc
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise ProfileError(f"Malformed JSON in {label} ({path}): {exc}") from exc
    if not isinstance(data, dict):
        raise ProfileError(f"Expected JSON object in {label} ({path}), got {type(data).__name__}")
    return data


def _atomic_write_bytes(dest: Path, content: bytes, mode: int = 0o600) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{dest.name}.", suffix=".tmp", dir=dest.parent)
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(content)
            handle.flush()
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, dest)
    except BaseException:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def _atomic_write_text(dest: Path, text: str, mode: int = 0o600) -> None:
    _atomic_write_bytes(dest, text.encode("utf-8"), mode=mode)


def _atomic_write_json(dest: Path, payload: dict[str, Any], mode: int = 0o600) -> None:
    _atomic_write_text(dest, json.dumps(payload, indent=2) + "\n", mode=mode)


def _ensure_dir_mode(path: Path, mode: int) -> None:
    path.mkdir(parents=True, exist_ok=True)
    os.chmod(path, mode)


def _validate_allowlist_field(value: Any, field_name: str) -> str | list[str]:
    if value == "all":
        return "all"
    if not isinstance(value, list):
        raise ProfileError(
            f"Invalid manifest field '{field_name}': expected 'all' or a list of names, got {type(value).__name__}"
        )
    seen: set[str] = set()
    cleaned: list[str] = []
    for item in value:
        if not _is_safe_name(item):
            raise ProfileError(
                f"Invalid entry {item!r} in manifest field '{field_name}': must be a non-empty safe name without path separators, '..', or leading '.'"
            )
        if item not in seen:
            seen.add(item)
            cleaned.append(item)
    return cleaned


def _validate_manifest(profile_dir: Path) -> tuple[Manifest, str | None]:
    manifest_path = profile_dir / "manifest.json"
    if not manifest_path.exists():
        return Manifest(skills="all", plugins="all", rules="inherit"), None

    if not manifest_path.is_file():
        raise ProfileError(f"manifest.json is not a regular file: {manifest_path}")

    data = _load_json_object(manifest_path, "manifest.json")
    unknown_keys = sorted(set(data.keys()) - VALID_MANIFEST_KEYS)
    if unknown_keys:
        raise ProfileError(
            f"Unknown manifest.json key(s): {', '.join(unknown_keys)} (allowed: {', '.join(sorted(VALID_MANIFEST_KEYS))})"
        )

    skills = _validate_allowlist_field(data.get("skills", "all"), "skills")
    plugins = _validate_allowlist_field(data.get("plugins", "all"), "plugins")
    rules = data.get("rules", "inherit")
    if not isinstance(rules, str) or rules not in VALID_RULES_MODES:
        raise ProfileError(
            f"Invalid manifest field 'rules': {rules!r} (expected one of: {', '.join(sorted(VALID_RULES_MODES))})"
        )

    rules_content: str | None = None
    if rules in ("override", "append"):
        rules_path = profile_dir / "rules" / "AGENTS.md"
        if not rules_path.is_file():
            raise ProfileError(
                f"manifest.json sets rules={rules!r} but {rules_path} does not exist or is not a regular file"
            )
        try:
            rules_content = rules_path.read_text(encoding="utf-8")
        except OSError as exc:
            raise ProfileError(f"Failed to read rules/AGENTS.md ({rules_path}): {exc}") from exc

    return Manifest(skills=skills, plugins=plugins, rules=rules), rules_content


def _expand_string_map(mapping: Any, label: str, home: Path) -> dict[str, str]:
    if not isinstance(mapping, dict):
        raise ProfileError(f"Expected object for {label}, got {type(mapping).__name__}")
    expanded: dict[str, str] = {}
    for key, val in mapping.items():
        if not isinstance(key, str) or not isinstance(val, str):
            raise ProfileError(f"Expected string keys and values in {label}, got {key!r}: {val!r}")
        expanded[key] = _expand_tilde(val, home)
    return expanded


def _validate_agy_mcp(profile_dir: Path, home: Path) -> dict[str, Any] | None:
    path = profile_dir / "agy" / "mcp_config.json"
    if not path.exists():
        return None
    if not path.is_file():
        raise ProfileError(f"agy/mcp_config.json is not a regular file: {path}")

    data = _load_json_object(path, "agy/mcp_config.json")
    servers = data.get("mcpServers")
    if not isinstance(servers, dict):
        raise ProfileError("agy/mcp_config.json must contain an 'mcpServers' JSON object")

    result = dict(data)
    expanded_servers: dict[str, Any] = {}
    for name, cfg in servers.items():
        if not isinstance(name, str) or not name:
            raise ProfileError(f"Invalid server name in agy/mcp_config.json: {name!r}")
        if not isinstance(cfg, dict):
            raise ProfileError(
                f"Invalid config for agy MCP server '{name}': expected object, got {type(cfg).__name__}"
            )
        server_copy = dict(cfg)
        if "args" in server_copy:
            raw_args = server_copy["args"]
            if not isinstance(raw_args, list) or not all(isinstance(part, str) for part in raw_args):
                raise ProfileError(
                    f"Invalid 'args' for agy MCP server '{name}': must be a list of strings"
                )
            server_copy["args"] = [_expand_tilde(part, home) for part in raw_args]
        if "env" in server_copy:
            server_copy["env"] = _expand_string_map(
                server_copy["env"], f"agy/mcp_config.json mcpServers.{name}.env", home
            )
        expanded_servers[name] = server_copy
    result["mcpServers"] = expanded_servers
    return result


def _validate_opencode_mcp(profile_dir: Path, home: Path) -> tuple[bool, dict[str, Any] | None]:
    path = profile_dir / "opencode" / "mcp.json"
    if not path.exists():
        return False, None
    if not path.is_file():
        raise ProfileError(f"opencode/mcp.json is not a regular file: {path}")

    data = _load_json_object(path, "opencode/mcp.json")
    if "mcp" in data or "$schema" in data:
        unknown = sorted(set(data.keys()) - {"mcp", "$schema"})
        if unknown:
            raise ProfileError(
                f"Unknown top-level key(s) in opencode/mcp.json: {', '.join(unknown)} (expected 'mcp' and optional '$schema')"
            )
        raw_mcp = data.get("mcp", {})
        if not isinstance(raw_mcp, dict):
            raise ProfileError(
                f"Expected JSON object for 'mcp' in opencode/mcp.json, got {type(raw_mcp).__name__}"
            )
        # Support canonical OpenCode v2 {"mcp": {"servers": {...}}} as well as v1 {"mcp": {<name>: {...}}}
        if "servers" in raw_mcp and isinstance(raw_mcp["servers"], dict) and not (
            "type" in raw_mcp["servers"] or "command" in raw_mcp["servers"] or "url" in raw_mcp["servers"]
        ):
            extra_mcp_keys = sorted(set(raw_mcp.keys()) - {"servers"})
            if extra_mcp_keys:
                raise ProfileError(
                    f"Unknown key(s) alongside 'mcp.servers' in opencode/mcp.json: {', '.join(extra_mcp_keys)}"
                )
            raw_servers = raw_mcp["servers"]
        else:
            raw_servers = raw_mcp
    elif "servers" in data and len(data) == 1 and isinstance(data["servers"], dict) and not (
        "type" in data["servers"] or "command" in data["servers"] or "url" in data["servers"]
    ):
        raw_servers = data["servers"]
    else:
        raw_servers = data

    if not isinstance(raw_servers, dict):
        raise ProfileError(
            f"Expected JSON object for 'mcp' in opencode/mcp.json, got {type(raw_servers).__name__}"
        )

    expanded_servers: dict[str, Any] = {}
    for name, cfg in raw_servers.items():
        if not isinstance(name, str) or not name:
            raise ProfileError(f"Invalid server name in opencode/mcp.json: {name!r}")
        if not isinstance(cfg, dict):
            raise ProfileError(
                f"Invalid config for OpenCode MCP server '{name}': expected object, got {type(cfg).__name__}"
            )
        server_copy = dict(cfg)
        if "type" in server_copy:
            if not isinstance(server_copy["type"], str) or not server_copy["type"]:
                raise ProfileError(
                    f"Invalid 'type' for OpenCode MCP server '{name}': must be a non-empty string"
                )
        if "command" in server_copy:
            cmd = server_copy["command"]
            if not isinstance(cmd, list) or not all(isinstance(part, str) for part in cmd):
                raise ProfileError(
                    f"Invalid 'command' for OpenCode MCP server '{name}': must be a list of strings"
                )
            server_copy["command"] = [_expand_tilde(part, home) for part in cmd]
        if "environment" in server_copy:
            server_copy["environment"] = _expand_string_map(
                server_copy["environment"], f"opencode/mcp.json mcp.{name}.environment", home
            )
        expanded_servers[name] = server_copy

    return True, expanded_servers


def _collect_credential_files(profile_dir: Path) -> list[tuple[Path, Path]]:
    creds_dir = profile_dir / "credentials"
    if not creds_dir.exists():
        return []
    if not creds_dir.is_dir():
        raise ProfileError(f"credentials path is not a directory: {creds_dir}")

    creds_root = creds_dir.resolve()
    collected: list[tuple[Path, Path]] = []

    def _walk(current: Path) -> None:
        for entry in sorted(current.iterdir()):
            if entry.name in IGNORED_FILENAMES:
                continue
            rel = entry.relative_to(creds_dir)
            if entry.is_symlink():
                try:
                    resolved = entry.resolve(strict=True)
                except OSError as exc:
                    raise ProfileError(f"Broken or unreadable symlink in credentials/: {rel}") from exc
                if not _is_under(resolved, creds_root):
                    raise ProfileError(
                        f"Symlink in credentials/ escapes profile credentials directory: {rel} -> {resolved}"
                    )
                if resolved.is_dir():
                    raise ProfileError(f"Directory symlink is not allowed in credentials/: {rel}")
                if resolved.is_file():
                    collected.append((resolved, rel))
                continue
            if entry.is_dir():
                _walk(entry)
            elif entry.is_file():
                collected.append((entry, rel))

    _walk(creds_dir)
    return collected


def _load_state(home: Path) -> dict[str, bool]:
    state_path = home / STATE_REL_PATH
    if not state_path.is_file():
        return {"agy_mcp_managed": False, "opencode_mcp_managed": False}
    try:
        raw = json.loads(state_path.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return {"agy_mcp_managed": False, "opencode_mcp_managed": False}
        return {
            "agy_mcp_managed": bool(raw.get("agy_mcp_managed", False)),
            "opencode_mcp_managed": bool(raw.get("opencode_mcp_managed", False)),
        }
    except (OSError, json.JSONDecodeError):
        return {"agy_mcp_managed": False, "opencode_mcp_managed": False}


def _save_state(home: Path, state: dict[str, bool]) -> None:
    _atomic_write_json(home / STATE_REL_PATH, state, mode=0o600)


def _validate_existing_opencode(home: Path) -> dict[str, Any] | None:
    opencode_path = home / ".config" / "opencode" / "opencode.json"
    if not opencode_path.exists() or opencode_path.stat().st_size == 0:
        return None
    return _load_json_object(opencode_path, "existing ~/.config/opencode/opencode.json")


def _is_profile_empty(profile_dir: Path) -> bool:
    if not profile_dir.exists() or not profile_dir.is_dir():
        return True
    for entry in profile_dir.iterdir():
        if entry.name not in IGNORED_FILENAMES:
            return False
    return True


def _validate_profile(profile_dir: Path, home: Path) -> ValidatedProfile:
    manifest, rules_content = _validate_manifest(profile_dir)
    agy_mcp = _validate_agy_mcp(profile_dir, home)
    opencode_mcp_present, opencode_mcp_servers = _validate_opencode_mcp(profile_dir, home)
    credential_files = _collect_credential_files(profile_dir)
    existing_opencode_cfg = _validate_existing_opencode(home)

    return ValidatedProfile(
        manifest=manifest,
        rules_content=rules_content,
        agy_mcp=agy_mcp,
        opencode_mcp_present=opencode_mcp_present,
        opencode_mcp_servers=opencode_mcp_servers,
        existing_opencode_cfg=existing_opencode_cfg,
        credential_files=credential_files,
    )


def _remove_path(path: Path) -> None:
    if path.is_symlink() or path.is_file():
        path.unlink(missing_ok=True)
    elif path.is_dir():
        shutil.rmtree(path)


def _copy_dir_clean(src: Path, dest: Path) -> None:
    _remove_path(dest)
    shutil.copytree(
        src,
        dest,
        symlinks=True,
        ignore=shutil.ignore_patterns("__pycache__", ".venv", ".DS_Store"),
    )


def _resolve_desired_items(
    available: dict[str, Path], spec: str | list[str], kind: str
) -> list[str]:
    if spec == "all":
        return sorted(available.keys())
    desired: list[str] = []
    for name in spec:
        if name in available:
            desired.append(name)
        else:
            print(
                f"[personal-profile] Warning: requested {kind} '{name}' not found in jl-agent-kit seed",
                file=sys.stderr,
            )
    return desired


def _filter_skills(
    seed_kit: Path, dest_kit: Path, home: Path, spec: str | list[str]
) -> tuple[list[str], int]:
    seed_skills_dir = seed_kit / "skills"
    dest_skills_dir = dest_kit / "skills"
    available: dict[str, Path] = {}
    if seed_skills_dir.is_dir():
        for item in sorted(seed_skills_dir.iterdir()):
            if item.is_dir() and not item.name.startswith(".") and (item / "SKILL.md").is_file():
                available[item.name] = item

    desired = _resolve_desired_items(available, spec, "skill")
    desired_set = set(desired)
    same_root = seed_kit.resolve(strict=False) == dest_kit.resolve(strict=False)

    dest_skills_dir.mkdir(parents=True, exist_ok=True)
    pruned = 0
    for entry in sorted(dest_skills_dir.iterdir()):
        if entry.name.startswith("."):
            continue
        if entry.name not in desired_set:
            _remove_path(entry)
            pruned += 1

    if not same_root:
        for name in desired:
            _copy_dir_clean(available[name], dest_skills_dir / name)

    # Prune stale symlinks in ~/.agents/skills that point into dest_kit/skills
    agents_skills_dir = home / ".agents" / "skills"
    if agents_skills_dir.is_dir():
        dest_skills_resolved = dest_skills_dir.resolve(strict=False)
        for entry in sorted(agents_skills_dir.iterdir()):
            if not entry.is_symlink():
                continue
            raw_target = Path(os.readlink(entry))
            resolved = (
                raw_target.resolve(strict=False)
                if raw_target.is_absolute()
                else (entry.parent / raw_target).resolve(strict=False)
            )
            if _is_under(resolved, dest_skills_resolved) and entry.name not in desired_set:
                entry.unlink()
                pruned += 1

    return desired, pruned


def _filter_plugins(
    seed_kit: Path,
    dest_kit: Path,
    spec: str | list[str],
    opencode_cfg: dict[str, Any] | None,
) -> tuple[list[str], int, bool]:
    seed_plugins_dir = seed_kit / "plugins"
    dest_plugins_dir = dest_kit / "plugins"
    available: dict[str, Path] = {}
    if seed_plugins_dir.is_dir():
        for item in sorted(seed_plugins_dir.iterdir()):
            if (
                item.is_dir()
                and not item.name.startswith(".")
                and ((item / "index.js").is_file() or (item / "plugin.json").is_file())
            ):
                available[item.name] = item

    desired = _resolve_desired_items(available, spec, "plugin")
    desired_set = set(desired)
    same_root = seed_kit.resolve(strict=False) == dest_kit.resolve(strict=False)

    dest_plugins_dir.mkdir(parents=True, exist_ok=True)
    pruned = 0
    for entry in sorted(dest_plugins_dir.iterdir()):
        if entry.name.startswith("."):
            continue
        if entry.name not in desired_set:
            _remove_path(entry)
            pruned += 1

    if not same_root:
        for name in desired:
            _copy_dir_clean(available[name], dest_plugins_dir / name)

    opencode_changed = False
    if opencode_cfg is not None and isinstance(opencode_cfg.get("plugins"), list):
        dest_plugins_resolved = dest_plugins_dir.resolve(strict=False)
        kept_plugins: list[Any] = []
        for entry in opencode_cfg["plugins"]:
            if isinstance(entry, str) and _is_under(Path(entry), dest_plugins_resolved):
                rel = Path(entry).resolve(strict=False).relative_to(dest_plugins_resolved)
                plugin_name = rel.parts[0] if rel.parts else ""
                if plugin_name and plugin_name not in desired_set:
                    opencode_changed = True
                    pruned += 1
                    continue
            kept_plugins.append(entry)
        if opencode_changed:
            opencode_cfg["plugins"] = kept_plugins

    return desired, pruned, opencode_changed


def _apply_rules(
    seed_kit: Path, dest_kit: Path, mode: str, rules_content: str | None
) -> None:
    seed_agents = seed_kit / "AGENTS.md"
    dest_agents = dest_kit / "AGENTS.md"
    base_exists = seed_agents.is_file()
    base_content = seed_agents.read_text(encoding="utf-8") if base_exists else ""

    if mode == "inherit":
        if base_exists:
            _atomic_write_text(dest_agents, base_content, mode=0o644)
    elif mode == "override":
        assert rules_content is not None
        _atomic_write_text(dest_agents, rules_content, mode=0o644)
    elif mode == "append":
        assert rules_content is not None
        if base_content.strip() and rules_content.strip():
            combined = f"{base_content.rstrip()}\n\n{rules_content.lstrip()}"
        elif base_content.strip():
            combined = base_content
        else:
            combined = rules_content
        _atomic_write_text(dest_agents, combined, mode=0o644)


def _apply_credentials(
    credential_files: list[tuple[Path, Path]], home: Path, reseed: bool
) -> tuple[int, int]:
    if not credential_files:
        return 0, 0
    creds_dest = home / ".config" / "personal-mcp"
    _ensure_dir_mode(creds_dest, 0o700)

    seeded = 0
    skipped = 0
    for src_path, rel_path in credential_files:
        dest_path = creds_dest / rel_path
        # Ensure any nested subdirectories under ~/.config/personal-mcp/ are 0700
        rel_parents: list[Path] = []
        parent = dest_path.parent
        while parent != creds_dest and parent != parent.parent:
            rel_parents.append(parent)
            parent = parent.parent
        for dir_path in reversed(rel_parents):
            _ensure_dir_mode(dir_path, 0o700)

        if dest_path.exists() and not reseed:
            skipped += 1
            continue

        _atomic_write_bytes(dest_path, src_path.read_bytes(), mode=0o600)
        seeded += 1

    return seeded, skipped


def apply_personal_profile(
    profile_dir: Path,
    seed_agent_kit_dir: Path,
    home: Path,
    reseed_credentials: bool = False,
) -> int:
    if _is_profile_empty(profile_dir):
        state = _load_state(home)
        if not state["agy_mcp_managed"] and not state["opencode_mcp_managed"]:
            return 0
        # Profile was previously active and is now empty: clean up managed MCP configs.
        if state["agy_mcp_managed"]:
            (home / ".gemini" / "config" / "mcp_config.json").unlink(missing_ok=True)
            state["agy_mcp_managed"] = False
        if state["opencode_mcp_managed"]:
            opencode_path = home / ".config" / "opencode" / "opencode.json"
            existing_oc = _validate_existing_opencode(home)
            if existing_oc is not None and "mcp" in existing_oc:
                existing_oc.pop("mcp", None)
                _atomic_write_json(opencode_path, existing_oc, mode=0o600)
            state["opencode_mcp_managed"] = False
        _save_state(home, state)
        print("[personal-profile] cleared previously managed MCP configs (profile directory is now empty)")
        return 0

    validated = _validate_profile(profile_dir, home)
    state = _load_state(home)

    opencode_cfg: dict[str, Any] | None = (
        dict(validated.existing_opencode_cfg)
        if validated.existing_opencode_cfg is not None
        else None
    )
    opencode_dirty = False

    dest_kit = home / "github" / "jl-agent-kit"
    seed_kit: Path | None = None
    if seed_agent_kit_dir.is_dir():
        seed_kit = seed_agent_kit_dir
    elif dest_kit.is_dir():
        seed_kit = dest_kit

    skills_count = 0
    plugins_count = 0
    pruned_count = 0
    if seed_kit is not None:
        dest_kit.mkdir(parents=True, exist_ok=True)
        desired_skills, skills_pruned = _filter_skills(
            seed_kit, dest_kit, home, validated.manifest.skills
        )
        desired_plugins, plugins_pruned, plugins_opencode_dirty = _filter_plugins(
            seed_kit, dest_kit, validated.manifest.plugins, opencode_cfg
        )
        _apply_rules(seed_kit, dest_kit, validated.manifest.rules, validated.rules_content)
        skills_count = len(desired_skills)
        plugins_count = len(desired_plugins)
        pruned_count = skills_pruned + plugins_pruned
        opencode_dirty = opencode_dirty or plugins_opencode_dirty

    # agy MCP config (~/.gemini/config/mcp_config.json)
    agy_mcp_path = home / ".gemini" / "config" / "mcp_config.json"
    if validated.agy_mcp is not None:
        _atomic_write_json(agy_mcp_path, validated.agy_mcp, mode=0o600)
        state["agy_mcp_managed"] = True
        agy_status = f"written ({len(validated.agy_mcp['mcpServers'])} server(s))"
    elif state["agy_mcp_managed"]:
        agy_mcp_path.unlink(missing_ok=True)
        state["agy_mcp_managed"] = False
        agy_status = "removed"
    else:
        agy_status = "unchanged"

    # OpenCode MCP merge (~/.config/opencode/opencode.json)
    opencode_path = home / ".config" / "opencode" / "opencode.json"
    if validated.opencode_mcp_present:
        if opencode_cfg is None:
            opencode_cfg = {}
        opencode_cfg.setdefault("$schema", DEFAULT_OPENCODE_SCHEMA)
        servers = validated.opencode_mcp_servers or {}
        if servers:
            opencode_cfg["mcp"] = {"servers": servers}
            oc_status = f"merged ({len(servers)} server(s))"
        else:
            opencode_cfg.pop("mcp", None)
            oc_status = "cleared"
        opencode_dirty = True
        state["opencode_mcp_managed"] = True
    elif state["opencode_mcp_managed"]:
        if opencode_cfg is not None and "mcp" in opencode_cfg:
            opencode_cfg.pop("mcp", None)
            opencode_dirty = True
        state["opencode_mcp_managed"] = False
        oc_status = "removed"
    else:
        oc_status = "unchanged"

    if opencode_dirty and opencode_cfg is not None:
        _atomic_write_json(opencode_path, opencode_cfg, mode=0o600)

    # Credential seeding (non-clobbering unless RESEED_PERSONAL_CREDENTIALS=1)
    seeded_creds, skipped_creds = _apply_credentials(
        validated.credential_files, home, reseed_credentials
    )

    _save_state(home, state)

    print(
        "[personal-profile] applied "
        f"(skills={skills_count}, plugins={plugins_count}, pruned={pruned_count}, "
        f"rules={validated.manifest.rules}, agy_mcp={agy_status}, "
        f"opencode_mcp={oc_status}, creds_seeded={seeded_creds}, creds_skipped={skipped_creds})"
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Apply host-controlled personal profile overlay into container home."
    )
    parser.add_argument(
        "--profile-dir",
        type=Path,
        default=Path(os.environ.get("PERSONAL_PROFILE_DIR_CONTAINER", "/seed/personal-profile")),
        help="Path to the read-only mounted personal profile directory.",
    )
    parser.add_argument(
        "--seed-agent-kit-dir",
        type=Path,
        default=Path("/seed/jl-agent-kit"),
        help="Path to the read-only jl-agent-kit seed directory.",
    )
    parser.add_argument(
        "--home",
        type=Path,
        default=Path.home(),
        help="Target container user home directory.",
    )
    parser.add_argument(
        "--reseed-credentials",
        action="store_true",
        help="Overwrite existing files in ~/.config/personal-mcp/ from credentials/.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    reseed = args.reseed_credentials or os.environ.get("RESEED_PERSONAL_CREDENTIALS", "0") == "1"
    try:
        return apply_personal_profile(
            profile_dir=args.profile_dir,
            seed_agent_kit_dir=args.seed_agent_kit_dir,
            home=args.home,
            reseed_credentials=reseed,
        )
    except ProfileError as exc:
        print(f"[personal-profile] Error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
