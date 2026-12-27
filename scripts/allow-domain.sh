#!/usr/bin/env bash
# Manage host-enforced Squid egress allowlists for orca-personal with live reload.
# Usage:
#   ./scripts/allow-domain.sh add <domain>      Add persistent domain (config/allowed-domains.txt)
#   ./scripts/allow-domain.sh temp <domain>     Add session-only domain (config/temp-domains.txt)
#   ./scripts/allow-domain.sh remove <domain>   Remove domain from allowed/temp lists
#   ./scripts/allow-domain.sh list              Show active domains by tier
#   ./scripts/allow-domain.sh blocked [limit]   Show recent HTTP 403 blocked requests from Squid
#   ./scripts/allow-domain.sh clear-temp        Clear all session-only domains
#   ./scripts/allow-domain.sh reload            Revalidate and live-reload Squid
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG_DIR="${EGRESS_CONFIG_DIR:-$REPO_ROOT/config}"
CONTAINER="${EGRESS_PROXY_CONTAINER:-orca-egress-proxy}"

BASE_FILE="$CONFIG_DIR/base-domains.txt"
ALLOWED_FILE="$CONFIG_DIR/allowed-domains.txt"
TEMP_FILE="$CONFIG_DIR/temp-domains.txt"

usage() {
  cat <<'EOF'
Usage: ./scripts/allow-domain.sh <command> [args]

Commands:
  add <domain>      Add a domain to persistent allowlist (config/allowed-domains.txt) and reload Squid
  temp <domain>     Add a domain to session-only allowlist (config/temp-domains.txt) and reload Squid
  remove <domain>   Remove a domain from allowed-domains.txt and/or temp-domains.txt and reload Squid
  list              List domains across base, persistent, and temporary allowlists
  blocked [limit]   Show blocked requests (TCP_DENIED/403) from Squid access log (default limit: 30)
  clear-temp        Remove all entries from config/temp-domains.txt and reload Squid
  reload            Trigger live Squid reload (squid -k reconfigure) without restarting orca-personal

Domain syntax:
  Exact host:         example.com
  Subdomain wildcard: .example.com   (matches example.com and *.example.com; requires >= 2 labels)

Environment overrides:
  EGRESS_PROXY_CONTAINER   Docker container name (default: orca-egress-proxy)
  EGRESS_CONFIG_DIR        Host config directory (default: <repo>/config)
EOF
}

# Normalize to lowercase and strictly validate domain syntax (no schemes, paths, ports, IPs, or bare TLDs)
normalize_and_validate_domain() {
  local raw="${1:-}"
  local domain
  domain="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"

  if [[ -z "$domain" ]]; then
    echo "Error: domain cannot be empty." >&2
    return 1
  fi

  if (( ${#domain} > 253 )); then
    echo "Error: domain '$raw' exceeds 253 characters." >&2
    return 1
  fi

  local check="$domain"
  if [[ "$check" == .* ]]; then
    check="${check#.}"
  fi

  # Must contain at least two dot-separated DNS labels; no leading/trailing hyphens or underscores
  if [[ ! "$check" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]]; then
    echo "Error: invalid domain '$raw'. Pass a bare hostname like 'example.com' or subdomain wildcard '.example.com' (no scheme, path, port, wildcard '*', or IP address)." >&2
    return 1
  fi

  # Reject numeric-only TLDs (blocks all IPv4 literals like 1.2.3.4 and invalid numeric TLDs)
  local tld="${check##*.}"
  if [[ "$tld" =~ ^[0-9]+$ ]] || (( ${#tld} < 2 )); then
    echo "Error: invalid domain '$raw' (IP addresses and numeric/single-character TLDs are not allowed)." >&2
    return 1
  fi

  printf '%s\n' "$domain"
}

read_entries() {
  local file="$1"
  if [[ -f "$file" ]]; then
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$file" | grep -Ev '^(#|$)' || true
  fi
}

file_contains_domain() {
  local file="$1"
  local domain="$2"
  read_entries "$file" | grep -Fxq "$domain"
}

reload_squid() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "Note: docker CLI not found; host allowlist updated and will apply when egress-proxy starts." >&2
    return 0
  fi

  local running
  running="$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)"
  if [[ "$running" != "true" ]]; then
    echo "Note: container '$CONTAINER' is not running; changes saved on host and will apply on next start."
    return 0
  fi

  docker exec "$CONTAINER" /usr/local/bin/egress-reload.sh
  echo "Reloaded Squid live in '$CONTAINER' (orca-personal was not restarted)."
}

write_file_atomic() {
  local target="$1"
  local header="$2"
  local entries_content="$3"

  mkdir -p "$CONFIG_DIR"
  local tmp
  tmp="$(mktemp "$CONFIG_DIR/.allowlist.tmp.XXXXXX")"
  trap 'rm -f "$tmp"' RETURN

  {
    printf '%s\n' "$header"
    if [[ -n "$entries_content" ]]; then
      printf '%s\n' "$entries_content"
    fi
  } > "$tmp"

  chmod 644 "$tmp"
  mv "$tmp" "$target"
  trap - RETURN
}

add_domain_to_file() {
  local domain="$1"
  local target="$2"
  local label="$3"
  local header="$4"

  if file_contains_domain "$BASE_FILE" "$domain"; then
    echo "'$domain' is already allowed in baseline ($BASE_FILE)."
    return 0
  fi

  if file_contains_domain "$target" "$domain"; then
    echo "'$domain' is already present in $label ($target)."
    reload_squid
    return 0
  fi

  local existing updated
  existing="$(read_entries "$target")"
  if [[ -n "$existing" ]]; then
    updated="$(printf '%s\n%s\n' "$existing" "$domain" | sort -u)"
  else
    updated="$domain"
  fi

  write_file_atomic "$target" "$header" "$updated"
  echo "Added '$domain' to $label ($target)."
  reload_squid
}

cmd_add() {
  if [[ $# -ne 1 ]]; then
    echo "Usage: ./scripts/allow-domain.sh add <domain>" >&2
    exit 1
  fi
  local domain
  domain="$(normalize_and_validate_domain "$1")"
  add_domain_to_file \
    "$domain" \
    "$ALLOWED_FILE" \
    "persistent allowlist" \
    "# Persistent host-approved egress domains for orca-personal (gitignored; managed via scripts/allow-domain.sh)"
}

cmd_temp() {
  if [[ $# -ne 1 ]]; then
    echo "Usage: ./scripts/allow-domain.sh temp <domain>" >&2
    exit 1
  fi
  local domain
  domain="$(normalize_and_validate_domain "$1")"
  add_domain_to_file \
    "$domain" \
    "$TEMP_FILE" \
    "session-only allowlist" \
    "# Session-only temporary egress domains for orca-personal (gitignored; managed via scripts/allow-domain.sh)"
}

cmd_remove() {
  if [[ $# -ne 1 ]]; then
    echo "Usage: ./scripts/allow-domain.sh remove <domain>" >&2
    exit 1
  fi
  local domain
  domain="$(normalize_and_validate_domain "$1")"

  local removed=0
  if file_contains_domain "$ALLOWED_FILE" "$domain"; then
    local remaining
    remaining="$(read_entries "$ALLOWED_FILE" | grep -Fxv "$domain" || true)"
    write_file_atomic \
      "$ALLOWED_FILE" \
      "# Persistent host-approved egress domains for orca-personal (gitignored; managed via scripts/allow-domain.sh)" \
      "$remaining"
    echo "Removed '$domain' from persistent allowlist ($ALLOWED_FILE)."
    removed=1
  fi

  if file_contains_domain "$TEMP_FILE" "$domain"; then
    local remaining
    remaining="$(read_entries "$TEMP_FILE" | grep -Fxv "$domain" || true)"
    write_file_atomic \
      "$TEMP_FILE" \
      "# Session-only temporary egress domains for orca-personal (gitignored; managed via scripts/allow-domain.sh)" \
      "$remaining"
    echo "Removed '$domain' from session-only allowlist ($TEMP_FILE)."
    removed=1
  fi

  if [[ "$removed" == "0" ]]; then
    if file_contains_domain "$BASE_FILE" "$domain"; then
      echo "Error: '$domain' is a baseline domain in $BASE_FILE; edit config/base-domains.txt directly if you intend to change baseline policy." >&2
      exit 1
    fi
    echo "Domain '$domain' was not found in persistent or temporary allowlists."
    return 0
  fi

  reload_squid
}

cmd_clear_temp() {
  if [[ $# -ne 0 ]]; then
    echo "Usage: ./scripts/allow-domain.sh clear-temp" >&2
    exit 1
  fi
  write_file_atomic \
    "$TEMP_FILE" \
    "# Session-only temporary egress domains for orca-personal (gitignored; managed via scripts/allow-domain.sh)" \
    ""
  echo "Cleared session-only allowlist ($TEMP_FILE)."
  reload_squid
}

cmd_list() {
  if [[ $# -ne 0 ]]; then
    echo "Usage: ./scripts/allow-domain.sh list" >&2
    exit 1
  fi

  print_tier() {
    local title="$1"
    local file="$2"
    echo "=== $title ($file) ==="
    local entries
    entries="$(read_entries "$file")"
    if [[ -z "$entries" ]]; then
      echo "  (none)"
    else
      while IFS= read -r entry; do
        echo "  $entry"
      done <<< "$entries"
    fi
  }

  print_tier "Baseline (tracked, :ro)" "$BASE_FILE"
  echo ""
  print_tier "Persistent (gitignored)" "$ALLOWED_FILE"
  echo ""
  print_tier "Temporary / Session-only (gitignored)" "$TEMP_FILE"
}

cmd_blocked() {
  if [[ $# -gt 1 ]]; then
    echo "Usage: ./scripts/allow-domain.sh blocked [limit]" >&2
    exit 1
  fi

  local limit="${1:-30}"
  if [[ ! "$limit" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: limit must be a positive integer (got '$limit')." >&2
    exit 1
  fi

  local running
  running="$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)"
  if [[ "$running" != "true" ]]; then
    echo "Error: egress-proxy container '$CONTAINER' is not running." >&2
    exit 1
  fi

  local raw_denied
  # Only scan the most recent log lines so lookups stay fast on long-running sidecars
  raw_denied="$(docker exec "$CONTAINER" sh -c 'test -f /var/log/squid/access.log && tail -n 20000 /var/log/squid/access.log | grep -E "TCP_DENIED/403" || true')"

  if [[ -z "$raw_denied" ]]; then
    echo "No blocked requests recorded in '$CONTAINER:/var/log/squid/access.log'."
    return 0
  fi

  echo "=== Blocked Domains Summary (count  host) ==="
  printf '%s\n' "$raw_denied" | awk '
    {
      target = $7
      sub(/^https?:\/\//, "", target)
      sub(/\/.*$/, "", target)
      sub(/:[0-9]+$/, "", target)
      if (target != "") counts[target]++
    }
    END {
      for (h in counts) printf "%6d  %s\n", counts[h], h
    }
  ' | sort -rn

  echo ""
  echo "=== Recent Blocked Requests (last $limit) ==="
  printf '%s\n' "$raw_denied" | tail -n "$limit" | awk '
    {
      printf "%s  %-7s  %-14s  %s\n", $1, $6, $4, $7
    }
  '
}

cmd_reload() {
  if [[ $# -ne 0 ]]; then
    echo "Usage: ./scripts/allow-domain.sh reload" >&2
    exit 1
  fi
  reload_squid
}

main() {
  if [[ $# -lt 1 ]]; then
    usage >&2
    exit 1
  fi

  local subcmd="$1"
  shift

  case "$subcmd" in
    add)        cmd_add "$@" ;;
    temp)       cmd_temp "$@" ;;
    remove)     cmd_remove "$@" ;;
    list)       cmd_list "$@" ;;
    blocked)    cmd_blocked "$@" ;;
    clear-temp) cmd_clear_temp "$@" ;;
    reload)     cmd_reload "$@" ;;
    -h|--help|help) usage ;;
    *)
      echo "Error: unknown command '$subcmd'." >&2
      usage >&2
      exit 1
      ;;
  esac
}

main "$@"
