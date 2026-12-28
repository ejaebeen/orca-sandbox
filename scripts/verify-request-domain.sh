#!/usr/bin/env bash
# Live verification of the ORCASBX-5 request-domain CLI + scoped itsaplan proxy.
#
# Spins up egress-proxy + taskchampion-sync + orca-personal in a DISPOSABLE compose
# project with non-colliding container names, host ports, and temporary config/wiki
# directories, verifies:
#   - the scoped itsaplan reverse proxy on egress-proxy:3000 (allowlisted issue
#     routes forwarded; /mcp, /docs, and every other route denied with 403),
#   - request-domain rejects invalid input and a missing API key inside the
#     container (no API call),
#   - jl-personal stays strictly on personal_internal,
#   - a REAL create + dedupe run of request-domain against the local itsaplan.
#
# WARNING: the live check creates a REAL ORCASBX ticket ("Allow egress domain:
# www.example.com") and LEAVES IT IN PLACE for you to approve or cancel with
# scripts/approve-domain-ticket.sh. Re-runs dedupe to the same ticket.
#
# Usage: ./scripts/verify-request-domain.sh [--keep]
#   --keep   leave the disposable stack running after checks (for debugging)
#
# Environment overrides:
#   PERSONAL_USER              Container Linux user & hostname (default: jl-personal)
#   VERIFY_PROJECT             Compose project name (default: orca-request-domain-verify)
#   VERIFY_PERSONAL_CONTAINER  Override personal container name
#   VERIFY_PROXY_CONTAINER     Override egress-proxy container name
#   VERIFY_TASK_CONTAINER      Override taskchampion-sync container name
#   VERIFY_NOVNC_PORT          Host port for noVNC (default: 16082)
#   VERIFY_ORCA_SERVE_PORT     Host port for Orca serve (default: 16771)
#   VERIFY_TASKCHAMPION_PORT   Host port for TaskChampion sync (default: 18081)
#   ITSAPLAN_API_KEY           itsaplan key (default: resolved from the shell
#                              environment, else the host .env, else
#                              ~/.config/opencode/opencode.json; "Bearer "
#                              stripped; never printed)
#   ITSAPLAN_EGRESS_PROJECT    Ticket project (default: ORCASBX)
#
# Notes:
# - The live create+dedupe section is skipped with a warning when no itsaplan key
#   or no host itsaplan API on :3000 is available (same pattern as the Ollama
#   checks in verify-egress.sh).
# - The disposable stack's ITSAPLAN_API_KEY is resolved from the shell
#   environment, else the host .env (read-only), else OpenCode's MCP config;
#   live containers are never touched.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

PERSONAL_USER="${PERSONAL_USER:-jl-personal}"
PROJECT="${VERIFY_PROJECT:-orca-request-domain-verify}"
PERSONAL_CONTAINER="${VERIFY_PERSONAL_CONTAINER:-${PROJECT}-${PERSONAL_USER}}"
PROXY_CONTAINER="${VERIFY_PROXY_CONTAINER:-${PROJECT}-egress-proxy}"
TASK_CONTAINER="${VERIFY_TASK_CONTAINER:-${PROJECT}-taskchampion-sync}"
NOVNC_PORT="${VERIFY_NOVNC_PORT:-16082}"
ORCA_PORT="${VERIFY_ORCA_SERVE_PORT:-16771}"
TASK_PORT="${VERIFY_TASKCHAMPION_PORT:-18081}"
ITSAPLAN_PROJECT="${ITSAPLAN_EGRESS_PROJECT:-ORCASBX}"

KEEP=0
[[ "${1:-}" == "--keep" ]] && KEEP=1

for name in "$PERSONAL_CONTAINER" "$PROXY_CONTAINER" "$TASK_CONTAINER"; do
  if docker inspect "$name" >/dev/null 2>&1; then
    echo "Error: container '$name' already exists; choose a different VERIFY_PROJECT or stop that disposable stack first." >&2
    exit 2
  fi
done

WIKI_DIR="$(mktemp -d)"
git -C "$WIKI_DIR" init -q
TMP_CFG="$(mktemp -d)"
cp -p config/base-domains.txt "$TMP_CFG/base-domains.txt"
TMP_PROFILE="$(mktemp -d)"

# Resolve the itsaplan API key: shell env, else the host .env, else the OpenCode
# MCP config (mcp.servers.itsaplan.headers.Authorization). A leading "Bearer "
# prefix is stripped in every case. The key is passed to compose through the
# environment only — never printed; the host .env is read, never modified.
resolve_itsaplan_key() {
  local value="${ITSAPLAN_API_KEY:-}"
  if [[ -z "$value" && -f "$REPO_ROOT/.env" ]]; then
    value="$(sed -nE 's/^ITSAPLAN_API_KEY=//p' "$REPO_ROOT/.env" | tail -n 1)"
    value="${value//$'\r'/}"
    value="${value#\"}"; value="${value%\"}"
    value="${value#\'}"; value="${value%\'}"
  fi
  if [[ -z "$value" ]]; then
    local cfg="$HOME/.config/opencode/opencode.json"
    if [[ -f "$cfg" ]]; then
      value="$(python3 - "$cfg" <<'PYEOF'
import json, sys
try:
    value = json.load(open(sys.argv[1]))["mcp"]["servers"]["itsaplan"]["headers"]["Authorization"]
except Exception:
    value = ""
print(value.strip())
PYEOF
)"
    fi
  fi
  # Strip a "Bearer " prefix so compose and the container always receive the bare key
  if [[ -n "$value" ]] && printf '%s' "$value" | grep -qiE '^bearer[[:space:]]'; then
    value="$(printf '%s' "$value" | sed -E 's/^[Bb][Ee][Aa][Rr][Ee][Rr][[:space:]]+//')"
  fi
  printf '%s' "$value"
}
ITSAPLAN_API_KEY="$(resolve_itsaplan_key)"
export ITSAPLAN_API_KEY

compose() {
  BIND_HOST=127.0.0.1 \
  PERSONAL_USER="$PERSONAL_USER" \
  PERSONAL_CONTAINER_NAME="$PERSONAL_CONTAINER" \
  EGRESS_PROXY_CONTAINER="$PROXY_CONTAINER" \
  TASKCHAMPION_CONTAINER="$TASK_CONTAINER" \
  EGRESS_CONFIG_DIR="$TMP_CFG" \
  PERSONAL_NOVNC_PORT="$NOVNC_PORT" \
  PERSONAL_ORCA_SERVE_PORT="$ORCA_PORT" \
  TASKCHAMPION_PORT="$TASK_PORT" \
  JL_WIKI_PATH="$WIKI_DIR" \
  PERSONAL_PROFILE_DIR="$TMP_PROFILE" \
  ITSAPLAN_API_KEY="${ITSAPLAN_API_KEY:-}" \
  ITSAPLAN_EGRESS_PROJECT="$ITSAPLAN_PROJECT" \
    docker compose -p "$PROJECT" -f docker-compose.yml -f docker-compose.personal.yml "$@"
}

teardown() {
  if [[ "$KEEP" == "0" ]]; then
    compose down -v --rmi local >/dev/null 2>&1 || true
    rm -rf "$WIKI_DIR" "$TMP_CFG" "$TMP_PROFILE"
  else
    echo "Stack left running (project '$PROJECT', user '$PERSONAL_USER', config '$TMP_CFG')."
    echo "Tear down with: PERSONAL_USER=$PERSONAL_USER PERSONAL_CONTAINER_NAME=$PERSONAL_CONTAINER EGRESS_PROXY_CONTAINER=$PROXY_CONTAINER TASKCHAMPION_CONTAINER=$TASK_CONTAINER EGRESS_CONFIG_DIR=$TMP_CFG PERSONAL_PROFILE_DIR=$TMP_PROFILE PERSONAL_NOVNC_PORT=$NOVNC_PORT PERSONAL_ORCA_SERVE_PORT=$ORCA_PORT TASKCHAMPION_PORT=$TASK_PORT docker compose -p $PROJECT -f docker-compose.yml -f docker-compose.personal.yml down -v --rmi local && rm -rf $WIKI_DIR $TMP_CFG $TMP_PROFILE"
  fi
}
trap teardown EXIT

echo "==> Building and starting disposable stack '$PROJECT' (user='$PERSONAL_USER', container='$PERSONAL_CONTAINER')..."
if ! compose up -d --build egress-proxy taskchampion-sync orca-personal >/tmp/verify-request-domain-build.log 2>&1; then
  tail -n 40 /tmp/verify-request-domain-build.log >&2
  exit 1
fi

echo "==> Waiting for $PERSONAL_CONTAINER entrypoint to finish..."
for _ in $(seq 1 60); do
  docker logs "$PERSONAL_CONTAINER" 2>&1 | grep -q "supervisord started" && break
  sleep 2
done

PASS=0
FAIL=0
check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "PASS  $desc"; PASS=$((PASS + 1)); else echo "FAIL  $desc"; FAIL=$((FAIL + 1)); fi
}
P() { docker exec "$PERSONAL_CONTAINER" "$@"; }
code() { P curl -s --max-time 15 -o /dev/null -w '%{http_code}' "$@" 2>/dev/null; }
is_code() { [[ "$(code "$2")" == "$1" ]]; }
# code_is <expected> <curl args...> — like is_code but forwards ALL curl args
code_is() { local expected="$1"; shift; [[ "$(code "$@")" == "$expected" ]]; }

echo ""
echo "--- Scoped itsaplan proxy (egress-proxy:3000) ---"
check "request-domain is on PATH in $PERSONAL_CONTAINER" P bash -lc 'command -v request-domain'
check "egress-proxy:3000 listens (healthcheck)" bash -c "docker exec '$PROXY_CONTAINER' nc -z 127.0.0.1 3000"
check "itsaplan proxy denies POST /mcp (403)" code_is 403 -X POST -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' http://egress-proxy:3000/mcp
check "itsaplan proxy denies GET /docs (403)" is_code 403 http://egress-proxy:3000/docs
check "itsaplan proxy denies GET /issues/1 (403)" is_code 403 http://egress-proxy:3000/issues/1
check "itsaplan proxy denies PATCH /issues/1 (403)" code_is 403 -X PATCH -d '{}' http://egress-proxy:3000/issues/1
check "itsaplan proxy denies DELETE /issues/1/comments (403)" code_is 403 -X DELETE http://egress-proxy:3000/issues/1/comments
check "itsaplan proxy denies GET / (403)" is_code 403 http://egress-proxy:3000/
check "$PERSONAL_CONTAINER is on personal_internal only (no personal_external)" \
  bash -c "nets=\$(docker inspect -f '{{range \$k, \$v := .NetworkSettings.Networks}}{{\$k}} {{end}}' '$PERSONAL_CONTAINER'); [[ \$nets == *personal_internal* && \$nets != *personal_external* ]]"
check "egress-proxy stays in NO_PROXY (Squid bypass for :3000 calls)" \
  bash -c "docker exec '$PERSONAL_CONTAINER' printenv NO_PROXY | grep -q egress-proxy"

echo ""
echo "--- request-domain input validation inside the container ---"
check "rejects raw IP '1.2.3.4' (non-zero, no API call)" \
  bash -c "! docker exec '$PERSONAL_CONTAINER' request-domain 1.2.3.4 --reason 'x'"
check "rejects 'localhost' (non-zero, no API call)" \
  bash -c "! docker exec '$PERSONAL_CONTAINER' request-domain localhost --reason 'x'"
check "fails fast when ITSAPLAN_API_KEY is unset" \
  bash -c "docker exec '$PERSONAL_CONTAINER' env -u ITSAPLAN_API_KEY request-domain example.org --reason 'x' 2>&1 | grep -q ITSAPLAN_API_KEY"

HOST_ITSAPLAN_OK=0
if curl -sf --max-time 3 http://127.0.0.1:3000/ >/dev/null 2>&1; then
  HOST_ITSAPLAN_OK=1
fi
if [[ -z "$ITSAPLAN_API_KEY" || "$HOST_ITSAPLAN_OK" == "0" ]]; then
  echo ""
  echo "WARN  itsaplan key or host itsaplan API (:3000) unavailable; skipping live proxy + create/dedupe checks"
else
  echo ""
  echo "--- Live proxy + create/dedupe against local itsaplan (project $ITSAPLAN_PROJECT) ---"
  # The key is expanded inside the container (sh -c in single quotes), never on
  # the host command line or in any output.
  proxy_project_ok() {
    local c
    c="$(docker exec "$PERSONAL_CONTAINER" sh -c \
      'curl -s --max-time 15 -o /dev/null -w "%{http_code}" -H "x-api-key: $ITSAPLAN_API_KEY" "http://egress-proxy:3000/projects/'"$ITSAPLAN_PROJECT"'"')"
    [[ "$c" == "200" ]]
  }
  check "GET /projects/$ITSAPLAN_PROJECT via egress-proxy:3000 (200)" proxy_project_ok
  check "GET /projects/$ITSAPLAN_PROJECT without a key is rejected (401)" \
    is_code 401 "http://egress-proxy:3000/projects/$ITSAPLAN_PROJECT"

  # REAL create + dedupe (AC3): leaves the ticket in place for the user to
  # approve or cancel with scripts/approve-domain-ticket.sh.
  first_key="$(P request-domain www.example.com --reason "Fetch test page" --temp 2>/dev/null || true)"
  if [[ "$first_key" =~ ^${ITSAPLAN_PROJECT}-[0-9]+$ ]]; then
    check "request-domain created/filed ticket and printed its key" true
    echo "      ticket: $first_key"
  else
    check "request-domain created/filed ticket and printed its key" false
    echo "      unexpected output: '$first_key'"
  fi
  second_key="$(P request-domain www.example.com --reason "Fetch test page" --temp 2>/dev/null || true)"
  if [[ "$second_key" == "$first_key" && -n "$first_key" ]]; then
    check "second run returned the existing ticket key (dedupe, no duplicate)" true
  else
    check "second run returned the existing ticket key (dedupe, no duplicate)" false
    echo "      first='$first_key' second='$second_key'"
  fi
fi

echo ""
echo "passed=$PASS failed=$FAIL"
if [[ -n "${first_key:-}" ]]; then
  echo ""
  echo "NOTE: ticket(s) left in place for you to approve or cancel:"
  echo "  approve:  ./scripts/approve-domain-ticket.sh ${first_key} --temp"
  echo "  cancel:   resolve the ticket in itsaplan (itsaplan project $ITSAPLAN_PROJECT)"
fi
[[ "$FAIL" -eq 0 ]]