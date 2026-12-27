#!/usr/bin/env bash
# Compile dynamic allowlists from read-only host mount and reload Squid cleanly.
# Usage: egress-reload.sh [--init]
set -euo pipefail

CONFIG_DIR="/etc/squid/config"
DYNAMIC_ACL="/var/run/squid/dynamic-domains.acl"
SQUID_CONF="/etc/squid/squid.conf"

INIT_ONLY=0
if [[ "${1:-}" == "--init" ]]; then
  INIT_ONLY=1
fi

TMP_ACL="$(mktemp /var/run/squid/dynamic-domains.acl.XXXXXX)"
trap 'rm -f "$TMP_ACL"' EXIT

# Collect non-empty, non-comment entries from gitignored host allowlists if present.
# Always include RFC 2606 .invalid placeholder when empty so Squid never sees an empty ACL.
{
  for src in "$CONFIG_DIR/allowed-domains.txt" "$CONFIG_DIR/temp-domains.txt"; do
    if [[ -f "$src" ]]; then
      sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$src" \
        | grep -Ev '^(#|$)' || true
    fi
  done
} | sort -u > "$TMP_ACL"

if [[ ! -s "$TMP_ACL" ]]; then
  echo ".invalid" > "$TMP_ACL"
fi

chmod 644 "$TMP_ACL"
mv "$TMP_ACL" "$DYNAMIC_ACL"
trap - EXIT

# Validate configuration before applying live reload
squid -k parse -f "$SQUID_CONF" >/dev/null 2>&1 || {
  echo "[egress-proxy] Squid configuration validation failed:" >&2
  squid -k parse -f "$SQUID_CONF" >&2 || true
  exit 1
}

if [[ "$INIT_ONLY" == "0" ]]; then
  squid -k reconfigure -f "$SQUID_CONF" >/dev/null 2>&1 || {
    echo "[egress-proxy] Squid live reload failed:" >&2
    squid -k reconfigure -f "$SQUID_CONF" >&2 || true
    exit 1
  }
fi
