#!/usr/bin/env bash
# Sidecar entrypoint: TCP port forwarders (host <-> personal_internal), Ollama + itsaplan HTTP proxies, and Squid egress proxy.
# If ANY child process exits, the container exits so Docker's restart policy recovers it.
set -euo pipefail

ORCA_TARGET_HOST="${ORCA_TARGET_HOST:-orca-personal}"
ORCA_SERVE_PORT="${PERSONAL_ORCA_SERVE_PORT:-6770}"
NOVNC_INTERNAL_PORT="${NOVNC_INTERNAL_PORT:-6080}"
TASKCHAMPION_TARGET_HOST="${TASKCHAMPION_TARGET_HOST:-taskchampion-sync}"
TASKCHAMPION_INTERNAL_PORT="${TASKCHAMPION_INTERNAL_PORT:-8080}"

PIDS=()

cleanup() {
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

# Reverse-proxy Mac Studio host Ollama (inference/read-only endpoints only) into personal_internal
nginx -c /etc/nginx/ollama-proxy.conf -g "daemon off;" &
PIDS+=("$!")

# Reverse-proxy Mac Studio itsaplan REST API (issue read/create/comment routes only)
# into personal_internal for the request-domain CLI (ORCASBX-5)
nginx -c /etc/nginx/itsaplan-proxy.conf -g "daemon off;" &
PIDS+=("$!")

echo "[egress-proxy] Forwarders active (noVNC:${NOVNC_INTERNAL_PORT}, orca:${ORCA_SERVE_PORT}, taskchampion:${TASKCHAMPION_INTERNAL_PORT}, ollama:11434, itsaplan:3000). Starting Squid on :3128..."

# Run Squid in foreground (-N); `squid -k reconfigure` reloads it live via its PID file without exiting
squid -N -f /etc/squid/squid.conf &
PIDS+=("$!")

# Periodically rotate Squid access.log within the configured rolling size cap (no in-image cron)
/usr/local/bin/egress-log-rotate.sh --daemon &
PIDS+=("$!")

# Exit as soon as any child dies (Squid, nginx, or a socat forwarder) so the sidecar is restarted
set +e
wait -n "${PIDS[@]}"
status=$?
echo "[egress-proxy] A child process exited (status ${status}); shutting down so Docker restarts the sidecar." >&2
exit "$status"
