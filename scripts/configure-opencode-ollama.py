#!/usr/bin/env python3
"""Configure OpenCode's Ollama provider, auto-discovering models from host Ollama."""

from __future__ import annotations

import json
import os
import urllib.error
import urllib.request
from pathlib import Path

OPENCODE_CONFIG = Path.home() / ".config" / "opencode" / "opencode.json"


def discover_ollama_models(base_url: str) -> list[str]:
    tags_url = base_url.rstrip("/")
    if tags_url.endswith("/v1"):
        tags_url = tags_url[:-3]
    tags_url = f"{tags_url}/api/tags"
    req = urllib.request.Request(tags_url, headers={"Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=3) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
        models = [
            item["name"]
            for item in payload.get("models", [])
            if isinstance(item, dict) and item.get("name")
        ]
        return models
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, OSError):
        return []


def main() -> int:
    base_url = os.environ.get("OLLAMA_BASE_URL", "http://host.docker.internal:11434/v1").strip()
    default_model = os.environ.get("OLLAMA_DEFAULT_MODEL", "qwen3-coder:30b").strip()

    discovered = discover_ollama_models(base_url)
    model_names = discovered or ([default_model] if default_model else ["qwen3-coder:30b"])

    data: dict = {}
    if OPENCODE_CONFIG.exists() and OPENCODE_CONFIG.stat().st_size > 0:
        try:
            data = json.loads(OPENCODE_CONFIG.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            data = {}

    data.setdefault("$schema", "https://opencode.ai/config.json")
    providers = data.setdefault("provider", {})
    ollama_cfg = providers.setdefault("ollama", {})
    ollama_cfg["npm"] = "@ai-sdk/openai-compatible"
    ollama_cfg["name"] = "Ollama (Mac Studio Host)"
    ollama_cfg["options"] = {"baseURL": base_url}

    models_map = ollama_cfg.setdefault("models", {})
    for name in model_names:
        models_map[name] = {"name": name}

    chosen_default = default_model if default_model in models_map else model_names[0]
    data.setdefault("model", f"ollama/{chosen_default}")

    OPENCODE_CONFIG.parent.mkdir(parents=True, exist_ok=True)
    OPENCODE_CONFIG.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

    source = f"discovered {len(discovered)} models" if discovered else "offline fallback"
    print(f"[opencode-ollama] configured {base_url} ({source}); default=ollama/{chosen_default}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
