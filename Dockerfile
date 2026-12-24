# syntax=docker/dockerfile:1.7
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

# Wrapper so launching Orca GUI inside an unprivileged container passes safe Electron flags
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
exec "$BIN" --no-sandbox --disable-dev-shm-usage --disable-gpu-sandbox "$@"
EOF
RUN chmod +x /usr/local/bin/orca-sandbox-launch

# Replace default ubuntu user (UID 1000) with unprivileged `sandbox` user (no sudo)
RUN userdel -r ubuntu 2>/dev/null || true \
    && useradd -m -u 1000 -s /bin/bash sandbox \
    && mkdir -p /home/sandbox/workspace /home/sandbox/github /home/sandbox/Desktop /home/sandbox/.local/bin \
    && chown -R sandbox:sandbox /home/sandbox

# Global PATH for login/interactive shells
RUN echo 'export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$PATH"' > /etc/profile.d/sandbox-path.sh

# Install uv system-wide so it persists regardless of /home/sandbox volume state
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh

# Copy container runtime scripts and supervisor config into /opt/sandbox (outside /home/sandbox volume)
RUN mkdir -p /opt/sandbox
COPY config/supervisord.conf /opt/sandbox/supervisord.conf
COPY scripts/entrypoint.sh /opt/sandbox/entrypoint.sh
COPY scripts/configure-opencode-ollama.py /opt/sandbox/configure-opencode-ollama.py
RUN chmod +x /opt/sandbox/entrypoint.sh /opt/sandbox/configure-opencode-ollama.py

# Switch to unprivileged user to install opencode and agy
USER sandbox
WORKDIR /home/sandbox
ENV HOME=/home/sandbox
ENV PATH="/home/sandbox/.local/bin:/home/sandbox/.opencode/bin:${PATH}"

# Install OpenCode CLI
RUN curl -fsSL https://opencode.ai/install | bash \
    && if [ -x "$HOME/.opencode/bin/opencode" ]; then ln -sf "$HOME/.opencode/bin/opencode" "$HOME/.local/bin/opencode"; fi

# Install Antigravity CLI (agy)
RUN curl -fsSL https://antigravity.google/cli/install.sh | bash

# Ensure bashrc loads user tool paths
RUN echo 'export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$PATH"' >> /home/sandbox/.bashrc

EXPOSE 6080 6769

ENTRYPOINT ["/opt/sandbox/entrypoint.sh"]
