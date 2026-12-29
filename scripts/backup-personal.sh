#!/usr/bin/env bash
# Create a client-side encrypted restic + rclone offsite backup of the orca-personal stack.
#
# What is backed up:
#   - Verified git bundle of ~/jl-wiki (outside the container mount)
#   - Host gitignored config/secrets (.env, profiles/<PERSONAL_USER>/, config/{allowed,temp}-domains*.txt)
#   - Optional host ~/.taskrc and ~/.config/google-health-mcp/
#   - Docker volumes: orca_taskchampion_data and orca_personal_home (excluding caches & github/jl-agent-kit)
#
# Consistency & safety:
#   - Runs all fail-fast checks (binaries, env, Docker, volumes, jl-wiki, restic repo) BEFORE stopping containers.
#   - Stops running orca-personal and taskchampion-sync containers only during snapshot capture.
#   - Guarantees via an EXIT trap that stopped containers are restarted (reverse order) and the 0700
#     staging directory is removed on both success and failure/interrupt.
#   - Never touches throwaway orca_sandbox_home.
#
# Usage:
#   ./scripts/backup-personal.sh [--dry-run] [-h|--help]
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="${BACKUP_ENV_FILE:-$REPO_ROOT/.env}"

DRY_RUN=0
STAGE_DIR=""
STOPPED_CONTAINERS=()

usage() {
  cat <<'EOF'
Usage: ./scripts/backup-personal.sh [options]

Options:
  --dry-run    Inspect configuration read-only and print planned backup steps without
               stopping containers, staging files, or writing to the remote repository.
  -h, --help   Show this help message.

Environment (caller env overrides .env; override .env path via BACKUP_ENV_FILE):
  RESTIC_REPOSITORY              Required for real runs (e.g. rclone:gdrive-personal:backups/orca-personal)
  RESTIC_PASSWORD_COMMAND        Recommended (e.g. macOS Keychain lookup)
  RESTIC_PASSWORD_FILE           Alternative path to a 0600 passphrase file
  RESTIC_PASSWORD                Alternative passphrase env var
  RCLONE_CONFIG                  Optional path to rclone config file
  BACKUP_KEEP_WEEKLY             Weekly snapshots to keep (default: 8)
  BACKUP_KEEP_MONTHLY            Monthly snapshots to keep (default: 6)
  BACKUP_TAG                     Restic snapshot tag (default: orca-personal)
  BACKUP_PERSONAL_HOME_VOLUME    Override personal home volume (default: <project>_orca_personal_home)
  BACKUP_TASKCHAMPION_VOLUME     Override TaskChampion volume (default: <project>_orca_taskchampion_data)
  BACKUP_HELPER_IMAGE            Override helper container image containing GNU tar
  BACKUP_HOST_TASKRC             Override host .taskrc path (default: $HOME/.taskrc)
  BACKUP_HOST_GOOGLE_HEALTH_DIR  Override host google-health-mcp dir (default: $HOME/.config/google-health-mcp)
  BACKUP_STAGE_PARENT            Override staging parent directory (default: ${TMPDIR:-/tmp})
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option '$1'." >&2
      usage >&2
      exit 1
      ;;
  esac
done

# Read a single key from $ENV_FILE without sourcing/executing it.
# Prints the last matching non-comment KEY=VALUE entry with \r and matching outer quotes stripped.
read_env_value() {
  local key="$1"
  local value=""
  if [[ -f "$ENV_FILE" ]]; then
    value="$(sed -nE "s/^${key}=//p" "$ENV_FILE" | tail -n 1)"
    value="${value//$'\r'/}"
    if [[ "$value" == \"*\" && ${#value} -ge 2 ]]; then
      value="${value#\"}"
      value="${value%\"}"
    elif [[ "$value" == \'*\' && ${#value} -ge 2 ]]; then
      value="${value#\'}"
      value="${value%\'}"
    fi
  fi
  printf '%s' "$value"
}

expand_home() {
  local val="$1"
  case "$val" in
    "~")
      val="$HOME"
      ;;
    "~/"*)
      val="${HOME}/${val#\~/}"
      ;;
  esac
  val="${val//\$\{HOME\}/$HOME}"
  val="${val//\$HOME/$HOME}"
  printf '%s' "$val"
}

resolve_path() {
  local val
  val="$(expand_home "$1")"
  if [[ -n "$val" && "$val" != /* ]]; then
    val="${REPO_ROOT}/${val}"
  fi
  printf '%s' "$val"
}

# Caller environment wins (even if set to empty string); else non-empty .env value; else default.
resolve_var() {
  local key="$1"
  local default_val="$2"
  local val=""
  if [[ -n "${!key+x}" ]]; then
    val="${!key}"
  else
    val="$(read_env_value "$key")"
    if [[ -z "$val" ]]; then
      val="$default_val"
    fi
  fi
  printf '%s' "$val"
}

# Resolve non-secret configuration
COMPOSE_PROJECT_NAME="$(resolve_var COMPOSE_PROJECT_NAME "orca-sandbox")"
PERSONAL_USER="$(resolve_var PERSONAL_USER "jl-personal")"
if [[ ! "$PERSONAL_USER" =~ ^[a-z][a-z0-9_-]{0,31}$ || "$PERSONAL_USER" == "root" ]]; then
  echo "Error: invalid PERSONAL_USER '$PERSONAL_USER' (must match ^[a-z][a-z0-9_-]{0,31}$ and cannot be root)." >&2
  exit 1
fi

PERSONAL_CONTAINER_NAME="$(resolve_var PERSONAL_CONTAINER_NAME "$PERSONAL_USER")"
TASKCHAMPION_CONTAINER="$(resolve_var TASKCHAMPION_CONTAINER "orca-taskchampion-sync")"

PERSONAL_HOME_VOLUME="$(resolve_var BACKUP_PERSONAL_HOME_VOLUME "${COMPOSE_PROJECT_NAME}_orca_personal_home")"
TASKCHAMPION_VOLUME="$(resolve_var BACKUP_TASKCHAMPION_VOLUME "${COMPOSE_PROJECT_NAME}_orca_taskchampion_data")"

# Safety guard: never touch throwaway orca_sandbox_home
if [[ "$PERSONAL_HOME_VOLUME" == *orca_sandbox_home* || "$TASKCHAMPION_VOLUME" == *orca_sandbox_home* ]]; then
  echo "Error: refusing to back up throwaway volume matching 'orca_sandbox_home' (got '$PERSONAL_HOME_VOLUME', '$TASKCHAMPION_VOLUME')." >&2
  exit 1
fi

JL_WIKI_PATH="$(resolve_var JL_WIKI_PATH "${HOME}/jl-wiki")"
JL_WIKI_PATH="$(expand_home "$JL_WIKI_PATH")"
if [[ -z "$JL_WIKI_PATH" ]]; then
  JL_WIKI_PATH="${HOME}/jl-wiki"
fi

PERSONAL_PROFILE_DIR="$(resolve_var PERSONAL_PROFILE_DIR "${REPO_ROOT}/profiles/${PERSONAL_USER}")"
PERSONAL_PROFILE_DIR="$(resolve_path "$PERSONAL_PROFILE_DIR")"
if [[ -z "$PERSONAL_PROFILE_DIR" ]]; then
  PERSONAL_PROFILE_DIR="${REPO_ROOT}/profiles/${PERSONAL_USER}"
fi

EGRESS_CONFIG_DIR="$(resolve_var EGRESS_CONFIG_DIR "${REPO_ROOT}/config")"
EGRESS_CONFIG_DIR="$(resolve_path "$EGRESS_CONFIG_DIR")"
if [[ -z "$EGRESS_CONFIG_DIR" ]]; then
  EGRESS_CONFIG_DIR="${REPO_ROOT}/config"
fi

HOST_TASKRC_PATH="$(resolve_var BACKUP_HOST_TASKRC "${HOME}/.taskrc")"
HOST_TASKRC_PATH="$(expand_home "$HOST_TASKRC_PATH")"

HOST_GOOGLE_HEALTH_DIR="$(resolve_var BACKUP_HOST_GOOGLE_HEALTH_DIR "${HOME}/.config/google-health-mcp")"
HOST_GOOGLE_HEALTH_DIR="$(expand_home "$HOST_GOOGLE_HEALTH_DIR")"

BACKUP_KEEP_WEEKLY="$(resolve_var BACKUP_KEEP_WEEKLY "8")"
BACKUP_KEEP_MONTHLY="$(resolve_var BACKUP_KEEP_MONTHLY "6")"
if [[ ! "$BACKUP_KEEP_WEEKLY" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: BACKUP_KEEP_WEEKLY must be a positive integer (got '$BACKUP_KEEP_WEEKLY')." >&2
  exit 1
fi
if [[ ! "$BACKUP_KEEP_MONTHLY" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: BACKUP_KEEP_MONTHLY must be a positive integer (got '$BACKUP_KEEP_MONTHLY')." >&2
  exit 1
fi

BACKUP_TAG="$(resolve_var BACKUP_TAG "orca-personal")"
if [[ -z "$BACKUP_TAG" ]]; then
  echo "Error: BACKUP_TAG cannot be empty." >&2
  exit 1
fi

BACKUP_HELPER_IMAGE="$(resolve_var BACKUP_HELPER_IMAGE "")"
BACKUP_STAGE_PARENT="$(resolve_var BACKUP_STAGE_PARENT "${TMPDIR:-/tmp}")"
BACKUP_STAGE_PARENT="$(expand_home "$BACKUP_STAGE_PARENT")"

# Resolve restic / rclone environment variables.
# Export when non-empty; explicitly unset when empty so blank lines in .env never confuse restic.
RESTIC_REPOSITORY="$(resolve_var RESTIC_REPOSITORY "")"
if [[ -n "$RESTIC_REPOSITORY" ]]; then
  export RESTIC_REPOSITORY
else
  unset RESTIC_REPOSITORY
fi

RESTIC_PASSWORD="$(resolve_var RESTIC_PASSWORD "")"
if [[ -n "$RESTIC_PASSWORD" ]]; then
  export RESTIC_PASSWORD
else
  unset RESTIC_PASSWORD
fi

RESTIC_PASSWORD_FILE="$(resolve_var RESTIC_PASSWORD_FILE "")"
RESTIC_PASSWORD_FILE="$(expand_home "$RESTIC_PASSWORD_FILE")"
if [[ -n "$RESTIC_PASSWORD_FILE" ]]; then
  export RESTIC_PASSWORD_FILE
else
  unset RESTIC_PASSWORD_FILE
fi

RESTIC_PASSWORD_COMMAND="$(resolve_var RESTIC_PASSWORD_COMMAND "")"
if [[ -n "$RESTIC_PASSWORD_COMMAND" ]]; then
  export RESTIC_PASSWORD_COMMAND
else
  unset RESTIC_PASSWORD_COMMAND
fi

RCLONE_CONFIG="$(resolve_var RCLONE_CONFIG "")"
RCLONE_CONFIG="$(expand_home "$RCLONE_CONFIG")"
if [[ -n "$RCLONE_CONFIG" ]]; then
  export RCLONE_CONFIG
else
  unset RCLONE_CONFIG
fi

# Reproducible caches & bind-mounted/re-seeded dirs excluded from orca_personal_home.
# NOTE: Do NOT exclude *-wal / *-shm SQLite sidecars, .orca/, or profile-state.db.
PERSONAL_HOME_EXCLUDES=(
  "./.cache"
  "./github/jl-agent-kit"
  "./jl-wiki"
  "./.npm"
  "./.local/share/Trash"
  "./.config/orca/orcad-artifacts"
  "./.config/orca/Cache"
  "./.config/orca/Code Cache"
  "./.config/orca/GPUCache"
  "./.config/orca/DawnCache"
  "./.config/orca/DawnGraphiteCache"
  "./.config/orca/DawnWebGPUCache"
  "./.config/orca/GrShaderCache"
  "./.config/orca/ShaderCache"
  "./.config/orca/Crashpad"
  "./.config/orca/BrowserMetrics"
  "./.config/orca/Service Worker/CacheStorage"
  "./.config/orca/Service Worker/ScriptCache"
  "*/Cache"
  "*/Code Cache"
  "*/GPUCache"
  "*/ShaderCache"
  "*/GrShaderCache"
  "*/DawnCache"
  "*/DawnGraphiteCache"
  "*/DawnWebGPUCache"
  "*.log"
  "*.tmp"
  "*.temp"
  "*.swp"
)

password_source_summary() {
  local sources=()
  if [[ -n "${RESTIC_PASSWORD:-}" ]]; then
    sources+=("RESTIC_PASSWORD")
  fi
  if [[ -n "${RESTIC_PASSWORD_FILE:-}" ]]; then
    sources+=("RESTIC_PASSWORD_FILE")
  fi
  if [[ -n "${RESTIC_PASSWORD_COMMAND:-}" ]]; then
    sources+=("RESTIC_PASSWORD_COMMAND")
  fi
  if [[ ${#sources[@]} -eq 0 ]]; then
    printf '<unset>'
  else
    local IFS=", "
    printf '%s' "${sources[*]}"
  fi
}

detect_helper_image() {
  if [[ -n "$BACKUP_HELPER_IMAGE" ]]; then
    return 0
  fi
  local candidate local_img
  for candidate in orca-sandbox-orca-personal orca-sandbox-orca-sandbox; do
    if docker image inspect "$candidate" >/dev/null 2>&1; then
      BACKUP_HELPER_IMAGE="$candidate"
      return 0
    fi
  done
  for pattern in 'python:3*' 'ubuntu*' 'debian*'; do
    local_img="$(docker images --format '{{.Repository}}:{{.Tag}}' "$pattern" 2>/dev/null | head -n 1 || true)"
    if [[ -n "$local_img" && "$local_img" != "<none>:<none>" ]]; then
      BACKUP_HELPER_IMAGE="$local_img"
      return 0
    fi
  done
  BACKUP_HELPER_IMAGE="debian:bookworm-slim"
}

container_status_ro() {
  local name="$1"
  local running
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    printf 'docker-unavailable'
    return 0
  fi
  if running="$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)"; then
    if [[ "$running" == "true" ]]; then
      printf 'running'
    else
      printf 'stopped'
    fi
  else
    printf 'not-found'
  fi
}

volume_status_ro() {
  local name="$1"
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    printf 'docker-unavailable'
    return 0
  fi
  if docker volume inspect "$name" >/dev/null 2>&1; then
    printf 'present'
  else
    printf 'missing'
  fi
}

path_status() {
  local kind="$1"
  local path="$2"
  case "$kind" in
    file)
      [[ -f "$path" ]] && printf 'present' || printf 'missing'
      ;;
    dir)
      [[ -d "$path" ]] && printf 'present' || printf 'missing'
      ;;
    git)
      if [[ ! -d "$path" ]]; then
        printf 'missing'
      elif command -v git >/dev/null 2>&1 \
        && git -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
        && git -C "$path" rev-parse --verify HEAD >/dev/null 2>&1; then
        printf 'valid-git-repo'
      else
        printf 'invalid-git-repo'
      fi
      ;;
  esac
}

print_dry_run() {
  local helper_display="$BACKUP_HELPER_IMAGE"
  if [[ -z "$helper_display" ]]; then
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
      detect_helper_image
      helper_display="$BACKUP_HELPER_IMAGE"
    else
      helper_display="auto (docker-unavailable)"
    fi
  fi

  echo "[backup] Mode:                DRY RUN (no containers stopped, no staging dir, no remote writes)"
  echo "[backup] Repository:          ${RESTIC_REPOSITORY:-<unset>}"
  echo "[backup] Password source:     $(password_source_summary)"
  echo "[backup] Tag:                 $BACKUP_TAG (plus user:${PERSONAL_USER})"
  echo "[backup] Retention:           keep-weekly=${BACKUP_KEEP_WEEKLY}, keep-monthly=${BACKUP_KEEP_MONTHLY}"
  echo "[backup] Env file:            $ENV_FILE ($(path_status file "$ENV_FILE"))"
  echo "[backup] Helper image:        $helper_display"
  echo "[backup] Staging parent:      $BACKUP_STAGE_PARENT"
  echo ""
  echo "[backup] Containers (stopped only if running during snapshot capture):"
  echo "  - $PERSONAL_CONTAINER_NAME ($(container_status_ro "$PERSONAL_CONTAINER_NAME"))"
  echo "  - $TASKCHAMPION_CONTAINER ($(container_status_ro "$TASKCHAMPION_CONTAINER"))"
  echo ""
  echo "[backup] Docker volumes:"
  echo "  - $TASKCHAMPION_VOLUME ($(volume_status_ro "$TASKCHAMPION_VOLUME"))"
  echo "  - $PERSONAL_HOME_VOLUME ($(volume_status_ro "$PERSONAL_HOME_VOLUME"))"
  echo ""
  echo "[backup] jl-wiki source:"
  echo "  - $JL_WIKI_PATH ($(path_status git "$JL_WIKI_PATH"))"
  echo ""
  echo "[backup] Host config & optional paths:"
  echo "  - $ENV_FILE ($(path_status file "$ENV_FILE"))"
  echo "  - $PERSONAL_PROFILE_DIR ($(path_status dir "$PERSONAL_PROFILE_DIR"))"
  echo "  - $EGRESS_CONFIG_DIR/{allowed,temp}-domains*.txt ($(path_status dir "$EGRESS_CONFIG_DIR"))"
  local f found_egress=0
  if [[ -d "$EGRESS_CONFIG_DIR" ]]; then
    for f in "$EGRESS_CONFIG_DIR"/allowed-domains*.txt "$EGRESS_CONFIG_DIR"/temp-domains*.txt; do
      [[ -f "$f" ]] || continue
      case "$f" in
        *.tmp.*) continue ;;
      esac
      echo "      * $f (present)"
      found_egress=1
    done
  fi
  if [[ "$found_egress" -eq 0 ]]; then
    echo "      * (none currently present)"
  fi
  echo "  - $HOST_TASKRC_PATH ($(path_status file "$HOST_TASKRC_PATH"), optional)"
  echo "  - $HOST_GOOGLE_HEALTH_DIR ($(path_status dir "$HOST_GOOGLE_HEALTH_DIR"), optional)"
  echo ""
  echo "[backup] orca_personal_home exclusions:"
  local pattern
  for pattern in "${PERSONAL_HOME_EXCLUDES[@]}"; do
    echo "  - $pattern"
  done
  echo ""
  echo "[backup] Planned restic steps:"
  echo "  1. restic cat config  (pre-flight repo & password check)"
  echo "  2. restic backup . --tag \"$BACKUP_TAG\" --tag \"user:${PERSONAL_USER}\""
  echo "  3. restic forget --prune --group-by host,tags --tag \"$BACKUP_TAG\" --keep-weekly \"$BACKUP_KEEP_WEEKLY\" --keep-monthly \"$BACKUP_KEEP_MONTHLY\""
  echo "  4. restic check"
}

if [[ "$DRY_RUN" -eq 1 ]]; then
  print_dry_run
  exit 0
fi

# --- Fail-fast pre-flight checks (BEFORE stopping any container) ---

for bin in docker git restic; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "Error: required binary '$bin' not found on PATH." >&2
    exit 1
  fi
done

if [[ -z "${RESTIC_REPOSITORY:-}" ]]; then
  echo "Error: RESTIC_REPOSITORY is not set. Configure it in .env or the environment (e.g. rclone:gdrive-personal:backups/orca-personal)." >&2
  exit 1
fi

if [[ "$RESTIC_REPOSITORY" == rclone:* ]]; then
  if ! command -v rclone >/dev/null 2>&1; then
    echo "Error: required binary 'rclone' not found on PATH for repository '$RESTIC_REPOSITORY'." >&2
    exit 1
  fi
fi

if [[ -z "${RESTIC_PASSWORD:-}" && -z "${RESTIC_PASSWORD_FILE:-}" && -z "${RESTIC_PASSWORD_COMMAND:-}" ]]; then
  echo "Error: no restic password configured. Set RESTIC_PASSWORD_COMMAND (recommended: macOS Keychain), RESTIC_PASSWORD_FILE, or RESTIC_PASSWORD." >&2
  exit 1
fi

if [[ -n "${RESTIC_PASSWORD_FILE:-}" && ! -r "$RESTIC_PASSWORD_FILE" ]]; then
  echo "Error: RESTIC_PASSWORD_FILE '$RESTIC_PASSWORD_FILE' does not exist or is not readable." >&2
  exit 1
fi

if ! docker info >/dev/null 2>&1; then
  echo "Error: Docker daemon is not reachable. Start Docker Desktop before running backups." >&2
  exit 1
fi

for vol in "$TASKCHAMPION_VOLUME" "$PERSONAL_HOME_VOLUME"; do
  if ! docker volume inspect "$vol" >/dev/null 2>&1; then
    echo "Error: Docker volume '$vol' does not exist." >&2
    exit 1
  fi
done

if [[ ! -d "$JL_WIKI_PATH" ]]; then
  echo "Error: jl-wiki directory not found at '$JL_WIKI_PATH'." >&2
  exit 1
fi
if ! git -C "$JL_WIKI_PATH" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Error: '$JL_WIKI_PATH' is not a Git repository." >&2
  exit 1
fi
if ! git -C "$JL_WIKI_PATH" rev-parse --verify HEAD >/dev/null 2>&1; then
  echo "Error: '$JL_WIKI_PATH' has no commits to back up yet." >&2
  exit 1
fi

detect_helper_image

if ! restic cat config >/dev/null; then
  echo "Error: unable to access or authenticate restic repository '$RESTIC_REPOSITORY'. Initialize it once with 'restic init' and verify rclone/password configuration." >&2
  exit 1
fi

# --- EXIT trap: always restart stopped containers (reverse order) & wipe staging dir ---

restart_stopped_containers() {
  local count=${#STOPPED_CONTAINERS[@]}
  if [[ "$count" -eq 0 ]]; then
    return 0
  fi
  local rc=0
  local i container
  for (( i = count - 1; i >= 0; i-- )); do
    container="${STOPPED_CONTAINERS[$i]}"
    echo "[backup] Restarting container '$container'..."
    if ! docker start "$container" >/dev/null; then
      echo "Error: failed to restart container '$container' — restart it manually!" >&2
      rc=1
    fi
  done
  STOPPED_CONTAINERS=()
  return "$rc"
}

cleanup() {
  local exit_code=$?
  set +e
  if [[ ${#STOPPED_CONTAINERS[@]} -gt 0 ]]; then
    if ! restart_stopped_containers; then
      if [[ "$exit_code" -eq 0 ]]; then
        exit_code=1
      fi
    fi
  fi
  if [[ -n "$STAGE_DIR" && -e "$STAGE_DIR" ]]; then
    rm -rf -- "$STAGE_DIR"
  fi
  exit "$exit_code"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Stage host files in a 0700 temp directory (before stopping containers) ---

mkdir -p "$BACKUP_STAGE_PARENT"
STAGE_DIR="$(mktemp -d "${BACKUP_STAGE_PARENT%/}/orca-personal-backup.XXXXXX")"
chmod 700 "$STAGE_DIR"
mkdir -p "$STAGE_DIR/host/config" "$STAGE_DIR/host/optional" "$STAGE_DIR/jl-wiki" "$STAGE_DIR/volumes"

if [[ -f "$ENV_FILE" ]]; then
  cp -p -- "$ENV_FILE" "$STAGE_DIR/host/.env"
  chmod 600 "$STAGE_DIR/host/.env"
else
  echo "[backup] Warning: env file not found at '$ENV_FILE'; skipping." >&2
fi

if [[ -d "$PERSONAL_PROFILE_DIR" ]]; then
  mkdir -p "$STAGE_DIR/host/profiles"
  cp -Rp -- "$PERSONAL_PROFILE_DIR" "$STAGE_DIR/host/profiles/${PERSONAL_USER}"
else
  echo "[backup] Warning: personal profile directory not found at '$PERSONAL_PROFILE_DIR'; skipping." >&2
fi

if [[ -d "$EGRESS_CONFIG_DIR" ]]; then
  for f in "$EGRESS_CONFIG_DIR"/allowed-domains*.txt "$EGRESS_CONFIG_DIR"/temp-domains*.txt; do
    [[ -f "$f" ]] || continue
    case "$f" in
      *.tmp.*) continue ;;
    esac
    cp -p -- "$f" "$STAGE_DIR/host/config/"
  done
fi

if [[ -f "$HOST_TASKRC_PATH" ]]; then
  cp -p -- "$HOST_TASKRC_PATH" "$STAGE_DIR/host/optional/.taskrc"
  chmod 600 "$STAGE_DIR/host/optional/.taskrc"
fi

if [[ -d "$HOST_GOOGLE_HEALTH_DIR" ]]; then
  cp -Rp -- "$HOST_GOOGLE_HEALTH_DIR" "$STAGE_DIR/host/optional/google-health-mcp"
fi

{
  echo "timestamp_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "personal_user=${PERSONAL_USER}"
  echo "personal_container=${PERSONAL_CONTAINER_NAME}"
  echo "taskchampion_container=${TASKCHAMPION_CONTAINER}"
  echo "personal_home_volume=${PERSONAL_HOME_VOLUME}"
  echo "taskchampion_volume=${TASKCHAMPION_VOLUME}"
  echo "helper_image=${BACKUP_HELPER_IMAGE}"
  echo "excludes:"
  for pattern in "${PERSONAL_HOME_EXCLUDES[@]}"; do
    echo "  - ${pattern}"
  done
} > "$STAGE_DIR/backup-manifest.txt"

# --- Stop running containers for SQLite consistency ---

for container in "$PERSONAL_CONTAINER_NAME" "$TASKCHAMPION_CONTAINER"; do
  running="$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null || printf 'false')"
  if [[ "$running" == "true" ]]; then
    echo "[backup] Stopping container '$container' for consistent snapshot..."
    # Append BEFORE docker stop so an interrupt mid-stop still triggers restart in cleanup().
    STOPPED_CONTAINERS+=("$container")
    docker stop "$container" >/dev/null
  else
    echo "[backup] Container '$container' is not running; leaving stopped."
  fi
done

# --- Capture consistent snapshots while containers are stopped ---

echo "[backup] Creating and verifying jl-wiki git bundle..."
BUNDLE_PATH="$STAGE_DIR/jl-wiki/jl-wiki.bundle"
git -C "$JL_WIKI_PATH" bundle create "$BUNDLE_PATH" --all >/dev/null
git -C "$JL_WIKI_PATH" bundle verify "$BUNDLE_PATH" >/dev/null

echo "[backup] Capturing Docker volume '$TASKCHAMPION_VOLUME'..."
TASKCHAMPION_TAR="$STAGE_DIR/volumes/orca_taskchampion_data.tar"
docker run --rm --user 0:0 --network none --entrypoint tar \
  -v "${TASKCHAMPION_VOLUME}:/vol:ro" "$BACKUP_HELPER_IMAGE" \
  --numeric-owner -cf - -C /vol . > "$TASKCHAMPION_TAR"
if [[ ! -s "$TASKCHAMPION_TAR" ]]; then
  echo "Error: captured archive '$TASKCHAMPION_TAR' is empty." >&2
  exit 1
fi

echo "[backup] Capturing Docker volume '$PERSONAL_HOME_VOLUME'..."
PERSONAL_HOME_TAR="$STAGE_DIR/volumes/orca_personal_home.tar"
TAR_EXCLUDE_ARGS=()
for pattern in "${PERSONAL_HOME_EXCLUDES[@]}"; do
  TAR_EXCLUDE_ARGS+=("--exclude=${pattern}")
done
docker run --rm --user 0:0 --network none --entrypoint tar \
  -v "${PERSONAL_HOME_VOLUME}:/vol:ro" "$BACKUP_HELPER_IMAGE" \
  --numeric-owner "${TAR_EXCLUDE_ARGS[@]}" -cf - -C /vol . > "$PERSONAL_HOME_TAR"
if [[ ! -s "$PERSONAL_HOME_TAR" ]]; then
  echo "Error: captured archive '$PERSONAL_HOME_TAR' is empty." >&2
  exit 1
fi

# Restart stopped containers immediately before network upload to minimize downtime.
restart_stopped_containers

# --- Encrypted upload, retention prune, and integrity check ---

echo "[backup] Uploading encrypted snapshot to '$RESTIC_REPOSITORY'..."
(cd "$STAGE_DIR" && restic backup . --tag "$BACKUP_TAG" --tag "user:${PERSONAL_USER}")

echo "[backup] Pruning snapshots (keep-weekly=${BACKUP_KEEP_WEEKLY}, keep-monthly=${BACKUP_KEEP_MONTHLY})..."
restic forget --prune --group-by host,tags --tag "$BACKUP_TAG" \
  --keep-weekly "$BACKUP_KEEP_WEEKLY" --keep-monthly "$BACKUP_KEEP_MONTHLY"

echo "[backup] Verifying repository integrity..."
restic check

echo "[backup] Complete."
