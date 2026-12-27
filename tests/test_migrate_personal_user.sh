#!/usr/bin/env bash
# Hermetic unit tests for scripts/migrate-personal-user.sh CLI validation (no Docker volume edits).
# Usage: ./tests/test_migrate_personal_user.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/migrate-personal-user.sh"

PASS=0
FAIL=0
ok()   { echo "ok   - $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL - $1"; FAIL=$((FAIL + 1)); }

# --help exits 0 and prints Usage
if "$SCRIPT" --help 2>&1 | grep -q "Usage:"; then
  ok "--help prints usage and exits 0"
else
  fail "--help prints usage and exits 0"
fi

# Invalid usernames rejected for --from-user and --to-user
for bad in "Root" "root" "BadUser" "1abc" "bad user" "a.b" "a/b" "-bad" "abcdefghijklmnopqrstuvwxyz0123456" ""; do
  if "$SCRIPT" --from-user "$bad" --to-user jl-personal >/dev/null 2>&1; then
    fail "rejects invalid --from-user '$bad'"
  else
    ok "rejects invalid --from-user '$bad'"
  fi
  if "$SCRIPT" --from-user sandbox --to-user "$bad" >/dev/null 2>&1; then
    fail "rejects invalid --to-user '$bad'"
  else
    ok "rejects invalid --to-user '$bad'"
  fi
done

# Identical from/to rejected
if "$SCRIPT" --from-user sandbox --to-user sandbox >/dev/null 2>&1; then
  fail "rejects identical --from-user and --to-user"
else
  ok "rejects identical --from-user and --to-user"
fi

# Unknown option rejected
if "$SCRIPT" --bogus >/dev/null 2>&1; then
  fail "rejects unknown option"
else
  ok "rejects unknown option"
fi

# Missing option value rejected
if "$SCRIPT" --volume >/dev/null 2>&1; then
  fail "rejects --volume without value"
else
  ok "rejects --volume without value"
fi

# Empty volume rejected
if "$SCRIPT" --volume "" >/dev/null 2>&1; then
  fail "rejects empty --volume"
else
  ok "rejects empty --volume"
fi

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
