#!/usr/bin/env bash
# Sidecar entrypoint: TCP port forwarders (host <-> personal_internal), Ollama HTTP proxy, and Squid egress proxy.
set -euo pipefail

ORCA_TARGET_HOST="${ORCA_TARGET_HOST:-orca-personal}"
ORCA_SERVE_PORT="${PERSONAL_ORCA_SERVE_PORT:-6770}"
NOVNC_INTERNAL_PORT="${NOVNC_INTERNAL_PORT:-6080}"
TASKCHAMPION_TARGET_HOST="${TASKCHAMPION_TARGET_HOST:-taskchampion-sync}"
TASKCHAMPION_INTERNAL_PORT="${TASKCHAMPION_INTERNAL_PORT:-8080}"

PIDS=()
SQUID_PID=""

cleanup() {
  if [[ -n "$SQUID_PID" ]] && kill -0 "$SQUID_PID" 2>/dev/null; then
    kill -TERM "$SQUID_PID" 2>/dev/null || true
  fi
  for pid in "${PIDS[@]:-}"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  wait 2>/dev/null || true
}
trap cleanup TERM INT EXIT

# Prepare dynamic allowlist ACL and validate Squid config before starting listeners
/usr/local/bin/egress-reload.sh --init

# Forward host-bound personal profile ports into internal-only containers
socat "TCP-LISTEN:${NOVNC_INTERNAL_PORT},fork,reuseaddr,keepalive" "TCP:${ORCA_TARGET_HOST}:${NOVNC_INTERNAL_PORT}" &
PIDS+=("$!")

socat "TCP-LISTEN:${ORCA_SERVE_PORT},fork,reuseaddr,keepalive" "TCP:${ORCA_TARGET_HOST}:${ORCA_SERVE_PORT}" &
PIDS+=("$!")

socat "TCP-LISTEN:${TASKCHAMPION_INTERNAL_PORT},fork,reuseaddr,keepalive" "TCP:${TASKCHAMPION_TARGET_HOST}:${TASKCHAMPION_INTERNAL_PORT}" &
PIDS+=("$!")

# Reverse-proxy Mac Studio host Ollama into personal_internal (rewrites Host header for Ollama DNS-rebinding check)
nginx -c /etc/nginx/ollama-proxy.conf -g "daemon off;" &
PIDS+=("$!")

echo "[egress-proxy] Forwarders active (noVNC:${NOVNC_INTERNAL_PORT}, orca:${ORCA_SERVE_PORT}, taskchampion:${TASKCHAMPION_INTERNAL_PORT}, ollama:11434). Starting Squid on :3128..."

# Run Squid in foreground (-N) without daemonizing; squid -k reconfigure reloads it live via PID file
squid -N -f /etc/squid/squid.conf &
SQUID_PID="$!"

# Wait on Squid (keep waiting if Squid stays alive after a live reconfigure signal)
while kill -0 "$SQUID_PID" 2>/dev/null; do
  if wait "$SQUID_PID"; then
    break
  else
    status=$?
    if kill -0 "$SQUID_PID" 2>/dev/null; then
      continue
    fi
    exit "$status"
  fi
done
