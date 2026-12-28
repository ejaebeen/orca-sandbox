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
trap '[[ -n "$TMP_ROWIKI" ]] && chmod -R u+w "$TMP_ROWIKI" 2>/dev/null || true; rm -rf "$TMP_CFG" ${TMP_WIKI:+"$TMP_WIKI"} ${TMP_HOME:+"$TMP_HOME"} ${TMP_NONGIT:+"$TMP_NONGIT"} ${TMP_ROWIKI:+"$TMP_ROWIKI"}' EXIT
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

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
