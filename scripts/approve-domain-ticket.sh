#!/usr/bin/env bash
# Approve an egress-domain approval ticket filed by the request-domain CLI
# (ORCASBX-5): validate the requested domain, add it to the Squid allowlist via
# scripts/allow-domain.sh, comment the approval on the ticket, and move the
# ticket to the project's Done column.
#
# Usage:
#   ./scripts/approve-domain-ticket.sh <TICKET-ID> [--temp|--permanent]
#
#   <TICKET-ID>   itsaplan identifier like ORCASBX-7 (title must be
#                 "Allow egress domain: <domain>")
#   --temp        approve as temporary (7-day auto-expiry; allow-domain.sh temp)
#   --permanent   approve as persistent (allow-domain.sh add)
#   (neither)     use the scope recorded on the ticket's structured
#                 "- Squid command:" line (must name the title's domain),
#                 falling back to temporary (7-day auto-expiry)
#
# Environment overrides:
#   ITSAPLAN_API_URL        itsaplan API base URL (default: http://localhost:3000)
#   ITSAPLAN_API_KEY        itsaplan API key; bare or "Bearer "-prefixed
#                           (resolved from the environment, else the host .env)
#   EGRESS_CONFIG_DIR       passed through to allow-domain.sh (default: <repo>/config)
#   EGRESS_PROXY_CONTAINER  passed through to allow-domain.sh (default: orca-egress-proxy)
#   EGRESS_TEMP_TTL_DAYS    passed through to allow-domain.sh (default: 7)
#   JL_WIKI_PATH            passed through to allow-domain.sh (default: $HOME/jl-wiki)
#   EGRESS_WIKI_SYNC        passed through to allow-domain.sh (0 disables wiki sync)
#
# Requires: bash, curl, jq, and the host itsaplan API reachable at ITSAPLAN_API_URL.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ITSAPLAN_API_URL="${ITSAPLAN_API_URL:-http://localhost:3000}"
ITSAPLAN_API_URL="${ITSAPLAN_API_URL%/}"

usage() {
  cat <<'EOF'
Usage: ./scripts/approve-domain-ticket.sh <TICKET-ID> [--temp|--permanent]

Approves an egress-domain ticket filed by the request-domain CLI: validates the
requested domain, runs scripts/allow-domain.sh add|temp <domain>, comments the
approval on the ticket, and moves the ticket to the project's Done column.

<TICKET-ID>   itsaplan identifier like ORCASBX-7
--temp        approve as temporary (7-day auto-expiry; allow-domain.sh temp)
--permanent   approve as persistent (allow-domain.sh add)
(neither)     use the scope recorded on the ticket's "- Squid command:" line,
              else temporary (7-day auto-expiry)

Environment:
  ITSAPLAN_API_URL        default: http://localhost:3000
  ITSAPLAN_API_KEY        required (environment, else host .env)
  APPROVE_ENV_FILE        optional override of the .env location (test hook)
  EGRESS_CONFIG_DIR       passed through to allow-domain.sh
  EGRESS_PROXY_CONTAINER  passed through to allow-domain.sh
  EGRESS_TEMP_TTL_DAYS    passed through to allow-domain.sh (default: 7)
  JL_WIKI_PATH            passed through to allow-domain.sh
  EGRESS_WIKI_SYNC        passed through to allow-domain.sh (0 disables wiki sync)
EOF
}

# Resolve a value from the environment, else the host .env (never print secrets).
# APPROVE_ENV_FILE overrides the .env location (test hook for hermetic runs).
read_env_value() {
  local key="$1" value=""
  local env_file="${APPROVE_ENV_FILE:-$REPO_ROOT/.env}"
  if [[ -f "$env_file" ]]; then
    value="$(sed -nE "s/^${key}=//p" "$env_file" | tail -n 1)"
    value="${value//$'\r'/}"
    value="${value#\"}"; value="${value%\"}"
    value="${value#\'}"; value="${value%\'}"
  fi
  printf '%s' "$value"
}

# Normalize to lowercase and strictly validate domain syntax. Mirrors
# normalize_and_validate_domain() in scripts/allow-domain.sh — keep the two in sync.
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

BODY_FILE="$(mktemp "${TMPDIR:-/tmp}/approve-domain-ticket.XXXXXX")"
REQ_FILE="$(mktemp "${TMPDIR:-/tmp}/approve-domain-ticket-req.XXXXXX")"
trap 'rm -f "$BODY_FILE" "$REQ_FILE"' EXIT

# Quote a value as a double-quoted curl --config line value (escapes \ and ")
cfg_quote() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '"%s"' "$s"
}

# api_call <method> <path> [json-body] -> prints HTTP status code; response body in $BODY_FILE.
# All options (including the x-api-key header) go through `curl --config -` on
# stdin so the secret never appears on curl's command line, where `ps` would
# briefly expose it while curl runs.
api_call() {
  local method="$1" path="$2" body="${3:-}"
  local cfg
  cfg="$(
    printf 'url = %s\n' "$(cfg_quote "${ITSAPLAN_API_URL}${path}")"
    printf 'request = %s\n' "$(cfg_quote "$method")"
    printf 'header = %s\n' "$(cfg_quote "x-api-key: ${ITSAPLAN_API_KEY}")"
    printf 'output = %s\n' "$(cfg_quote "$BODY_FILE")"
    printf 'write-out = %s\n' "$(cfg_quote '%{http_code}')"
    if [[ -n "$body" ]]; then
      printf '%s' "$body" > "$REQ_FILE"
      printf 'header = %s\n' "$(cfg_quote 'Content-Type: application/json')"
      printf 'data = %s\n' "$(cfg_quote "@${REQ_FILE}")"
    fi
  )"
  printf '%s\n' "$cfg" | curl --silent --show-error --max-time 20 --config -
}

# api_ok <expected-codes-space-separated> <action> <method> <path> [json-body]
api_ok() {
  local expected="$1" action="$2" method="$3" path="$4" body="${5:-}"
  local code
  if ! code="$(api_call "$method" "$path" "$body")"; then
    echo "Error: ${action}: request to ${ITSAPLAN_API_URL}${path} failed." >&2
    exit 1
  fi
  local ok=0 exp
  for exp in $expected; do
    [[ "$code" == "$exp" ]] && ok=1
  done
  if [[ "$ok" == "0" ]]; then
    local detail
    detail="$(head -c 300 "$BODY_FILE" 2>/dev/null || true)"
    echo "Error: ${action}: HTTP ${code} ${detail}" >&2
    if [[ "$code" == "401" ]]; then
      echo "Hint: check ITSAPLAN_API_KEY (environment or .env)." >&2
    elif [[ "$code" == "404" ]]; then
      echo "Hint: check ITSAPLAN_API_URL and that the ticket/project exists." >&2
    fi
    exit 1
  fi
  cat "$BODY_FILE"
}

main() {
  if [[ $# -lt 1 ]]; then
    usage >&2
    exit 1
  fi
  case "$1" in
    -h|--help|help) usage; exit 0 ;;
  esac

  local ticket_id="${1:-}"
  shift

  local scope_flag=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --temp)
        if [[ -n "$scope_flag" && "$scope_flag" != "temp" ]]; then
          echo "Error: --temp and --permanent are mutually exclusive." >&2
          exit 1
        fi
        scope_flag="temp" ;;
      --permanent)
        if [[ -n "$scope_flag" && "$scope_flag" != "permanent" ]]; then
          echo "Error: --temp and --permanent are mutually exclusive." >&2
          exit 1
        fi
        scope_flag="permanent" ;;
      *)
        echo "Error: unknown argument '$1'." >&2
        usage >&2
        exit 1 ;;
    esac
    shift
  done

  # Split <PROJECTKEY>-<N>; itsaplan project keys match ^[A-Z][A-Z0-9]{0,9}$
  # and sequence numbers are small positive integers (cap at 9 digits so absurd
  # input fails here instead of round-tripping to the API).
  if [[ ! "$ticket_id" =~ ^[A-Z][A-Z0-9]{0,9}-[1-9][0-9]{0,8}$ ]]; then
    echo "Error: invalid ticket id '$ticket_id'. Expected <PROJECTKEY>-<N> like ORCASBX-7 (uppercase project key)." >&2
    exit 1
  fi
  local project_key="${ticket_id%%-*}"
  local sequence_number="${ticket_id##*-}"

  for tool in curl jq; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "Error: '$tool' is required but was not found on PATH." >&2
      exit 1
    fi
  done

  ITSAPLAN_API_KEY="${ITSAPLAN_API_KEY:-$(read_env_value ITSAPLAN_API_KEY)}"
  # Trim leading/trailing whitespace and accept a "Bearer "-prefixed value;
  # the REST API expects the bare key. Check non-empty AFTER stripping so
  # whitespace-only or "Bearer   " fails fast before any HTTP call.
  ITSAPLAN_API_KEY="$(printf '%s' "$ITSAPLAN_API_KEY" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  if printf '%s' "$ITSAPLAN_API_KEY" | grep -qiE '^bearer([[:space:]]|$)'; then
    ITSAPLAN_API_KEY="$(printf '%s' "$ITSAPLAN_API_KEY" | sed -E 's/^[Bb][Ee][Aa][Rr][Ee][Rr][[:space:]]*//')"
  fi
  if [[ -z "$ITSAPLAN_API_KEY" ]]; then
    echo "Error: ITSAPLAN_API_KEY is not set. Export it or add it to .env before approving tickets." >&2
    exit 1
  fi

  # 1. Fetch the ticket by project key + sequence number
  local issue_json
  issue_json="$(api_ok "200" "fetching ticket ${ticket_id}" GET "/projects/${project_key}/issues/${sequence_number}")"

  local issue_id title description
  issue_id="$(jq -r '.id // empty' <<<"$issue_json")"
  title="$(jq -r '.title // empty' <<<"$issue_json")"
  description="$(jq -r '.description // empty' <<<"$issue_json")"
  if [[ -z "$issue_id" ]]; then
    echo "Error: ticket ${ticket_id} returned no numeric issue id." >&2
    exit 1
  fi

  # 2. Extract + validate the requested domain from the title
  local title_lc domain_raw domain
  title_lc="$(printf '%s' "$title" | tr '[:upper:]' '[:lower:]')"
  if [[ ! "$title_lc" =~ ^allow[[:space:]]+egress[[:space:]]+domain:[[:space:]]*([^[:space:]]+)[[:space:]]*$ ]]; then
    echo "Error: ticket ${ticket_id} is not an egress-domain request." >&2
    echo "Title must be 'Allow egress domain: <domain>' (got: '$title')." >&2
    exit 1
  fi
  domain_raw="${BASH_REMATCH[1]}"
  if ! domain="$(normalize_and_validate_domain "$domain_raw")"; then
    echo "Error: ticket ${ticket_id} requests an invalid domain." >&2
    exit 1
  fi

  # 3. Resolve scope: explicit flag, else the scope recorded on the ticket, else temp (least-privilege)
  local ttl_days="${EGRESS_TEMP_TTL_DAYS:-7}"
  if [[ "$ttl_days" =~ ^[0-9]+$ ]]; then
    ttl_days="$((10#$ttl_days))"
  fi
  local day_word="days"
  if [[ "$ttl_days" == "1" ]]; then
    day_word="day"
  fi
  local temp_scope_label="temporary allowlist (valid for ${ttl_days} ${day_word})"

  local scope scope_label
  if [[ "$scope_flag" == "temp" ]]; then
    scope="temp"; scope_label="$temp_scope_label"
  elif [[ "$scope_flag" == "permanent" ]]; then
    scope="add"; scope_label="persistent allowlist"
  else
    # Anchor to the structured "- Squid command:" line written by
    # scripts/request-domain — never scan free-form text top-to-bottom, so a
    # bot-supplied --reason cannot override the recorded scope. The CLI
    # flattens CR/LF in --reason/--bot, so a fake "- Squid command:" line
    # cannot be injected; require the recorded line to name this ticket's
    # domain too, and refuse tickets whose recorded command disagrees.
    local cmd_line recorded_domain
    cmd_line="$(printf '%s' "$description" \
      | tr -d '\r' \
      | grep -E '^- Squid command: \./scripts/allow-domain\.sh (add|temp) ' \
      | tail -n 1 || true)"
    scope="$(awk '{print $5}' <<<"$cmd_line")"
    recorded_domain="$(awk '{print $6}' <<<"$cmd_line")"
    if [[ -n "$cmd_line" && "$recorded_domain" != "$domain" ]]; then
      echo "Error: ticket ${ticket_id} records a Squid command for a different domain ('$recorded_domain' vs '$domain' in the title); refusing to approve." >&2
      exit 1
    fi
    if [[ "$scope" != "add" && "$scope" != "temp" ]]; then
      scope="temp"
    fi
    if [[ "$scope" == "add" ]]; then scope_label="persistent allowlist"; else scope_label="$temp_scope_label"; fi
  fi

  # 4. Add the domain via allow-domain.sh (fails fast on baseline conflict etc.)
  echo "Running: ./scripts/allow-domain.sh ${scope} ${domain}"
  if ! "$SCRIPT_DIR/allow-domain.sh" "$scope" "$domain"; then
    echo "Error: allow-domain.sh failed; ticket ${ticket_id} was NOT commented or moved." >&2
    exit 1
  fi

  # 5. Comment the approval on the ticket
  local comment_body comment_json
  comment_body="Approved: added ${domain} to the ${scope_label} via ./scripts/allow-domain.sh ${scope} ${domain} on the Mac Studio host. Moving this ticket to Done."
  comment_json="$(jq -cn --arg body "$comment_body" '{body: $body}')"
  api_ok "201" "commenting on ${ticket_id}" POST "/issues/${issue_id}/comments" "$comment_json" >/dev/null

  # 6. Move the ticket to the project's Done column (stateType 'completed')
  local project_json done_column_id patch_json
  project_json="$(api_ok "200" "reading project ${project_key}" GET "/projects/${project_key}")"
  done_column_id="$(jq -r '[.columns[]? | select(.stateType == "completed") | .id][0] // empty' <<<"$project_json")"
  if [[ -z "$done_column_id" ]]; then
    echo "Error: project ${project_key} has no column with stateType 'completed' (Done); domain was added but ticket ${ticket_id} was NOT moved." >&2
    exit 1
  fi
  patch_json="$(jq -cn --argjson col "$done_column_id" '{columnId: $col}')"
  api_ok "200" "moving ${ticket_id} to Done" PATCH "/issues/${issue_id}" "$patch_json" >/dev/null

  echo "${ticket_id}: added ${domain} — ${scope_label}; ticket moved to Done."
}

main "$@"