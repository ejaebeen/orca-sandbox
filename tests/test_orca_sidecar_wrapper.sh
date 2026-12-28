#!/usr/bin/env bash
# Hermetic unit tests for the Orca sidecar trampoline (scripts/orca-ide-trampoline.c,
# ORCASBX-22). No Docker required: compiles the trampoline on the host against a stub
# "orca-ide.real" and verifies the --no-sandbox injection rules:
#   1. injects --no-sandbox when absent from argv (orcad sidecar spawn path)
#   2. never duplicates --no-sandbox when already present (GUI wrapper path)
#   3. passes through untouched when ELECTRON_RUN_AS_NODE is set (CLI node mode)
# plus exec-replacement semantics, fail-fast on a missing real binary, and the
# "compiled binary, not a #! script" property orcad's resolver depends on.
# Usage: ./tests/test_orca_sidecar_wrapper.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$REPO_ROOT/scripts/orca-ide-trampoline.c"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

CC="${CC:-cc}"
PASS=0
FAIL=0
ok()   { echo "ok   - $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL - $1"; FAIL=$((FAIL + 1)); }

if [[ ! -f "$SRC" ]]; then
  echo "FAIL - trampoline source not found at $SRC"
  echo ""
  echo "passed=$PASS failed=$FAIL"
  exit 1
fi

# Stub "orca-ide.real": records the argv it was exec'd with (one argument per
# line; the kernel drops argv[0] when execing a shebang script) into
# $STUB_OUT, then exits with $STUB_EXIT (default 0) so tests can observe
# exec-replacement semantics.
STUB="$TMP/orca-ide-real-stub"
cat <<'EOF' > "$STUB"
#!/usr/bin/env bash
: "${STUB_EXIT:=0}"
: "${STUB_OUT:?STUB_OUT must be set}"
: > "$STUB_OUT"
for a in "$@"; do
  printf '%s\n' "$a" >> "$STUB_OUT"
done
exit "$STUB_EXIT"
EOF
chmod +x "$STUB"

OUT="$TMP/argv.out"

build_tramp() { # build_tramp <output-binary> <real-binary-path>
  local dest="$1" real="$2"
  "$CC" -O2 -Wall -Wextra -Werror -DORCA_IDE_REAL="\"$real\"" \
    -o "$dest" "$SRC" 2>"$TMP/compile.err"
}

TRAMPOLINE="$TMP/orca-ide"
if ! build_tramp "$TRAMPOLINE" "$STUB"; then
  echo "FAIL - trampoline did not compile with -Wall -Wextra -Werror:"
  cat "$TMP/compile.err"
  echo ""
  echo "passed=$PASS failed=$FAIL"
  exit 1
fi
ok "trampoline compiles cleanly with -Wall -Wextra -Werror"

# --- 1. injects --no-sandbox when absent (orcad sidecar spawn) ---
STUB_OUT="$OUT" "$TRAMPOLINE" --serve --port 16769 --bind 127.0.0.1 >/dev/null 2>&1
rc=$?
[[ "$rc" -eq 0 ]] && ok "sidecar spawn: exits 0" || fail "sidecar spawn: exits 0 (rc=$rc)"
[[ "$(head -1 "$OUT")" == "--no-sandbox" ]] \
  && ok "sidecar spawn: injects --no-sandbox as first arg" \
  || fail "sidecar spawn: injects --no-sandbox as first arg (got '$(head -1 "$OUT")')"
n="$(grep -cxF -e '--no-sandbox' "$OUT")"
[[ "$n" == "1" ]] && ok "sidecar spawn: injects exactly one --no-sandbox" || fail "sidecar spawn: injects exactly one --no-sandbox (found $n)"
expected="$(printf '%s\n' --serve --port 16769 --bind 127.0.0.1)"
actual="$(tail -n +2 "$OUT")"
[[ "$actual" == "$expected" ]] \
  && ok "sidecar spawn: preserves original args in order" \
  || fail "sidecar spawn: preserves original args in order (got '$actual')"

# Zero-extra-arg edge: injection arithmetic (argc + 2 slots) stays correct.
STUB_OUT="$OUT" "$TRAMPOLINE" >/dev/null 2>&1
[[ "$(cat "$OUT")" == "--no-sandbox" ]] \
  && ok "no-arg spawn: injects only --no-sandbox" \
  || fail "no-arg spawn: injects only --no-sandbox (got '$(cat "$OUT")')"

# --- 2. never duplicates --no-sandbox when already present (GUI wrapper) ---
STUB_OUT="$OUT" "$TRAMPOLINE" --no-sandbox --disable-dev-shm-usage --disable-gpu-sandbox --foo=bar >/dev/null 2>&1
rc=$?
n="$(grep -cxF -e '--no-sandbox' "$OUT")"
[[ "$rc" -eq 0 && "$n" == "1" ]] \
  && ok "gui wrapper: no duplicate --no-sandbox" \
  || fail "gui wrapper: no duplicate --no-sandbox (rc=$rc, found $n)"
expected="$(printf '%s\n' --no-sandbox --disable-dev-shm-usage --disable-gpu-sandbox --foo=bar)"
actual="$(cat "$OUT")"
[[ "$actual" == "$expected" ]] \
  && ok "gui wrapper: argv unchanged" \
  || fail "gui wrapper: argv unchanged (got '$actual')"

# --- 3. ELECTRON_RUN_AS_NODE passthrough (CLI node mode) ---
ELECTRON_RUN_AS_NODE=1 STUB_OUT="$OUT" "$TRAMPOLINE" --serve --port 16769 --no-pairing >/dev/null 2>&1
rc=$?
n="$(grep -cxF -e '--no-sandbox' "$OUT")"
[[ "$rc" -eq 0 && "$n" == "0" ]] \
  && ok "node mode: no --no-sandbox injected" \
  || fail "node mode: no --no-sandbox injected (rc=$rc, found $n)"
expected="$(printf '%s\n' --serve --port 16769 --no-pairing)"
actual="$(cat "$OUT")"
[[ "$actual" == "$expected" ]] \
  && ok "node mode: argv passed through untouched" \
  || fail "node mode: argv passed through untouched (got '$actual')"

# --- 4. exec-replacement: the real binary's exit code propagates ---
STUB_EXIT=42 STUB_OUT="$OUT" "$TRAMPOLINE" --serve >/dev/null 2>&1
rc=$?
[[ "$rc" -eq 42 ]] && ok "exit code propagates from real binary (42)" || fail "exit code propagates from real binary (rc=$rc)"

# --- 5. missing real binary fails fast with a clear error ---
BROKEN="$TMP/orca-ide-broken"
if build_tramp "$BROKEN" "$TMP/definitely-missing-binary"; then
  err="$("$BROKEN" --serve 2>&1)"; rc=$?
  if [[ "$rc" -ne 0 ]] && grep -qiF 'failed to exec' <<<"$err"; then
    ok "missing real binary: non-zero exit with clear error"
  else
    fail "missing real binary: non-zero exit with clear error (rc=$rc, err='$err')"
  fi
else
  fail "missing real binary: trampoline compiled (unexpected compile failure)"
  cat "$TMP/compile.err"
fi

# --- 6. must be a compiled binary, not a #! script (orcad skips script candidates) ---
if [[ "$(head -c 2 "$TRAMPOLINE")" == '#!' ]]; then
  fail "trampoline is a compiled binary, not a #! script"
else
  ok "trampoline is a compiled binary, not a #! script"
fi

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]