# syntax=docker/dockerfile:1.7
FROM ubuntu:24.04 AS taskwarrior-builder

ARG DEBIAN_FRONTEND=noninteractive
ARG TASKWARRIOR_VERSION=3.6.0
ARG TASKWARRIOR_SHA256=2873ca80feb03ac202816d69a57f06403bf1c2d7ca082ac9f3aa06ad9f1d7a8a

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    cmake \
    curl \
    git \
    libsqlite3-dev \
    libssl-dev \
    pkg-config \
    uuid-dev \
    && rm -rf /var/lib/apt/lists/*

ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH

RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable

WORKDIR /tmp/task-build
RUN curl -fsSL "https://github.com/GothenburgBitFactory/taskwarrior/releases/download/v${TASKWARRIOR_VERSION}/task-${TASKWARRIOR_VERSION}.tar.gz" \
       -o task.tar.gz \
    && echo "${TASKWARRIOR_SHA256}  task.tar.gz" | sha256sum -c - \
    && tar -xzf task.tar.gz \
    && cd "task-${TASKWARRIOR_VERSION}" \
    && cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local \
    && cmake --build build -j "$(nproc)" \
    && DESTDIR=/opt/taskwarrior cmake --install build \
    && /opt/taskwarrior/usr/local/bin/task --version

# ORCASBX-22: builder stage for the Orca sidecar trampoline. Statically linked so
# the final stage gains no new runtime dependencies. The trampoline must be a
# compiled ELF binary (not a #! script) because orcad's sidecar resolver skips
# script candidates.
FROM ubuntu:24.04 AS orca-trampoline-builder

RUN apt-get update && apt-get install -y --no-install-recommends \
    gcc \
    libc6-dev \
    && rm -rf /var/lib/apt/lists/*

COPY scripts/orca-ide-trampoline.c /tmp/orca-ide-trampoline.c
RUN gcc -static -O2 -Wall -Wextra -Werror \
    -o /tmp/orca-ide-trampoline /tmp/orca-ide-trampoline.c

FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG TARGETARCH
ARG ORCA_VERSION=1.4.319

# Base desktop, noVNC, accessibility bus (for `orca computer`), and dev toolchain
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    wget \
    git \
    jq \
    rsync \
    unzip \
    openssh-client \
    ripgrep \
    python3 \
    python3-venv \
    nodejs \
    npm \
    libsqlite3-0 \
    supervisor \
    xvfb \
    x11-utils \
    xfce4 \
    xfce4-terminal \
    dbus-x11 \
    at-spi2-core \
    libatk-adaptor \
    x11vnc \
    novnc \
    websockify \
    xdotool \
    scrot \
    xdg-utils \
    libsecret-1-0 \
    libnss3 \
    libgbm1 \
    libasound2t64 \
    libgtk-3-0 \
    libnotify4 \
    libxss1 \
    libxtst6 \
    libatspi2.0-0 \
    libdrm2 \
    libgl1 \
    libegl1 \
    fonts-dejavu-core \
    fonts-liberation \
    fonts-noto-color-emoji \
    && rm -rf /var/lib/apt/lists/*

# Install GitHub CLI (gh)
RUN mkdir -p -m 755 /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
       -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
       > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/*

# Install Orca Desktop (.deb) for target architecture (arm64 / amd64)
RUN ARCH="${TARGETARCH:-$(dpkg --print-architecture)}" \
    && curl -fsSL "https://github.com/stablyai/orca/releases/download/v${ORCA_VERSION}/orca-ide_${ORCA_VERSION}_${ARCH}.deb" \
       -o /tmp/orca-ide.deb \
    && apt-get update \
    && apt-get install -y --no-install-recommends /tmp/orca-ide.deb \
    && rm -f /tmp/orca-ide.deb \
    && rm -rf /var/lib/apt/lists/*

# ORCASBX-22: move the real Electron binary aside and install the trampoline at
# /opt/Orca/orca-ide. When orcad spawns the embedded-browser sidecar
# (`/opt/Orca/orca-ide --serve ...`) the trampoline injects --no-sandbox, so the
# browser provider can start under the container's no-new-privileges +
# cap_drop: ALL hardening (which disables Chromium's setuid chrome-sandbox
# helper). Version-agnostic: reapplied by this Dockerfile on every
# ORCA_VERSION bump. See scripts/orca-ide-trampoline.c and the README section
# "Orca browser sidecar trampoline".
COPY --from=orca-trampoline-builder /tmp/orca-ide-trampoline /opt/Orca/orca-ide.trampoline
RUN set -eu \
    && if [ ! -f /opt/Orca/orca-ide ]; then \
         echo "ORCASBX-22: expected Orca binary at /opt/Orca/orca-ide (ORCA_VERSION=${ORCA_VERSION} layout change?)" >&2; \
         exit 1; \
       fi \
    && mv /opt/Orca/orca-ide /opt/Orca/orca-ide.real \
    && install -m 755 /opt/Orca/orca-ide.trampoline /opt/Orca/orca-ide \
    && rm -f /opt/Orca/orca-ide.trampoline \
    && test -x /opt/Orca/orca-ide.real

# Wrapper so launching Orca GUI inside an unprivileged container passes safe Electron flags
# and honors egress proxy settings (when configured on orca-personal) without affecting orca-sandbox.
RUN cat <<'EOF' > /usr/local/bin/orca-sandbox-launch
#!/usr/bin/env bash
set -euo pipefail
BIN=""
for candidate in /opt/Orca/orca-ide /opt/Orca/orca; do
  if [[ -x "$candidate" ]]; then
    BIN="$candidate"
    break
  fi
done
if [[ -z "$BIN" ]]; then
  echo "Orca GUI binary not found in /opt/Orca" >&2
  exit 1
fi
ARGS=(--no-sandbox --disable-dev-shm-usage --disable-gpu-sandbox)
PROXY_SERVER="${ORCA_PROXY_SERVER:-${HTTPS_PROXY:-${HTTP_PROXY:-}}}"
if [[ -n "$PROXY_SERVER" ]]; then
  ARGS+=("--proxy-server=${PROXY_SERVER}")
  if [[ -n "${NO_PROXY:-}" ]]; then
    BYPASS="${NO_PROXY//,/;}"
    BYPASS="${BYPASS//::1/[::1]}"
    ARGS+=("--proxy-bypass-list=${BYPASS}")
  fi
fi
exec "$BIN" "${ARGS[@]}" "$@"
EOF
RUN chmod +x /usr/local/bin/orca-sandbox-launch

# Global PATH for login/interactive shells
RUN echo 'export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$PATH"' > /etc/profile.d/sandbox-path.sh

# Install uv system-wide so it persists regardless of user home volume state
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh

# Pre-install workspace-mcp (with PySocks so httplib2 honors HTTP_PROXY/HTTPS_PROXY)
# and google-health-mcp (read-only Google Health API stdio MCP with local SQLite cache)
# outside /home/${SANDBOX_USER} so they persist across home volume resets and run 100%
# offline over stdio inside Squid-locked containers.
RUN mkdir -p /opt/uv-tools /opt/uv-python \
    && UV_TOOL_DIR=/opt/uv-tools \
       UV_TOOL_BIN_DIR=/usr/local/bin \
       UV_PYTHON_INSTALL_DIR=/opt/uv-python \
       UV_CACHE_DIR=/tmp/uv-cache \
       uv tool install --with pysocks workspace-mcp \
    && UV_TOOL_DIR=/opt/uv-tools \
       UV_TOOL_BIN_DIR=/usr/local/bin \
       UV_PYTHON_INSTALL_DIR=/opt/uv-python \
       UV_CACHE_DIR=/tmp/uv-cache \
       uv tool install google-health-mcp==1.15.0 \
    && rm -rf /tmp/uv-cache \
    && chmod -R a+rX /opt/uv-tools /opt/uv-python \
    && chmod a+rx /usr/local/bin/workspace-mcp /usr/local/bin/google-health-mcp \
    && /opt/uv-tools/workspace-mcp/bin/python -c "import httplib2; assert httplib2.socks is not None"

# Install compiled Taskwarrior 3.x binary and rc themes matching macOS TaskChampion SQLite format
COPY --from=taskwarrior-builder /opt/taskwarrior/usr/local/bin/task /usr/local/bin/task
COPY --from=taskwarrior-builder /opt/taskwarrior/usr/local/share/doc/task/rc /usr/local/share/doc/task/rc
RUN /usr/local/bin/task --version

# Pre-seed Orca's orcad Node runtime artifacts before ARG SANDBOX_USER so user-specific rebuilds
# stay fast and `orca-ide serve` starts 100% offline inside egress-locked containers.
RUN mkdir -p /opt/sandbox/orcad-seed /opt/sandbox/orcad-seed-home \
    && chown -R ubuntu:ubuntu /opt/sandbox/orcad-seed /opt/sandbox/orcad-seed-home
USER ubuntu
RUN bash -lc 'set -euo pipefail; \
    HOME=/opt/sandbox/orcad-seed-home ORCA_USER_DATA_PATH=/opt/sandbox/orcad-seed /opt/Orca/resources/bin/orca-ide serve --port 16769 --bind 127.0.0.1 --no-pairing >/tmp/orca-seed.log 2>&1 & \
    PID=$!; \
    for _ in $(seq 1 60); do \
      if [[ -d /opt/sandbox/orcad-seed/orcad-artifacts/node ]] && grep -q "^Orca server ready" /tmp/orca-seed.log 2>/dev/null; then break; fi; \
      sleep 1; \
    done; \
    kill "$PID" 2>/dev/null || true; \
    wait "$PID" 2>/dev/null || true; \
    if [[ ! -d /opt/sandbox/orcad-seed/orcad-artifacts/node ]] || ! grep -q "^Orca server ready" /tmp/orca-seed.log; then \
      echo "Failed to pre-seed Orca orcad-artifacts:" >&2; cat /tmp/orca-seed.log >&2; exit 1; \
    fi; \
    rm -f /tmp/orca-seed.log'
USER root
RUN mv /opt/sandbox/orcad-seed/orcad-artifacts /opt/sandbox/orcad-artifacts \
    && echo "${ORCA_VERSION}" > /opt/sandbox/orcad-artifacts/.orca-version \
    && rm -rf /opt/sandbox/orcad-seed /opt/sandbox/orcad-seed-home \
    && chown -R root:root /opt/sandbox/orcad-artifacts \
    && chmod -R a+rX /opt/sandbox/orcad-artifacts

# Copy container runtime scripts and supervisor config into /opt/sandbox (outside user home volume)
COPY config/supervisord.conf /opt/sandbox/supervisord.conf
COPY scripts/entrypoint.sh /opt/sandbox/entrypoint.sh
COPY scripts/configure-opencode-ollama.py /opt/sandbox/configure-opencode-ollama.py
COPY scripts/apply-personal-profile.py /opt/sandbox/apply-personal-profile.py
RUN chmod +x /opt/sandbox/entrypoint.sh /opt/sandbox/configure-opencode-ollama.py /opt/sandbox/apply-personal-profile.py

# request-domain CLI: files deduplicated egress-domain approval tickets in itsaplan
# through the scoped egress-proxy:3000 reverse proxy (ORCASBX-5). Stdlib-only
# Python; talks REST (x-api-key) to the itsaplan API via ITSAPLAN_API_URL.
COPY scripts/request-domain /usr/local/bin/request-domain
RUN chmod 755 /usr/local/bin/request-domain

# Parameterize runtime user after shared OS/Orca/Taskwarrior/uv/orcad-artifacts layers for fast rebuilds
ARG SANDBOX_USER=sandbox

# Replace default ubuntu user (UID 1000) with unprivileged `${SANDBOX_USER}` user (no sudo)
RUN set -eu \
    && if ! printf '%s\n' "${SANDBOX_USER}" | grep -Eq '^[a-z][a-z0-9_-]{0,31}$' || [ "${SANDBOX_USER}" = "root" ]; then \
      echo "Invalid SANDBOX_USER '${SANDBOX_USER}': must match ^[a-z][a-z0-9_-]{0,31}$ and cannot be root." >&2; \
      exit 1; \
    fi \
    && userdel -r ubuntu 2>/dev/null || true \
    && useradd -m -u 1000 -s /bin/bash "${SANDBOX_USER}" \
    && mkdir -p "/home/${SANDBOX_USER}/workspace" "/home/${SANDBOX_USER}/github" "/home/${SANDBOX_USER}/Desktop" "/home/${SANDBOX_USER}/.local/bin" \
    && chown -R "${SANDBOX_USER}:${SANDBOX_USER}" "/home/${SANDBOX_USER}"

ENV SANDBOX_USER=${SANDBOX_USER}
ENV USER=${SANDBOX_USER}
ENV HOME=/home/${SANDBOX_USER}
ENV PATH="/home/${SANDBOX_USER}/.local/bin:/home/${SANDBOX_USER}/.opencode/bin:${PATH}"

# Switch to unprivileged user to install opencode and agy
USER ${SANDBOX_USER}
WORKDIR /home/${SANDBOX_USER}

# Install OpenCode CLI (use a relative symlink so home-dir renames stay intact)
RUN curl -fsSL https://opencode.ai/install | bash \
    && if [ -x "$HOME/.opencode/bin/opencode" ]; then ln -sf ../../.opencode/bin/opencode "$HOME/.local/bin/opencode"; fi

# Install Antigravity CLI (agy)
RUN curl -fsSL https://antigravity.google/cli/install.sh | bash

# Ensure bashrc loads user tool paths
RUN echo 'export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$PATH"' >> "$HOME/.bashrc"

# Verify pre-installed workspace-mcp (with PySocks) and google-health-mcp are usable by the unprivileged runtime user offline
RUN /usr/local/bin/workspace-mcp --help >/dev/null \
    && /opt/uv-tools/workspace-mcp/bin/python -c "import httplib2; assert httplib2.socks is not None" \
    && /usr/local/bin/google-health-mcp --version >/dev/null

EXPOSE 6080 6769

ENTRYPOINT ["/opt/sandbox/entrypoint.sh"]
