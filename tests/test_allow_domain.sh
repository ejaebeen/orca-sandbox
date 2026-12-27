#!/usr/bin/env bash
# Hermetic unit tests for scripts/allow-domain.sh (no Docker required).
# Usage: ./tests/test_allow_domain.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/allow-domain.sh"

TMP_CFG="$(mktemp -d)"
trap 'rm -rf "$TMP_CFG"' EXIT
cp "$REPO_ROOT/config/base-domains.txt" "$TMP_CFG/"

export EGRESS_CONFIG_DIR="$TMP_CFG"
# Point at a container that never exists so reloads are skipped without touching Docker
export EGRESS_PROXY_CONTAINER="allow-domain-unit-test-nonexistent"

PASS=0
FAIL=0
ok()   { echo "ok   - $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL - $1"; FAIL=$((FAIL + 1)); }

run() { "$SCRIPT" "$@" >/dev/null 2>&1; }
has() { grep -Fxq "$2" "$TMP_CFG/$1" 2>/dev/null; }

# --- Invalid domains are rejected (and nothing is written) ---
for bad in \
  "https://example.com" "example.com/path" "example.com:443" \
  "1.2.3.4" "127.0.0.1" "[::1]" "::1" \
  ".com" "com" "localhost" "*.example.com" "example.*" \
  "bad domain.com" "-bad.com" "bad-.com" "example.com." "a..b.com" \
  "under_score.com" "example.c" "example.123" ""; do
  if run add "$bad"; then fail "rejects invalid domain '$bad'"; else ok "rejects invalid domain '$bad'"; fi
done
if [[ -s "$TMP_CFG/allowed-domains.txt" ]] && grep -Ev '^#' "$TMP_CFG/allowed-domains.txt" | grep -q .; then
  fail "no entries written after invalid input"
else
  ok "no entries written after invalid input"
fi

# --- add: normalizes case, dedupes, skips baseline ---
run add EXAMPLE.COM && has allowed-domains.txt example.com && ok "add normalizes case" || fail "add normalizes case"
run add example.com
[[ "$(grep -cFx example.com "$TMP_CFG/allowed-domains.txt")" == "1" ]] && ok "add is idempotent" || fail "add is idempotent"
run add api.telegram.org
has allowed-domains.txt api.telegram.org && fail "add skips baseline domain" || ok "add skips baseline domain"

# --- temp: supports leading-dot subdomain wildcard ---
run temp .Sub.Example.Org && has temp-domains.txt .sub.example.org && ok "temp accepts .wildcard" || fail "temp accepts .wildcard"
has allowed-domains.txt .sub.example.org && fail "temp does not write persistent list" || ok "temp does not write persistent list"

# --- list shows all tiers ---
out="$("$SCRIPT" list 2>&1)"
for want in api.telegram.org example.com .sub.example.org; do
  grep -q -- "$want" <<<"$out" && ok "list shows $want" || fail "list shows $want"
done

# --- remove: persistent + temp, refuses baseline, tolerates unknown ---
run remove example.com && ! has allowed-domains.txt example.com && ok "remove deletes persistent entry" || fail "remove deletes persistent entry"
run remove .sub.example.org && ! has temp-domains.txt .sub.example.org && ok "remove deletes temp entry" || fail "remove deletes temp entry"
run remove api.telegram.org && fail "remove refuses baseline domain" || ok "remove refuses baseline domain"
run remove not-present.example.net && ok "remove tolerates unknown domain" || fail "remove tolerates unknown domain"

# --- clear-temp empties temp list only ---
run add keep.example.com
run temp drop.example.com
run clear-temp
has temp-domains.txt drop.example.com && fail "clear-temp empties temp list" || ok "clear-temp empties temp list"
has allowed-domains.txt keep.example.com && ok "clear-temp keeps persistent list" || fail "clear-temp keeps persistent list"

# --- argument validation ---
run add && fail "add requires a domain" || ok "add requires a domain"
run add a.com b.com && fail "add rejects extra args" || ok "add rejects extra args"
run blocked 5 6 && fail "blocked rejects extra args" || ok "blocked rejects extra args"
run blocked abc && fail "blocked rejects non-numeric limit" || ok "blocked rejects non-numeric limit"
run bogus && fail "unknown command fails" || ok "unknown command fails"

# --- no stray temp files left in config dir ---
if compgen -G "$TMP_CFG/.allowlist.tmp.*" >/dev/null; then fail "no leftover temp files"; else ok "no leftover temp files"; fi

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
