#!/usr/bin/env bash
# Hermetic unit tests for scripts/backup-personal.sh using mock docker/restic/rclone shims.
# Never touches real Docker, real restic/rclone repos, real $HOME, or the repo .env.
# Usage: ./tests/test_backup_personal.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/backup-personal.sh"
PLIST="$REPO_ROOT/config/launchd/local.orca-personal.backup.plist.example"

PASS=0
FAIL=0
ok()   { echo "ok   - $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL - $1"; FAIL=$((FAIL + 1)); }

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT

# Helper: build a controlled PATH containing only explicitly requested system tools + our mocks.
# Prevents real /opt/homebrew/bin/restic or /usr/local/bin/rclone from leaking into fail-fast tests.
build_safe_bin() {
  local dest="$1"
  mkdir -p "$dest"
  local tool real_path
  for tool in bash sh env dirname basename cd pwd mkdir mktemp chmod cp rm mv cat sed awk tr grep head tail date ls wc id tar git python3; do
    real_path="$(command -v "$tool" 2>/dev/null || true)"
    if [[ -n "$real_path" ]]; then
      ln -sf "$real_path" "$dest/$tool"
    fi
  done
}

# --- 1. Static CLI & config validation ---
SAFE_BIN="$TMP_ROOT/safe_bin"
build_safe_bin "$SAFE_BIN"
EMPTY_ENV="$TMP_ROOT/empty.env"
: > "$EMPTY_ENV"
FAKE_HOME="$TMP_ROOT/fake_home"
mkdir -p "$FAKE_HOME"

if PATH="$SAFE_BIN" HOME="$FAKE_HOME" BACKUP_ENV_FILE="$EMPTY_ENV" "$SCRIPT" --help 2>&1 | grep -q "Usage:"; then
  ok "--help prints usage and exits 0"
else
  fail "--help prints usage and exits 0"
fi

if PATH="$SAFE_BIN" HOME="$FAKE_HOME" BACKUP_ENV_FILE="$EMPTY_ENV" "$SCRIPT" --bogus >/dev/null 2>&1; then
  fail "rejects unknown option"
else
  ok "rejects unknown option"
fi

for bad_user in root BadUser "1abc" "bad user"; do
  if PATH="$SAFE_BIN" HOME="$FAKE_HOME" BACKUP_ENV_FILE="$EMPTY_ENV" PERSONAL_USER="$bad_user" "$SCRIPT" --dry-run >/dev/null 2>&1; then
    fail "rejects invalid PERSONAL_USER '$bad_user'"
  else
    ok "rejects invalid PERSONAL_USER '$bad_user'"
  fi
done

for bad_keep in 0 -1 abc ""; do
  if [[ "$bad_keep" == "" ]]; then
    continue
  fi
  if PATH="$SAFE_BIN" HOME="$FAKE_HOME" BACKUP_ENV_FILE="$EMPTY_ENV" BACKUP_KEEP_WEEKLY="$bad_keep" "$SCRIPT" --dry-run >/dev/null 2>&1; then
    fail "rejects invalid BACKUP_KEEP_WEEKLY '$bad_keep'"
  else
    ok "rejects invalid BACKUP_KEEP_WEEKLY '$bad_keep'"
  fi
  if PATH="$SAFE_BIN" HOME="$FAKE_HOME" BACKUP_ENV_FILE="$EMPTY_ENV" BACKUP_KEEP_MONTHLY="$bad_keep" "$SCRIPT" --dry-run >/dev/null 2>&1; then
    fail "rejects invalid BACKUP_KEEP_MONTHLY '$bad_keep'"
  else
    ok "rejects invalid BACKUP_KEEP_MONTHLY '$bad_keep'"
  fi
done

if PATH="$SAFE_BIN" HOME="$FAKE_HOME" BACKUP_ENV_FILE="$EMPTY_ENV" BACKUP_PERSONAL_HOME_VOLUME="orca-sandbox_orca_sandbox_home" "$SCRIPT" --dry-run >/dev/null 2>&1; then
  fail "refuses throwaway orca_sandbox_home volume"
else
  ok "refuses throwaway orca_sandbox_home volume"
fi

# --- Fixture builder for mock docker/restic/rclone tests ---
make_fixture() {
  local name="$1"
  local dir="$TMP_ROOT/$name"
  mkdir -p "$dir/bin" "$dir/home/.config/google-health-mcp" "$dir/stage_parent" \
           "$dir/profile/credentials" "$dir/egress_config" \
           "$dir/vol_home/.orca/telegram" "$dir/vol_home/.config/orca/profiles/default" \
           "$dir/vol_home/.cache/uv" "$dir/vol_home/github/jl-agent-kit" \
           "$dir/vol_home/.config/orca/Cache" "$dir/vol_home/sub" \
           "$dir/vol_tc" "$dir/state"

  build_safe_bin "$dir/bin"

  # Host config & optional files
  cat > "$dir/test.env" <<EOF
COMPOSE_PROJECT_NAME=orca-sandbox
PERSONAL_USER=jl-personal
JL_WIKI_PATH=$dir/jl-wiki
PERSONAL_PROFILE_DIR=$dir/profile
EGRESS_CONFIG_DIR=$dir/egress_config
RESTIC_REPOSITORY=rclone:gdrive-personal:backups/orca-personal
RESTIC_PASSWORD=super-secret-test-pass
EOF
  chmod 600 "$dir/test.env"

  echo '{"skills":["jl-wiki"]}' > "$dir/profile/manifest.json"
  echo '{"token":"secret"}' > "$dir/profile/credentials/token.json"
  echo 'example.com' > "$dir/egress_config/allowed-domains.txt"
  echo 'docs.python.org' > "$dir/egress_config/temp-domains.txt"
  echo 'docs.python.org 2099-01-01' > "$dir/egress_config/temp-domains-expiry.txt"
  echo 'should-skip' > "$dir/egress_config/allowed-domains.tmp.123.txt"
  echo 'sync.server.url=http://127.0.0.1:8080' > "$dir/home/.taskrc"
  echo '{"refresh":"tok"}' > "$dir/home/.config/google-health-mcp/google_tokens.json"

  # Real temp git repo for jl-wiki
  mkdir -p "$dir/jl-wiki"
  git -C "$dir/jl-wiki" init -b main >/dev/null 2>&1
  git -C "$dir/jl-wiki" config user.name "Test User"
  git -C "$dir/jl-wiki" config user.email "test@example.com"
  echo "# Test Wiki" > "$dir/jl-wiki/README.md"
  git -C "$dir/jl-wiki" add README.md
  git -C "$dir/jl-wiki" commit -m "init wiki" >/dev/null 2>&1

  # Fake Docker volume contents (kept + excluded)
  echo "enc-bot-data" > "$dir/vol_home/.orca/telegram/bots.enc"
  echo "sqlite-bytes" > "$dir/vol_home/.config/orca/profiles/default/profile-state.db"
  echo "wal-bytes" > "$dir/vol_home/.config/orca/profiles/default/profile-state.db-wal"
  echo "cache-data" > "$dir/vol_home/.cache/uv/blob"
  echo "kit-data" > "$dir/vol_home/github/jl-agent-kit/README.md"
  echo "browser-cache" > "$dir/vol_home/.config/orca/Cache/entry"
  echo "log-noise" > "$dir/vol_home/sub/debug.log"
  echo "tc-sqlite" > "$dir/vol_tc/taskchampion.sqlite3"

  # Event timeline & capture files
  : > "$dir/state/events.log"
  printf '%s' "true" > "$dir/state/running_jl-personal"
  printf '%s' "true" > "$dir/state/running_orca-taskchampion-sync"

  # Mock docker shim
  cat > "$dir/bin/docker" <<'MOCK_DOCKER'
#!/usr/bin/env bash
set -euo pipefail
FIX="${MOCK_FIXTURE_DIR}"
STATE="$FIX/state"
log() { printf '%s\n' "$*" >> "$STATE/events.log"; }

sub="${1:-}"
shift || true
case "$sub" in
  info)
    exit 0
    ;;
  volume)
    if [[ "${1:-}" == "inspect" ]]; then
      vol="${2:-}"
      if [[ -f "$STATE/missing_volume_${vol}" ]]; then
        exit 1
      fi
      exit 0
    fi
    exit 0
    ;;
  image)
    if [[ "${1:-}" == "inspect" ]]; then
      exit 0
    fi
    exit 0
    ;;
  images)
    echo "orca-sandbox-orca-personal:latest"
    exit 0
    ;;
  inspect)
    # docker inspect -f '{{.State.Running}}' <container>
    name="${@: -1}"
    if [[ -f "$STATE/running_${name}" ]]; then
      cat "$STATE/running_${name}"
      exit 0
    fi
    exit 1
    ;;
  stop)
    name="${1:-}"
    log "docker:stop:${name}"
    printf '%s' "false" > "$STATE/running_${name}"
    exit 0
    ;;
  start)
    name="${1:-}"
    log "docker:start:${name}"
    printf '%s' "true" > "$STATE/running_${name}"
    exit 0
    ;;
  run)
    # Parse -v <vol>:/vol:ro and collect tar args after image name
    vol=""
    saw_entrypoint=0
    tar_args=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -v)
          vol="${2%%:*}"
          shift 2
          ;;
        --entrypoint)
          saw_entrypoint=1
          shift 2
          ;;
        --rm|--user|--network)
          if [[ "$1" == "--rm" ]]; then shift; else shift 2; fi
          ;;
        *)
          # First remaining arg is image name; rest are tar args
          shift
          tar_args=("$@")
          break
          ;;
      esac
    done
    log "docker:run:${vol}"
    if [[ -n "${MOCK_FAIL_VOLUME:-}" && "$vol" == "$MOCK_FAIL_VOLUME" ]]; then
      echo "simulated tar failure for $vol" >&2
      exit 1
    fi
    case "$vol" in
      *orca_personal_home*) src="$FIX/vol_home" ;;
      *orca_taskchampion_data*) src="$FIX/vol_tc" ;;
      *) echo "unknown mock volume: $vol" >&2; exit 1 ;;
    esac
    # Replace -C /vol with -C $src
    real_args=()
    skip_next=0
    for a in "${tar_args[@]}"; do
      if [[ "$skip_next" -eq 1 ]]; then
        real_args+=("$src")
        skip_next=0
      elif [[ "$a" == "-C" ]]; then
        real_args+=("-C")
        skip_next=1
      else
        real_args+=("$a")
      fi
    done
    exec tar "${real_args[@]}"
    ;;
  *)
    echo "unexpected mock docker subcommand: $sub $*" >&2
    exit 1
    ;;
esac
MOCK_DOCKER
  chmod +x "$dir/bin/docker"

  # Mock rclone shim
  cat > "$dir/bin/rclone" <<'MOCK_RCLONE'
#!/usr/bin/env bash
exit 0
MOCK_RCLONE
  chmod +x "$dir/bin/rclone"

  # Mock restic shim
  cat > "$dir/bin/restic" <<'MOCK_RESTIC'
#!/usr/bin/env bash
set -euo pipefail
FIX="${MOCK_FIXTURE_DIR}"
STATE="$FIX/state"
log() { printf '%s\n' "$*" >> "$STATE/events.log"; }

cmd="${1:-}"
shift || true
case "$cmd" in
  cat)
    log "restic:cat:${1:-}"
    if [[ "${MOCK_FAIL_RESTIC_CAT:-0}" == "1" ]]; then
      echo "Fatal: unable to open config file" >&2
      exit 1
    fi
    exit 0
    ;;
  backup)
    log "restic:backup:$*"
    printf '%s' "$PWD" > "$STATE/last_stage_dir"
    python3 - "$PWD" "$STATE" "$FIX/jl-wiki" <<'PYCHK'
import os, stat, subprocess, sys
stage, state, wiki_repo = sys.argv[1], sys.argv[2], sys.argv[3]
mode = oct(stat.S_IMODE(os.stat(stage).st_mode))
with open(os.path.join(state, "stage_mode"), "w") as fh:
    fh.write(mode)
expected = [
    "backup-manifest.txt",
    "host/.env",
    "host/profiles/jl-personal/manifest.json",
    "host/profiles/jl-personal/credentials/token.json",
    "host/config/allowed-domains.txt",
    "host/config/temp-domains.txt",
    "host/config/temp-domains-expiry.txt",
    "host/optional/.taskrc",
    "host/optional/google-health-mcp/google_tokens.json",
    "jl-wiki/jl-wiki.bundle",
    "volumes/orca_taskchampion_data.tar",
    "volumes/orca_personal_home.tar",
]
missing = [p for p in expected if not os.path.isfile(os.path.join(stage, p))]
unexpected = [p for p in ["host/config/allowed-domains.tmp.123.txt"] if os.path.exists(os.path.join(stage, p))]
with open(os.path.join(state, "stage_missing"), "w") as fh:
    fh.write("\n".join(missing))
with open(os.path.join(state, "stage_unexpected"), "w") as fh:
    fh.write("\n".join(unexpected))
bundle = os.path.join(stage, "jl-wiki/jl-wiki.bundle")
rc = subprocess.call(["git", "-C", wiki_repo, "bundle", "verify", bundle], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
with open(os.path.join(state, "bundle_verify_rc"), "w") as fh:
    fh.write(str(rc))
listing = subprocess.check_output(["tar", "-tf", os.path.join(stage, "volumes/orca_personal_home.tar")]).decode()
with open(os.path.join(state, "home_tar_list"), "w") as fh:
    fh.write(listing)
tc_listing = subprocess.check_output(["tar", "-tf", os.path.join(stage, "volumes/orca_taskchampion_data.tar")]).decode()
with open(os.path.join(state, "tc_tar_list"), "w") as fh:
    fh.write(tc_listing)
PYCHK
    if [[ "${MOCK_FAIL_RESTIC_BACKUP:-0}" == "1" ]]; then
      echo "simulated restic backup failure" >&2
      exit 1
    fi
    exit 0
    ;;
  forget)
    log "restic:forget:$*"
    exit 0
    ;;
  check)
    log "restic:check"
    exit 0
    ;;
  *)
    echo "unexpected mock restic command: $cmd $*" >&2
    exit 1
    ;;
esac
MOCK_RESTIC
  chmod +x "$dir/bin/restic"

  printf '%s' "$dir"
}

run_in_fixture() {
  local dir="$1"
  shift
  PATH="$dir/bin" \
  HOME="$dir/home" \
  BACKUP_ENV_FILE="$dir/test.env" \
  BACKUP_STAGE_PARENT="$dir/stage_parent" \
  MOCK_FIXTURE_DIR="$dir" \
  "$@" "$SCRIPT"
}

# --- 2. --dry-run (AC 1) ---
DRY_DIR="$(make_fixture dry_run)"
rm -f "$DRY_DIR/bin/restic" "$DRY_DIR/bin/rclone"
dry_out="$(PATH="$DRY_DIR/bin" HOME="$DRY_DIR/home" BACKUP_ENV_FILE="$DRY_DIR/test.env" BACKUP_STAGE_PARENT="$DRY_DIR/stage_parent" MOCK_FIXTURE_DIR="$DRY_DIR" \
  RESTIC_REPOSITORY="" RESTIC_PASSWORD="" "$SCRIPT" --dry-run 2>&1)"
dry_rc=$?
if [[ "$dry_rc" -eq 0 ]]; then
  ok "--dry-run exits 0 without restic/rclone or RESTIC_REPOSITORY"
else
  fail "--dry-run exits 0 without restic/rclone or RESTIC_REPOSITORY (rc=$dry_rc)"
fi
if ! grep -qE 'docker:(stop|start|run)|restic:(backup|forget|check)' "$DRY_DIR/state/events.log"; then
  ok "--dry-run never stops containers or runs backup/forget/check"
else
  fail "--dry-run never stops containers or runs backup/forget/check"
fi
for needle in "jl-personal" "orca-taskchampion-sync" "orca-sandbox_orca_personal_home" "orca-sandbox_orca_taskchampion_data" "$DRY_DIR/jl-wiki" "$DRY_DIR/test.env" "$DRY_DIR/profile" ".cache" "github/jl-agent-kit" "*.log"; do
  if grep -qF -- "$needle" <<<"$dry_out"; then
    ok "--dry-run output includes '$needle'"
  else
    fail "--dry-run output includes '$needle'"
  fi
done
if grep -qF "super-secret-test-pass" <<<"$dry_out"; then
  fail "--dry-run does not leak password value"
else
  ok "--dry-run does not leak password value"
fi

# --- 3. Fail-fast checks BEFORE stopping containers (AC 2) ---
assert_fail_fast() {
  local label="$1"
  local fix_dir="$2"
  shift 2
  if run_in_fixture "$fix_dir" "$@" >/dev/null 2>&1; then
    fail "$label (expected non-zero exit)"
  else
    if grep -q 'docker:stop' "$fix_dir/state/events.log"; then
      fail "$label (stopped a container before failing!)"
    else
      ok "$label (failed before stopping containers)"
    fi
  fi
}

FF1="$(make_fixture ff_no_restic)"; rm -f "$FF1/bin/restic"
assert_fail_fast "missing restic" "$FF1" env

FF2="$(make_fixture ff_no_rclone)"; rm -f "$FF2/bin/rclone"
assert_fail_fast "missing rclone for rclone: repo" "$FF2" env

FF3="$(make_fixture ff_no_repo)"
assert_fail_fast "missing RESTIC_REPOSITORY" "$FF3" env RESTIC_REPOSITORY=""

FF4="$(make_fixture ff_no_pass)"
assert_fail_fast "missing RESTIC_PASSWORD*" "$FF4" env RESTIC_PASSWORD="" RESTIC_PASSWORD_FILE="" RESTIC_PASSWORD_COMMAND=""

FF5="$(make_fixture ff_bad_passfile)"
assert_fail_fast "unreadable RESTIC_PASSWORD_FILE" "$FF5" env RESTIC_PASSWORD="" RESTIC_PASSWORD_FILE="$FF5/does-not-exist"

FF6="$(make_fixture ff_cat_fail)"
assert_fail_fast "uninitialized/unreachable repo (restic cat config fails)" "$FF6" env MOCK_FAIL_RESTIC_CAT=1

FF7="$(make_fixture ff_missing_vol)"
: > "$FF7/state/missing_volume_orca-sandbox_orca_personal_home"
assert_fail_fast "missing Docker volume" "$FF7" env

FF8="$(make_fixture ff_missing_wiki)"
rm -rf "$FF8/jl-wiki"
assert_fail_fast "missing jl-wiki repo" "$FF8" env

# --- 4. Full successful run (AC 3 & AC 4) ---
OK_DIR="$(make_fixture full_ok)"
if run_in_fixture "$OK_DIR" env >/dev/null 2>&1; then
  ok "full backup run exits 0"
else
  fail "full backup run exits 0"
fi

if [[ "$(cat "$OK_DIR/state/stage_mode" 2>/dev/null || true)" == "0o700" ]]; then
  ok "staging directory created with 0700 permissions"
else
  fail "staging directory created with 0700 permissions (got '$(cat "$OK_DIR/state/stage_mode" 2>/dev/null || true)')"
fi

LAST_STAGE="$(cat "$OK_DIR/state/last_stage_dir" 2>/dev/null || true)"
if [[ -n "$LAST_STAGE" && ! -e "$LAST_STAGE" ]]; then
  ok "staging directory removed after success"
else
  fail "staging directory removed after success (still exists: '$LAST_STAGE')"
fi

if [[ ! -s "$OK_DIR/state/stage_missing" ]]; then
  ok "all expected host configs, jl-wiki bundle, and volume tars staged"
else
  fail "missing staged files: $(cat "$OK_DIR/state/stage_missing")"
fi

if [[ ! -s "$OK_DIR/state/stage_unexpected" ]]; then
  ok "temporary *.tmp.* allowlist files excluded from staging"
else
  fail "unexpected staged files: $(cat "$OK_DIR/state/stage_unexpected")"
fi

if [[ "$(cat "$OK_DIR/state/bundle_verify_rc" 2>/dev/null || true)" == "0" ]]; then
  ok "staged jl-wiki.bundle passes git bundle verify"
else
  fail "staged jl-wiki.bundle passes git bundle verify"
fi

home_list="$OK_DIR/state/home_tar_list"
for keep in ".orca/telegram/bots.enc" "profile-state.db" "profile-state.db-wal"; do
  if grep -qF "$keep" "$home_list"; then
    ok "orca_personal_home tar includes '$keep'"
  else
    fail "orca_personal_home tar includes '$keep'"
  fi
done
for drop in ".cache/uv/blob" "github/jl-agent-kit/README.md" ".config/orca/Cache/entry" "debug.log"; do
  if grep -qF "$drop" "$home_list"; then
    fail "orca_personal_home tar excludes '$drop'"
  else
    ok "orca_personal_home tar excludes '$drop'"
  fi
done

if grep -qF "taskchampion.sqlite3" "$OK_DIR/state/tc_tar_list"; then
  ok "orca_taskchampion_data tar includes taskchampion.sqlite3"
else
  fail "orca_taskchampion_data tar includes taskchampion.sqlite3"
fi

# Verify timeline ordering: stop -> run -> reverse start -> backup -> forget --prune -> check
python3 - "$OK_DIR/state/events.log" <<'PYORDER'
import sys
lines = [l.strip() for l in open(sys.argv[1]) if l.strip()]
def idx(prefix):
    for i, l in enumerate(lines):
        if l.startswith(prefix):
            return i
    raise AssertionError(f"missing event starting with {prefix!r} in {lines}")

i_stop_p = idx("docker:stop:jl-personal")
i_stop_t = idx("docker:stop:orca-taskchampion-sync")
i_run_t = idx("docker:run:orca-sandbox_orca_taskchampion_data")
i_run_p = idx("docker:run:orca-sandbox_orca_personal_home")
i_start_t = idx("docker:start:orca-taskchampion-sync")
i_start_p = idx("docker:start:jl-personal")
i_backup = idx("restic:backup:")
i_forget = idx("restic:forget:")
i_check = idx("restic:check")

assert i_stop_p < i_stop_t < i_run_t < i_run_p < i_start_t < i_start_p < i_backup < i_forget < i_check, lines
assert "--prune" in lines[i_forget], lines[i_forget]
assert "--group-by host,tags" in lines[i_forget], lines[i_forget]
assert "--keep-weekly 8" in lines[i_forget], lines[i_forget]
assert "--keep-monthly 6" in lines[i_forget], lines[i_forget]
PYORDER
if [[ $? -eq 0 ]]; then
  ok "timeline order verified (stop -> snapshot -> reverse start -> backup -> forget --prune -> check)"
else
  fail "timeline order verified"
fi

# --- 5. Partial running containers ---
PART_DIR="$(make_fixture partial_running)"
printf '%s' "false" > "$PART_DIR/state/running_orca-taskchampion-sync"
if run_in_fixture "$PART_DIR" env >/dev/null 2>&1; then
  if grep -q 'docker:stop:jl-personal' "$PART_DIR/state/events.log" \
    && grep -q 'docker:start:jl-personal' "$PART_DIR/state/events.log" \
    && ! grep -q 'docker:stop:orca-taskchampion-sync' "$PART_DIR/state/events.log" \
    && ! grep -q 'docker:start:orca-taskchampion-sync' "$PART_DIR/state/events.log"; then
    ok "only running container stopped and restarted"
  else
    fail "only running container stopped and restarted"
  fi
else
  fail "partial running container run exited 0"
fi

# --- 6. Simulated mid-run failure during volume capture (AC 3) ---
FAIL_VOL_DIR="$(make_fixture fail_volume)"
if run_in_fixture "$FAIL_VOL_DIR" env MOCK_FAIL_VOLUME="orca-sandbox_orca_personal_home" >/dev/null 2>&1; then
  fail "volume capture failure exits non-zero"
else
  ok "volume capture failure exits non-zero"
fi
if grep -q 'docker:start:orca-taskchampion-sync' "$FAIL_VOL_DIR/state/events.log" \
  && grep -q 'docker:start:jl-personal' "$FAIL_VOL_DIR/state/events.log"; then
  ok "EXIT trap restarted both containers after volume capture failure"
else
  fail "EXIT trap restarted both containers after volume capture failure"
fi
if [[ "$(cat "$FAIL_VOL_DIR/state/running_jl-personal")" == "true" && "$(cat "$FAIL_VOL_DIR/state/running_orca-taskchampion-sync")" == "true" ]]; then
  ok "both containers end in running state after volume capture failure"
else
  fail "both containers end in running state after volume capture failure"
fi
if [[ -z "$(ls -A "$FAIL_VOL_DIR/stage_parent")" ]]; then
  ok "staging directory cleaned up after volume capture failure"
else
  fail "staging directory cleaned up after volume capture failure"
fi
if grep -q 'restic:backup:' "$FAIL_VOL_DIR/state/events.log"; then
  fail "restic backup skipped after volume capture failure"
else
  ok "restic backup skipped after volume capture failure"
fi

# --- 7. Simulated mid-run failure during restic backup (AC 3) ---
FAIL_BK_DIR="$(make_fixture fail_backup)"
if run_in_fixture "$FAIL_BK_DIR" env MOCK_FAIL_RESTIC_BACKUP=1 >/dev/null 2>&1; then
  fail "restic backup failure exits non-zero"
else
  ok "restic backup failure exits non-zero"
fi
if [[ "$(cat "$FAIL_BK_DIR/state/running_jl-personal")" == "true" && "$(cat "$FAIL_BK_DIR/state/running_orca-taskchampion-sync")" == "true" ]]; then
  ok "containers running after restic backup failure"
else
  fail "containers running after restic backup failure"
fi
if [[ -z "$(ls -A "$FAIL_BK_DIR/stage_parent")" ]]; then
  ok "staging directory cleaned up after restic backup failure"
else
  fail "staging directory cleaned up after restic backup failure"
fi
if grep -qE 'restic:(forget|check)' "$FAIL_BK_DIR/state/events.log"; then
  fail "restic forget/check skipped after backup failure"
else
  ok "restic forget/check skipped after backup failure"
fi

# --- 8. Static hygiene & plist lint (AC 5) ---
for target in "$SCRIPT" "$PLIST" "$REPO_ROOT/.env.example" "$REPO_ROOT/README.md"; do
  if grep -q '/Users/' "$target"; then
    fail "no hardcoded /Users/ paths in $(basename "$target")"
  else
    ok "no hardcoded /Users/ paths in $(basename "$target")"
  fi
done

if command -v plutil >/dev/null 2>&1; then
  if plutil -lint "$PLIST" >/dev/null 2>&1; then
    ok "launchd plist template passes plutil -lint"
  else
    fail "launchd plist template passes plutil -lint"
  fi
fi

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
