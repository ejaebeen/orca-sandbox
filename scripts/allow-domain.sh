#!/usr/bin/env bash
# Manage host-enforced Squid egress allowlists for orca-personal with live reload.
# Usage:
#   ./scripts/allow-domain.sh add <domain>      Add persistent domain (config/allowed-domains.txt)
#   ./scripts/allow-domain.sh temp <domain>     Add temporary domain with 7-day expiry (config/temp-domains.txt)
#   ./scripts/allow-domain.sh remove <domain>   Remove domain from allowed/temp lists
#   ./scripts/allow-domain.sh list              Show active domains by tier
#   ./scripts/allow-domain.sh blocked [limit]   Show recent HTTP 403 blocked requests from Squid
#   ./scripts/allow-domain.sh clear-temp        Clear all temporary domains and expiry stamps
#   ./scripts/allow-domain.sh sync-wiki         Sync config/*.txt allowlists to jl-wiki
#   ./scripts/allow-domain.sh reload            Revalidate and live-reload Squid
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG_DIR_OVERRIDDEN=0
if [[ -n "${EGRESS_CONFIG_DIR:-}" ]]; then
  CONFIG_DIR_OVERRIDDEN=1
fi
CONFIG_DIR="${EGRESS_CONFIG_DIR:-$REPO_ROOT/config}"
CONTAINER="${EGRESS_PROXY_CONTAINER:-orca-egress-proxy}"
WIKI_SYNC="${EGRESS_WIKI_SYNC:-1}"
TEMP_TTL_DAYS="${EGRESS_TEMP_TTL_DAYS:-7}"

BASE_FILE="$CONFIG_DIR/base-domains.txt"
ALLOWED_FILE="$CONFIG_DIR/allowed-domains.txt"
TEMP_FILE="$CONFIG_DIR/temp-domains.txt"
TEMP_EXPIRY_FILE="$CONFIG_DIR/temp-domains-expiry.txt"

ALLOWED_HEADER="# Persistent host-approved egress domains for orca-personal (gitignored; managed via scripts/allow-domain.sh)"
TEMP_HEADER="# Temporary egress domains for orca-personal (auto-expire; gitignored; managed via scripts/allow-domain.sh)"
TEMP_EXPIRY_HEADER="# Expiry dates (YYYY-MM-DD, UTC) for temporary egress domains (gitignored; managed via scripts/allow-domain.sh)"

LAST_PRUNED_COUNT=0

usage() {
  cat <<'EOF'
Usage: ./scripts/allow-domain.sh <command> [args]

Commands:
  add <domain>      Add a domain to persistent allowlist (config/allowed-domains.txt) and reload Squid
  temp <domain>     Add/refresh a temporary domain (config/temp-domains.txt + expiry stamp) and reload Squid
  remove <domain>   Remove a domain from allowed-domains.txt and/or temp-domains.txt and reload Squid
  list              List domains across base, persistent, and temporary allowlists (pruning expired temp entries)
  blocked [limit]   Show blocked requests (TCP_DENIED/403) from Squid access log (default limit: 30)
  clear-temp        Remove all entries from config/temp-domains.txt and config/temp-domains-expiry.txt and reload Squid
  sync-wiki         Sync current config/*.txt allowlists to $JL_WIKI_PATH/memories/orca-egress-allowlist.md
  reload            Trigger live Squid reload (squid -k reconfigure) without restarting orca-personal

Domain syntax:
  Exact host:         example.com
  Subdomain wildcard: .example.com   (matches example.com and *.example.com; requires >= 2 labels)

Environment overrides:
  EGRESS_PROXY_CONTAINER   Docker container name (default: orca-egress-proxy)
  EGRESS_CONFIG_DIR        Host config directory (default: <repo>/config)
  EGRESS_TEMP_TTL_DAYS     TTL in days for temp domains (default: 7; 0 stamps today so next prune/reload expires it)
  JL_WIKI_PATH             Local-only jl-wiki Git repo path (default: $HOME/jl-wiki; skipped when EGRESS_CONFIG_DIR is overridden without JL_WIKI_PATH)
  EGRESS_WIKI_SYNC         Set to 0 to disable automatic jl-wiki syncing (default: 1)
  EGRESS_BLOCKED_PER_HOST_LIMIT  Max lines per host in 'blocked' recent view (default: 3)
  EGRESS_BLOCKED_LOG_FILE        Read Squid access log from path or '-' (stdin) instead of Docker (for testing/offline analysis)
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

validate_ttl_days() {
  if [[ ! "$TEMP_TTL_DAYS" =~ ^[0-9]+$ ]]; then
    echo "Error: EGRESS_TEMP_TTL_DAYS must be a non-negative integer (got '$TEMP_TTL_DAYS')." >&2
    exit 1
  fi
  TEMP_TTL_DAYS="$((10#$TEMP_TTL_DAYS))"
}

today_date() {
  date -u +%Y-%m-%d
}

compute_expiry_date() {
  local days=$((10#$1))
  local result=""
  if result="$(date -u -v+"${days}d" +%Y-%m-%d 2>/dev/null)"; then
    printf '%s\n' "$result"
  elif result="$(date -u -d "+${days} days" +%Y-%m-%d 2>/dev/null)"; then
    printf '%s\n' "$result"
  else
    local target_epoch
    target_epoch=$(( $(date -u +%s) + days * 86400 ))
    date -u -d "@${target_epoch}" +%Y-%m-%d
  fi
}

read_expiry_entries() {
  if [[ -f "$TEMP_EXPIRY_FILE" ]]; then
    awk '
      /^[[:space:]]*(#|$)/ { next }
      NF >= 2 {
        d = tolower($1)
        dt = $2
        if (dt ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) {
          stamps[d] = dt
        }
      }
      END {
        for (d in stamps) print d " " stamps[d]
      }
    ' "$TEMP_EXPIRY_FILE" | LC_ALL=C sort
  fi
}

set_temp_expiry() {
  local domain="$1"
  local expiry="$2"
  local existing updated
  existing="$(read_expiry_entries | awk -v d="$domain" '$1 != d')"
  if [[ -n "$existing" ]]; then
    updated="$(printf '%s\n%s %s\n' "$existing" "$domain" "$expiry" | LC_ALL=C sort)"
  else
    updated="$domain $expiry"
  fi
  write_file_atomic "$TEMP_EXPIRY_FILE" "$TEMP_EXPIRY_HEADER" "$updated"
}

remove_temp_expiry() {
  local domain="$1"
  if [[ ! -f "$TEMP_EXPIRY_FILE" ]]; then
    return 0
  fi
  local current remaining
  current="$(read_entries "$TEMP_EXPIRY_FILE")"
  remaining="$(read_expiry_entries | awk -v d="$domain" '$1 != d')"
  if [[ "$current" != "$remaining" ]]; then
    write_file_atomic "$TEMP_EXPIRY_FILE" "$TEMP_EXPIRY_HEADER" "$remaining"
  fi
}

clear_temp_expiry() {
  if [[ -f "$TEMP_EXPIRY_FILE" ]]; then
    write_file_atomic "$TEMP_EXPIRY_FILE" "$TEMP_EXPIRY_HEADER" ""
  fi
}

prune_expired_temp() {
  LAST_PRUNED_COUNT=0
  if [[ ! -f "$TEMP_FILE" && ! -f "$TEMP_EXPIRY_FILE" ]]; then
    return 0
  fi

  local today
  today="$(today_date)"

  local temp_entries=""
  if [[ -f "$TEMP_FILE" ]]; then
    temp_entries="$(read_entries "$TEMP_FILE")"
  fi

  local clean_expiry=""
  if [[ -f "$TEMP_EXPIRY_FILE" ]]; then
    clean_expiry="$(read_expiry_entries)"
  fi

  local kept_temp=""
  local pruned_count=0
  if [[ -n "$temp_entries" ]]; then
    while IFS= read -r entry; do
      [[ -z "$entry" ]] && continue
      local lc_entry exp
      lc_entry="$(printf '%s' "$entry" | tr '[:upper:]' '[:lower:]')"
      exp=""
      if [[ -n "$clean_expiry" ]]; then
        exp="$(printf '%s\n' "$clean_expiry" | awk -v d="$lc_entry" '$1 == d { print $2; exit }')"
      fi
      if [[ -n "$exp" ]] && [[ "$exp" < "$today" || "$exp" == "$today" ]]; then
        echo "Note: pruned expired temporary domain '$entry' (expired $exp)." >&2
        pruned_count=$((pruned_count + 1))
      else
        if [[ -n "$kept_temp" ]]; then
          kept_temp="${kept_temp}"$'\n'"${entry}"
        else
          kept_temp="$entry"
        fi
      fi
    done <<< "$temp_entries"
  fi

  if (( pruned_count > 0 )); then
    write_file_atomic "$TEMP_FILE" "$TEMP_HEADER" "$kept_temp"
    LAST_PRUNED_COUNT="$pruned_count"
  fi

  if [[ -f "$TEMP_EXPIRY_FILE" ]]; then
    local current_raw valid_stamps
    current_raw="$(read_entries "$TEMP_EXPIRY_FILE")"
    valid_stamps=""
    if [[ -n "$clean_expiry" && -n "$kept_temp" ]]; then
      local kept_lc
      kept_lc="$(printf '%s\n' "$kept_temp" | tr '[:upper:]' '[:lower:]')"
      while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        local d dt
        d="${line%% *}"
        dt="${line#* }"
        if [[ "$dt" > "$today" ]] && printf '%s\n' "$kept_lc" | grep -Fxq "$d"; then
          if [[ -n "$valid_stamps" ]]; then
            valid_stamps="${valid_stamps}"$'\n'"${d} ${dt}"
          else
            valid_stamps="${d} ${dt}"
          fi
        fi
      done <<< "$clean_expiry"
    fi
    if [[ "$current_raw" != "$valid_stamps" ]]; then
      write_file_atomic "$TEMP_EXPIRY_FILE" "$TEMP_EXPIRY_HEADER" "$valid_stamps"
    fi
  fi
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

write_wiki_file_atomic() {
  local target="$1"
  local content="$2"
  local dir
  dir="$(dirname "$target")" || return 1

  mkdir -p "$dir" || return 1
  local tmp
  tmp="$(mktemp "$dir/.wiki-sync.tmp.XXXXXX")" || return 1
  trap 'rm -f "$tmp"' RETURN

  printf '%s\n' "$content" > "$tmp" || return 1
  chmod 644 "$tmp" || return 1
  mv "$tmp" "$target" || return 1
  trap - RETURN
}

normalize_allowlist_for_diff() {
  awk 'NR <= 10 && /^updated:[[:space:]]/ { next } { print }'
}

format_domain_bullets() {
  local entries="$1"
  if [[ -z "$entries" ]]; then
    printf '%s\n' "_(none)_"
    return 0
  fi
  while IFS= read -r entry; do
    [[ -n "$entry" ]] && printf -- '- `%s`\n' "$entry"
  done <<< "$entries"
}

format_temp_domain_bullets() {
  local entries="$1"
  if [[ -z "$entries" ]]; then
    printf '%s\n' "_(none)_"
    return 0
  fi
  local expiry_map
  expiry_map="$(read_expiry_entries)"
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    local lc_entry exp
    lc_entry="$(printf '%s' "$entry" | tr '[:upper:]' '[:lower:]')"
    exp=""
    if [[ -n "$expiry_map" ]]; then
      exp="$(printf '%s\n' "$expiry_map" | awk -v d="$lc_entry" '$1 == d { print $2; exit }')"
    fi
    if [[ -n "$exp" ]]; then
      printf -- '- `%s` (expires %s)\n' "$entry" "$exp"
    else
      printf -- '- `%s` (no expiry)\n' "$entry"
    fi
  done <<< "$entries"
}

render_wiki_allowlist() {
  local today="$1"
  local persistent_entries temp_entries base_entries
  persistent_entries="$(read_entries "$ALLOWED_FILE" | LC_ALL=C sort -u)"
  temp_entries="$(read_entries "$TEMP_FILE" | LC_ALL=C sort -u)"
  base_entries="$(read_entries "$BASE_FILE")"

  cat <<EOF
---
type: Memory
title: "orca-personal approved egress domains"
description: "Auto-synced list of persistent, temporary, and baseline outbound domains reachable through the Squid egress proxy inside orca-personal."
tags: [orca, egress, allowlist]
updated: $today
---

# orca-personal Approved Egress Domains

\`orca-personal\` runs behind an egress-locked Squid proxy (\`orca-egress-proxy\`). Only domains listed below are reachable; anything else returns HTTP \`403\` and requires a \`request-domain\` ticket in \`itsaplan\` (\`ORCASBX\`).

> Managed automatically by \`scripts/allow-domain.sh\` (and \`scripts/approve-domain-ticket.sh\`). Run \`./scripts/allow-domain.sh sync-wiki\` to resync from host \`config/*.txt\`.

## Persistent Host-Approved Domains
Source: \`config/allowed-domains.txt\`

$(format_domain_bullets "$persistent_entries")

## Temporary Domains (Auto-Expire After 7 Days)
Source: \`config/temp-domains.txt\` (expiry stamps in \`config/temp-domains-expiry.txt\`)

$(format_temp_domain_bullets "$temp_entries")

## Baseline Domains (Always Allowed)
Source: \`config/base-domains.txt\`

$(format_domain_bullets "$base_entries")

## Notes for Agents
- Check this list before filing a new \`request-domain\` ticket so you can reuse already-approved sources.
- Temporary domains expire automatically after 7 days (TTL overridable via \`EGRESS_TEMP_TTL_DAYS\`, default \`7\`), or earlier via \`./scripts/allow-domain.sh remove <domain>\` or \`./scripts/allow-domain.sh clear-temp\`.
EOF
}

sync_wiki_allowlist() {
  local action="$1"
  local domain="${2:-}"

  if [[ "$WIKI_SYNC" == "0" ]]; then
    if [[ "$action" == "sync-wiki" ]]; then
      echo "Note: jl-wiki sync disabled (EGRESS_WIKI_SYNC=0); skipping."
    fi
    return 0
  fi

  if [[ "$CONFIG_DIR_OVERRIDDEN" == "1" && -z "${JL_WIKI_PATH:-}" ]]; then
    if [[ "$action" == "sync-wiki" ]]; then
      echo "Note: skipping jl-wiki sync because EGRESS_CONFIG_DIR is overridden without JL_WIKI_PATH."
    fi
    return 0
  fi

  local wiki_dir="${JL_WIKI_PATH:-$HOME/jl-wiki}"
  if [[ ! -d "$wiki_dir" ]]; then
    echo "Warning: jl-wiki directory not found at '$wiki_dir'; skipping jl-wiki sync." >&2
    return 0
  fi

  if ! command -v git >/dev/null 2>&1; then
    echo "Warning: git not found on PATH; skipping jl-wiki sync." >&2
    return 0
  fi

  if [[ ! -e "$wiki_dir/.git" ]] || ! git -C "$wiki_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "Warning: '$wiki_dir' is not a Git repository; skipping jl-wiki sync." >&2
    return 0
  fi

  if [[ ! -w "$wiki_dir" ]]; then
    echo "Warning: jl-wiki directory '$wiki_dir' is not writable; skipping jl-wiki sync." >&2
    return 0
  fi

  local today allowlist_rel index_rel log_rel
  today="$(date +%Y-%m-%d)"
  allowlist_rel="memories/orca-egress-allowlist.md"
  index_rel="memories/index.md"
  log_rel="log.md"

  local rendered
  rendered="$(render_wiki_allowlist "$today")"

  local allowlist_changed=1
  if [[ -f "$wiki_dir/$allowlist_rel" ]]; then
    local existing_norm rendered_norm
    existing_norm="$(normalize_allowlist_for_diff < "$wiki_dir/$allowlist_rel")"
    rendered_norm="$(printf '%s\n' "$rendered" | normalize_allowlist_for_diff)"
    if [[ "$existing_norm" == "$rendered_norm" ]]; then
      allowlist_changed=0
    fi
  fi

  local touched=()
  if [[ "$allowlist_changed" == "1" ]]; then
    if ! write_wiki_file_atomic "$wiki_dir/$allowlist_rel" "$rendered"; then
      echo "Warning: failed to write jl-wiki file '$wiki_dir/$allowlist_rel'; skipping jl-wiki sync." >&2
      return 0
    fi
    touched+=("$allowlist_rel")
  fi

  local index_bullet='- [orca-personal approved egress domains](./orca-egress-allowlist.md) — Auto-synced persistent, temporary, and baseline outbound domains reachable inside `orca-personal`.'
  if [[ ! -f "$wiki_dir/$index_rel" ]]; then
    local new_index
    new_index="$(cat <<EOF
---
type: Index
title: Memories
description: Durable personal facts, people, home, health, finances, and key life decisions.
tags: [index, memories]
---

# Memories

Reference facts and life decisions. Never store passwords, PINs, card numbers, or API secrets here.

## Entries

$index_bullet
EOF
)"
    if ! write_wiki_file_atomic "$wiki_dir/$index_rel" "$new_index"; then
      echo "Warning: failed to write jl-wiki file '$wiki_dir/$index_rel'; skipping jl-wiki sync." >&2
      return 0
    fi
    touched+=("$index_rel")
  elif ! grep -Fq '(./orca-egress-allowlist.md)' "$wiki_dir/$index_rel" && ! grep -Fq '(orca-egress-allowlist.md)' "$wiki_dir/$index_rel"; then
    local existing_index
    existing_index="$(cat "$wiki_dir/$index_rel")"
    if ! write_wiki_file_atomic "$wiki_dir/$index_rel" "$(printf '%s\n%s' "$existing_index" "$index_bullet")"; then
      echo "Warning: failed to write jl-wiki file '$wiki_dir/$index_rel'; skipping jl-wiki sync." >&2
      return 0
    fi
    touched+=("$index_rel")
  fi

  if [[ "$allowlist_changed" == "1" ]]; then
    local log_bullet
    case "$action" in
      add)        log_bullet="Updated \`memories/orca-egress-allowlist.md\` (added persistent domain \`$domain\`)." ;;
      temp)       log_bullet="Updated \`memories/orca-egress-allowlist.md\` (added temporary domain \`$domain\`)." ;;
      remove)     log_bullet="Updated \`memories/orca-egress-allowlist.md\` (removed domain \`$domain\`)." ;;
      clear-temp) log_bullet="Updated \`memories/orca-egress-allowlist.md\` (cleared temporary domains)." ;;
      prune)      log_bullet="Updated \`memories/orca-egress-allowlist.md\` (pruned expired temporary domains)." ;;
      sync-wiki)  log_bullet="Synced \`memories/orca-egress-allowlist.md\` from host egress allowlist config." ;;
      *)          log_bullet="Updated \`memories/orca-egress-allowlist.md\`." ;;
    esac

    if [[ ! -f "$wiki_dir/$log_rel" ]]; then
      local new_log
      new_log="$(cat <<EOF
# Changelog

Chronological log of notable additions, decisions, and weekly reviews in \`jl-wiki\`.

## $today
- $log_bullet
EOF
)"
      if ! write_wiki_file_atomic "$wiki_dir/$log_rel" "$new_log"; then
        echo "Warning: failed to write jl-wiki file '$wiki_dir/$log_rel'; skipping jl-wiki sync." >&2
        return 0
      fi
    else
      local existing_log last_heading updated_log
      existing_log="$(cat "$wiki_dir/$log_rel")"
      last_heading="$(grep -E '^## [0-9]{4}-[0-9]{2}-[0-9]{2}$' "$wiki_dir/$log_rel" | tail -n 1 || true)"
      if [[ "$last_heading" == "## $today" ]]; then
        updated_log="$(printf '%s\n- %s' "$existing_log" "$log_bullet")"
      else
        updated_log="$(printf '%s\n\n## %s\n- %s' "$existing_log" "$today" "$log_bullet")"
      fi
      if ! write_wiki_file_atomic "$wiki_dir/$log_rel" "$updated_log"; then
        echo "Warning: failed to write jl-wiki file '$wiki_dir/$log_rel'; skipping jl-wiki sync." >&2
        return 0
      fi
    fi
    touched+=("$log_rel")
  fi

  if (( ${#touched[@]} == 0 )); then
    if [[ "$action" == "sync-wiki" ]]; then
      echo "jl-wiki allowlist is already up to date ($wiki_dir/$allowlist_rel)."
    fi
    return 0
  fi

  local commit_msg
  case "$action" in
    add)        commit_msg="egress: sync allowlist (add $domain)" ;;
    temp)       commit_msg="egress: sync allowlist (temp $domain)" ;;
    remove)     commit_msg="egress: sync allowlist (remove $domain)" ;;
    clear-temp) commit_msg="egress: sync allowlist (clear-temp)" ;;
    prune)      commit_msg="egress: sync allowlist (prune expired temp domains)" ;;
    sync-wiki)  commit_msg="egress: sync allowlist (sync-wiki)" ;;
    *)          commit_msg="egress: sync allowlist" ;;
  esac

  local git_id_args=()
  if ! git -C "$wiki_dir" config user.name >/dev/null 2>&1; then
    git_id_args+=(-c "user.name=${SANDBOX_GIT_USER_NAME:-orca-sandbox}")
  fi
  if ! git -C "$wiki_dir" config user.email >/dev/null 2>&1; then
    git_id_args+=(-c "user.email=${SANDBOX_GIT_USER_EMAIL:-orca-sandbox@local}")
  fi

  if git -C "$wiki_dir" rev-parse --verify HEAD >/dev/null 2>&1; then
    if ! git -C "$wiki_dir" add -- "${touched[@]}"; then
      echo "Warning: failed to stage jl-wiki allowlist files in '$wiki_dir'; skipping commit." >&2
      return 0
    fi
    if ! git -C "$wiki_dir" ${git_id_args[@]+"${git_id_args[@]}"} commit --only -q -m "$commit_msg" -- "${touched[@]}"; then
      echo "Warning: failed to commit jl-wiki allowlist update in '$wiki_dir'." >&2
      return 0
    fi
  else
    local unrelated_staged
    unrelated_staged="$(git -C "$wiki_dir" diff --cached --name-only 2>/dev/null || true)"
    if [[ -n "$unrelated_staged" ]]; then
      echo "Warning: '$wiki_dir' has an unborn HEAD with unrelated staged files; skipping jl-wiki commit." >&2
      return 0
    fi
    if ! git -C "$wiki_dir" add -- "${touched[@]}"; then
      echo "Warning: failed to stage jl-wiki allowlist files in '$wiki_dir'; skipping commit." >&2
      return 0
    fi
    if ! git -C "$wiki_dir" ${git_id_args[@]+"${git_id_args[@]}"} commit -q -m "$commit_msg"; then
      echo "Warning: failed to create initial jl-wiki allowlist commit in '$wiki_dir'." >&2
      return 0
    fi
  fi

  echo "Synced jl-wiki allowlist ($wiki_dir/$allowlist_rel)."
}

cmd_add() {
  if [[ $# -ne 1 ]]; then
    echo "Usage: ./scripts/allow-domain.sh add <domain>" >&2
    exit 1
  fi
  local domain
  domain="$(normalize_and_validate_domain "$1")"
  prune_expired_temp

  if file_contains_domain "$BASE_FILE" "$domain"; then
    echo "'$domain' is already allowed in baseline ($BASE_FILE)."
    if (( LAST_PRUNED_COUNT > 0 )); then
      reload_squid
      sync_wiki_allowlist "prune"
    fi
    return 0
  fi

  if file_contains_domain "$ALLOWED_FILE" "$domain"; then
    echo "'$domain' is already present in persistent allowlist ($ALLOWED_FILE)."
    reload_squid
    if (( LAST_PRUNED_COUNT > 0 )); then
      sync_wiki_allowlist "prune"
    fi
    return 0
  fi

  local existing updated
  existing="$(read_entries "$ALLOWED_FILE")"
  if [[ -n "$existing" ]]; then
    updated="$(printf '%s\n%s\n' "$existing" "$domain" | sort -u)"
  else
    updated="$domain"
  fi

  write_file_atomic "$ALLOWED_FILE" "$ALLOWED_HEADER" "$updated"
  echo "Added '$domain' to persistent allowlist ($ALLOWED_FILE)."
  reload_squid
  sync_wiki_allowlist "add" "$domain"
}

cmd_temp() {
  if [[ $# -ne 1 ]]; then
    echo "Usage: ./scripts/allow-domain.sh temp <domain>" >&2
    exit 1
  fi
  local domain
  domain="$(normalize_and_validate_domain "$1")"
  validate_ttl_days
  prune_expired_temp

  if file_contains_domain "$BASE_FILE" "$domain"; then
    echo "'$domain' is already allowed in baseline ($BASE_FILE)."
    if (( LAST_PRUNED_COUNT > 0 )); then
      reload_squid
      sync_wiki_allowlist "prune"
    fi
    return 0
  fi

  local expiry
  expiry="$(compute_expiry_date "$TEMP_TTL_DAYS")"

  if file_contains_domain "$TEMP_FILE" "$domain"; then
    set_temp_expiry "$domain" "$expiry"
    echo "Refreshed '$domain' in temporary allowlist ($TEMP_FILE; expires $expiry)."
    reload_squid
    sync_wiki_allowlist "temp" "$domain"
    return 0
  fi

  local existing updated
  existing="$(read_entries "$TEMP_FILE")"
  if [[ -n "$existing" ]]; then
    updated="$(printf '%s\n%s\n' "$existing" "$domain" | sort -u)"
  else
    updated="$domain"
  fi

  write_file_atomic "$TEMP_FILE" "$TEMP_HEADER" "$updated"
  set_temp_expiry "$domain" "$expiry"
  echo "Added '$domain' to temporary allowlist ($TEMP_FILE; expires $expiry)."
  reload_squid
  sync_wiki_allowlist "temp" "$domain"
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
    write_file_atomic "$ALLOWED_FILE" "$ALLOWED_HEADER" "$remaining"
    echo "Removed '$domain' from persistent allowlist ($ALLOWED_FILE)."
    removed=1
  fi

  if file_contains_domain "$TEMP_FILE" "$domain"; then
    local remaining
    remaining="$(read_entries "$TEMP_FILE" | grep -Fxv "$domain" || true)"
    write_file_atomic "$TEMP_FILE" "$TEMP_HEADER" "$remaining"
    remove_temp_expiry "$domain"
    echo "Removed '$domain' from temporary allowlist ($TEMP_FILE)."
    removed=1
  else
    remove_temp_expiry "$domain"
  fi

  if [[ "$removed" == "0" ]]; then
    if file_contains_domain "$BASE_FILE" "$domain"; then
      echo "Error: '$domain' is a baseline domain in $BASE_FILE; edit config/base-domains.txt directly if you intend to change baseline policy." >&2
      exit 1
    fi
    prune_expired_temp
    echo "Domain '$domain' was not found in persistent or temporary allowlists."
    if (( LAST_PRUNED_COUNT > 0 )); then
      reload_squid
      sync_wiki_allowlist "prune"
    fi
    return 0
  fi

  prune_expired_temp
  reload_squid
  sync_wiki_allowlist "remove" "$domain"
}

cmd_clear_temp() {
  if [[ $# -ne 0 ]]; then
    echo "Usage: ./scripts/allow-domain.sh clear-temp" >&2
    exit 1
  fi
  write_file_atomic "$TEMP_FILE" "$TEMP_HEADER" ""
  clear_temp_expiry
  echo "Cleared temporary allowlist ($TEMP_FILE)."
  reload_squid
  sync_wiki_allowlist "clear-temp"
}

cmd_sync_wiki() {
  if [[ $# -ne 0 ]]; then
    echo "Usage: ./scripts/allow-domain.sh sync-wiki" >&2
    exit 1
  fi
  prune_expired_temp
  if (( LAST_PRUNED_COUNT > 0 )); then
    reload_squid
  fi
  sync_wiki_allowlist "sync-wiki"
}

cmd_list() {
  if [[ $# -ne 0 ]]; then
    echo "Usage: ./scripts/allow-domain.sh list" >&2
    exit 1
  fi

  prune_expired_temp
  if (( LAST_PRUNED_COUNT > 0 )); then
    reload_squid
    sync_wiki_allowlist "prune"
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
  echo "=== Temporary / 7-day auto-expiring (gitignored) ($TEMP_FILE) ==="
  local temp_entries expiry_map
  temp_entries="$(read_entries "$TEMP_FILE")"
  if [[ -z "$temp_entries" ]]; then
    echo "  (none)"
  else
    expiry_map="$(read_expiry_entries)"
    while IFS= read -r entry; do
      [[ -z "$entry" ]] && continue
      local lc_entry exp
      lc_entry="$(printf '%s' "$entry" | tr '[:upper:]' '[:lower:]')"
      exp=""
      if [[ -n "$expiry_map" ]]; then
        exp="$(printf '%s\n' "$expiry_map" | awk -v d="$lc_entry" '$1 == d { print $2; exit }')"
      fi
      if [[ -n "$exp" ]]; then
        echo "  $entry  (expires $exp)"
      else
        echo "  $entry  (no expiry)"
      fi
    done <<< "$temp_entries"
  fi
}

# Render deduped blocked-domain summary and recent requests from Squid access log lines on stdin.
# Usage: render_blocked_report <limit> <per_host_limit> <now_override> <source_label>
render_blocked_report() {
  local limit="$1"
  local per_host_limit="$2"
  local now_override="$3"
  local source_label="$4"

  local raw_denied
  raw_denied="$(tail -n 20000 | awk '$4 ~ /TCP_DENIED\/403/ { print }')"

  if [[ -z "$raw_denied" ]]; then
    echo "No blocked requests recorded in ${source_label}."
    return 0
  fi

  echo "=== Blocked Domains Summary (count  denials/min  last-seen                         host) ==="
  printf '%s\n' "$raw_denied" | awk -v now_override="$now_override" '
    function extract_host(raw,    h) {
      h = tolower(raw)
      sub(/^https?:\/\//, "", h)
      sub(/[\/?].*$/, "", h)
      sub(/:[0-9]+$/, "", h)
      return h
    }
    function fmt_utc(ts,    sec, z, era, doe, yoe, y, doy, mp, d, m, hh, mm, ss) {
      sec = int(ts)
      ss = sec % 60; sec = int(sec / 60)
      mm = sec % 60; sec = int(sec / 60)
      hh = sec % 24; z = int(sec / 24)
      z += 719468
      era = int((z >= 0 ? z : z - 146096) / 146097)
      doe = z - era * 146097
      yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
      y = yoe + era * 400
      doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
      mp = int((5 * doy + 2) / 153)
      d = doy - int((153 * mp + 2) / 5) + 1
      m = mp + (mp < 10 ? 3 : -9)
      if (m <= 2) y += 1
      return sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, hh, mm, ss)
    }
    function fmt_age(sec) {
      if (sec < 0) sec = 0
      if (sec < 60) return sprintf("%ds ago", int(sec))
      if (sec < 3600) return sprintf("%dm ago", int(sec / 60))
      if (sec < 86400) return sprintf("%dh ago", int(sec / 3600))
      return sprintf("%dd ago", int(sec / 86400))
    }
    {
      h = extract_host($7)
      if (h == "") next
      counts[h]++
      if ($1 ~ /^[0-9]+(\.[0-9]+)?$/) {
        ts = $1 + 0
        if (!has_ts[h] || ts < first_ts[h]) first_ts[h] = ts
        if (!has_ts[h] || ts > last_ts[h]) last_ts[h] = ts
        has_ts[h] = 1
        if (!has_global_ts || ts > global_max_ts) {
          global_max_ts = ts
          has_global_ts = 1
        }
      }
    }
    END {
      ref_now = (now_override != "" ? now_override + 0 : global_max_ts)
      if (has_global_ts && ref_now < global_max_ts) ref_now = global_max_ts
      for (h in counts) {
        if (has_ts[h]) {
          span_sec = ref_now - first_ts[h]
          if (span_sec < 60) span_sec = 60
          rate = sprintf("%.1f", counts[h] / (span_sec / 60.0))
          last_seen = sprintf("%s (%s)", fmt_utc(last_ts[h]), fmt_age(ref_now - last_ts[h]))
        } else {
          rate = "n/a"
          last_seen = "unknown"
        }
        printf "%6d  %11s  %-32s  %s\n", counts[h], rate, last_seen, h
      }
    }
  ' | LC_ALL=C sort -k1,1nr -k2,2nr

  echo ""
  echo "=== Recent Blocked Requests (last $limit, max $per_host_limit per host) ==="
  printf '%s\n' "$raw_denied" | awk -v limit="$limit" -v per_host_limit="$per_host_limit" '
    function extract_host(raw,    h) {
      h = tolower(raw)
      sub(/^https?:\/\//, "", h)
      sub(/[\/?].*$/, "", h)
      sub(/:[0-9]+$/, "", h)
      return h
    }
    function fmt_utc(ts,    sec, z, era, doe, yoe, y, doy, mp, d, m, hh, mm, ss) {
      sec = int(ts)
      ss = sec % 60; sec = int(sec / 60)
      mm = sec % 60; sec = int(sec / 60)
      hh = sec % 24; z = int(sec / 24)
      z += 719468
      era = int((z >= 0 ? z : z - 146096) / 146097)
      doe = z - era * 146097
      yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
      y = yoe + era * 400
      doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
      mp = int((5 * doy + 2) / 153)
      d = doy - int((153 * mp + 2) / 5) + 1
      m = mp + (mp < 10 ? 3 : -9)
      if (m <= 2) y += 1
      return sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, hh, mm, ss)
    }
    {
      h = extract_host($7)
      if (h == "") next
      n++
      ts[n] = $1
      method[n] = $6
      status[n] = $4
      target[n] = $7
      hosts[n] = h
    }
    END {
      kept = 0
      omitted = 0
      for (i = n; i >= 1; i--) {
        h = hosts[i]
        if (seen[h] < per_host_limit) {
          seen[h]++
          kept++
          keep_idx[kept] = i
          if (kept >= limit) break
        } else {
          omitted++
        }
      }
      for (j = kept; j >= 1; j--) {
        idx = keep_idx[j]
        if (ts[idx] ~ /^[0-9]+(\.[0-9]+)?$/) {
          ts_str = fmt_utc(ts[idx] + 0)
        } else {
          ts_str = ts[idx]
        }
        printf "%s  %-7s  %-14s  %s\n", ts_str, method[idx], status[idx], target[idx]
      }
      if (omitted > 0) {
        printf "(capped at %d lines per host; %d additional lines omitted)\n", per_host_limit, omitted
      }
    }
  '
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

  local per_host_limit="${EGRESS_BLOCKED_PER_HOST_LIMIT:-3}"
  if [[ ! "$per_host_limit" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: EGRESS_BLOCKED_PER_HOST_LIMIT must be a positive integer (got '$per_host_limit')." >&2
    exit 1
  fi

  local now_override="${EGRESS_BLOCKED_NOW:-}"
  if [[ -n "$now_override" && ! "$now_override" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    echo "Error: EGRESS_BLOCKED_NOW must be a numeric epoch timestamp (got '$now_override')." >&2
    exit 1
  fi

  local log_file="${EGRESS_BLOCKED_LOG_FILE:-}"
  if [[ "$log_file" == "-" ]]; then
    render_blocked_report "$limit" "$per_host_limit" "$now_override" "stdin"
    return 0
  elif [[ -n "$log_file" ]]; then
    if [[ ! -f "$log_file" ]]; then
      echo "Error: EGRESS_BLOCKED_LOG_FILE '$log_file' not found." >&2
      exit 1
    fi
    render_blocked_report "$limit" "$per_host_limit" "$now_override" "'$log_file'" < "$log_file"
    return 0
  fi

  local running
  running="$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)"
  if [[ "$running" != "true" ]]; then
    echo "Error: egress-proxy container '$CONTAINER' is not running." >&2
    exit 1
  fi

  local effective_now
  effective_now="${now_override:-$(date +%s)}"

  # Only scan the most recent log lines across rotated .1 + active log so lookups stay fast
  docker exec "$CONTAINER" sh -c '{ test -f /var/log/squid/access.log.1 && tail -n 20000 /var/log/squid/access.log.1; test -f /var/log/squid/access.log && tail -n 20000 /var/log/squid/access.log; } | tail -n 20000 | grep -E "TCP_DENIED/403" || true' \
    | render_blocked_report "$limit" "$per_host_limit" "$effective_now" "'$CONTAINER:/var/log/squid/access.log'"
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
    sync-wiki)  cmd_sync_wiki "$@" ;;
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
