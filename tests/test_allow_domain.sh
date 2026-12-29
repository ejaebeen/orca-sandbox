#!/usr/bin/env bash
# Hermetic unit tests for scripts/allow-domain.sh (no Docker required).
# Usage: ./tests/test_allow_domain.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/allow-domain.sh"

TMP_CFG="$(mktemp -d)"
TMP_WIKI=""
TMP_HOME=""
TMP_NONGIT=""
TMP_ROWIKI=""
TMP_EXP=""
TMP_EXP_WIKI=""
TMP_RELOAD=""
trap '[[ -n "$TMP_ROWIKI" ]] && chmod -R u+w "$TMP_ROWIKI" 2>/dev/null || true; rm -rf "$TMP_CFG" ${TMP_WIKI:+"$TMP_WIKI"} ${TMP_HOME:+"$TMP_HOME"} ${TMP_NONGIT:+"$TMP_NONGIT"} ${TMP_ROWIKI:+"$TMP_ROWIKI"} ${TMP_EXP:+"$TMP_EXP"} ${TMP_EXP_WIKI:+"$TMP_EXP_WIKI"} ${TMP_RELOAD:+"$TMP_RELOAD"}' EXIT
cp "$REPO_ROOT/config/base-domains.txt" "$TMP_CFG/"

export EGRESS_CONFIG_DIR="$TMP_CFG"
unset JL_WIKI_PATH EGRESS_WIKI_SYNC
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

# --- jl-wiki auto-sync tests (disposable local Git repos only) ---
TMP_WIKI="$(mktemp -d)"
TMP_HOME="$(mktemp -d)"
TMP_NONGIT="$(mktemp -d)"

git -C "$TMP_WIKI" init -q
git -C "$TMP_WIKI" config user.name "Test User"
git -C "$TMP_WIKI" config user.email "test@local"
printf '%s\n' "seed" > "$TMP_WIKI/seed.md"
git -C "$TMP_WIKI" add seed.md
git -C "$TMP_WIKI" commit -q -m "seed"

wiki_commits() { git -C "$1" rev-list --count HEAD; }
log_lines() { [[ -f "$1/log.md" ]] && wc -l < "$1/log.md" | tr -d '[:space:]' || echo 0; }
WIKI_NOTE="$TMP_WIKI/memories/orca-egress-allowlist.md"
TODAY="$(date +%Y-%m-%d)"

# 1. add creates note (OKF v0.3), memories/index.md link, log.md bullet, and commits +1
before_c="$(wiki_commits "$TMP_WIKI")"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" add sync-persist.example.com >/dev/null 2>&1
rc=$?
after_c="$(wiki_commits "$TMP_WIKI")"
[[ "$rc" -eq 0 && "$after_c" -eq "$((before_c + 1))" ]] \
  && ok "wiki sync: add creates commit" \
  || fail "wiki sync: add creates commit (rc=$rc, commits $before_c->$after_c)"
grep -qx 'type: Memory' "$WIKI_NOTE" 2>/dev/null \
  && grep -qxE 'updated: [0-9]{4}-[0-9]{2}-[0-9]{2}' "$WIKI_NOTE" 2>/dev/null \
  && ok "wiki sync: note has OKF v0.3 Memory frontmatter" \
  || fail "wiki sync: note has OKF v0.3 Memory frontmatter"
grep -Fq '`sync-persist.example.com`' "$WIKI_NOTE" 2>/dev/null \
  && grep -Fq '_(none)_' "$WIKI_NOTE" 2>/dev/null \
  && grep -Fq '`api.telegram.org`' "$WIKI_NOTE" 2>/dev/null \
  && ok "wiki sync: note lists persistent, empty temp, and baseline tiers" \
  || fail "wiki sync: note lists persistent, empty temp, and baseline tiers"
grep -qx 'type: Index' "$TMP_WIKI/memories/index.md" 2>/dev/null \
  && grep -Fq '(./orca-egress-allowlist.md)' "$TMP_WIKI/memories/index.md" 2>/dev/null \
  && ok "wiki sync: memories/index.md created with link" \
  || fail "wiki sync: memories/index.md created with link"
grep -qx "## $TODAY" "$TMP_WIKI/log.md" 2>/dev/null \
  && grep -Fq 'sync-persist.example.com' "$TMP_WIKI/log.md" 2>/dev/null \
  && ok "wiki sync: log.md records dated add bullet" \
  || fail "wiki sync: log.md records dated add bullet"

# 2. add is idempotent on wiki commit + log.md
before_c="$(wiki_commits "$TMP_WIKI")"
before_l="$(log_lines "$TMP_WIKI")"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" add sync-persist.example.com >/dev/null 2>&1
[[ "$(wiki_commits "$TMP_WIKI")" == "$before_c" && "$(log_lines "$TMP_WIKI")" == "$before_l" ]] \
  && ok "wiki sync: repeat add makes no commit or duplicate log entry" \
  || fail "wiki sync: repeat add makes no commit or duplicate log entry"

# 3. temp updates Temporary section and commits +1
before_c="$(wiki_commits "$TMP_WIKI")"
before_l="$(log_lines "$TMP_WIKI")"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" temp .sync-temp.example.org >/dev/null 2>&1
after_c="$(wiki_commits "$TMP_WIKI")"
after_l="$(log_lines "$TMP_WIKI")"
[[ "$after_c" -eq "$((before_c + 1))" && "$after_l" -eq "$((before_l + 1))" ]] \
  && grep -Fq '`.sync-temp.example.org`' "$WIKI_NOTE" \
  && grep -Fq '`sync-persist.example.com`' "$WIKI_NOTE" \
  && ok "wiki sync: temp updates note, logs, and commits" \
  || fail "wiki sync: temp updates note, logs, and commits (commits $before_c->$after_c, log $before_l->$after_l)"

# 4. unrelated staged, unstaged, and untracked files are NOT swept into commit (--only)
printf '%s\n' "staged" > "$TMP_WIKI/unrelated-staged.md"
git -C "$TMP_WIKI" add unrelated-staged.md
printf '%s\n' "untracked" > "$TMP_WIKI/unrelated-untracked.md"
printf '%s\n' "seed modified" >> "$TMP_WIKI/seed.md"
before_c="$(wiki_commits "$TMP_WIKI")"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" add isolated.example.com >/dev/null 2>&1
after_c="$(wiki_commits "$TMP_WIKI")"
head_files="$(git -C "$TMP_WIKI" show --name-only --pretty='' HEAD)"
still_staged="$(git -C "$TMP_WIKI" diff --cached --name-only)"
if [[ "$after_c" -eq "$((before_c + 1))" ]] \
   && grep -qx 'memories/orca-egress-allowlist.md' <<<"$head_files" \
   && grep -qx 'log.md' <<<"$head_files" \
   && ! grep -qx 'unrelated-staged.md' <<<"$head_files" \
   && ! grep -qx 'unrelated-untracked.md' <<<"$head_files" \
   && ! grep -qx 'seed.md' <<<"$head_files" \
   && grep -qx 'unrelated-staged.md' <<<"$still_staged"; then
  ok "wiki sync: git commit --only isolates unrelated staged/unstaged/untracked files"
else
  fail "wiki sync: git commit --only isolates unrelated staged/unstaged/untracked files (head='$head_files', staged='$still_staged')"
fi
git -C "$TMP_WIKI" reset -q HEAD -- unrelated-staged.md
rm -f "$TMP_WIKI/unrelated-staged.md" "$TMP_WIKI/unrelated-untracked.md"
git -C "$TMP_WIKI" checkout -q -- seed.md

# 5. remove deletes domain from note and commits; repeat remove is idempotent
before_c="$(wiki_commits "$TMP_WIKI")"
before_l="$(log_lines "$TMP_WIKI")"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" remove isolated.example.com >/dev/null 2>&1
after_c="$(wiki_commits "$TMP_WIKI")"
after_l="$(log_lines "$TMP_WIKI")"
[[ "$after_c" -eq "$((before_c + 1))" && "$after_l" -eq "$((before_l + 1))" ]] \
  && ! grep -Fq '`isolated.example.com`' "$WIKI_NOTE" \
  && ok "wiki sync: remove updates note, logs, and commits" \
  || fail "wiki sync: remove updates note, logs, and commits"
before_c="$after_c"; before_l="$after_l"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" remove isolated.example.com >/dev/null 2>&1
[[ "$(wiki_commits "$TMP_WIKI")" == "$before_c" && "$(log_lines "$TMP_WIKI")" == "$before_l" ]] \
  && ok "wiki sync: repeat remove makes no commit or duplicate log entry" \
  || fail "wiki sync: repeat remove makes no commit or duplicate log entry"

# 6. clear-temp clears temp entries while keeping persistent; repeat clear-temp is idempotent
before_c="$(wiki_commits "$TMP_WIKI")"
before_l="$(log_lines "$TMP_WIKI")"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" clear-temp >/dev/null 2>&1
after_c="$(wiki_commits "$TMP_WIKI")"
after_l="$(log_lines "$TMP_WIKI")"
[[ "$after_c" -eq "$((before_c + 1))" && "$after_l" -eq "$((before_l + 1))" ]] \
  && ! grep -Fq '`.sync-temp.example.org`' "$WIKI_NOTE" \
  && grep -Fq '`sync-persist.example.com`' "$WIKI_NOTE" \
  && ok "wiki sync: clear-temp removes temp entries and commits" \
  || fail "wiki sync: clear-temp removes temp entries and commits"
before_c="$after_c"; before_l="$after_l"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" clear-temp >/dev/null 2>&1
[[ "$(wiki_commits "$TMP_WIKI")" == "$before_c" && "$(log_lines "$TMP_WIKI")" == "$before_l" ]] \
  && ok "wiki sync: repeat clear-temp makes no commit or duplicate log entry" \
  || fail "wiki sync: repeat clear-temp makes no commit or duplicate log entry"

# 7. sync-wiki regenerates from config/*.txt, stays idempotent on repeat and date rollover, rejects extra args
printf '%s\n' "manual-sync.example.com" >> "$TMP_CFG/allowed-domains.txt"
before_c="$(wiki_commits "$TMP_WIKI")"
before_l="$(log_lines "$TMP_WIKI")"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" sync-wiki >/dev/null 2>&1
after_c="$(wiki_commits "$TMP_WIKI")"
after_l="$(log_lines "$TMP_WIKI")"
[[ "$after_c" -eq "$((before_c + 1))" && "$after_l" -eq "$((before_l + 1))" ]] \
  && grep -Fq '`manual-sync.example.com`' "$WIKI_NOTE" \
  && ok "wiki sync: sync-wiki picks up manual allowlist edit" \
  || fail "wiki sync: sync-wiki picks up manual allowlist edit"
before_c="$after_c"; before_l="$after_l"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" sync-wiki >/dev/null 2>&1
[[ "$(wiki_commits "$TMP_WIKI")" == "$before_c" && "$(log_lines "$TMP_WIKI")" == "$before_l" ]] \
  && ok "wiki sync: repeat sync-wiki is idempotent" \
  || fail "wiki sync: repeat sync-wiki is idempotent"
awk '{ if (NR <= 10 && /^updated:/) print "updated: 2020-01-01"; else print }' "$WIKI_NOTE" > "$WIKI_NOTE.tmp"
mv "$WIKI_NOTE.tmp" "$WIKI_NOTE"
git -C "$TMP_WIKI" add memories/orca-egress-allowlist.md
git -C "$TMP_WIKI" commit -q -m "simulate old updated date"
before_c="$(wiki_commits "$TMP_WIKI")"; before_l="$(log_lines "$TMP_WIKI")"
JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" sync-wiki >/dev/null 2>&1
[[ "$(wiki_commits "$TMP_WIKI")" == "$before_c" && "$(log_lines "$TMP_WIKI")" == "$before_l" ]] \
  && ok "wiki sync: sync-wiki ignores updated-date-only difference" \
  || fail "wiki sync: sync-wiki ignores updated-date-only difference"
run sync-wiki extra && fail "sync-wiki rejects extra args" || ok "sync-wiki rejects extra args"

# 8. Missing and non-git JL_WIKI_PATH warn and exit 0 without blocking allowlist updates
err_out="$(JL_WIKI_PATH="$TMP_CFG/nonexistent-wiki" "$SCRIPT" add fallback1.example.com 2>&1)"
rc=$?
[[ "$rc" -eq 0 ]] && has allowed-domains.txt fallback1.example.com && grep -qi 'warning' <<<"$err_out" \
  && ok "wiki sync: missing JL_WIKI_PATH warns and exits 0" \
  || fail "wiki sync: missing JL_WIKI_PATH warns and exits 0 (rc=$rc, out='$err_out')"
err_out="$(JL_WIKI_PATH="$TMP_NONGIT" "$SCRIPT" add fallback2.example.com 2>&1)"
rc=$?
[[ "$rc" -eq 0 ]] && has allowed-domains.txt fallback2.example.com && grep -qi 'not a git repository' <<<"$err_out" \
  && ok "wiki sync: non-git JL_WIKI_PATH warns and exits 0" \
  || fail "wiki sync: non-git JL_WIKI_PATH warns and exits 0 (rc=$rc, out='$err_out')"

# 9. EGRESS_WIKI_SYNC=0 disables sync even when JL_WIKI_PATH is set
before_c="$(wiki_commits "$TMP_WIKI")"
EGRESS_WIKI_SYNC=0 JL_WIKI_PATH="$TMP_WIKI" "$SCRIPT" add nosync.example.com >/dev/null 2>&1
rc=$?
[[ "$rc" -eq 0 ]] && has allowed-domains.txt nosync.example.com \
  && [[ "$(wiki_commits "$TMP_WIKI")" == "$before_c" ]] \
  && ! grep -Fq '`nosync.example.com`' "$WIKI_NOTE" \
  && ok "wiki sync: EGRESS_WIKI_SYNC=0 skips sync" \
  || fail "wiki sync: EGRESS_WIKI_SYNC=0 skips sync"

# 10. Overriding EGRESS_CONFIG_DIR without JL_WIKI_PATH leaves $HOME/jl-wiki untouched
mkdir -p "$TMP_HOME/jl-wiki"
git -C "$TMP_HOME/jl-wiki" init -q
git -C "$TMP_HOME/jl-wiki" config user.name "Test User"
git -C "$TMP_HOME/jl-wiki" config user.email "test@local"
printf '%s\n' "home seed" > "$TMP_HOME/jl-wiki/seed.md"
git -C "$TMP_HOME/jl-wiki" add seed.md
git -C "$TMP_HOME/jl-wiki" commit -q -m "home seed"
env -u JL_WIKI_PATH HOME="$TMP_HOME" EGRESS_CONFIG_DIR="$TMP_CFG" \
  EGRESS_PROXY_CONTAINER="allow-domain-unit-test-nonexistent" \
  "$SCRIPT" add homeguard.example.com >/dev/null 2>&1
rc=$?
[[ "$rc" -eq 0 ]] && has allowed-domains.txt homeguard.example.com \
  && [[ ! -e "$TMP_HOME/jl-wiki/memories/orca-egress-allowlist.md" ]] \
  && [[ "$(wiki_commits "$TMP_HOME/jl-wiki")" == "1" ]] \
  && ok "wiki sync: EGRESS_CONFIG_DIR override without JL_WIKI_PATH leaves \$HOME/jl-wiki untouched" \
  || fail "wiki sync: EGRESS_CONFIG_DIR override without JL_WIKI_PATH leaves \$HOME/jl-wiki untouched"

# 11. --help prints clean env var names without literal backslash escapes
help_out="$("$SCRIPT" --help 2>&1)"
if grep -Fq '$JL_WIKI_PATH' <<<"$help_out" \
   && grep -Fq '$HOME/jl-wiki' <<<"$help_out" \
   && ! grep -Fq '\$' <<<"$help_out"; then
  ok "usage: --help prints \$JL_WIKI_PATH and \$HOME/jl-wiki without backslash escapes"
else
  fail "usage: --help prints \$JL_WIKI_PATH and \$HOME/jl-wiki without backslash escapes"
fi

# 12. Unwritable JL_WIKI_PATH and memories/ subdirectory warn and exit 0 (non-root only)
if [[ "$(id -u)" -ne 0 ]]; then
  TMP_ROWIKI="$(mktemp -d)"
  git -C "$TMP_ROWIKI" init -q
  git -C "$TMP_ROWIKI" config user.name "Test User"
  git -C "$TMP_ROWIKI" config user.email "test@local"
  printf '%s\n' "seed" > "$TMP_ROWIKI/seed.md"
  git -C "$TMP_ROWIKI" add seed.md
  git -C "$TMP_ROWIKI" commit -q -m "seed"
  chmod a-w "$TMP_ROWIKI"
  err_out="$(JL_WIKI_PATH="$TMP_ROWIKI" "$SCRIPT" add rowiki1.example.com 2>&1)"
  rc=$?
  chmod u+w "$TMP_ROWIKI"
  [[ "$rc" -eq 0 ]] && has allowed-domains.txt rowiki1.example.com && grep -qi 'not writable' <<<"$err_out" \
    && ok "wiki sync: unwritable JL_WIKI_PATH warns and exits 0" \
    || fail "wiki sync: unwritable JL_WIKI_PATH warns and exits 0 (rc=$rc, out='$err_out')"

  mkdir -p "$TMP_ROWIKI/memories"
  chmod a-w "$TMP_ROWIKI/memories"
  err_out="$(JL_WIKI_PATH="$TMP_ROWIKI" "$SCRIPT" add rowiki2.example.com 2>&1)"
  rc=$?
  chmod -R u+w "$TMP_ROWIKI"
  [[ "$rc" -eq 0 ]] && has allowed-domains.txt rowiki2.example.com && grep -qi 'warning' <<<"$err_out" \
    && ok "wiki sync: unwritable memories/ subdirectory warns and exits 0" \
    || fail "wiki sync: unwritable memories/ subdirectory warns and exits 0 (rc=$rc, out='$err_out')"
fi

# 13. No stray wiki temp files left behind
if compgen -G "$TMP_WIKI/.wiki-sync.tmp.*" >/dev/null || compgen -G "$TMP_WIKI/memories/.wiki-sync.tmp.*" >/dev/null; then
  fail "wiki sync: no leftover temp files"
else
  ok "wiki sync: no leftover temp files"
fi

# --- blocked view dedupe, summary metrics, and seam tests (ORCASBX-20) ---
TMP_BLOCKED="$(mktemp -d)"

# 1. Dominant-host deduping in Recent Blocked Requests
DEDUPE_LOG="$TMP_BLOCKED/dedupe.log"
{
  printf '%s\n' "1700000001.000      1 172.20.0.2 TCP_TUNNEL/200 1234 CONNECT allowed-host.example.com:443 - HIER_DIRECT/93.184.216.34 -"
  printf '%s\n' "1700000010.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT alpha.example.com:443 - HIER_NONE/- text/html"
  printf '%s\n' "1700000011.000      0 172.20.0.2 TCP_DENIED/403 300 GET http://alpha.example.com/path - HIER_NONE/- text/html"
  printf '%s\n' "1700000012.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT beta.example.com:443 - HIER_NONE/- text/html"
  printf '%s\n' "1700000013.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT gamma.example.com:443 - HIER_NONE/- text/html"
  printf '%s\n' "1700000014.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT gamma.example.com:443 - HIER_NONE/- text/html"
  printf '%s\n' "1700000015.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT gamma.example.com:443 - HIER_NONE/- text/html"
  printf '%s\n' "1700000016.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT gamma.example.com:443 - HIER_NONE/- text/html"
  printf '%s\n' "1700000020.000      1 172.20.0.2 TCP_TUNNEL/200 1234 GET https://allowed-two.example.com/ok - HIER_DIRECT/93.184.216.34 -"
  for i in $(seq 1 100); do
    ts=$((1700000100 + i))
    if (( i % 3 == 0 )); then
      printf '%d.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT PLAY.GOOGLEAPIS.COM:443 - HIER_NONE/- text/html\n' "$ts"
    elif (( i % 3 == 1 )); then
      printf '%d.000      0 172.20.0.2 TCP_DENIED/403 300 POST https://play.googleapis.com/log?id=%d - HIER_NONE/- text/html\n' "$ts" "$i"
    else
      printf '%d.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT play.googleapis.com:443 - HIER_NONE/- text/html\n' "$ts"
    fi
  done
} > "$DEDUPE_LOG"

blocked_out="$(EGRESS_BLOCKED_LOG_FILE="$DEDUPE_LOG" "$SCRIPT" blocked 30 2>&1)"
rc=$?
recent_section="$(awk '/^=== Recent Blocked Requests/{flag=1; next} flag' <<<"$blocked_out")"
summary_section="$(awk '/^=== Blocked Domains Summary/{flag=1; next} /^=== Recent Blocked Requests/{flag=0} flag' <<<"$blocked_out")"
play_recent_cnt="$(printf '%s\n' "$recent_section" | grep -ci 'play\.googleapis\.com' || true)"
gamma_recent_cnt="$(printf '%s\n' "$recent_section" | grep -ci 'gamma\.example\.com' || true)"

[[ "$rc" -eq 0 && "$play_recent_cnt" -eq 3 ]] \
  && ok "blocked dedupe: dominant host capped to 3 lines in recent view" \
  || fail "blocked dedupe: dominant host capped to 3 lines in recent view (rc=$rc, count=$play_recent_cnt)"
grep -qi 'alpha\.example\.com' <<<"$recent_section" \
  && grep -qi 'beta\.example\.com' <<<"$recent_section" \
  && grep -qi 'gamma\.example\.com' <<<"$recent_section" \
  && ok "blocked dedupe: other recently-blocked hosts remain visible" \
  || fail "blocked dedupe: other recently-blocked hosts remain visible"
[[ "$gamma_recent_cnt" -eq 3 ]] \
  && ok "blocked dedupe: non-dominant host gamma capped to 3 lines" \
  || fail "blocked dedupe: non-dominant host gamma capped to 3 lines (count=$gamma_recent_cnt)"
! grep -qi 'allowed-host\.example\.com' <<<"$blocked_out" \
  && ! grep -qi 'allowed-two\.example\.com' <<<"$blocked_out" \
  && ok "blocked dedupe: TCP_TUNNEL/200 allowed hosts excluded" \
  || fail "blocked dedupe: TCP_TUNNEL/200 allowed hosts excluded"
grep -Fq '(capped at 3 lines per host;' <<<"$recent_section" \
  && ok "blocked dedupe: omitted-lines footer printed" \
  || fail "blocked dedupe: omitted-lines footer printed"
grep -qE '^ *100 +.*play\.googleapis\.com$' <<<"$summary_section" \
  && ok "blocked dedupe: summary normalizes case/port/URL for dominant host" \
  || fail "blocked dedupe: summary normalizes case/port/URL for dominant host"

# 2. Summary metrics: count, denials/min, and last-seen (ongoing vs one-off)
METRICS_LOG="$TMP_BLOCKED/metrics.log"
{
  printf '%s\n' "1700000000.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT oneoff-old.example.com:443 - HIER_NONE/- text/html"
  for i in $(seq 0 119); do
    ts=$((1700000000 + (i * 600) / 119))
    printf '%d.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT play.googleapis.com:443 - HIER_NONE/- text/html\n' "$ts"
  done
  printf '%s\n' "1700000590.000      0 172.20.0.2 TCP_DENIED/403 300 CONNECT oneoff-fresh.example.com:443 - HIER_NONE/- text/html"
} > "$METRICS_LOG"

metrics_out="$(EGRESS_BLOCKED_LOG_FILE="$METRICS_LOG" "$SCRIPT" blocked 30 2>&1)"
rc=$?
[[ "$rc" -eq 0 ]] \
  && grep -qE '^ *120 +12\.0 +2023-11-14T22:23:20Z \(0s ago\) +play\.googleapis\.com$' <<<"$metrics_out" \
  && ok "blocked metrics: ongoing host reports count=120, denials/min=12.0, last-seen 0s ago" \
  || fail "blocked metrics: ongoing host reports count=120, denials/min=12.0, last-seen 0s ago (out='$metrics_out')"
grep -qE '^ *1 +0\.1 +2023-11-14T22:13:20Z \(10m ago\) +oneoff-old\.example\.com$' <<<"$metrics_out" \
  && ok "blocked metrics: old one-off reports count=1, denials/min=0.1, last-seen 10m ago" \
  || fail "blocked metrics: old one-off reports count=1, denials/min=0.1, last-seen 10m ago"
grep -qE '^ *1 +1\.0 +2023-11-14T22:23:10Z \(10s ago\) +oneoff-fresh\.example\.com$' <<<"$metrics_out" \
  && ok "blocked metrics: fresh one-off reports count=1, denials/min=1.0, last-seen 10s ago" \
  || fail "blocked metrics: fresh one-off reports count=1, denials/min=1.0, last-seen 10s ago"

metrics_later_out="$(EGRESS_BLOCKED_LOG_FILE="$METRICS_LOG" EGRESS_BLOCKED_NOW=1700004200 "$SCRIPT" blocked 30 2>&1)"
grep -qE '^ *120 +1\.7 +2023-11-14T22:23:20Z \(1h ago\) +play\.googleapis\.com$' <<<"$metrics_later_out" \
  && ok "blocked metrics: EGRESS_BLOCKED_NOW shifts last-seen age (1h ago) and denials/min (1.7)" \
  || fail "blocked metrics: EGRESS_BLOCKED_NOW shifts last-seen age (1h ago) and denials/min (1.7)"

# 3. Seam modes & validation
stdin_out="$(EGRESS_BLOCKED_LOG_FILE=- "$SCRIPT" blocked 30 < "$DEDUPE_LOG" 2>&1)"
stdin_recent="$(awk '/^=== Recent Blocked Requests/{flag=1; next} flag' <<<"$stdin_out")"
stdin_play_cnt="$(printf '%s\n' "$stdin_recent" | grep -ci 'play\.googleapis\.com' || true)"
[[ "$stdin_play_cnt" -eq 3 ]] && grep -qi 'alpha\.example\.com' <<<"$stdin_recent" \
  && ok "blocked seam: stdin mode (EGRESS_BLOCKED_LOG_FILE=-) matches file mode" \
  || fail "blocked seam: stdin mode (EGRESS_BLOCKED_LOG_FILE=-) matches file mode"

cap1_out="$(EGRESS_BLOCKED_LOG_FILE="$DEDUPE_LOG" EGRESS_BLOCKED_PER_HOST_LIMIT=1 "$SCRIPT" blocked 30 2>&1)"
cap1_recent="$(awk '/^=== Recent Blocked Requests/{flag=1; next} flag' <<<"$cap1_out")"
cap1_play_cnt="$(printf '%s\n' "$cap1_recent" | grep -ci 'play\.googleapis\.com' || true)"
cap1_gamma_cnt="$(printf '%s\n' "$cap1_recent" | grep -ci 'gamma\.example\.com' || true)"
[[ "$cap1_play_cnt" -eq 1 && "$cap1_gamma_cnt" -eq 1 ]] \
  && ok "blocked seam: EGRESS_BLOCKED_PER_HOST_LIMIT=1 caps each host to 1 line" \
  || fail "blocked seam: EGRESS_BLOCKED_PER_HOST_LIMIT=1 caps each host to 1 line (play=$cap1_play_cnt, gamma=$cap1_gamma_cnt)"

lim2_out="$(EGRESS_BLOCKED_LOG_FILE="$DEDUPE_LOG" "$SCRIPT" blocked 2 2>&1)"
lim2_lines="$(awk '/^=== Recent Blocked Requests/{flag=1; next} flag && !/^\(capped/' <<<"$lim2_out" | grep -c . || true)"
[[ "$lim2_lines" -eq 2 ]] \
  && ok "blocked seam: total limit (blocked 2) emits at most 2 recent lines" \
  || fail "blocked seam: total limit (blocked 2) emits at most 2 recent lines (got $lim2_lines)"

ALLOW_ONLY_LOG="$TMP_BLOCKED/allow-only.log"
printf '%s\n' "1700000001.000      1 172.20.0.2 TCP_TUNNEL/200 1234 CONNECT ok.example.com:443 - HIER_DIRECT/93.184.216.34 -" > "$ALLOW_ONLY_LOG"
empty_out="$(EGRESS_BLOCKED_LOG_FILE="$ALLOW_ONLY_LOG" "$SCRIPT" blocked 30 2>&1)"
rc=$?
[[ "$rc" -eq 0 ]] && grep -Fq 'No blocked requests recorded' <<<"$empty_out" \
  && ok "blocked seam: allow-only log reports no blocked requests and exits 0" \
  || fail "blocked seam: allow-only log reports no blocked requests and exits 0 (rc=$rc, out='$empty_out')"

EGRESS_BLOCKED_LOG_FILE="$DEDUPE_LOG" EGRESS_BLOCKED_PER_HOST_LIMIT=0 "$SCRIPT" blocked >/dev/null 2>&1 \
  && fail "blocked validation: rejects EGRESS_BLOCKED_PER_HOST_LIMIT=0" \
  || ok "blocked validation: rejects EGRESS_BLOCKED_PER_HOST_LIMIT=0"
EGRESS_BLOCKED_LOG_FILE="$DEDUPE_LOG" EGRESS_BLOCKED_NOW=abc "$SCRIPT" blocked >/dev/null 2>&1 \
  && fail "blocked validation: rejects non-numeric EGRESS_BLOCKED_NOW" \
  || ok "blocked validation: rejects non-numeric EGRESS_BLOCKED_NOW"
EGRESS_BLOCKED_LOG_FILE="$TMP_BLOCKED/does-not-exist.log" "$SCRIPT" blocked >/dev/null 2>&1 \
  && fail "blocked validation: rejects missing EGRESS_BLOCKED_LOG_FILE" \
  || ok "blocked validation: rejects missing EGRESS_BLOCKED_LOG_FILE"

# 4. scripts/egress-log-rotate.sh hermetic tests (no cron, no sparse files, no lost fd)
ROTATE_SCRIPT="$REPO_ROOT/scripts/egress-log-rotate.sh"
ROT_LOG="$TMP_BLOCKED/access.log"
ROT_MARKER="$TMP_BLOCKED/reopen.marker"
inode_of() { stat -c%i "$1" 2>/dev/null || stat -f%i "$1"; }
size_of() { stat -c%s "$1" 2>/dev/null || stat -f%z "$1" 2>/dev/null || wc -c < "$1" | tr -d '[:space:]'; }

# Missing log exits 0 without invoking rotate command
EGRESS_ACCESS_LOG_PATH="$ROT_LOG" EGRESS_ACCESS_LOG_MAX_BYTES=100 \
  EGRESS_SQUID_ROTATE_CMD="touch '$ROT_MARKER'" \
  "$ROTATE_SCRIPT" --once >/dev/null 2>&1
rc=$?
[[ "$rc" -eq 0 && ! -e "$ROT_MARKER" ]] \
  && ok "log rotate: missing log exits 0 without invoking rotate command" \
  || fail "log rotate: missing log exits 0 without invoking rotate command (rc=$rc)"

# Below cap does not rotate
printf 'small line\n' > "$ROT_LOG"
EGRESS_ACCESS_LOG_PATH="$ROT_LOG" EGRESS_ACCESS_LOG_MAX_BYTES=100 \
  EGRESS_SQUID_ROTATE_CMD="touch '$ROT_MARKER'" \
  "$ROTATE_SCRIPT" --once >/dev/null 2>&1
rc=$?
[[ "$rc" -eq 0 && ! -e "${ROT_LOG}.1" && ! -e "$ROT_MARKER" ]] \
  && ok "log rotate: file below max bytes is not rotated" \
  || fail "log rotate: file below max bytes is not rotated (rc=$rc)"

# At/above cap with open writer fd simulating Squid: atomic rename + reopen, no sparse hole
rm -f "$ROT_LOG" "$ROT_MARKER"
exec 9>>"$ROT_LOG"
pre_content="$(printf 'PRE-ROTATION-%0100d\n' 1)"
printf '%s\n' "$pre_content" >&9
old_inode="$(inode_of "$ROT_LOG")"
EGRESS_ACCESS_LOG_PATH="$ROT_LOG" EGRESS_ACCESS_LOG_MAX_BYTES=100 \
  EGRESS_SQUID_ROTATE_CMD="touch '$ROT_MARKER'" \
  "$ROTATE_SCRIPT" --once >/dev/null 2>&1
rc=$?
# Simulate Squid closing old fd and reopening access.log on SIGUSR1
exec 9>&-
exec 9>>"$ROT_LOG"
post_content="POST-ROTATION-LINE"
printf '%s\n' "$post_content" >&9
exec 9>&-
new_inode="$(inode_of "$ROT_LOG")"
nul_count="$(tr -cd '\000' < "$ROT_LOG" | wc -c | tr -d '[:space:]')"
expected_post_size=$(( ${#post_content} + 1 ))
actual_post_size="$(size_of "$ROT_LOG")"

[[ "$rc" -eq 0 && -f "$ROT_MARKER" && -f "${ROT_LOG}.1" ]] \
  && grep -Fq "$pre_content" "${ROT_LOG}.1" \
  && [[ "$old_inode" != "$new_inode" ]] \
  && [[ "$nul_count" -eq 0 && "$actual_post_size" -eq "$expected_post_size" ]] \
  && grep -qx "$post_content" "$ROT_LOG" \
  && ok "log rotate: rotates >= cap atomically, reopens new inode, zero sparse NUL bytes" \
  || fail "log rotate: rotates >= cap atomically, reopens new inode, zero sparse NUL bytes (rc=$rc, old=$old_inode, new=$new_inode, nul=$nul_count, size=$actual_post_size/$expected_post_size)"

# Second rotation overwrites .1 so rolling window remains <= 2 segments
rm -f "$ROT_MARKER"
second_content="$(printf 'SECOND-SEGMENT-%0100d' 2)"
printf '%s\n' "$second_content" > "$ROT_LOG"
EGRESS_ACCESS_LOG_PATH="$ROT_LOG" EGRESS_ACCESS_LOG_MAX_BYTES=100 \
  EGRESS_SQUID_ROTATE_CMD="touch '$ROT_MARKER'" \
  "$ROTATE_SCRIPT" --once >/dev/null 2>&1
rc=$?
[[ "$rc" -eq 0 && -f "$ROT_MARKER" && -f "${ROT_LOG}.1" ]] \
  && grep -Fq "$second_content" "${ROT_LOG}.1" \
  && ! grep -Fq "$pre_content" "${ROT_LOG}.1" \
  && [[ ! -e "${ROT_LOG}.2" ]] \
  && ok "log rotate: second rotation overwrites .1 (no unbounded backups)" \
  || fail "log rotate: second rotation overwrites .1 (no unbounded backups)"

# Failing rotate command restores access.log from .1 and exits non-zero
printf 'RESTORE-ME-%0100d\n' 3 > "$ROT_LOG"
rm -f "${ROT_LOG}.1"
EGRESS_ACCESS_LOG_PATH="$ROT_LOG" EGRESS_ACCESS_LOG_MAX_BYTES=100 \
  EGRESS_SQUID_ROTATE_CMD="exit 1" \
  "$ROTATE_SCRIPT" --once >/dev/null 2>&1
rc=$?
[[ "$rc" -ne 0 && -f "$ROT_LOG" && ! -e "${ROT_LOG}.1" ]] \
  && grep -Fq 'RESTORE-ME-' "$ROT_LOG" \
  && ok "log rotate: failed rotate command restores access.log from .1 and exits non-zero" \
  || fail "log rotate: failed rotate command restores access.log from .1 and exits non-zero (rc=$rc)"

# Invalid max bytes fails fast
EGRESS_ACCESS_LOG_PATH="$ROT_LOG" EGRESS_ACCESS_LOG_MAX_BYTES=0 \
  "$ROTATE_SCRIPT" --once >/dev/null 2>&1 \
  && fail "log rotate: rejects EGRESS_ACCESS_LOG_MAX_BYTES=0" \
  || ok "log rotate: rejects EGRESS_ACCESS_LOG_MAX_BYTES=0"

rm -rf "$TMP_BLOCKED"

# --- 14. Temporary domain expiry tests (ORCASBX-13) ---
future_date() {
  local days=$((10#$1))
  if date -u -v+"${days}d" +%Y-%m-%d 2>/dev/null; then
    return 0
  elif date -u -d "+${days} days" +%Y-%m-%d 2>/dev/null; then
    return 0
  else
    date -u -d "@$(( $(date -u +%s) + days * 86400 ))" +%Y-%m-%d
  fi
}

RELOAD_SCRIPT="$REPO_ROOT/scripts/egress-reload.sh"
TMP_EXP="$(mktemp -d)"
cp "$REPO_ROOT/config/base-domains.txt" "$TMP_EXP/"
TODAY_UTC="$(date -u +%Y-%m-%d)"
EXP_D7="$(future_date 7)"
EXP_D3="$(future_date 3)"
EXP_D8="$(future_date 8)"
EXP_D10="$(future_date 10)"
exp_has() { grep -Fxq "$2" "$TMP_EXP/$1" 2>/dev/null; }
exp_run() { EGRESS_CONFIG_DIR="$TMP_EXP" "$SCRIPT" "$@" >/dev/null 2>&1; }

# 14a. Default TTL stamps +7 days; custom TTL stamps +3 days; invalid TTL rejected
exp_run temp default-ttl.example.com
exp_has temp-domains.txt default-ttl.example.com \
  && exp_has temp-domains-expiry.txt "default-ttl.example.com $EXP_D7" \
  && ok "expiry: temp defaults to +7 days stamp" \
  || fail "expiry: temp defaults to +7 days stamp"

EGRESS_TEMP_TTL_DAYS=3 exp_run temp custom-ttl.example.com
exp_has temp-domains-expiry.txt "custom-ttl.example.com $EXP_D3" \
  && ok "expiry: EGRESS_TEMP_TTL_DAYS=3 stamps +3 days" \
  || fail "expiry: EGRESS_TEMP_TTL_DAYS=3 stamps +3 days"

EGRESS_TEMP_TTL_DAYS=08 exp_run temp leading-zero-ttl.example.com
exp_has temp-domains-expiry.txt "leading-zero-ttl.example.com $EXP_D8" \
  && ok "expiry: EGRESS_TEMP_TTL_DAYS=08 avoids octal error and stamps +8 days" \
  || fail "expiry: EGRESS_TEMP_TTL_DAYS=08 avoids octal error and stamps +8 days"

EGRESS_TEMP_TTL_DAYS=abc exp_run temp bad-ttl1.example.com \
  && fail "expiry: rejects non-numeric EGRESS_TEMP_TTL_DAYS" \
  || ok "expiry: rejects non-numeric EGRESS_TEMP_TTL_DAYS"
EGRESS_TEMP_TTL_DAYS=-1 exp_run temp bad-ttl2.example.com \
  && fail "expiry: rejects negative EGRESS_TEMP_TTL_DAYS" \
  || ok "expiry: rejects negative EGRESS_TEMP_TTL_DAYS"
! exp_has temp-domains.txt bad-ttl1.example.com && ! exp_has temp-domains.txt bad-ttl2.example.com \
  && ok "expiry: invalid TTL writes nothing" \
  || fail "expiry: invalid TTL writes nothing"

# 14b. Re-adding refreshes stamp without duplicating temp entry; legacy unstamped entry gets stamped on re-add
EGRESS_TEMP_TTL_DAYS=10 exp_run temp default-ttl.example.com
[[ "$(grep -cFx default-ttl.example.com "$TMP_EXP/temp-domains.txt")" == "1" ]] \
  && exp_has temp-domains-expiry.txt "default-ttl.example.com $EXP_D10" \
  && ! exp_has temp-domains-expiry.txt "default-ttl.example.com $EXP_D7" \
  && ok "expiry: re-adding temp domain refreshes stamp without duplicates" \
  || fail "expiry: re-adding temp domain refreshes stamp without duplicates"

printf '%s\n' "legacy-keep.example.com" "legacy-stamp.example.com" >> "$TMP_EXP/temp-domains.txt"
exp_run temp legacy-stamp.example.com
exp_has temp-domains-expiry.txt "legacy-stamp.example.com $EXP_D7" \
  && ! grep -q '^legacy-keep\.example\.com ' "$TMP_EXP/temp-domains-expiry.txt" \
  && ok "expiry: re-adding legacy temp domain stamps it while leaving other legacy entries unstamped" \
  || fail "expiry: re-adding legacy temp domain stamps it while leaving other legacy entries unstamped"

# 14c. list shows expiry dates for stamped entries and (no expiry) for legacy entries
list_out="$(EGRESS_CONFIG_DIR="$TMP_EXP" "$SCRIPT" list 2>&1)"
grep -Fq "default-ttl.example.com  (expires $EXP_D10)" <<<"$list_out" \
  && grep -Fq "legacy-keep.example.com  (no expiry)" <<<"$list_out" \
  && ok "expiry: list displays expiry dates and (no expiry) for legacy entries" \
  || fail "expiry: list displays expiry dates and (no expiry) for legacy entries (out='$list_out')"

# 14d. Host-side pruning on list, temp, add, remove (past date, today, and orphaned stamp)
printf '%s\n' "expired-past.example.com" "expired-today.example.com" >> "$TMP_EXP/temp-domains.txt"
printf '%s\n' \
  "expired-past.example.com 2020-01-01" \
  "expired-today.example.com $TODAY_UTC" \
  "orphan.example.com $EXP_D7" >> "$TMP_EXP/temp-domains-expiry.txt"
list_out="$(EGRESS_CONFIG_DIR="$TMP_EXP" "$SCRIPT" list 2>&1)"
! exp_has temp-domains.txt expired-past.example.com \
  && ! exp_has temp-domains.txt expired-today.example.com \
  && ! grep -q '^expired-past\.example\.com ' "$TMP_EXP/temp-domains-expiry.txt" \
  && ! grep -q '^expired-today\.example\.com ' "$TMP_EXP/temp-domains-expiry.txt" \
  && ! grep -q '^orphan\.example\.com ' "$TMP_EXP/temp-domains-expiry.txt" \
  && exp_has temp-domains.txt default-ttl.example.com \
  && exp_has temp-domains.txt legacy-keep.example.com \
  && ok "expiry: list prunes expired (past/today) and orphaned stamps while keeping active + legacy" \
  || fail "expiry: list prunes expired (past/today) and orphaned stamps while keeping active + legacy"

# Prune via add
printf '%s\n' "prune-on-add.example.com" >> "$TMP_EXP/temp-domains.txt"
printf '%s\n' "prune-on-add.example.com 2020-01-01" >> "$TMP_EXP/temp-domains-expiry.txt"
exp_run add persist-after-prune.example.com
! exp_has temp-domains.txt prune-on-add.example.com \
  && ! grep -q '^prune-on-add\.example\.com ' "$TMP_EXP/temp-domains-expiry.txt" \
  && exp_has allowed-domains.txt persist-after-prune.example.com \
  && ok "expiry: add prunes expired temp entries" \
  || fail "expiry: add prunes expired temp entries"

# Prune via temp (including EGRESS_TEMP_TTL_DAYS=0 stamping today then pruned on next temp)
EGRESS_TEMP_TTL_DAYS=0 exp_run temp zero-ttl.example.com
exp_has temp-domains.txt zero-ttl.example.com \
  && exp_has temp-domains-expiry.txt "zero-ttl.example.com $TODAY_UTC" \
  && ok "expiry: EGRESS_TEMP_TTL_DAYS=0 stamps today" \
  || fail "expiry: EGRESS_TEMP_TTL_DAYS=0 stamps today"
exp_run temp trigger-prune.example.com
! exp_has temp-domains.txt zero-ttl.example.com \
  && ! grep -q '^zero-ttl\.example\.com ' "$TMP_EXP/temp-domains-expiry.txt" \
  && exp_has temp-domains.txt trigger-prune.example.com \
  && ok "expiry: temp prunes previously expired (today-stamped) entries" \
  || fail "expiry: temp prunes previously expired (today-stamped) entries"

# Prune via remove + remove deletes matching stamp while keeping others
printf '%s\n' "prune-on-remove.example.com" >> "$TMP_EXP/temp-domains.txt"
printf '%s\n' "prune-on-remove.example.com 2020-01-01" >> "$TMP_EXP/temp-domains-expiry.txt"
exp_run remove custom-ttl.example.com
! exp_has temp-domains.txt custom-ttl.example.com \
  && ! grep -q '^custom-ttl\.example\.com ' "$TMP_EXP/temp-domains-expiry.txt" \
  && ! exp_has temp-domains.txt prune-on-remove.example.com \
  && exp_has temp-domains-expiry.txt "default-ttl.example.com $EXP_D10" \
  && ok "expiry: remove deletes matching stamp, prunes expired, and keeps other stamps" \
  || fail "expiry: remove deletes matching stamp, prunes expired, and keeps other stamps"

# clear-temp empties both temp-domains.txt and temp-domains-expiry.txt while keeping persistent
exp_run clear-temp
! grep -Ev '^(#|$)' "$TMP_EXP/temp-domains.txt" | grep -q . \
  && ! grep -Ev '^(#|$)' "$TMP_EXP/temp-domains-expiry.txt" | grep -q . \
  && exp_has allowed-domains.txt persist-after-prune.example.com \
  && ok "expiry: clear-temp empties temp list and expiry sidecar while keeping persistent" \
  || fail "expiry: clear-temp empties temp list and expiry sidecar while keeping persistent"

# 14e. jl-wiki sync displays expiry dates and (no expiry), refreshes on TTL change, and is idempotent on repeat
TMP_EXP_WIKI="$(mktemp -d)"
git -C "$TMP_EXP_WIKI" init -q
git -C "$TMP_EXP_WIKI" config user.name "Test User"
git -C "$TMP_EXP_WIKI" config user.email "test@local"
printf '%s\n' "seed" > "$TMP_EXP_WIKI/seed.md"
git -C "$TMP_EXP_WIKI" add seed.md
git -C "$TMP_EXP_WIKI" commit -q -m "seed"
EXP_WIKI_NOTE="$TMP_EXP_WIKI/memories/orca-egress-allowlist.md"

printf '%s\n' "legacy-wiki.example.com" > "$TMP_EXP/temp-domains.txt"
EGRESS_CONFIG_DIR="$TMP_EXP" JL_WIKI_PATH="$TMP_EXP_WIKI" EGRESS_TEMP_TTL_DAYS=7 "$SCRIPT" temp wiki-temp.example.com >/dev/null 2>&1
grep -Fq "\`wiki-temp.example.com\` (expires $EXP_D7)" "$EXP_WIKI_NOTE" \
  && grep -Fq '`legacy-wiki.example.com` (no expiry)' "$EXP_WIKI_NOTE" \
  && grep -Fq '7 days' "$EXP_WIKI_NOTE" \
  && ok "expiry: wiki sync displays expiry dates and (no expiry) for legacy temp domains" \
  || fail "expiry: wiki sync displays expiry dates and (no expiry) for legacy temp domains"

before_c="$(wiki_commits "$TMP_EXP_WIKI")"; before_l="$(log_lines "$TMP_EXP_WIKI")"
EGRESS_CONFIG_DIR="$TMP_EXP" JL_WIKI_PATH="$TMP_EXP_WIKI" EGRESS_TEMP_TTL_DAYS=7 "$SCRIPT" temp wiki-temp.example.com >/dev/null 2>&1
[[ "$(wiki_commits "$TMP_EXP_WIKI")" == "$before_c" && "$(log_lines "$TMP_EXP_WIKI")" == "$before_l" ]] \
  && ok "expiry: wiki sync is idempotent when refreshing temp domain to same expiry" \
  || fail "expiry: wiki sync is idempotent when refreshing temp domain to same expiry"

before_c="$(wiki_commits "$TMP_EXP_WIKI")"
EGRESS_CONFIG_DIR="$TMP_EXP" JL_WIKI_PATH="$TMP_EXP_WIKI" EGRESS_TEMP_TTL_DAYS=10 "$SCRIPT" temp wiki-temp.example.com >/dev/null 2>&1
[[ "$(wiki_commits "$TMP_EXP_WIKI")" -eq "$((before_c + 1))" ]] \
  && grep -Fq "\`wiki-temp.example.com\` (expires $EXP_D10)" "$EXP_WIKI_NOTE" \
  && ok "expiry: wiki sync updates expiry date and commits when temp domain is refreshed" \
  || fail "expiry: wiki sync updates expiry date and commits when temp domain is refreshed"

EGRESS_CONFIG_DIR="$TMP_EXP" JL_WIKI_PATH="$TMP_EXP_WIKI" EGRESS_TEMP_TTL_DAYS=7 "$SCRIPT" temp wiki-expired.example.com >/dev/null 2>&1
grep -Fq "\`wiki-expired.example.com\` (expires $EXP_D7)" "$EXP_WIKI_NOTE" \
  && ok "expiry: wiki-expired domain added and synced to jl-wiki before pruning" \
  || fail "expiry: wiki-expired domain added and synced to jl-wiki before pruning"
awk '{ if ($1 == "wiki-expired.example.com") print $1 " 2020-01-01"; else print }' \
  "$TMP_EXP/temp-domains-expiry.txt" > "$TMP_EXP/temp-domains-expiry.txt.tmp"
mv "$TMP_EXP/temp-domains-expiry.txt.tmp" "$TMP_EXP/temp-domains-expiry.txt"
before_c="$(wiki_commits "$TMP_EXP_WIKI")"
before_l="$(log_lines "$TMP_EXP_WIKI")"
EGRESS_CONFIG_DIR="$TMP_EXP" JL_WIKI_PATH="$TMP_EXP_WIKI" "$SCRIPT" list >/dev/null 2>&1
after_c="$(wiki_commits "$TMP_EXP_WIKI")"
after_l="$(log_lines "$TMP_EXP_WIKI")"
[[ "$after_c" -eq "$((before_c + 1))" && "$after_l" -eq "$((before_l + 1))" ]] \
  && ! grep -Fq '`wiki-expired.example.com`' "$EXP_WIKI_NOTE" \
  && grep -Fq "\`wiki-temp.example.com\` (expires $EXP_D10)" "$EXP_WIKI_NOTE" \
  && grep -Fq 'pruned expired temporary domains' "$TMP_EXP_WIKI/log.md" \
  && ok "expiry: list pruning updates jl-wiki allowlist note" \
  || fail "expiry: list pruning updates jl-wiki allowlist note (commits $before_c->$after_c, log $before_l->$after_l)"

# 14f. Container-side scripts/egress-reload.sh expiry filtering and --if-changed
TMP_RELOAD="$(mktemp -d)"
SQUID_LOG="$TMP_RELOAD/squid.log"
FAKE_SQUID="$TMP_RELOAD/fake-squid"
cat > "$FAKE_SQUID" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SQUID_LOG:-/dev/null}"
exit 0
EOF
chmod 755 "$FAKE_SQUID"
mkdir -p "$TMP_RELOAD/cfg" "$TMP_RELOAD/run"
RELOAD_ACL="$TMP_RELOAD/run/dynamic-domains.acl"

printf '%s\n' "persist.example.com" > "$TMP_RELOAD/cfg/allowed-domains.txt"
printf '%s\n' \
  "active.example.com" \
  "expired-past.example.com" \
  "expired-today.example.com" \
  "legacy-unstamped.example.com" > "$TMP_RELOAD/cfg/temp-domains.txt"
printf '%s\n' \
  "active.example.com $EXP_D7" \
  "expired-past.example.com 2020-01-01" \
  "expired-today.example.com $TODAY_UTC" > "$TMP_RELOAD/cfg/temp-domains-expiry.txt"

SQUID_LOG="$SQUID_LOG" EGRESS_CONFIG_DIR="$TMP_RELOAD/cfg" EGRESS_DYNAMIC_ACL="$RELOAD_ACL" \
  EGRESS_SQUID_CONF=/dev/null EGRESS_SQUID_BIN="$FAKE_SQUID" \
  "$RELOAD_SCRIPT" --init >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 0 ]] \
   && grep -Fxq "persist.example.com" "$RELOAD_ACL" \
   && grep -Fxq "active.example.com" "$RELOAD_ACL" \
   && grep -Fxq "legacy-unstamped.example.com" "$RELOAD_ACL" \
   && ! grep -Fxq "expired-past.example.com" "$RELOAD_ACL" \
   && ! grep -Fxq "expired-today.example.com" "$RELOAD_ACL"; then
  ok "egress-reload: keeps persistent, active temp, and legacy unstamped; drops expired (past/today)"
else
  fail "egress-reload: keeps persistent, active temp, and legacy unstamped; drops expired (rc=$rc)"
fi

# --if-changed skips parse/reconfigure when compiled ACL is unchanged
: > "$SQUID_LOG"
SQUID_LOG="$SQUID_LOG" EGRESS_CONFIG_DIR="$TMP_RELOAD/cfg" EGRESS_DYNAMIC_ACL="$RELOAD_ACL" \
  EGRESS_SQUID_CONF=/dev/null EGRESS_SQUID_BIN="$FAKE_SQUID" \
  "$RELOAD_SCRIPT" --if-changed >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 0 && ! -s "$SQUID_LOG" ]]; then
  ok "egress-reload: --if-changed skips squid parse/reconfigure when ACL unchanged"
else
  fail "egress-reload: --if-changed skips squid parse/reconfigure when ACL unchanged (rc=$rc, log='$(cat "$SQUID_LOG")')"
fi

# --if-changed reconfigures Squid when an entry expires and ACL changes
awk '{ if ($1 == "active.example.com") print $1 " 2020-01-01"; else print }' \
  "$TMP_RELOAD/cfg/temp-domains-expiry.txt" > "$TMP_RELOAD/cfg/temp-domains-expiry.txt.tmp"
mv "$TMP_RELOAD/cfg/temp-domains-expiry.txt.tmp" "$TMP_RELOAD/cfg/temp-domains-expiry.txt"
: > "$SQUID_LOG"
SQUID_LOG="$SQUID_LOG" EGRESS_CONFIG_DIR="$TMP_RELOAD/cfg" EGRESS_DYNAMIC_ACL="$RELOAD_ACL" \
  EGRESS_SQUID_CONF=/dev/null EGRESS_SQUID_BIN="$FAKE_SQUID" \
  "$RELOAD_SCRIPT" --if-changed >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 0 ]] \
   && ! grep -Fxq "active.example.com" "$RELOAD_ACL" \
   && grep -Fq -- "-k parse" "$SQUID_LOG" \
   && grep -Fq -- "-k reconfigure" "$SQUID_LOG"; then
  ok "egress-reload: --if-changed updates ACL and reconfigures squid when changed"
else
  fail "egress-reload: --if-changed updates ACL and reconfigures squid when changed (rc=$rc, log='$(cat "$SQUID_LOG")')"
fi

# Explicit reload without --if-changed always runs parse/reconfigure even when unchanged
: > "$SQUID_LOG"
SQUID_LOG="$SQUID_LOG" EGRESS_CONFIG_DIR="$TMP_RELOAD/cfg" EGRESS_DYNAMIC_ACL="$RELOAD_ACL" \
  EGRESS_SQUID_CONF=/dev/null EGRESS_SQUID_BIN="$FAKE_SQUID" \
  "$RELOAD_SCRIPT" >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 0 ]] \
   && grep -Fq -- "-k parse" "$SQUID_LOG" \
   && grep -Fq -- "-k reconfigure" "$SQUID_LOG"; then
  ok "egress-reload: explicit reload without --if-changed always reconfigures squid"
else
  fail "egress-reload: explicit reload without --if-changed always reconfigures squid (rc=$rc, log='$(cat "$SQUID_LOG")')"
fi

# Regression: --if-changed restores BACKUP_ACL on transient reconfigure failure so the next sweep retries
FLAKY_SQUID="$TMP_RELOAD/flaky-squid"
FLAKY_STATE="$TMP_RELOAD/flaky-state"
cat > "$FLAKY_SQUID" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${SQUID_LOG:-}" ]]; then
  printf '%s\n' "$*" >> "$SQUID_LOG"
fi
if [[ "${1:-}" == "-k" && "${2:-}" == "reconfigure" && ! -f "${FLAKY_STATE:-}" ]]; then
  : > "$FLAKY_STATE"
  exit 1
fi
exit 0
EOF
chmod 755 "$FLAKY_SQUID"
: > "$SQUID_LOG"
rm -f "$FLAKY_STATE"
printf '%s\n' "old-active.example.com" > "$RELOAD_ACL"
printf '%s\n' "new-active.example.com" > "$TMP_RELOAD/cfg/temp-domains.txt"
printf '%s\n' "new-active.example.com $EXP_D7" > "$TMP_RELOAD/cfg/temp-domains-expiry.txt"
FLAKY_STATE="$FLAKY_STATE" SQUID_LOG="$SQUID_LOG" EGRESS_CONFIG_DIR="$TMP_RELOAD/cfg" \
  EGRESS_DYNAMIC_ACL="$RELOAD_ACL" EGRESS_SQUID_CONF=/dev/null EGRESS_SQUID_BIN="$FLAKY_SQUID" \
  "$RELOAD_SCRIPT" --if-changed >/dev/null 2>&1
rc1=$?
acl_after_fail="$(cat "$RELOAD_ACL")"
: > "$SQUID_LOG"
FLAKY_STATE="$FLAKY_STATE" SQUID_LOG="$SQUID_LOG" EGRESS_CONFIG_DIR="$TMP_RELOAD/cfg" \
  EGRESS_DYNAMIC_ACL="$RELOAD_ACL" EGRESS_SQUID_CONF=/dev/null EGRESS_SQUID_BIN="$FLAKY_SQUID" \
  "$RELOAD_SCRIPT" --if-changed >/dev/null 2>&1
rc2=$?
if [[ "$rc1" -ne 0 ]] \
   && [[ "$acl_after_fail" == "old-active.example.com" ]] \
   && [[ "$rc2" -eq 0 ]] \
   && grep -Fxq "new-active.example.com" "$RELOAD_ACL" \
   && grep -Fq -- "-k reconfigure" "$SQUID_LOG"; then
  ok "egress-reload: restores BACKUP_ACL on reconfigure failure so next --if-changed retries"
else
  fail "egress-reload: restores BACKUP_ACL on reconfigure failure (rc1=$rc1, acl_after_fail='$acl_after_fail', rc2=$rc2, log='$(cat "$SQUID_LOG")')"
fi

# Empty (0-byte) expiry sidecar keeps legacy temp entries allowed
rm -f "$TMP_RELOAD/cfg/allowed-domains.txt"
printf '%s\n' "legacy-only.example.com" > "$TMP_RELOAD/cfg/temp-domains.txt"
: > "$TMP_RELOAD/cfg/temp-domains-expiry.txt"
EGRESS_CONFIG_DIR="$TMP_RELOAD/cfg" EGRESS_DYNAMIC_ACL="$RELOAD_ACL" \
  EGRESS_SQUID_CONF=/dev/null EGRESS_SQUID_BIN="$FAKE_SQUID" \
  "$RELOAD_SCRIPT" --init >/dev/null 2>&1
grep -Fxq "legacy-only.example.com" "$RELOAD_ACL" \
  && ok "egress-reload: 0-byte expiry sidecar keeps legacy temp entries allowed" \
  || fail "egress-reload: 0-byte expiry sidecar keeps legacy temp entries allowed"

# When all temp entries are expired and no persistent entries exist, ACL falls back to .invalid
printf '%s\n' "only-expired.example.com" > "$TMP_RELOAD/cfg/temp-domains.txt"
printf '%s\n' "only-expired.example.com 2020-01-01" > "$TMP_RELOAD/cfg/temp-domains-expiry.txt"
EGRESS_CONFIG_DIR="$TMP_RELOAD/cfg" EGRESS_DYNAMIC_ACL="$RELOAD_ACL" \
  EGRESS_SQUID_CONF=/dev/null EGRESS_SQUID_BIN="$FAKE_SQUID" \
  "$RELOAD_SCRIPT" --init >/dev/null 2>&1
grep -Fxq ".invalid" "$RELOAD_ACL" \
  && ! grep -Fxq "only-expired.example.com" "$RELOAD_ACL" \
  && ok "egress-reload: falls back to .invalid when all temp entries are expired" \
  || fail "egress-reload: falls back to .invalid when all temp entries are expired"

# No stray temp files in expiry test dir
if compgen -G "$TMP_EXP/.allowlist.tmp.*" >/dev/null; then
  fail "expiry: no leftover temp files"
else
  ok "expiry: no leftover temp files"
fi

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
