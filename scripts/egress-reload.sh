#!/usr/bin/env bash
# Compile dynamic allowlists from read-only host mount and reload Squid cleanly.
# Usage: egress-reload.sh [--init] [--if-changed]
set -euo pipefail

CONFIG_DIR="${EGRESS_CONFIG_DIR:-/etc/squid/config}"
DYNAMIC_ACL="${EGRESS_DYNAMIC_ACL:-/var/run/squid/dynamic-domains.acl}"
SQUID_CONF="${EGRESS_SQUID_CONF:-/etc/squid/squid.conf}"
SQUID_BIN="${EGRESS_SQUID_BIN:-squid}"

INIT_ONLY=0
IF_CHANGED=0
for arg in "$@"; do
  case "$arg" in
    --init) INIT_ONLY=1 ;;
    --if-changed) IF_CHANGED=1 ;;
    *)
      echo "[egress-proxy] Error: unknown argument '$arg'. Usage: egress-reload.sh [--init] [--if-changed]" >&2
      exit 1
      ;;
  esac
done

ACL_DIR="$(dirname "$DYNAMIC_ACL")"
mkdir -p "$ACL_DIR"
LOCK_FILE="$ACL_DIR/.egress-reload.lock"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  flock 9
fi
TMP_ACL="$(mktemp "$ACL_DIR/dynamic-domains.acl.XXXXXX")"
BACKUP_ACL=""
cleanup() {
  rm -f "$TMP_ACL"
  if [[ -n "$BACKUP_ACL" ]]; then
    rm -f "$BACKUP_ACL"
  fi
}
trap cleanup EXIT

ALLOWED_FILE="$CONFIG_DIR/allowed-domains.txt"
TEMP_FILE="$CONFIG_DIR/temp-domains.txt"
TEMP_EXPIRY_FILE="$CONFIG_DIR/temp-domains-expiry.txt"
TODAY="$(date -u +%Y-%m-%d)"

# Collect non-empty, non-comment entries from gitignored host allowlists if present.
# Persistent entries are always kept. Temporary entries are dropped when they have
# a YYYY-MM-DD stamp <= today in temp-domains-expiry.txt; unstamped legacy entries
# stay allowed for backward compatibility.
# Normalize to lowercase, deduplicate, and drop entries already covered by a broader
# leading-dot wildcard (e.g., sub.example.com or .sub.example.com when .example.com
# is present) so Squid's dstdomain splay tree never warns or ignores parent wildcards.
# Always include RFC 2606 .invalid placeholder when empty so Squid never sees an empty ACL.
{
  if [[ -f "$ALLOWED_FILE" ]]; then
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$ALLOWED_FILE" \
      | grep -Ev '^(#|$)' \
      | tr '[:upper:]' '[:lower:]' || true
  fi
  if [[ -f "$TEMP_FILE" ]]; then
    if [[ -f "$TEMP_EXPIRY_FILE" ]]; then
      awk -v today="$TODAY" '
        phase == "expiry" {
          line = $0
          sub(/^[[:space:]]+/, "", line)
          sub(/[[:space:]]+$/, "", line)
          if (line == "" || substr(line, 1, 1) == "#") next
          n = split(line, parts, /[[:space:]]+/)
          if (n >= 2 && parts[2] ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) {
            expiry[tolower(parts[1])] = parts[2]
          }
          next
        }
        phase == "temp" {
          line = $0
          sub(/^[[:space:]]+/, "", line)
          sub(/[[:space:]]+$/, "", line)
          if (line == "" || substr(line, 1, 1) == "#") next
          d = tolower(line)
          if ((d in expiry) && expiry[d] <= today) next
          print d
        }
      ' phase=expiry "$TEMP_EXPIRY_FILE" phase=temp "$TEMP_FILE" || true
    else
      sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$TEMP_FILE" \
        | grep -Ev '^(#|$)' \
        | tr '[:upper:]' '[:lower:]' || true
    fi
  fi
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

chmod 644 "$TMP_ACL"
if [[ "$IF_CHANGED" == "1" && "$INIT_ONLY" == "0" && -f "$DYNAMIC_ACL" ]] && cmp -s "$TMP_ACL" "$DYNAMIC_ACL"; then
  exit 0
fi

if [[ -f "$DYNAMIC_ACL" ]]; then
  BACKUP_ACL="$(mktemp "$ACL_DIR/dynamic-domains.acl.bak.XXXXXX")"
  cp -p "$DYNAMIC_ACL" "$BACKUP_ACL"
fi

mv "$TMP_ACL" "$DYNAMIC_ACL"

restore_backup_acl() {
  if [[ -n "$BACKUP_ACL" && -f "$BACKUP_ACL" ]]; then
    mv "$BACKUP_ACL" "$DYNAMIC_ACL"
    BACKUP_ACL=""
  else
    rm -f "$DYNAMIC_ACL"
  fi
}

# Validate configuration before applying live reload; restore previous ACL on failure
if ! "$SQUID_BIN" -k parse -f "$SQUID_CONF" >/dev/null 2>&1; then
  echo "[egress-proxy] Squid configuration validation failed:" >&2
  "$SQUID_BIN" -k parse -f "$SQUID_CONF" >&2 || true
  restore_backup_acl
  exit 1
fi

if [[ "$INIT_ONLY" == "0" ]]; then
  "$SQUID_BIN" -k reconfigure -f "$SQUID_CONF" >/dev/null 2>&1 || {
    echo "[egress-proxy] Squid live reload failed:" >&2
    "$SQUID_BIN" -k reconfigure -f "$SQUID_CONF" >&2 || true
    restore_backup_acl
    exit 1
  }
fi
