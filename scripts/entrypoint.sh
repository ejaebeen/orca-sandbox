#!/usr/bin/env bash
set -euo pipefail

USER="${SANDBOX_USER:-$(id -un)}"
HOME="/home/${USER}"
export USER HOME SANDBOX_USER="$USER"
export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$PATH"
export SCREEN_RESOLUTION="${SCREEN_RESOLUTION:-1920x1080x24}"
export XDG_RUNTIME_DIR="/tmp/runtime-${USER}"

mkdir -p "/tmp/runtime-${USER}" "$HOME/workspace" "$HOME/github" "$HOME/Desktop" "$HOME/.config/autostart" "$HOME/.vnc" "$HOME/.local/bin"
chmod 700 "/tmp/runtime-${USER}"

# 1. Seed jl-agent-kit from read-only host mount (host repo is never writable from container)
if [[ -d /seed/jl-agent-kit ]]; then
  if [[ ! -d "$HOME/github/jl-agent-kit" || "${RESEED_AGENT_KIT:-0}" == "1" ]]; then
    echo "[${USER}] Seeding ~/github/jl-agent-kit from read-only host mount..."
    mkdir -p "$HOME/github/jl-agent-kit"
    rsync -a --delete \
      --exclude '.venv' \
      --exclude '.worktrees' \
      --exclude '.status' \
      --exclude '__pycache__' \
      /seed/jl-agent-kit/ "$HOME/github/jl-agent-kit/"
  fi
fi

# 1b. Seed pre-warmed Orca orcad-artifacts so `orca-ide serve` works offline. Re-seed when the
#     image's Orca version differs from the stamp in the persistent home volume (e.g. after upgrades).
ORCAD_SEED=/opt/sandbox/orcad-artifacts
ORCAD_DEST="$HOME/.config/orca/orcad-artifacts"
if [[ -d "$ORCAD_SEED" ]]; then
  SEED_VER="$(cat "$ORCAD_SEED/.orca-version" 2>/dev/null || true)"
  DEST_VER="$(cat "$ORCAD_DEST/.orca-version" 2>/dev/null || true)"
  if [[ ! -d "$ORCAD_DEST/node" || "$SEED_VER" != "$DEST_VER" ]]; then
    echo "[${USER}] Seeding pre-warmed Orca runtime artifacts (${SEED_VER:-unknown})..."
    rm -rf "$ORCAD_DEST"
    mkdir -p "$ORCAD_DEST"
    cp -R "$ORCAD_SEED/." "$ORCAD_DEST/"
  fi
fi

# 2. Configure OpenCode Ollama provider (auto-discovers models from host.docker.internal:11434)
python3 /opt/sandbox/configure-opencode-ollama.py || true

# 2b. Apply host-controlled personal profile overlay (no-op when /seed/personal-profile is absent/empty;
#     fails fast on malformed JSON or invalid manifest fields before sync.py runs)
if [[ -f /opt/sandbox/apply-personal-profile.py ]]; then
  python3 /opt/sandbox/apply-personal-profile.py
fi

# 3. Sync jl-agent-kit into ~/.agents, OpenCode, agy, and ~/.local/bin/pr-gate
if [[ -f "$HOME/github/jl-agent-kit/scripts/sync.py" ]]; then
  echo "[${USER}] Running jl-agent-kit sync.py..."
  UV_ARGS=(run)
  # Egress-locked profiles (orca-personal) cannot reach PyPI; sync.py has no runtime dependencies.
  if [[ -n "${HTTPS_PROXY:-}${ORCA_PROXY_SERVER:-}" ]]; then
    UV_ARGS+=(--offline --no-dev)
  fi
  if command -v uv >/dev/null 2>&1; then
    (cd "$HOME/github/jl-agent-kit" && uv "${UV_ARGS[@]}" scripts/sync.py) || echo "[${USER}] Warning: jl-agent-kit sync.py returned non-zero"
  else
    (cd "$HOME/github/jl-agent-kit" && python3 scripts/sync.py) || echo "[${USER}] Warning: jl-agent-kit sync.py returned non-zero"
  fi
fi

# 4. Configure git safe.directory and default identity when jl-wiki is mounted
WIKI_DIR="${JL_WIKI_DIR:-$HOME/jl-wiki}"
if [[ -d "$WIKI_DIR" ]]; then
  if ! (git config --global --get-all safe.directory 2>/dev/null || true) | grep -Fx "$WIKI_DIR" >/dev/null; then
    git config --global --add safe.directory "$WIKI_DIR"
  fi
  if [[ -z "$(git config --global --get user.name 2>/dev/null || true)" ]]; then
    git config --global user.name "${SANDBOX_GIT_USER_NAME:-${USER}}"
  fi
  if [[ -z "$(git config --global --get user.email 2>/dev/null || true)" ]]; then
    git config --global user.email "${SANDBOX_GIT_USER_EMAIL:-${USER}@local}"
  fi
fi

# 5. Configure Taskwarrior 3.x (~/.taskrc with wiki UDA + optional TaskChampion sync)
if command -v task >/dev/null 2>&1; then
  mkdir -p "$HOME/.task"
  TASK_VER="$(task --version 2>/dev/null || echo 3.6.0)"
  (
    umask 077
    TASKRC="$HOME/.taskrc"
    TMP_TASKRC="$(mktemp "$HOME/.taskrc.tmp.XXXXXX")"
    trap 'rm -f "$TMP_TASKRC"' EXIT
    if [[ -f "$TASKRC" ]]; then
      awk '
        /^# BEGIN orca-sandbox managed$/ { skip = 1; next }
        /^# END orca-sandbox managed$/   { skip = 0; next }
        !skip { print }
      ' "$TASKRC" > "$TMP_TASKRC"
    fi
    {
      echo "# BEGIN orca-sandbox managed"
      echo "data.location=$HOME/.task"
      echo "news.version=${TASK_VER}"
      echo "uda.wiki.type=string"
      echo "uda.wiki.label=Wiki"
      echo "uda.wiki.default="
      echo "urgency.uda.wiki.coefficient=0.5"
      if [[ -n "${TASKCHAMPION_SYNC_URL:-}" && -n "${TASKCHAMPION_CLIENT_ID:-}" && -n "${TASKCHAMPION_ENCRYPTION_SECRET:-}" ]]; then
        echo "sync.server.url=${TASKCHAMPION_SYNC_URL}"
        echo "sync.server.client_id=${TASKCHAMPION_CLIENT_ID}"
        echo "sync.encryption_secret=${TASKCHAMPION_ENCRYPTION_SECRET}"
      fi
      echo "# END orca-sandbox managed"
    } >> "$TMP_TASKRC"
    chmod 600 "$TMP_TASKRC"
    mv "$TMP_TASKRC" "$TASKRC"
  )
  if [[ -n "${TASKCHAMPION_SYNC_URL:-}" && ( -z "${TASKCHAMPION_CLIENT_ID:-}" || -z "${TASKCHAMPION_ENCRYPTION_SECRET:-}" ) ]]; then
    echo "[${USER}] Note: set TASKCHAMPION_CLIENT_ID and TASKCHAMPION_ENCRYPTION_SECRET in .env to enable task sync."
  fi
  # ORCASBX-3: Taskwarrior 3.x's Rust sync client (ureq) ignores NO_PROXY, so with HTTP_PROXY
  # set it would route taskchampion-sync through Squid (TCP_DENIED/403). Install an idempotent
  # proxy-stripping wrapper in ~/.local/bin (first on PATH in every shell type: login, non-login,
  # and the supervisord tree) so plain `task sync` reaches the internal server directly. Plain
  # orca-sandbox has no TASKCHAMPION_SYNC_URL, so no wrapper is ever installed there.
  if [[ -n "${TASKCHAMPION_SYNC_URL:-}" ]] && [[ -n "${HTTP_PROXY:-}${HTTPS_PROXY:-}${http_proxy:-}${https_proxy:-}" ]]; then
    if [[ ! -x /usr/local/bin/task ]]; then
      echo "[${USER}] Error: task binary is not executable at /usr/local/bin/task; skipping the proxy-stripping wrapper install so 'task' keeps resolving to the real binary (ORCASBX-3)." >&2
    else
      cat <<'EOF' > "$HOME/.local/bin/task"
#!/usr/bin/env bash
# orca-sandbox managed: strip proxy env so Taskwarrior's sync client (ureq,
# ignores NO_PROXY) reaches the internal taskchampion-sync server directly instead of
# being routed through Squid (TCP_DENIED/403). See ORCASBX-3.
# ALL_PROXY/all_proxy are stripped too: ureq honors them when set.
unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy ALL_PROXY all_proxy
exec /usr/local/bin/task "$@"
EOF
      chmod 755 "$HOME/.local/bin/task"
      echo "[${USER}] Installed proxy-stripping task wrapper at ~/.local/bin/task (ORCASBX-3)."
    fi
  fi
fi

# 6. Create Orca desktop shortcut and optional autostart entry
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

# 7. Prepare x11vnc launcher (localhost-only inside container; optional password)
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

echo "[${USER}] Ready. Open http://${BIND_HOST:-127.0.0.1}:${NOVNC_PORT:-6080}/vnc.html"
exec /usr/bin/supervisord -c /opt/sandbox/supervisord.conf
