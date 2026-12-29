"""Hermetic unit tests for scripts/apply-personal-profile.py (no Docker required)."""

from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "apply-personal-profile.py"


def _load_module() -> Any:
    spec = importlib.util.spec_from_file_location("apply_personal_profile", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


app = _load_module()


def _write_json(path: Path, payload: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")


def _write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def _file_mode(path: Path) -> int:
    return stat.S_IMODE(path.stat().st_mode)


def _create_mock_seed_kit(seed_kit: Path) -> None:
    _write_text(seed_kit / "AGENTS.md", "# Base Rules\nBase instruction line.\n")
    for skill in ("jl-wiki", "egress-domain-request", "git-standards"):
        _write_text(seed_kit / "skills" / skill / "SKILL.md", f"# {skill}\n")
    for plugin in ("session-status", "other-plugin"):
        _write_text(seed_kit / "plugins" / plugin / "index.js", f"// {plugin}\n")
        _write_json(seed_kit / "plugins" / plugin / "plugin.json", {"name": plugin})


class PersonalProfileTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.profile_dir = self.root / "profile"
        self.seed_kit = self.root / "seed-jl-agent-kit"
        self.home = self.root / "home"
        self.home.mkdir()
        _create_mock_seed_kit(self.seed_kit)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _run_cli(self, *extra_args: str, env_override: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env.pop("RESEED_PERSONAL_CREDENTIALS", None)
        if env_override:
            env.update(env_override)
        return subprocess.run(
            [
                sys.executable,
                str(SCRIPT_PATH),
                "--profile-dir",
                str(self.profile_dir),
                "--seed-agent-kit-dir",
                str(self.seed_kit),
                "--home",
                str(self.home),
                *extra_args,
            ],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )

    def test_noop_when_profile_dir_missing(self) -> None:
        # Simulate throwaway orca-sandbox where /seed/personal-profile is never mounted
        dest_kit = self.home / "github" / "jl-agent-kit"
        _write_text(dest_kit / "skills" / "git-standards" / "SKILL.md", "keep\n")
        rc = app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home)
        self.assertEqual(rc, 0)
        self.assertTrue((dest_kit / "skills" / "git-standards" / "SKILL.md").is_file())
        self.assertFalse((self.home / ".gemini").exists())
        self.assertFalse((self.home / ".config" / "personal-mcp").exists())

    def test_noop_when_profile_dir_empty_or_ds_store_only(self) -> None:
        self.profile_dir.mkdir()
        (self.profile_dir / ".DS_Store").write_bytes(b"junk")
        res = self._run_cli()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse((self.home / "github" / "jl-agent-kit").exists())
        self.assertFalse((self.home / ".config" / "orca-sandbox").exists())

    def test_manifest_allowlist_and_rules_override(self) -> None:
        _write_json(
            self.profile_dir / "manifest.json",
            {
                "skills": ["jl-wiki"],
                "plugins": ["session-status"],
                "rules": "override",
            },
        )
        _write_text(self.profile_dir / "rules" / "AGENTS.md", "# Personal Rules\nOverride only.\n")

        res = self._run_cli()
        self.assertEqual(res.returncode, 0, res.stderr)

        dest_kit = self.home / "github" / "jl-agent-kit"
        self.assertEqual(sorted(p.name for p in (dest_kit / "skills").iterdir()), ["jl-wiki"])
        self.assertEqual(sorted(p.name for p in (dest_kit / "plugins").iterdir()), ["session-status"])
        self.assertEqual(
            (dest_kit / "AGENTS.md").read_text(encoding="utf-8"),
            "# Personal Rules\nOverride only.\n",
        )

    def test_pruning_stale_skills_and_plugins_preserves_third_party(self) -> None:
        dest_kit = self.home / "github" / "jl-agent-kit"
        agents_skills = self.home / ".agents" / "skills"
        agents_skills.mkdir(parents=True)

        # First run allows two skills and two plugins
        _write_json(
            self.profile_dir / "manifest.json",
            {
                "skills": ["jl-wiki", "git-standards"],
                "plugins": ["session-status", "other-plugin"],
                "rules": "inherit",
            },
        )
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)

        # Simulate symlinks created by sync.py + a third-party skill symlink
        (agents_skills / "jl-wiki").symlink_to(dest_kit / "skills" / "jl-wiki")
        (agents_skills / "git-standards").symlink_to(dest_kit / "skills" / "git-standards")
        third_party_skill = self.root / "third-party-skill"
        _write_text(third_party_skill / "SKILL.md", "# third-party\n")
        (agents_skills / "third-party").symlink_to(third_party_skill)

        # Simulate opencode.json with repo plugins + third-party plugin + ollama provider
        opencode_cfg = self.home / ".config" / "opencode" / "opencode.json"
        _write_json(
            opencode_cfg,
            {
                "provider": {"ollama": {"name": "Ollama"}},
                "plugins": [
                    "/opt/third-party-plugin",
                    str((dest_kit / "plugins" / "session-status").resolve()),
                    str((dest_kit / "plugins" / "other-plugin").resolve()),
                ],
            },
        )

        # Second run drops git-standards and other-plugin
        _write_json(
            self.profile_dir / "manifest.json",
            {
                "skills": ["jl-wiki"],
                "plugins": ["session-status"],
                "rules": "inherit",
            },
        )
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)

        self.assertEqual(sorted(p.name for p in (dest_kit / "skills").iterdir()), ["jl-wiki"])
        self.assertEqual(sorted(p.name for p in (dest_kit / "plugins").iterdir()), ["session-status"])
        self.assertTrue((agents_skills / "jl-wiki").is_symlink())
        self.assertFalse((agents_skills / "git-standards").exists())
        self.assertFalse((agents_skills / "git-standards").is_symlink())
        self.assertTrue((agents_skills / "third-party").is_symlink())

        updated_oc = json.loads(opencode_cfg.read_text(encoding="utf-8"))
        self.assertEqual(updated_oc["provider"], {"ollama": {"name": "Ollama"}})
        self.assertEqual(
            updated_oc["plugins"],
            [
                "/opt/third-party-plugin",
                str((dest_kit / "plugins" / "session-status").resolve()),
            ],
        )

    def test_reenable_filtered_items_and_inherit_rules(self) -> None:
        _write_json(
            self.profile_dir / "manifest.json",
            {"skills": ["jl-wiki"], "plugins": [], "rules": "override"},
        )
        _write_text(self.profile_dir / "rules" / "AGENTS.md", "# Override\n")
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)

        dest_kit = self.home / "github" / "jl-agent-kit"
        self.assertEqual(sorted(p.name for p in (dest_kit / "skills").iterdir()), ["jl-wiki"])
        self.assertEqual(list((dest_kit / "plugins").iterdir()), [])

        # Restore everything from seed without RESEED_AGENT_KIT=1
        _write_json(
            self.profile_dir / "manifest.json",
            {"skills": "all", "plugins": "all", "rules": "inherit"},
        )
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)

        self.assertEqual(
            sorted(p.name for p in (dest_kit / "skills").iterdir()),
            ["egress-domain-request", "git-standards", "jl-wiki"],
        )
        self.assertEqual(
            sorted(p.name for p in (dest_kit / "plugins").iterdir()),
            ["other-plugin", "session-status"],
        )
        self.assertEqual(
            (dest_kit / "AGENTS.md").read_text(encoding="utf-8"),
            "# Base Rules\nBase instruction line.\n",
        )

    def test_rules_append_is_idempotent(self) -> None:
        _write_json(self.profile_dir / "manifest.json", {"rules": "append"})
        _write_text(self.profile_dir / "rules" / "AGENTS.md", "# Addendum\nPersonal note.\n")

        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)
        dest_agents = self.home / "github" / "jl-agent-kit" / "AGENTS.md"
        first = dest_agents.read_text(encoding="utf-8")

        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)
        second = dest_agents.read_text(encoding="utf-8")

        self.assertEqual(first, second)
        self.assertEqual(first, "# Base Rules\nBase instruction line.\n\n# Addendum\nPersonal note.\n")

    def test_agy_mcp_write_expand_and_removal(self) -> None:
        _write_json(
            self.profile_dir / "agy" / "mcp_config.json",
            {
                "mcpServers": {
                    "google-workspace": {
                        "command": "/usr/local/bin/workspace-mcp",
                        "args": ["--single-user", "--tools", "gmail", "calendar", "~/.config/personal-mcp"],
                        "env": {
                            "WORKSPACE_MCP_CREDENTIALS_DIR": "~/.config/personal-mcp",
                            "PLAIN": "value",
                        },
                    }
                }
            },
        )
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)

        agy_path = self.home / ".gemini" / "config" / "mcp_config.json"
        self.assertTrue(agy_path.is_file())
        self.assertEqual(_file_mode(agy_path), 0o600)
        data = json.loads(agy_path.read_text(encoding="utf-8"))
        self.assertEqual(
            data["mcpServers"]["google-workspace"]["args"][-1],
            str(self.home / ".config" / "personal-mcp"),
        )
        self.assertEqual(
            data["mcpServers"]["google-workspace"]["env"]["WORKSPACE_MCP_CREDENTIALS_DIR"],
            str(self.home / ".config" / "personal-mcp"),
        )
        self.assertEqual(data["mcpServers"]["google-workspace"]["env"]["PLAIN"], "value")

        # Update host config -> container config is overwritten
        _write_json(
            self.profile_dir / "agy" / "mcp_config.json",
            {"mcpServers": {"minimal": {"command": "/bin/true"}}},
        )
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)
        data = json.loads(agy_path.read_text(encoding="utf-8"))
        self.assertEqual(list(data["mcpServers"].keys()), ["minimal"])

        # Removing the ONLY file in profile dir (leaving profile empty) still cleans up managed MCP
        (self.profile_dir / "agy" / "mcp_config.json").unlink()
        (self.profile_dir / "agy").rmdir()
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)
        self.assertFalse(agy_path.exists())

    def test_opencode_mcp_merge_preserves_ollama_and_plugins_and_prunes_stale(self) -> None:
        oc_path = self.home / ".config" / "opencode" / "opencode.json"
        _write_json(
            oc_path,
            {
                "$schema": "https://opencode.ai/config.json",
                "model": "ollama/qwen3-coder:30b",
                "provider": {"ollama": {"options": {"baseURL": "http://egress-proxy:11434/v1"}}},
                "plugins": ["/home/jl-personal/github/jl-agent-kit/plugins/session-status"],
                "mcp": {"stale-server": {"type": "local", "command": ["/bin/false"]}},
            },
        )
        _write_json(
            self.profile_dir / "opencode" / "mcp.json",
            {
                "mcp": {
                    "servers": {
                        "google-workspace": {
                            "type": "local",
                            "command": [
                                "/usr/local/bin/workspace-mcp",
                                "--tools",
                                "gmail",
                                "calendar",
                                "~/.config/personal-mcp",
                            ],
                            "environment": {
                                "WORKSPACE_MCP_CREDENTIALS_DIR": "~/.config/personal-mcp",
                            },
                            "enabled": True,
                        }
                    }
                }
            },
        )

        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)
        merged = json.loads(oc_path.read_text(encoding="utf-8"))
        self.assertEqual(_file_mode(oc_path), 0o600)
        self.assertEqual(merged["model"], "ollama/qwen3-coder:30b")
        self.assertEqual(merged["provider"]["ollama"]["options"]["baseURL"], "http://egress-proxy:11434/v1")
        self.assertEqual(merged["plugins"], ["/home/jl-personal/github/jl-agent-kit/plugins/session-status"])
        self.assertNotIn("stale-server", merged["mcp"]["servers"])
        self.assertEqual(
            merged["mcp"]["servers"]["google-workspace"]["command"][-1],
            str(self.home / ".config" / "personal-mcp"),
        )
        self.assertEqual(
            merged["mcp"]["servers"]["google-workspace"]["environment"]["WORKSPACE_MCP_CREDENTIALS_DIR"],
            str(self.home / ".config" / "personal-mcp"),
        )

        # Legacy v1 format {"mcp": {<name>: {...}}} normalizes into canonical v2 mcp.servers
        _write_json(
            self.profile_dir / "opencode" / "mcp.json",
            {
                "mcp": {
                    "legacy-server": {
                        "type": "local",
                        "command": ["/usr/local/bin/workspace-mcp", "--read-only"],
                    }
                }
            },
        )
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)
        merged = json.loads(oc_path.read_text(encoding="utf-8"))
        self.assertEqual(list(merged["mcp"]["servers"].keys()), ["legacy-server"])

        # Direct server-map format (without outer "mcp" key)
        _write_json(
            self.profile_dir / "opencode" / "mcp.json",
            {
                "direct-server": {
                    "type": "local",
                    "command": ["/usr/local/bin/workspace-mcp", "--read-only"],
                }
            },
        )
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)
        merged = json.loads(oc_path.read_text(encoding="utf-8"))
        self.assertEqual(list(merged["mcp"]["servers"].keys()), ["direct-server"])
        self.assertIn("ollama", merged["provider"])

        # Removing the ONLY file in profile dir clears managed "mcp" while preserving ollama & plugins
        (self.profile_dir / "opencode" / "mcp.json").unlink()
        (self.profile_dir / "opencode").rmdir()
        self.assertEqual(app.apply_personal_profile(self.profile_dir, self.seed_kit, self.home), 0)
        merged = json.loads(oc_path.read_text(encoding="utf-8"))
        self.assertNotIn("mcp", merged)
        self.assertIn("ollama", merged["provider"])
        self.assertEqual(merged["plugins"], ["/home/jl-personal/github/jl-agent-kit/plugins/session-status"])

    def test_credentials_seed_0600_non_clobber_and_reseed(self) -> None:
        _write_text(self.profile_dir / "credentials" / "client_secret.json", '{"installed":{}}\n')
        _write_text(self.profile_dir / "credentials" / "nested" / "token.json", '{"token":"initial"}\n')
        (self.profile_dir / "credentials" / ".DS_Store").write_bytes(b"ignore")

        res = self._run_cli()
        self.assertEqual(res.returncode, 0, res.stderr)

        creds_dest = self.home / ".config" / "personal-mcp"
        self.assertEqual(_file_mode(creds_dest), 0o700)
        self.assertEqual(_file_mode(creds_dest / "nested"), 0o700)
        self.assertEqual(_file_mode(creds_dest / "client_secret.json"), 0o600)
        self.assertEqual(_file_mode(creds_dest / "nested" / "token.json"), 0o600)
        self.assertFalse((creds_dest / ".DS_Store").exists())

        # Simulate runtime token refresh inside container
        (creds_dest / "nested" / "token.json").write_text('{"token":"refreshed"}\n', encoding="utf-8")
        res = self._run_cli()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(
            (creds_dest / "nested" / "token.json").read_text(encoding="utf-8"),
            '{"token":"refreshed"}\n',
        )

        # Force reseed via env var
        res = self._run_cli(env_override={"RESEED_PERSONAL_CREDENTIALS": "1"})
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(
            (creds_dest / "nested" / "token.json").read_text(encoding="utf-8"),
            '{"token":"initial"}\n',
        )
        self.assertEqual(_file_mode(creds_dest / "nested" / "token.json"), 0o600)

    def test_validation_fails_fast_without_partial_mutation(self) -> None:
        # Seed a valid existing agy mcp_config to verify it is untouched on failure
        existing_agy = self.home / ".gemini" / "config" / "mcp_config.json"
        _write_json(existing_agy, {"mcpServers": {"keep": {"command": "/bin/true"}}})
        existing_oc = self.home / ".config" / "opencode" / "opencode.json"
        _write_json(existing_oc, {"provider": {"ollama": {"name": "Keep"}}})

        cases: list[tuple[str, Any]] = [
            ("manifest_malformed_json", lambda: _write_text(self.profile_dir / "manifest.json", "{bad")),
            ("manifest_unknown_key", lambda: _write_json(self.profile_dir / "manifest.json", {"extra": True})),
            ("manifest_invalid_skills_type", lambda: _write_json(self.profile_dir / "manifest.json", {"skills": 123})),
            ("manifest_path_traversal", lambda: _write_json(self.profile_dir / "manifest.json", {"skills": ["../evil"]})),
            ("manifest_invalid_rules", lambda: _write_json(self.profile_dir / "manifest.json", {"rules": "replace"})),
            ("manifest_missing_rules_file", lambda: _write_json(self.profile_dir / "manifest.json", {"rules": "override"})),
            ("agy_malformed_json", lambda: _write_text(self.profile_dir / "agy" / "mcp_config.json", "{bad")),
            ("agy_missing_mcpServers", lambda: _write_json(self.profile_dir / "agy" / "mcp_config.json", {"foo": {}})),
            ("opencode_malformed_json", lambda: _write_text(self.profile_dir / "opencode" / "mcp.json", "{bad")),
            ("opencode_bad_command", lambda: _write_json(self.profile_dir / "opencode" / "mcp.json", {"mcp": {"x": {"command": "str"}}})),
        ]

        for name, setup_fn in cases:
            with self.subTest(case=name):
                if self.profile_dir.exists():
                    for child in list(self.profile_dir.iterdir()):
                        app._remove_path(child)
                setup_fn()
                res = self._run_cli()
                self.assertNotEqual(res.returncode, 0, f"expected failure for {name}")
                self.assertIn("[personal-profile] Error:", res.stderr)
                self.assertEqual(
                    json.loads(existing_agy.read_text(encoding="utf-8")),
                    {"mcpServers": {"keep": {"command": "/bin/true"}}},
                )
                self.assertEqual(
                    json.loads(existing_oc.read_text(encoding="utf-8")),
                    {"provider": {"ollama": {"name": "Keep"}}},
                )

    def test_example_profile_template_applies_cleanly(self) -> None:
        example_dir = REPO_ROOT / "profiles" / "example"
        oc_path = self.home / ".config" / "opencode" / "opencode.json"
        _write_json(oc_path, {"provider": {"ollama": {"name": "Ollama Host"}}})

        rc = app.apply_personal_profile(example_dir, self.seed_kit, self.home)
        self.assertEqual(rc, 0)

        dest_kit = self.home / "github" / "jl-agent-kit"
        self.assertEqual(sorted(p.name for p in (dest_kit / "skills").iterdir()), ["jl-wiki"])
        self.assertEqual(sorted(p.name for p in (dest_kit / "plugins").iterdir()), ["session-status"])

        agy_cfg = json.loads((self.home / ".gemini" / "config" / "mcp_config.json").read_text(encoding="utf-8"))
        self.assertIn("google-workspace", agy_cfg["mcpServers"])
        self.assertEqual(
            agy_cfg["mcpServers"]["google-workspace"]["env"]["WORKSPACE_MCP_CREDENTIALS_DIR"],
            str(self.home / ".config" / "personal-mcp"),
        )
        self.assertIn("google-health", agy_cfg["mcpServers"])
        self.assertEqual(
            agy_cfg["mcpServers"]["google-health"]["env"]["GOOGLE_HEALTH_MCP_CONFIG_DIR"],
            str(self.home / ".config" / "personal-mcp-health"),
        )

        oc_cfg = json.loads(oc_path.read_text(encoding="utf-8"))
        self.assertEqual(oc_cfg["provider"], {"ollama": {"name": "Ollama Host"}})
        self.assertIn("google-workspace", oc_cfg["mcp"]["servers"])
        self.assertEqual(
            oc_cfg["mcp"]["servers"]["google-workspace"]["environment"]["WORKSPACE_MCP_CREDENTIALS_DIR"],
            str(self.home / ".config" / "personal-mcp"),
        )
        self.assertIn("google-health", oc_cfg["mcp"]["servers"])
        self.assertEqual(
            oc_cfg["mcp"]["servers"]["google-health"]["environment"]["GOOGLE_HEALTH_MCP_CONFIG_DIR"],
            str(self.home / ".config" / "personal-mcp-health"),
        )
        self.assertFalse(oc_cfg["mcp"]["servers"]["google-health"]["enabled"])


if __name__ == "__main__":
    unittest.main()
