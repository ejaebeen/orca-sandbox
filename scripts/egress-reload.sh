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
BACKUP_ACL=""
cleanup() {
  rm -f "$TMP_ACL"
  if [[ -n "$BACKUP_ACL" ]]; then
    rm -f "$BACKUP_ACL"
  fi
}
trap cleanup EXIT

# Collect non-empty, non-comment entries from gitignored host allowlists if present.
# Normalize to lowercase, deduplicate, and drop entries already covered by a broader
# leading-dot wildcard (e.g., sub.example.com or .sub.example.com when .example.com
# is present) so Squid's dstdomain splay tree never warns or ignores parent wildcards.
# Always include RFC 2606 .invalid placeholder when empty so Squid never sees an empty ACL.
{
  for src in "$CONFIG_DIR/allowed-domains.txt" "$CONFIG_DIR/temp-domains.txt"; do
    if [[ -f "$src" ]]; then
      sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$src" \
        | grep -Ev '^(#|$)' \
        | tr '[:upper:]' '[:lower:]' || true
    fi
  done
} | sort -u | awk '
  {
    entries[++n] = $0
    if (substr($0, 1, 1) == ".") {
      wildcards[++w] = $0
      bases[w] = substr($0, 2)
    }
  }
  END {
    for (i = 1; i <= n; i++) {
      e = entries[i]
      covered = 0
      for (j = 1; j <= w; j++) {
        wc = wildcards[j]
        if (e == wc) continue
        if (e == bases[j]) {
          covered = 1
          break
        }
        if (length(e) > length(wc) && substr(e, length(e) - length(wc) + 1) == wc) {
          covered = 1
          break
        }
      }
      if (!covered) print e
    }
  }
' > "$TMP_ACL"

if [[ ! -s "$TMP_ACL" ]]; then
  echo ".invalid" > "$TMP_ACL"
fi

if [[ -f "$DYNAMIC_ACL" ]]; then
  BACKUP_ACL="$(mktemp /var/run/squid/dynamic-domains.acl.bak.XXXXXX)"
  cp -p "$DYNAMIC_ACL" "$BACKUP_ACL"
fi

chmod 644 "$TMP_ACL"
mv "$TMP_ACL" "$DYNAMIC_ACL"

# Validate configuration before applying live reload; restore previous ACL on failure
if ! squid -k parse -f "$SQUID_CONF" >/dev/null 2>&1; then
  echo "[egress-proxy] Squid configuration validation failed:" >&2
  squid -k parse -f "$SQUID_CONF" >&2 || true
  if [[ -n "$BACKUP_ACL" && -f "$BACKUP_ACL" ]]; then
    mv "$BACKUP_ACL" "$DYNAMIC_ACL"
    BACKUP_ACL=""
  else
    rm -f "$DYNAMIC_ACL"
  fi
  exit 1
fi

if [[ "$INIT_ONLY" == "0" ]]; then
  squid -k reconfigure -f "$SQUID_CONF" >/dev/null 2>&1 || {
    echo "[egress-proxy] Squid live reload failed:" >&2
    squid -k reconfigure -f "$SQUID_CONF" >&2 || true
    exit 1
  }
fi
