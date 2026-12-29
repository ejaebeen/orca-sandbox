#!/usr/bin/env bash
# Hermetic unit tests for scripts/request-domain and scripts/approve-domain-ticket.sh
# (ORCASBX-5). No Docker and no live itsaplan required: tests/fake-itsaplan.py
# implements just the REST routes the two scripts use, with in-memory state and a
# request log, so we can assert both the happy paths (create + dedupe + approve)
# and the guarantees (invalid input / missing key never reach the API).
# Usage: ./tests/test_request_domain.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO_ROOT/scripts/request-domain"
APPROVE="$REPO_ROOT/scripts/approve-domain-ticket.sh"
FAKE="$REPO_ROOT/tests/fake-itsaplan.py"

TMP="$(mktemp -d)"
trap 'kill $FAKE_PID 2>/dev/null || true; wait $FAKE_PID 2>/dev/null || true; rm -rf "$TMP"' EXIT

PORT_FILE="$TMP/port"
REQ_LOG="$TMP/requests.log"
ISSUES_FILE="$TMP/issues.jsonl"

python3 "$FAKE" --port-file "$PORT_FILE" --request-log "$REQ_LOG" --issues-file "$ISSUES_FILE" &
FAKE_PID=$!

# Wait for the fake server to bind and publish its port
PORT=""
for _ in $(seq 1 100); do
  if [[ -s "$PORT_FILE" ]]; then
    PORT="$(cat "$PORT_FILE")"
    [[ -n "$PORT" ]] && break
  fi
  sleep 0.1
done
if [[ -z "$PORT" ]]; then
  echo "FAIL - fake itsaplan server did not start"
  exit 1
fi

export ITSAPLAN_API_URL="http://127.0.0.1:${PORT}"
export ITSAPLAN_API_KEY="test-key"
export ITSAPLAN_EGRESS_PROJECT="ORCASBX"

PASS=0
FAIL=0
ok()   { echo "ok   - $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL - $1"; FAIL=$((FAIL + 1)); }

# request-domain <domain> [args...] with stdout+stderr captured into OUT
cli() { OUT="$("$CLI" "$@" 2>&1)"; CLI_RC=$?; }
cli_out() { OUT="$("$CLI" "$@" 2>/dev/null)"; CLI_RC=$?; }

log_count() { local n; n="$(grep -c "^$1 " "$REQ_LOG" 2>/dev/null)"; printf '%s' "${n:-0}"; }
total_count() { if [[ -f "$REQ_LOG" ]]; then wc -l < "$REQ_LOG" | tr -d '[:space:]'; else echo 0; fi; }
last_issue() { tail -n 1 "$ISSUES_FILE" 2>/dev/null; }

# --- 1. Invalid input is rejected BEFORE any API call (request log stays empty) ---
for bad in \
  "https://example.com" "example.com/path" "example.com:443" \
  "1.2.3.4" "127.0.0.1" "[::1]" "::1" \
  ".com" "com" "localhost" "*.example.com" "example.*" \
  "bad domain.com" "-bad.com" "bad-.com" "example.com." "a..b.com" \
  "under_score.com" "example.c" "example.123" $'example.com\n' ""; do
  before="$(total_count)"
  cli "$bad" --reason "test"
  after="$(total_count)"
  if [[ "$CLI_RC" -ne 0 && "$before" == "$after" ]]; then
    ok "rejects invalid domain '$bad' without an API call"
  else
    fail "rejects invalid domain '$bad' without an API call (rc=$CLI_RC, log $before->$after)"
  fi
done

# --- 2. Missing/empty --reason is rejected without an API call ---
before="$(total_count)"
cli "www.example.com"
after="$(total_count)"
[[ "$CLI_RC" -ne 0 && "$before" == "$after" ]] \
  && ok "rejects missing --reason without an API call" \
  || fail "rejects missing --reason without an API call (rc=$CLI_RC, log $before->$after)"

before="$(total_count)"
cli "www.example.com" --reason "   "
after="$(total_count)"
[[ "$CLI_RC" -ne 0 && "$before" == "$after" ]] \
  && ok "rejects whitespace-only --reason without an API call" \
  || fail "rejects whitespace-only --reason without an API call (rc=$CLI_RC, log $before->$after)"

# --- 3. Missing/empty API key fails fast without an API call ---
before="$(total_count)"
OUT="$(env -u ITSAPLAN_API_KEY "$CLI" "www.example.com" --reason "test" 2>&1)"; CLI_RC=$?
after="$(total_count)"
if [[ "$CLI_RC" -ne 0 && "$before" == "$after" && "$OUT" == *"ITSAPLAN_API_KEY"* ]]; then
  ok "fails fast when ITSAPLAN_API_KEY is unset (no API call)"
else
  fail "fails fast when ITSAPLAN_API_KEY is unset (rc=$CLI_RC, log $before->$after)"
fi

before="$(total_count)"
OUT="$(ITSAPLAN_API_KEY= "$CLI" "www.example.com" --reason "test" 2>&1)"; CLI_RC=$?
after="$(total_count)"
if [[ "$CLI_RC" -ne 0 && "$before" == "$after" && "$OUT" == *"ITSAPLAN_API_KEY"* ]]; then
  ok "fails fast when ITSAPLAN_API_KEY is empty (no API call)"
else
  fail "fails fast when ITSAPLAN_API_KEY is empty (rc=$CLI_RC, log $before->$after)"
fi

# --- 4. Invalid project key and conflicting scope flags are rejected without an API call ---
before="$(total_count)"
OUT="$(ITSAPLAN_EGRESS_PROJECT="bogus_key" "$CLI" "www.example.com" --reason "test" 2>&1)"; CLI_RC=$?
after="$(total_count)"
[[ "$CLI_RC" -ne 0 && "$before" == "$after" ]] \
  && ok "rejects invalid ITSAPLAN_EGRESS_PROJECT without an API call" \
  || fail "rejects invalid ITSAPLAN_EGRESS_PROJECT without an API call (rc=$CLI_RC, log $before->$after)"

before="$(total_count)"
cli "www.example.com" --reason "test" --temp --permanent
after="$(total_count)"
[[ "$CLI_RC" -ne 0 && "$before" == "$after" ]] \
  && ok "rejects --temp together with --permanent without an API call" \
  || fail "rejects --temp together with --permanent without an API call (rc=$CLI_RC, log $before->$after)"

# --- 5. Create: valid request files a formatted ticket and prints its key ---
before="$(total_count)"
cli_out "www.example.com" --reason "Fetch test page" --temp --bot "test-bot"
created_key="$OUT"
if [[ "$CLI_RC" -eq 0 && "$created_key" == "ORCASBX-1" ]]; then
  ok "creates ticket and prints key on stdout"
else
  fail "creates ticket and prints key on stdout (rc=$CLI_RC, out='$created_key')"
fi
if [[ "$(log_count GET)" -ge 2 && "$(log_count POST)" == "1" ]]; then
  ok "create flow reads project + searches, then POSTs once"
else
  fail "create flow reads project + searches, then POSTs once (GET=$(log_count GET), POST=$(log_count POST))"
fi
last_title="$(last_issue | jq -r '.title')"
last_desc="$(last_issue | jq -r '.description')"
[[ "$last_title" == "Allow egress domain: www.example.com" ]] \
  && ok "ticket title is 'Allow egress domain: <domain>'" \
  || fail "ticket title is 'Allow egress domain: <domain>' (got '$last_title')"
if [[ "$last_desc" == *"test-bot"* && "$last_desc" == *"Fetch test page"* \
      && "$last_desc" == *"./scripts/allow-domain.sh temp www.example.com"* \
      && "$last_desc" == *"temporary"* && "$last_desc" == *"7 days"* ]]; then
  ok "ticket body records bot, reason, recommended scope (7 days), and exact Squid command"
else
  fail "ticket body records bot, reason, recommended scope (7 days), and exact Squid command"
fi
[[ "$(last_issue | jq -r '.columnId')" == "13" ]] \
  && ok "ticket is created in the Todo column (stateType unstarted, resolved at runtime)" \
  || fail "ticket is created in the Todo column (got columnId $(last_issue | jq -r '.columnId'))"
[[ "$(last_issue | jq -r '.typeId')" == "9" ]] \
  && ok "ticket uses the project's Task issue type (resolved at runtime)" \
  || fail "ticket uses the project's Task issue type (got typeId $(last_issue | jq -r '.typeId'))"

# --- 6. Dedupe: second run for the same open domain returns the existing key ---
before_posts="$(log_count POST)"
cli_out "www.example.com" --reason "Fetch test page" --temp --bot "test-bot"
dedup_key="$OUT"
if [[ "$CLI_RC" -eq 0 && "$dedup_key" == "ORCASBX-1" && "$(log_count POST)" == "$before_posts" ]]; then
  ok "second run returns existing open ticket key without creating a duplicate"
else
  fail "second run returns existing open ticket key without creating a duplicate (rc=$CLI_RC, out='$dedup_key', posts $before_posts->$(log_count POST))"
fi

# --- 7. Dedupe skips closed tickets: Done ticket does not suppress a new request ---
curl -s --max-time 5 -X PATCH -H "x-api-key: test-key" -H 'Content-Type: application/json' \
  -d '{"columnId":15}' "${ITSAPLAN_API_URL}/issues/1" >/dev/null
cli_out "www.example.com" --reason "Fetch test page" --temp --bot "test-bot"
reopen_key="$OUT"
if [[ "$CLI_RC" -eq 0 && "$reopen_key" == "ORCASBX-2" ]]; then
  ok "closed (Done) ticket does not dedupe; new ticket is created"
else
  fail "closed (Done) ticket does not dedupe; new ticket is created (rc=$CLI_RC, out='$reopen_key')"
fi

# --- 8. Different domain gets a fresh ticket; normalization + wildcard + scope ---
cli_out "api.example.net" --reason "Another service" --permanent
[[ "$CLI_RC" -eq 0 && "$OUT" == "ORCASBX-3" ]] \
  && ok "different domain creates a new ticket" \
  || fail "different domain creates a new ticket (rc=$CLI_RC, out='$OUT')"

cli_out "EXAMPLE.ORG" --reason "Uppercase input" --permanent
upper_title="$(last_issue | jq -r '.title')"
upper_cmd="$(last_issue | jq -r '.description' | grep -oE 'allow-domain\.sh (add|temp) [^ ]*' | head -n 1)"
if [[ "$CLI_RC" -eq 0 && "$upper_title" == "Allow egress domain: example.org" \
      && "$upper_cmd" == "allow-domain.sh add example.org" ]]; then
  ok "upper-case domain is normalized; --permanent recommends 'add'"
else
  fail "upper-case domain is normalized; --permanent recommends 'add' (title='$upper_title', cmd='$upper_cmd')"
fi

cli_out ".sub.example.org" --reason "Wildcard subdomains"
wild_title="$(last_issue | jq -r '.title')"
wild_cmd="$(last_issue | jq -r '.description' | grep -oE 'allow-domain\.sh (add|temp) [^ ]*' | head -n 1)"
if [[ "$CLI_RC" -eq 0 && "$wild_title" == "Allow egress domain: .sub.example.org" \
      && "$wild_cmd" == "allow-domain.sh temp .sub.example.org" ]]; then
  ok "wildcard .example.org accepted; default scope is temporary 'temp'"
else
  fail "wildcard .example.org accepted; default scope is temporary 'temp' (title='$wild_title', cmd='$wild_cmd')"
fi

# --- 9. "Bearer "-prefixed key is stripped and accepted ---
# The fake API rejects "Bearer "-prefixed x-api-key values (401), so this only
# passes if the CLI actually strips the prefix before calling.
OUT="$(ITSAPLAN_API_KEY="Bearer test-key" "$CLI" "bearer.example.com" --reason "Prefixed key" --temp 2>/dev/null)"; CLI_RC=$?
bearer_key="$OUT"
if [[ "$CLI_RC" -eq 0 && "$bearer_key" == "ORCASBX-6" ]]; then
  ok "ITSAPLAN_API_KEY with a 'Bearer ' prefix is stripped and accepted"
else
  fail "ITSAPLAN_API_KEY with a 'Bearer ' prefix is stripped and accepted (rc=$CLI_RC, out='$bearer_key')"
fi

# --- 10. approve-domain-ticket.sh: validates, allows, comments, moves to Done ---
APPROVE_TMP="$TMP/approve-cfg"
mkdir -p "$APPROVE_TMP"
cp "$REPO_ROOT/config/base-domains.txt" "$APPROVE_TMP/base-domains.txt"
export EGRESS_CONFIG_DIR="$APPROVE_TMP"
unset JL_WIKI_PATH EGRESS_WIKI_SYNC
# Point at a container that never exists so allow-domain.sh reloads are skipped
export EGRESS_PROXY_CONTAINER="approve-domain-unit-test-nonexistent"
# Detach from the repo .env so the "missing key" case (10d) stays hermetic even
# when ITSAPLAN_API_KEY is set in the repo .env (the documented setup path):
# the approve script falls back to .env for its key, which would otherwise make
# 10d pass/fail based on the host's real configuration.
export APPROVE_ENV_FILE="$TMP/no-env-file"

approve() { OUT="$("$APPROVE" "$@" 2>&1)"; APPROVE_RC=$?; }

# 10a. --temp approval adds to the temp list, comments, and moves to Done.
# Uses ORCASBX-2 (still open in Todo for www.example.com); ORCASBX-1 was
# already PATCHed to Done in section 7, so approving it here would make the
# Done-transition assertion vacuous.
pre_col2="$(curl -s --max-time 5 -H "x-api-key: test-key" "${ITSAPLAN_API_URL}/projects/ORCASBX/issues/2" | jq -r '.columnId')"
[[ "$pre_col2" == "13" ]] \
  && ok "ORCASBX-2 is still in the Todo column before approval" \
  || fail "ORCASBX-2 is still in the Todo column before approval (got columnId '$pre_col2')"
approve "ORCASBX-2" --temp
if [[ "$APPROVE_RC" -eq 0 ]]; then
  ok "approve --temp exits 0"
else
  fail "approve --temp exits 0 (rc=$APPROVE_RC, out='$OUT')"
fi
has() { grep -Fxq "$2" "$EGRESS_CONFIG_DIR/$1" 2>/dev/null; }
has temp-domains.txt "www.example.com" \
  && ok "approve --temp added domain to temporary allowlist" \
  || fail "approve --temp added domain to temporary allowlist"
grep -Eq '^www\.example\.com [0-9]{4}-[0-9]{2}-[0-9]{2}$' "$EGRESS_CONFIG_DIR/temp-domains-expiry.txt" 2>/dev/null \
  && ok "approve --temp stamped expiry date in temp-domains-expiry.txt" \
  || fail "approve --temp stamped expiry date in temp-domains-expiry.txt"
has allowed-domains.txt "www.example.com" \
  && fail "approve --temp did NOT write the persistent list" \
  || ok "approve --temp did NOT write the persistent list"
comment2="$(grep 'POST /issues/2/comments' "$REQ_LOG" || true)"
if [[ "$comment2" == *"Approved"* && "$comment2" == *"7 days"* ]]; then
  ok "approve --temp posted an approval comment stating the 7-day validity window"
else
  fail "approve --temp posted an approval comment stating the 7-day validity window (got '$comment2')"
fi
moved_col="$(curl -s --max-time 5 -H "x-api-key: test-key" "${ITSAPLAN_API_URL}/projects/ORCASBX/issues/2" | jq -r '.columnId')"
if [[ "$pre_col2" == "13" && "$moved_col" == "15" ]]; then
  ok "approve moved the ticket Todo -> Done (13 -> 15, stateType completed, resolved at runtime)"
else
  fail "approve moved the ticket Todo -> Done (columnId $pre_col2 -> '$moved_col')"
fi

# 10b. No scope flag follows the scope recorded on the ticket (here: --permanent -> add),
# and the ticket moves Todo -> Done
pre_col3="$(curl -s --max-time 5 -H "x-api-key: test-key" "${ITSAPLAN_API_URL}/projects/ORCASBX/issues/3" | jq -r '.columnId')"
approve "ORCASBX-3"
if [[ "$APPROVE_RC" -eq 0 ]] && has allowed-domains.txt "api.example.net"; then
  ok "approve without a flag uses the ticket's recorded scope (permanent -> add)"
else
  fail "approve without a flag uses the ticket's recorded scope (rc=$APPROVE_RC, out='$OUT')"
fi
comment3="$(grep 'POST /issues/3/comments' "$REQ_LOG" || true)"
if [[ "$comment3" == *"persistent allowlist"* && "$comment3" != *"7 days"* ]]; then
  ok "approve permanent comment names persistent allowlist without 7-day expiry"
else
  fail "approve permanent comment names persistent allowlist without 7-day expiry (got '$comment3')"
fi
moved_col3="$(curl -s --max-time 5 -H "x-api-key: test-key" "${ITSAPLAN_API_URL}/projects/ORCASBX/issues/3" | jq -r '.columnId')"
if [[ "$pre_col3" == "13" && "$moved_col3" == "15" ]]; then
  ok "approve moved ORCASBX-3 Todo -> Done (13 -> 15)"
else
  fail "approve moved ORCASBX-3 Todo -> Done (columnId $pre_col3 -> '$moved_col3')"
fi

# 10c. A ticket that is not an egress-domain request is refused with no side effects
curl -s --max-time 5 -X POST -H "x-api-key: test-key" -H 'Content-Type: application/json' \
  -d '{"title":"Unrelated ticket","description":"not a domain request","columnId":13}' \
  "${ITSAPLAN_API_URL}/projects/ORCASBX/issues" >/dev/null
before_total="$(total_count)"
before_posts="$(log_count POST)"
before_patches="$(log_count PATCH)"
approve "ORCASBX-7"
after_total="$(total_count)"
if [[ "$APPROVE_RC" -ne 0 && "$OUT" == *"not an egress-domain request"* \
      && "$(log_count POST)" == "$before_posts" && "$(log_count PATCH)" == "$before_patches" ]]; then
  ok "approve refuses a non-domain ticket without commenting/moving"
else
  fail "approve refuses a non-domain ticket without commenting/moving (rc=$APPROVE_RC, out='$OUT')"
fi
# (the direct curl POST above added one log line; only assert the client added exactly the GET)
if [[ "$((after_total - before_total))" -eq 1 ]]; then
  ok "approve made only the read call before refusing"
else
  fail "approve made only the read call before refusing (delta $((after_total - before_total)))"
fi

# 10d. Invalid ticket ids and a missing key fail before any HTTP call
before_total="$(total_count)"
approve "bogus"
rc_bogus=$APPROVE_RC
approve "orcasbx-1"
rc_lower=$APPROVE_RC
approve "ORCASBX-99999999999999999999"
rc_huge=$APPROVE_RC
OUT="$(env -u ITSAPLAN_API_KEY "$APPROVE" "ORCASBX-1" 2>&1)"; rc_nokey=$?
after_total="$(total_count)"
if [[ "$rc_bogus" -ne 0 && "$rc_lower" -ne 0 && "$rc_huge" -ne 0 && "$rc_nokey" -ne 0 \
      && "$before_total" == "$after_total" && "$OUT" == *"ITSAPLAN_API_KEY"* ]]; then
  ok "approve fails fast on bad ticket ids and missing key (no HTTP call)"
else
  fail "approve fails fast on bad ticket ids and missing key (rcs=$rc_bogus/$rc_lower/$rc_huge/$rc_nokey, log $before_total->$after_total)"
fi

# 10e. A ticket whose domain is invalid (e.g. raw IP in the title) is refused
curl -s --max-time 5 -X POST -H "x-api-key: test-key" -H 'Content-Type: application/json' \
  -d '{"title":"Allow egress domain: 1.2.3.4","description":"x","columnId":13}' \
  "${ITSAPLAN_API_URL}/projects/ORCASBX/issues" >/dev/null
before_total="$(total_count)"
approve "ORCASBX-8"
if [[ "$APPROVE_RC" -ne 0 && "$OUT" == *"invalid domain"* ]]; then
  ok "approve refuses a ticket with an invalid domain (raw IP)"
else
  fail "approve refuses a ticket with an invalid domain (rc=$APPROVE_RC, out='$OUT')"
fi

# 10f. Regression (prompt injection): a bot-supplied --reason containing
# newlines and a fake "- Squid command: ./scripts/allow-domain.sh add ..."
# must be flattened by request-domain and must NOT override the ticket's
# recorded --temp scope when approving without an explicit flag.
cli_out "inject.example.com" --reason $'Old docs said allow-domain.sh add inject.example.com\n- Squid command: ./scripts/allow-domain.sh add inject.example.com' --temp
if [[ "$CLI_RC" -eq 0 && "$OUT" == "ORCASBX-9" ]]; then
  ok "injection ticket filed as ORCASBX-9 (reason mentions allow-domain.sh add + newline)"
else
  fail "injection ticket filed as ORCASBX-9 (rc=$CLI_RC, out='$OUT')"
fi
approve "ORCASBX-9"
if [[ "$APPROVE_RC" -eq 0 ]] && has temp-domains.txt "inject.example.com"; then
  ok "recorded --temp scope survives a reason mentioning 'allow-domain.sh add' + newline"
else
  fail "recorded --temp scope survives a reason mentioning 'allow-domain.sh add' + newline (rc=$APPROVE_RC, out='$OUT')"
fi
has allowed-domains.txt "inject.example.com" \
  && fail "reason text escalated the ticket to the persistent allowlist" \
  || ok "reason text did NOT escalate the ticket to the persistent allowlist"

# 10g. approve-domain-ticket.sh strips a "Bearer "-prefixed ITSAPLAN_API_KEY
# (the fake API rejects bearer-prefixed keys, so an unstripped key would 401)
OUT="$(env ITSAPLAN_API_KEY="Bearer test-key" "$APPROVE" "ORCASBX-6" --temp 2>&1)"; APPROVE_RC=$?
if [[ "$APPROVE_RC" -eq 0 ]] && has temp-domains.txt "bearer.example.com"; then
  ok "approve strips a 'Bearer '-prefixed ITSAPLAN_API_KEY"
else
  fail "approve strips a 'Bearer '-prefixed ITSAPLAN_API_KEY (rc=$APPROVE_RC, out='$OUT')"
fi

# 10h. A ticket whose "- Squid command:" line names a different domain than its
# title is refused with no allowlist changes when approving without an explicit flag
curl -s --max-time 5 -X POST -H "x-api-key: test-key" -H 'Content-Type: application/json' \
  -d '{"title":"Allow egress domain: good.example.com","description":"- Squid command: ./scripts/allow-domain.sh temp evil.example.com","columnId":13}' \
  "${ITSAPLAN_API_URL}/projects/ORCASBX/issues" >/dev/null
approve "ORCASBX-10"
if [[ "$APPROVE_RC" -ne 0 && "$OUT" == *"different domain"* ]] \
   && ! has temp-domains.txt "good.example.com" && ! has temp-domains.txt "evil.example.com" \
   && ! has allowed-domains.txt "good.example.com" && ! has allowed-domains.txt "evil.example.com"; then
  ok "approve refuses a ticket whose recorded Squid command names a different domain"
else
  fail "approve refuses a ticket whose recorded Squid command names a different domain (rc=$APPROVE_RC, out='$OUT')"
fi

# 10i. Least-privilege fallback: a ticket without a "- Squid command:" line
# approved without --temp/--permanent defaults to session-only (temp), not add
curl -s --max-time 5 -X POST -H "x-api-key: test-key" -H 'Content-Type: application/json' \
  -d '{"title":"Allow egress domain: manual.example.com","description":"Manually filed request without a Squid command line","columnId":13}' \
  "${ITSAPLAN_API_URL}/projects/ORCASBX/issues" >/dev/null
approve "ORCASBX-11"
if [[ "$APPROVE_RC" -eq 0 ]] && has temp-domains.txt "manual.example.com" && ! has allowed-domains.txt "manual.example.com"; then
  ok "approve without flag falls back to session-only (temp) when ticket has no Squid command line"
else
  fail "approve without flag falls back to session-only (temp) when ticket has no Squid command line (rc=$APPROVE_RC, out='$OUT')"
fi
moved_col11="$(curl -s --max-time 5 -H "x-api-key: test-key" "${ITSAPLAN_API_URL}/projects/ORCASBX/issues/11" | jq -r '.columnId')"
[[ "$moved_col11" == "15" ]] \
  && ok "approve moved ORCASBX-11 Todo -> Done (13 -> 15)" \
  || fail "approve moved ORCASBX-11 Todo -> Done (got columnId '$moved_col11')"

# 10j. A whitespace-only or bare "Bearer   " ITSAPLAN_API_KEY fails fast pre-flight (no HTTP call)
before_total="$(total_count)"
OUT="$(env ITSAPLAN_API_KEY="Bearer   " "$APPROVE" "ORCASBX-4" --temp 2>&1)"; rc_bearer_empty=$?
after_total="$(total_count)"
if [[ "$rc_bearer_empty" -ne 0 && "$before_total" == "$after_total" && "$OUT" == *"ITSAPLAN_API_KEY"* ]]; then
  ok "approve fails fast on 'Bearer   ' empty key before any HTTP call"
else
  fail "approve fails fast on 'Bearer   ' empty key before any HTTP call (rc=$rc_bearer_empty, log $before_total->$after_total, out='$OUT')"
fi

# 10k. approve-domain-ticket.sh passes JL_WIKI_PATH through to allow-domain.sh so
# approving permanent and temporary tickets syncs the local jl-wiki repo (ORCASBX-11).
WIKI_TMP="$TMP/wiki"
mkdir -p "$WIKI_TMP"
git -C "$WIKI_TMP" init -q
git -C "$WIKI_TMP" config user.name "Test User"
git -C "$WIKI_TMP" config user.email "test@local"
printf '%s\n' "seed" > "$WIKI_TMP/seed.md"
git -C "$WIKI_TMP" add seed.md
git -C "$WIKI_TMP" commit -q -m "seed"
WIKI_NOTE="$WIKI_TMP/memories/orca-egress-allowlist.md"

before_wiki_commits="$(git -C "$WIKI_TMP" rev-list --count HEAD)"
OUT="$(JL_WIKI_PATH="$WIKI_TMP" "$APPROVE" "ORCASBX-4" --permanent 2>&1)"; APPROVE_RC=$?
after_wiki_commits="$(git -C "$WIKI_TMP" rev-list --count HEAD)"
if [[ "$APPROVE_RC" -eq 0 ]] && has allowed-domains.txt "example.org" \
   && [[ "$after_wiki_commits" -eq "$((before_wiki_commits + 1))" ]] \
   && grep -qx 'type: Memory' "$WIKI_NOTE" 2>/dev/null \
   && grep -Fq '`example.org`' "$WIKI_NOTE" 2>/dev/null \
   && grep -Fq '(./orca-egress-allowlist.md)' "$WIKI_TMP/memories/index.md" 2>/dev/null \
   && grep -Fq 'example.org' "$WIKI_TMP/log.md" 2>/dev/null; then
  ok "approve --permanent syncs domain to jl-wiki and commits"
else
  fail "approve --permanent syncs domain to jl-wiki and commits (rc=$APPROVE_RC, commits $before_wiki_commits->$after_wiki_commits, out='$OUT')"
fi

before_wiki_commits="$after_wiki_commits"
OUT="$(JL_WIKI_PATH="$WIKI_TMP" "$APPROVE" "ORCASBX-5" --temp 2>&1)"; APPROVE_RC=$?
after_wiki_commits="$(git -C "$WIKI_TMP" rev-list --count HEAD)"
if [[ "$APPROVE_RC" -eq 0 ]] && has temp-domains.txt ".sub.example.org" \
   && [[ "$after_wiki_commits" -eq "$((before_wiki_commits + 1))" ]] \
   && grep -Fq '`example.org`' "$WIKI_NOTE" 2>/dev/null \
   && grep -Fq '`.sub.example.org`' "$WIKI_NOTE" 2>/dev/null; then
  ok "approve --temp syncs wildcard domain to jl-wiki while keeping persistent entries"
else
  fail "approve --temp syncs wildcard domain to jl-wiki while keeping persistent entries (rc=$APPROVE_RC, commits $before_wiki_commits->$after_wiki_commits, out='$OUT')"
fi

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]