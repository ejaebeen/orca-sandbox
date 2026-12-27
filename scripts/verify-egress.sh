#!/usr/bin/env bash
# Live end-to-end verification of the orca-personal egress lockdown (ORCASBX-2 acceptance criteria).
#
# Spins up egress-proxy + taskchampion-sync + orca-personal in a DISPOSABLE compose project,
# runs the checks, and tears everything down (containers, volumes, images) on exit.
#
# Usage: ./scripts/verify-egress.sh [--keep]
#   --keep   leave the stack running after checks (for debugging)
#
# Notes:
# - Container names are fixed (orca-personal, orca-egress-proxy, orca-taskchampion-sync), so this
#   refuses to run if those names are already in use. It never touches orca-sandbox.
# - Requires host Ollama on :11434 for the Ollama checks (skipped with a warning if absent).
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

PROJECT="${VERIFY_PROJECT:-orca-personal-verify}"
KEEP=0
[[ "${1:-}" == "--keep" ]] && KEEP=1

for name in orca-personal orca-egress-proxy orca-taskchampion-sync; do
  if docker inspect "$name" >/dev/null 2>&1; then
    echo "Error: container '$name' already exists; stop that stack first (this script will not remove it)." >&2
    exit 2
  fi
done

WIKI_DIR="$(mktemp -d)"
git -C "$WIKI_DIR" init -q
BACKUP_DIR="$(mktemp -d)"
for f in allowed-domains.txt temp-domains.txt; do
  [[ -f "config/$f" ]] && cp -p "config/$f" "$BACKUP_DIR/$f"
done

compose() {
  BIND_HOST=127.0.0.1 JL_WIKI_PATH="$WIKI_DIR" \
    docker compose -p "$PROJECT" -f docker-compose.yml -f docker-compose.personal.yml "$@"
}

teardown() {
  rm -f config/allowed-domains.txt config/temp-domains.txt
  for f in allowed-domains.txt temp-domains.txt; do
    [[ -f "$BACKUP_DIR/$f" ]] && cp -p "$BACKUP_DIR/$f" "config/$f"
  done
  rm -rf "$BACKUP_DIR"
  if [[ "$KEEP" == "0" ]]; then
    compose down -v --rmi local >/dev/null 2>&1 || true
    rm -rf "$WIKI_DIR"
  else
    echo "Stack left running (project '$PROJECT'). Tear down with: docker compose -p $PROJECT -f docker-compose.yml -f docker-compose.personal.yml down -v --rmi local"
  fi
}
trap teardown EXIT

rm -f config/allowed-domains.txt config/temp-domains.txt

echo "==> Building and starting disposable stack '$PROJECT'..."
if ! compose up -d --build egress-proxy taskchampion-sync orca-personal >/tmp/verify-egress-build.log 2>&1; then
  tail -n 30 /tmp/verify-egress-build.log >&2
  exit 1
fi

echo "==> Waiting for orca-personal entrypoint to finish..."
for _ in $(seq 1 60); do
  docker logs orca-personal 2>&1 | grep -q "supervisord started" && break
  sleep 2
done

PASS=0
FAIL=0
check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "PASS  $desc"; PASS=$((PASS + 1)); else echo "FAIL  $desc"; FAIL=$((FAIL + 1)); fi
}
P() { docker exec orca-personal "$@"; }
code() { P curl -s --max-time 15 -o /dev/null -w '%{http_code}' "$@" 2>/dev/null; }
connect_denied() { local out; out="$(P curl -sS --max-time 15 -o /dev/null "$1" 2>&1)"; grep -q "response 403" <<<"$out"; }
reachable() { local c; c="$(code "$1")"; [[ "$c" != "000" && "$c" != "403" ]]; }
is_code() { [[ "$(code "$2")" == "$1" ]]; }

echo ""
echo "--- AC1: direct (non-proxy) egress fails ---"
check "no default route in orca-personal" bash -c "! docker exec orca-personal awk 'NR>1 && \$2==\"00000000\"' /proc/net/route | grep -q ."
check "curl --noproxy '*' https://example.com fails" bash -c "! docker exec orca-personal curl -s --max-time 5 --noproxy '*' https://example.com"
check "curl --noproxy '*' https://1.1.1.1 fails" bash -c "! docker exec orca-personal curl -s --max-time 5 --noproxy '*' https://1.1.1.1"

echo ""
echo "--- AC2: unapproved destinations get 403 and show in 'blocked' ---"
check "http://example.com -> 403" is_code 403 http://example.com
check "https://example.com -> CONNECT 403" connect_denied https://example.com
check "https://1.1.1.1 (raw IP) -> CONNECT 403" connect_denied https://1.1.1.1
blocked_out="$(./scripts/allow-domain.sh blocked 50 2>&1)"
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
  check "Ollama /api/tags via egress-proxy:11434" bash -c "docker exec orca-personal curl -sf --max-time 10 http://egress-proxy:11434/api/tags | grep -q models"
  check "Ollama /v1/models via egress-proxy:11434" bash -c "docker exec orca-personal curl -sf --max-time 10 http://egress-proxy:11434/v1/models | grep -q data"
  check "Ollama /api/pull blocked (403)" bash -c "[ \"\$(docker exec orca-personal curl -s -o /dev/null -w '%{http_code}' -X POST -d '{\"model\":\"x\"}' http://egress-proxy:11434/api/pull)\" = 403 ]"
  check "Ollama /api/push blocked (403)" bash -c "[ \"\$(docker exec orca-personal curl -s -o /dev/null -w '%{http_code}' -X POST -d '{\"model\":\"x\"}' http://egress-proxy:11434/api/push)\" = 403 ]"
  check "Ollama /api/create blocked (403)" bash -c "[ \"\$(docker exec orca-personal curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' http://egress-proxy:11434/api/create)\" = 403 ]"
  check "Ollama /api/delete blocked (403)" bash -c "[ \"\$(docker exec orca-personal curl -s -o /dev/null -w '%{http_code}' -X DELETE -d '{}' http://egress-proxy:11434/api/delete)\" = 403 ]"
  check "OpenCode discovered host Ollama models" bash -c "docker exec orca-personal grep -q egress-proxy:11434 /home/sandbox/.config/opencode/opencode.json"
else
  echo "WARN  host Ollama not reachable on 127.0.0.1:11434; skipping Ollama checks"
fi
check "taskchampion-sync:8080 (internal)" bash -c "[ \"\$(docker exec orca-personal curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://taskchampion-sync:8080)\" != 000 ]"
check "127.0.0.1:8080 TaskChampion (host-forwarded)" bash -c "[ \"\$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080)\" != 000 ]"
check "127.0.0.1:6081 noVNC (host-forwarded)" bash -c "[ \"\$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:6081/vnc.html)\" = 200 ]"
check "127.0.0.1:6770 Orca serve (host-forwarded)" nc -z 127.0.0.1 6770
check "Orca serve started offline" bash -c "for i in \$(seq 1 30); do docker exec orca-personal grep -q 'Orca server ready' /tmp/orca-serve.out.log && exit 0; sleep 2; done; exit 1"

echo ""
echo "--- AC4: live allowlist reload without restarting orca-personal ---"
started_before="$(docker inspect -f '{{.State.StartedAt}}' orca-personal)"
./scripts/allow-domain.sh add example.com >/dev/null 2>&1
check "after 'add example.com' -> https://example.com 200" is_code 200 https://example.com
./scripts/allow-domain.sh remove example.com >/dev/null 2>&1
check "after 'remove example.com' -> CONNECT 403" connect_denied https://example.com
./scripts/allow-domain.sh temp example.com >/dev/null 2>&1
check "after 'temp example.com' -> https://example.com 200" is_code 200 https://example.com
./scripts/allow-domain.sh clear-temp >/dev/null 2>&1
check "after 'clear-temp' -> CONNECT 403" connect_denied https://example.com
check "orca-personal was not restarted" bash -c "[ \"\$(docker inspect -f '{{.State.StartedAt}}' orca-personal)\" = '$started_before' ]"

echo ""
echo "--- Hardening ---"
./scripts/allow-domain.sh temp localtest.me >/dev/null 2>&1
check "allowlisted name resolving to 127.0.0.1 still denied (SSRF)" is_code 403 http://localtest.me
./scripts/allow-domain.sh clear-temp >/dev/null 2>&1
check "allowlist mount is read-only in egress-proxy" bash -c "! docker exec orca-egress-proxy touch /etc/squid/config/.rw-test"
check "allowlist config not mounted in orca-personal" bash -c "! docker exec orca-personal test -e /etc/squid/config/base-domains.txt"

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
