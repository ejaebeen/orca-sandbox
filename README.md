# orca-sandbox

Disposable, unprivileged **Ubuntu ARM64** Docker desktop sandbox for safely testing **Orca** (`stablyai/orca`)—including its embedded browser, Design Mode, and `orca computer`—alongside **`opencode`** (connected to your Mac Studio host's Metal-accelerated **Ollama**), **`agy`**, and a read-only-seeded copy of **`jl-agent-kit`**.

## Security Model

- **Zero host home mounts:** Never mounts `~`, `~/.ssh`, `~/.config`, or `~/.gemini`.
- **Read-only tooling seed:** `jl-agent-kit` is mounted `:ro` at `/seed/jl-agent-kit` and copied into the container's isolated home at startup; the host repo cannot be modified from inside the container.
- **Unprivileged container:** Runs as non-root `sandbox` user (no `sudo`), `cap_drop: [ALL]`, `no-new-privileges:true`.
- **Zero macOS permissions:** No macOS Accessibility or Screen Recording permissions are granted on your Mac Studio host.
- **Localhost-only by default:** Both the headless Orca runtime (`6769`) and noVNC (`6080`) bind to `127.0.0.1` by default. To access from your MacBook Air or phone over Tailscale, set `BIND_HOST=<mac-studio-tailscale-ip>` (and a strong `VNC_PASSWORD` if you use noVNC) in `.env`.
- **Host-enforced network boundary for `orca serve`:** Inside the container, `orca-ide serve` runs with `--allow-public` to avoid Docker Desktop for Mac NAT source-IP false positives; host reachability is still restricted strictly to `BIND_HOST` by Docker's port mapping, and all clients must pair cryptographically (`orca://pair?...`).

## Quick Start

1. Create your local `.env` from `.env.example`:
   ```bash
   cp .env.example .env
   ```
2. *(Recommended for OpenCode + Ollama)* Make sure Ollama on your Mac Studio is running with at least a 64k context window:
   ```bash
   OLLAMA_CONTEXT_LENGTH=64000 ollama serve
   ```
3. Build and start the sandbox:
   ```bash
   docker compose up -d --build
   ```
4. Connect with **native macOS `Orca.app`** (recommended — seamless UI, no VNC):
   - Grab the startup pairing link from the container:
     ```bash
     docker exec orca-sandbox cat /tmp/orca-serve.out.log
     ```
   - Open **Orca.app** on your Mac Studio or MacBook Air → **Settings → Remote Orca Servers → Add Server** (or **File → Connect to Remote**) and paste the `orca://pair?code=...` URL.
   - *(Or via CLI on macOS: `/Applications/Orca.app/Contents/Resources/bin/orca environment add --name orca-sandbox --pairing-code "<pairing-url>"`)*
   - *(Alternative: open the `Web client URL` printed in the same log directly in Chrome/Safari — no VNC required.)*
   - *(Note: `ORCA_SERVE_PORT` defaults to `6769` so it won't collide with a native `Orca.app` listening on `6768` on your Mac host.)*
5. *(Optional)* Virtual Linux desktop fallback via noVNC:
   ```text
   http://127.0.0.1:6080/vnc.html
   ```
   *(If you set `BIND_HOST` to your Mac Studio Tailscale IP in `.env`, open `http://<tailscale-ip>:6080/vnc.html` from your MacBook Air or phone. Because only one Orca process can hold the profile lock at a time, GUI autostart is disabled while `ORCA_SERVE=1`; set `ORCA_SERVE=0` and `AUTOSTART_ORCA=1` in `.env` if you want to run the Electron GUI inside noVNC instead.)*

## Inside the Sandbox

- **Orca (Headless Server Mode — Default):** Runs `orca-ide serve` under Supervisor on `ORCA_SERVE_PORT` (`6769`) advertising `ORCA_PAIRING_ADDRESS` (defaults to `BIND_HOST`), so you control sandboxed agents, bots, and automations from your native macOS/mobile Orca client while keeping execution isolated inside Docker.
- **Orca (GUI Fallback):** If you switch to `ORCA_SERVE=0` and `AUTOSTART_ORCA=1`, Orca auto-launches inside the Xfce/noVNC desktop (or double-click `Orca (Sandboxed)` on the Desktop / run `orca-sandbox-launch`).
- **OpenCode + Ollama:** Pre-configured in `~/.config/opencode/opencode.json` using all models auto-discovered from `http://host.docker.internal:11434/api/tags`. Launch with `opencode` in any terminal or Orca pane.
- **Antigravity CLI (`agy`):** Pre-installed at `~/.local/bin/agy`. Note that `agy` uses Google's hosted models rather than Ollama; authenticate only if you want cloud models inside the sandbox via `agy login --no-browser`.
- **`jl-agent-kit`:** Copied into `~/github/jl-agent-kit` and synced automatically via `uv run scripts/sync.py` (wires `AGENTS.md`, skills, dual plugins, and `pr-gate`).

## Useful Commands

```bash
# Print the current headless Orca pairing URL and web client URL
docker exec orca-sandbox cat /tmp/orca-serve.out.log

# Generate a fresh pairing link (desktop/web or mobile companion app)
docker exec orca-sandbox /opt/Orca/resources/bin/orca-ide pair
docker exec orca-sandbox /opt/Orca/resources/bin/orca-ide pair --mobile

# Refresh jl-agent-kit inside the container after editing it on your Mac Studio
RESEED_AGENT_KIT=1 docker compose up -d --force-recreate

# Re-discover newly pulled Ollama models on the Mac Studio
docker exec orca-sandbox python3 /opt/sandbox/configure-opencode-ollama.py

# Open a shell inside the sandbox
docker exec -it orca-sandbox bash

# Nuke everything and reset to a 100% clean slate
docker compose down -v
```
