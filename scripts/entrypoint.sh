#!/usr/bin/env bash
set -euo pipefail

export HOME=/home/sandbox
export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$PATH"
export SCREEN_RESOLUTION="${SCREEN_RESOLUTION:-1920x1080x24}"

mkdir -p /tmp/runtime-sandbox "$HOME/workspace" "$HOME/github" "$HOME/Desktop" "$HOME/.config/autostart" "$HOME/.vnc"
chmod 700 /tmp/runtime-sandbox

# 1. Seed jl-agent-kit from read-only host mount (host repo is never writable from container)
if [[ -d /seed/jl-agent-kit ]]; then
  if [[ ! -d "$HOME/github/jl-agent-kit" || "${RESEED_AGENT_KIT:-0}" == "1" ]]; then
    echo "[sandbox] Seeding ~/github/jl-agent-kit from read-only host mount..."
    mkdir -p "$HOME/github/jl-agent-kit"
    rsync -a --delete \
      --exclude '.venv' \
      --exclude '.worktrees' \
      --exclude '.status' \
      --exclude '__pycache__' \
      /seed/jl-agent-kit/ "$HOME/github/jl-agent-kit/"
  fi
fi

# 2. Configure OpenCode Ollama provider (auto-discovers models from host.docker.internal:11434)
python3 /opt/sandbox/configure-opencode-ollama.py || true

# 3. Sync jl-agent-kit into ~/.agents, OpenCode, agy, and ~/.local/bin/pr-gate
if [[ -f "$HOME/github/jl-agent-kit/scripts/sync.py" ]]; then
  echo "[sandbox] Running jl-agent-kit sync.py..."
  (cd "$HOME/github/jl-agent-kit" && uv run scripts/sync.py) || echo "[sandbox] Warning: jl-agent-kit sync.py returned non-zero"
fi

# 4. Create Orca desktop shortcut and optional autostart entry
cat <<'EOF' > "$HOME/Desktop/Orca.desktop"
[Desktop Entry]
Type=Application
Name=Orca (Sandboxed)
Comment=Launch Orca Agent Development Environment
Exec=/usr/local/bin/orca-sandbox-launch
Icon=orca-ide
Terminal=false
Categories=Development;
EOF
chmod +x "$HOME/Desktop/Orca.desktop"

if [[ "${AUTOSTART_ORCA:-0}" == "1" && "${ORCA_SERVE:-1}" != "1" ]]; then
  cp "$HOME/Desktop/Orca.desktop" "$HOME/.config/autostart/Orca.desktop"
else
  rm -f "$HOME/.config/autostart/Orca.desktop"
fi

# 5. Prepare x11vnc launcher (localhost-only inside container; optional password)
cat <<'EOF' > "$HOME/.local/bin/start-x11vnc.sh"
#!/usr/bin/env bash
set -euo pipefail
ARGS=(-display :1 -localhost -rfbport 5900 -forever -shared -xkb)
if [[ -n "${VNC_PASSWORD:-}" ]]; then
  x11vnc -storepasswd "$VNC_PASSWORD" "$HOME/.vnc/passwd" >/dev/null
  ARGS+=(-rfbauth "$HOME/.vnc/passwd")
else
  ARGS+=(-nopw)
fi
exec x11vnc "${ARGS[@]}"
EOF
chmod +x "$HOME/.local/bin/start-x11vnc.sh"

echo "[sandbox] Ready. Open http://${BIND_HOST:-127.0.0.1}:${NOVNC_PORT:-6080}/vnc.html"
exec /usr/bin/supervisord -c /opt/sandbox/supervisord.conf
