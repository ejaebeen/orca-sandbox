#!/usr/bin/env bash
# Periodically rotate Squid access.log when it reaches a size threshold so total
# retained log volume stays within a bounded rolling window (<= 2 * MAX_BYTES)
# without in-image cron, sparse files, or interrupting Squid's open log fd.
#
# Usage:
#   egress-log-rotate.sh --once     Check size once and rotate if >= MAX_BYTES
#   egress-log-rotate.sh --daemon   Check periodically until SIGTERM/SIGINT
#
# Environment overrides:
#   EGRESS_ACCESS_LOG_PATH            Access log path (default: /var/log/squid/access.log)
#   EGRESS_ACCESS_LOG_MAX_BYTES       Max bytes per segment (default: 25000000; 2 segments <= 50 MB)
#   EGRESS_ACCESS_LOG_CHECK_INTERVAL  Poll interval in seconds for --daemon (default: 300)
#   EGRESS_SQUID_CONF                 Squid config path (default: /etc/squid/squid.conf)
#   EGRESS_SQUID_PID_FILE             Squid PID file path (default: /var/run/squid/squid.pid)
#   EGRESS_SQUID_ROTATE_CMD           Optional reopen command override (for hermetic testing)
set -euo pipefail

LOG_PATH="${EGRESS_ACCESS_LOG_PATH:-/var/log/squid/access.log}"
MAX_BYTES="${EGRESS_ACCESS_LOG_MAX_BYTES:-25000000}"
CHECK_INTERVAL="${EGRESS_ACCESS_LOG_CHECK_INTERVAL:-300}"
SQUID_CONF="${EGRESS_SQUID_CONF:-/etc/squid/squid.conf}"
PID_FILE="${EGRESS_SQUID_PID_FILE:-/var/run/squid/squid.pid}"
ROTATE_CMD="${EGRESS_SQUID_ROTATE_CMD:-}"

usage() {
  echo "Usage: $0 <--once|--daemon>" >&2
}

if [[ ! "$MAX_BYTES" =~ ^[1-9][0-9]*$ ]]; then
  echo "[egress-log-rotate] Error: EGRESS_ACCESS_LOG_MAX_BYTES must be a positive integer (got '$MAX_BYTES')." >&2
  exit 1
fi

if [[ ! "$CHECK_INTERVAL" =~ ^[1-9][0-9]*$ ]]; then
  echo "[egress-log-rotate] Error: EGRESS_ACCESS_LOG_CHECK_INTERVAL must be a positive integer (got '$CHECK_INTERVAL')." >&2
  exit 1
fi

file_size_bytes() {
  local target="$1"
  stat -c%s "$target" 2>/dev/null \
    || stat -f%z "$target" 2>/dev/null \
    || wc -c < "$target" | tr -d '[:space:]'
}

rotate_once() {
  if [[ ! -f "$LOG_PATH" ]]; then
    return 0
  fi

  local size
  size="$(file_size_bytes "$LOG_PATH")"
  if [[ ! "$size" =~ ^[0-9]+$ ]]; then
    echo "[egress-log-rotate] Warning: could not determine size of '$LOG_PATH' (got '$size')." >&2
    return 1
  fi

  if (( size < MAX_BYTES )); then
    return 0
  fi

  # In production mode, verify Squid is running before moving the active log away
  if [[ -z "$ROTATE_CMD" ]]; then
    if [[ ! -s "$PID_FILE" ]]; then
      echo "[egress-log-rotate] Warning: Squid PID file '$PID_FILE' missing or empty; deferring rotation." >&2
      return 1
    fi
    local squid_pid
    squid_pid="$(tr -d '[:space:]' < "$PID_FILE")"
    if [[ ! "$squid_pid" =~ ^[0-9]+$ ]] || ! kill -0 "$squid_pid" 2>/dev/null; then
      echo "[egress-log-rotate] Warning: Squid process '${squid_pid:-unknown}' is not running; deferring rotation." >&2
      return 1
    fi
  fi

  local backup_path="${LOG_PATH}.1"

  # Rename atomically on the same filesystem: Squid keeps writing to the old inode
  # with zero sparse holes or dropped lines while overwriting any prior .1 segment.
  mv -f "$LOG_PATH" "$backup_path"

  local rotate_rc=0
  if [[ -n "$ROTATE_CMD" ]]; then
    sh -c "$ROTATE_CMD" || rotate_rc=$?
  else
    squid -k rotate -f "$SQUID_CONF" || rotate_rc=$?
  fi

  if (( rotate_rc != 0 )); then
    if [[ ! -e "$LOG_PATH" && -f "$backup_path" ]]; then
      mv "$backup_path" "$LOG_PATH" 2>/dev/null || true
    fi
    echo "[egress-log-rotate] Warning: rotate command failed (exit $rotate_rc); will retry on next check." >&2
    return 1
  fi

  echo "[egress-log-rotate] Rotated $LOG_PATH (${size} bytes >= ${MAX_BYTES} bytes) -> ${backup_path}"
  return 0
}

run_daemon() {
  local sleep_pid=""
  cleanup() {
    if [[ -n "$sleep_pid" ]] && kill -0 "$sleep_pid" 2>/dev/null; then
      kill -TERM "$sleep_pid" 2>/dev/null || true
      wait "$sleep_pid" 2>/dev/null || true
    fi
    exit 0
  }
  trap cleanup TERM INT

  while true; do
    rotate_once || true
    sleep "$CHECK_INTERVAL" &
    sleep_pid="$!"
    wait "$sleep_pid" || true
    sleep_pid=""
  done
}

if [[ $# -ne 1 ]]; then
  usage
  exit 1
fi

case "$1" in
  --once)
    rotate_once
    ;;
  --daemon)
    run_daemon
    ;;
  *)
    usage
    exit 1
    ;;
esac
