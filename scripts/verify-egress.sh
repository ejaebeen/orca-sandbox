#!/usr/bin/env bash
# Live end-to-end verification of the orca-personal profile and egress lockdown (ORCASBX-2 / ORCASBX-3 / ORCASBX-4 / ORCASBX-8).
#
# Spins up egress-proxy + taskchampion-sync + orca-personal in a DISPOSABLE compose project
# with non-colliding container names, host ports, and temporary config/wiki directories,
# runs all checks, and tears everything down (containers, volumes, local images) on exit.
#
# Usage: ./scripts/verify-egress.sh [--keep]
#   --keep   leave the disposable stack running after checks (for debugging)
#
# Environment overrides:
#   PERSONAL_USER              Container Linux user & hostname (default: jl-personal)
#   VERIFY_PROJECT             Compose project name (default: orca-personal-verify)
#   VERIFY_PERSONAL_CONTAINER  Override personal container name
#   VERIFY_PROXY_CONTAINER     Override egress-proxy container name
#   VERIFY_TASK_CONTAINER      Override taskchampion-sync container name
#   VERIFY_NOVNC_PORT          Host port for noVNC (default: 16081)
#   VERIFY_ORCA_SERVE_PORT     Host port for Orca serve (default: 16770)
#   VERIFY_TASKCHAMPION_PORT   Host port for TaskChampion sync (default: 18080)
#
# Notes:
# - Uses non-colliding names, ports, and a temp config copy so it can run safely alongside
#   live running orca-sandbox / orca-personal / jl-personal stacks without disturbing them.
# - Requires host Ollama on :11434 for the Ollama checks (skipped with a warning if absent).
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

PERSONAL_USER="${PERSONAL_USER:-jl-personal}"
PROJECT="${VERIFY_PROJECT:-orca-personal-verify}"
PERSONAL_CONTAINER="${VERIFY_PERSONAL_CONTAINER:-${PROJECT}-${PERSONAL_USER}}"
PROXY_CONTAINER="${VERIFY_PROXY_CONTAINER:-${PROJECT}-egress-proxy}"
TASK_CONTAINER="${VERIFY_TASK_CONTAINER:-${PROJECT}-taskchampion-sync}"
NOVNC_PORT="${VERIFY_NOVNC_PORT:-16081}"
ORCA_PORT="${VERIFY_ORCA_SERVE_PORT:-16770}"
TASK_PORT="${VERIFY_TASKCHAMPION_PORT:-18080}"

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

# ORCASBX-3: the plain `task sync` regression check needs sync.server.* in .taskrc, which the
# entrypoint only writes when TASKCHAMPION_CLIENT_ID and TASKCHAMPION_ENCRYPTION_SECRET are set.
# Generate throwaway values (UUID-shaped client id + 64-hex-char secret, matching the host .env
# formats) so the check is hermetic. Real host .env secrets are NEVER injected into the
# disposable stack (it runs its own ephemeral taskchampion volume); shell-env overrides are
# honored only when explicitly set by the caller.
if [[ -z "${TASKCHAMPION_CLIENT_ID:-}" ]]; then
  _h="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  TASKCHAMPION_CLIENT_ID="${_h:0:8}-${_h:8:4}-4${_h:13:3}-a${_h:17:3}-${_h:20:12}"
fi
if [[ -z "${TASKCHAMPION_ENCRYPTION_SECRET:-}" ]]; then
  TASKCHAMPION_ENCRYPTION_SECRET="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
fi
export TASKCHAMPION_CLIENT_ID TASKCHAMPION_ENCRYPTION_SECRET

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
    docker compose -p "$PROJECT" -f docker-compose.yml -f docker-compose.personal.yml "$@"
}

allow_domain() {
  EGRESS_CONFIG_DIR="$TMP_CFG" EGRESS_PROXY_CONTAINER="$PROXY_CONTAINER" \
    ./scripts/allow-domain.sh "$@"
}

teardown() {
  if [[ "$KEEP" == "0" ]]; then
    compose down -v --rmi local >/dev/null 2>&1 || true
    rm -rf "$WIKI_DIR" "$TMP_CFG"
  else
    echo "Stack left running (project '$PROJECT', user '$PERSONAL_USER', config '$TMP_CFG')."
    echo "Tear down with: PERSONAL_USER=$PERSONAL_USER PERSONAL_CONTAINER_NAME=$PERSONAL_CONTAINER EGRESS_PROXY_CONTAINER=$PROXY_CONTAINER TASKCHAMPION_CONTAINER=$TASK_CONTAINER EGRESS_CONFIG_DIR=$TMP_CFG PERSONAL_NOVNC_PORT=$NOVNC_PORT PERSONAL_ORCA_SERVE_PORT=$ORCA_PORT TASKCHAMPION_PORT=$TASK_PORT docker compose -p $PROJECT -f docker-compose.yml -f docker-compose.personal.yml down -v --rmi local && rm -rf $WIKI_DIR $TMP_CFG"
  fi
}
trap teardown EXIT

echo "==> Building and starting disposable stack '$PROJECT' (user='$PERSONAL_USER', container='$PERSONAL_CONTAINER')..."
if ! compose up -d --build egress-proxy taskchampion-sync orca-personal >/tmp/verify-egress-build.log 2>&1; then
  tail -n 40 /tmp/verify-egress-build.log >&2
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
connect_denied() { local out; out="$(P curl -sS --max-time 15 -o /dev/null "$1" 2>&1)"; grep -q "response 403" <<<"$out"; }
reachable() { local c; c="$(code "$1")"; [[ "$c" != "000" && "$c" != "403" ]]; }
is_code() { [[ "$(code "$2")" == "$1" ]]; }

echo ""
echo "--- User & Runtime Identity ($PERSONAL_USER) ---"
check "whoami == $PERSONAL_USER" bash -c "[ \"\$(docker exec '$PERSONAL_CONTAINER' whoami)\" = '$PERSONAL_USER' ]"
check "id -u == 1000" bash -c "[ \"\$(docker exec '$PERSONAL_CONTAINER' id -u)\" = 1000 ]"
check "\$HOME == /home/$PERSONAL_USER" bash -c "[ \"\$(docker exec '$PERSONAL_CONTAINER' printenv HOME)\" = '/home/$PERSONAL_USER' ]"
check "jl-wiki mounted and readable via git" P git -C "/home/${PERSONAL_USER}/jl-wiki" status
check "opencode binary on PATH" P bash -lc 'command -v opencode'
check "agy binary on PATH" P bash -lc 'command -v agy'
check "task binary on PATH" P bash -lc 'command -v task'
if [[ "$PERSONAL_USER" != "sandbox" ]]; then
  check "zero /home/sandbox in supervisord.conf" bash -c "! docker exec '$PERSONAL_CONTAINER' grep -q '/home/sandbox' /opt/sandbox/supervisord.conf"
  check "zero /home/sandbox in entrypoint.sh" bash -c "! docker exec '$PERSONAL_CONTAINER' grep -q '/home/sandbox' /opt/sandbox/entrypoint.sh"
  check "zero /home/sandbox in .taskrc" bash -c "! docker exec '$PERSONAL_CONTAINER' grep -q '/home/sandbox' '/home/${PERSONAL_USER}/.taskrc'"
fi

echo ""
echo "--- AC1: direct (non-proxy) egress fails ---"
check "no default route in $PERSONAL_CONTAINER" bash -c "! docker exec '$PERSONAL_CONTAINER' awk 'NR>1 && \$2==\"00000000\"' /proc/net/route | grep -q ."
check "curl --noproxy '*' https://example.com fails" bash -c "! docker exec '$PERSONAL_CONTAINER' curl -s --max-time 5 --noproxy '*' https://example.com"
check "curl --noproxy '*' https://1.1.1.1 fails" bash -c "! docker exec '$PERSONAL_CONTAINER' curl -s --max-time 5 --noproxy '*' https://1.1.1.1"

echo ""
echo "--- AC2: unapproved destinations get 403 and show in 'blocked' ---"
check "http://example.com -> 403" is_code 403 http://example.com
check "https://example.com -> CONNECT 403" connect_denied https://example.com
check "https://1.1.1.1 (raw IP) -> CONNECT 403" connect_denied https://1.1.1.1
blocked_out="$(allow_domain blocked 50 2>&1)"
check "'allow-domain.sh blocked' lists example.com" grep -q "example.com" <<<"$blocked_out"
check "'allow-domain.sh blocked' lists 1.1.1.1" grep -q "1.1.1.1" <<<"$blocked_out"

echo ""
echo "--- AC3: baseline services reachable ---"
check "api.telegram.org via proxy" reachable https://api.telegram.org
for h in accounts.google.com oauth2.googleapis.com www.googleapis.com antigravity.google \
         cloudcode-pa.googleapis.com daily-cloudcode-pa.googleapis.com \
         gmail.googleapis.com calendar-json.googleapis.com; do
  check "$h via proxy" reachable "https://$h"
done
if curl -sf --max-time 3 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then
  check "Ollama /api/tags via egress-proxy:11434" bash -c "docker exec '$PERSONAL_CONTAINER' curl -sf --max-time 10 http://egress-proxy:11434/api/tags | grep -q models"
  check "Ollama /v1/models via egress-proxy:11434" bash -c "docker exec '$PERSONAL_CONTAINER' curl -sf --max-time 10 http://egress-proxy:11434/v1/models | grep -q data"
  check "Ollama /api/pull blocked (403)" bash -c "[ \"\$(docker exec '$PERSONAL_CONTAINER' curl -s -o /dev/null -w '%{http_code}' -X POST -d '{\"model\":\"x\"}' http://egress-proxy:11434/api/pull)\" = 403 ]"
  check "Ollama /api/push blocked (403)" bash -c "[ \"\$(docker exec '$PERSONAL_CONTAINER' curl -s -o /dev/null -w '%{http_code}' -X POST -d '{\"model\":\"x\"}' http://egress-proxy:11434/api/push)\" = 403 ]"
  check "Ollama /api/create blocked (403)" bash -c "[ \"\$(docker exec '$PERSONAL_CONTAINER' curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' http://egress-proxy:11434/api/create)\" = 403 ]"
  check "Ollama /api/delete blocked (403)" bash -c "[ \"\$(docker exec '$PERSONAL_CONTAINER' curl -s -o /dev/null -w '%{http_code}' -X DELETE -d '{}' http://egress-proxy:11434/api/delete)\" = 403 ]"
  check "OpenCode discovered host Ollama models" bash -c "docker exec '$PERSONAL_CONTAINER' grep -q egress-proxy:11434 '/home/${PERSONAL_USER}/.config/opencode/opencode.json'"
else
  echo "WARN  host Ollama not reachable on 127.0.0.1:11434; skipping Ollama checks"
fi
check "taskchampion-sync:8080 (internal)" bash -c "[ \"\$(docker exec '$PERSONAL_CONTAINER' curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://taskchampion-sync:8080)\" != 000 ]"
check "127.0.0.1:${TASK_PORT} TaskChampion (host-forwarded)" bash -c "[ \"\$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:${TASK_PORT})\" != 000 ]"
check "127.0.0.1:${NOVNC_PORT} noVNC (host-forwarded)" bash -c "[ \"\$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:${NOVNC_PORT}/vnc.html)\" = 200 ]"
check "127.0.0.1:${ORCA_PORT} Orca serve (host-forwarded)" nc -z 127.0.0.1 "$ORCA_PORT"
check "Orca serve started offline" bash -c "for i in \$(seq 1 30); do docker exec '$PERSONAL_CONTAINER' grep -q 'Orca server ready' /tmp/orca-serve.out.log && exit 0; sleep 2; done; exit 1"

echo ""
echo "--- AC4: live allowlist reload without restarting $PERSONAL_CONTAINER ---"
started_before="$(docker inspect -f '{{.State.StartedAt}}' "$PERSONAL_CONTAINER")"
allow_domain add example.com >/dev/null 2>&1
check "after 'add example.com' -> https://example.com 200" is_code 200 https://example.com
allow_domain remove example.com >/dev/null 2>&1
check "after 'remove example.com' -> CONNECT 403" connect_denied https://example.com
allow_domain temp example.com >/dev/null 2>&1
check "after 'temp example.com' -> https://example.com 200" is_code 200 https://example.com
allow_domain clear-temp >/dev/null 2>&1
check "after 'clear-temp' -> CONNECT 403" connect_denied https://example.com
check "$PERSONAL_CONTAINER was not restarted" bash -c "[ \"\$(docker inspect -f '{{.State.StartedAt}}' '$PERSONAL_CONTAINER')\" = '$started_before' ]"

echo ""
echo "--- ORCASBX-3: task sync proxy bypass ---"
# Taskwarrior's Rust sync client (ureq) ignores NO_PROXY, so with HTTP_PROXY set it would route
# taskchampion-sync through Squid (TCP_DENIED/403). The entrypoint installs a proxy-stripping
# wrapper at $HOME/.local/bin/task; verify it wins over /usr/local/bin/task in every shell type,
# that a plain `task sync` succeeds while the proxy env remains set (no manual unsetting), and
# that Squid logged zero denials for taskchampion-sync.
check "HTTP_PROXY still set in container env" P bash -c '[ "$HTTP_PROXY" = "http://egress-proxy:3128" ]'
check "task resolves to wrapper in login shell" P bash -lc "[ \"\$(command -v task)\" = '/home/${PERSONAL_USER}/.local/bin/task' ]"
check "task resolves to wrapper in non-login shell" P bash -c "[ \"\$(command -v task)\" = '/home/${PERSONAL_USER}/.local/bin/task' ]"
check "plain task sync succeeds with proxies set" P bash -lc 'task rc.confirmation=no sync'
check "Squid access.log present in $PROXY_CONTAINER" docker exec "$PROXY_CONTAINER" test -f /var/log/squid/access.log
squid_task_denials="$(docker exec "$PROXY_CONTAINER" sh -c 'grep -E "TCP_DENIED/403" /var/log/squid/access.log 2>/dev/null | grep -c "taskchampion-sync" || true')"
[[ "$squid_task_denials" =~ ^[0-9]+$ ]] || squid_task_denials="n/a"
check "zero Squid TCP_DENIED/403 for taskchampion-sync (found: ${squid_task_denials})" test "$squid_task_denials" = "0"

echo ""
echo "--- ORCASBX-8: workspace-mcp httplib2 proxy support ---"
check "workspace-mcp httplib2.socks is not None" \
  P /opt/uv-tools/workspace-mcp/bin/python -c 'import httplib2; assert httplib2.socks is not None'
check "workspace-mcp httplib2 reaches allowlisted Google discovery endpoint (200)" \
  P /opt/uv-tools/workspace-mcp/bin/python -c 'import httplib2; r, _ = httplib2.Http(timeout=15).request("https://www.googleapis.com/discovery/v1/apis/oauth2/v2/rest"); assert r.status == 200, r.status'
denied_before="$(docker exec "$PROXY_CONTAINER" sh -c 'grep -E "TCP_DENIED/403" /var/log/squid/access.log 2>/dev/null | grep -c "example\.com:443" || true')"
[[ "$denied_before" =~ ^[0-9]+$ ]] || denied_before=0
check "workspace-mcp httplib2 https://example.com rejected by Squid (403)" \
  P /opt/uv-tools/workspace-mcp/bin/python -c 'import sys, httplib2
try:
    r, _ = httplib2.Http(timeout=15).request("https://example.com")
except httplib2.socks.ProxyError as e:
    sys.exit(0 if "403" in str(e) else 1)
sys.exit(0 if r.status == 403 else 1)'
denied_after="$(docker exec "$PROXY_CONTAINER" sh -c 'grep -E "TCP_DENIED/403" /var/log/squid/access.log 2>/dev/null | grep -c "example\.com:443" || true')"
[[ "$denied_after" =~ ^[0-9]+$ ]] || denied_after=0
check "Squid logged TCP_DENIED/403 for workspace-mcp httplib2 example.com (${denied_before} -> ${denied_after})" \
  test "$denied_after" -gt "$denied_before"

echo ""
echo "--- Hardening ---"
allow_domain temp localtest.me >/dev/null 2>&1
check "allowlisted name resolving to 127.0.0.1 still denied (SSRF)" is_code 403 http://localtest.me
allow_domain clear-temp >/dev/null 2>&1
check "allowlist mount is read-only in $PROXY_CONTAINER" bash -c "! docker exec '$PROXY_CONTAINER' touch /etc/squid/config/.rw-test"
check "allowlist config not mounted in $PERSONAL_CONTAINER" bash -c "! docker exec '$PERSONAL_CONTAINER' test -e /etc/squid/config/base-domains.txt"

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
