#!/usr/bin/env bash
# Safely back up and migrate an existing Orca personal Docker volume from /home/<from-user>
# to /home/<to-user> (default: sandbox -> jl-personal).
#
# What it updates:
# - Rewrites /home/<from-user> paths in profile-state.db (including projectGroups,
#   folderWorkspaces, settings, worktreeMeta, worktreeIdentityAliases, workspaceSession,
#   and profile_state_automation_runs), reconstructing any active split domains from
#   profile_state_document_parts, recomputing SHA-256 content_hash values, clearing
#   migrated split-part rows (matching Orca's jtu()), and aligning profile_state_meta.revision.
# - Preserves .orca/orcad-secret-store-<hash>.json with 0600 permissions so Telegram bots.enc
#   stays decryptable (Orca computes <hash> from /etc/machine-id or "no-machine-id" ->
#   cde918bd54e15d74, NOT from $HOME; defensive path-hash renaming is still handled if found).
# - Verifies .orca/telegram/bots.enc, .config/orca/orca-devices.json, and
#   .config/orca/orca-e2ee-keypair.json remain byte-for-byte unchanged.
# - Atomically retargets symlinks and updates targeted dotfiles/config/CLI wrapper scripts.
#
# Usage:
#   ./scripts/migrate-personal-user.sh [options]
#
# Options:
#   --volume <name>       Docker volume to migrate (default: orca-sandbox_orca_personal_home)
#   --from-user <user>    Source Linux username (default: sandbox)
#   --to-user <user>      Target Linux username (default: $PERSONAL_USER or jl-personal)
#   --backup-dir <dir>    Host backup directory (default: ~/.backups/orca-personal-migration)
#   --image <image>       Helper container image with python3 & tar (auto-detected if omitted)
#   --dry-run             Inspect read-only and print planned changes without backup or edits
#   -h, --help            Show this help message
set -euo pipefail

VOLUME="${MIGRATE_VOLUME:-orca-sandbox_orca_personal_home}"
FROM_USER="sandbox"
TO_USER="${PERSONAL_USER:-jl-personal}"
BACKUP_DIR="${MIGRATE_BACKUP_DIR:-${HOME}/.backups/orca-personal-migration}"
HELPER_IMAGE="${MIGRATE_HELPER_IMAGE:-}"
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: ./scripts/migrate-personal-user.sh [options]

Options:
  --volume <name>       Docker volume to migrate (default: orca-sandbox_orca_personal_home)
  --from-user <user>    Source Linux username (default: sandbox)
  --to-user <user>      Target Linux username (default: $PERSONAL_USER or jl-personal)
  --backup-dir <dir>    Host backup directory (default: ~/.backups/orca-personal-migration)
  --image <image>       Helper container image with python3 & tar (auto-detected if omitted)
  --dry-run             Inspect read-only and print planned changes without backup or edits
  -h, --help            Show this help message
EOF
}

validate_username() {
  local label="$1"
  local value="$2"
  if [[ ! "$value" =~ ^[a-z][a-z0-9_-]{0,31}$ || "$value" == "root" ]]; then
    echo "Error: invalid $label '$value' (must match ^[a-z][a-z0-9_-]{0,31}$ and cannot be root)." >&2
    exit 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --volume)
      [[ $# -ge 2 ]] || { echo "Error: --volume requires a value." >&2; exit 1; }
      VOLUME="$2"; shift 2 ;;
    --from-user)
      [[ $# -ge 2 ]] || { echo "Error: --from-user requires a value." >&2; exit 1; }
      FROM_USER="$2"; shift 2 ;;
    --to-user)
      [[ $# -ge 2 ]] || { echo "Error: --to-user requires a value." >&2; exit 1; }
      TO_USER="$2"; shift 2 ;;
    --backup-dir)
      [[ $# -ge 2 ]] || { echo "Error: --backup-dir requires a value." >&2; exit 1; }
      BACKUP_DIR="$2"; shift 2 ;;
    --image)
      [[ $# -ge 2 ]] || { echo "Error: --image requires a value." >&2; exit 1; }
      HELPER_IMAGE="$2"; shift 2 ;;
    --dry-run)
      DRY_RUN=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "Error: unknown option '$1'." >&2
      usage >&2
      exit 1 ;;
  esac
done

validate_username "--from-user" "$FROM_USER"
validate_username "--to-user" "$TO_USER"

if [[ "$FROM_USER" == "$TO_USER" ]]; then
  echo "Error: --from-user and --to-user must differ (both are '$FROM_USER')." >&2
  exit 1
fi

if [[ -z "$VOLUME" ]]; then
  echo "Error: --volume cannot be empty." >&2
  exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "Error: docker CLI is required." >&2
  exit 1
fi

if ! docker volume inspect "$VOLUME" >/dev/null 2>&1; then
  echo "Error: Docker volume '$VOLUME' does not exist." >&2
  exit 1
fi

# Never migrate a volume while a running container holds it open
if [[ "$DRY_RUN" == "0" ]]; then
  ACTIVE_CONTAINERS="$(docker ps --filter "volume=${VOLUME}" --format '{{.Names}}' || true)"
  if [[ -n "$ACTIVE_CONTAINERS" ]]; then
    echo "Error: volume '$VOLUME' is currently mounted by running container(s):" >&2
    printf '  %s\n' $ACTIVE_CONTAINERS >&2
    echo "Stop them first before migrating (this script will not stop containers automatically)." >&2
    exit 1
  fi
fi

# Choose a helper image containing python3 and tar (prefer local images to stay offline/fast)
if [[ -z "$HELPER_IMAGE" ]]; then
  for candidate in orca-sandbox-orca-personal orca-sandbox-orca-sandbox; do
    if docker image inspect "$candidate" >/dev/null 2>&1; then
      HELPER_IMAGE="$candidate"
      break
    fi
  done
  if [[ -z "$HELPER_IMAGE" ]]; then
    local_py="$(docker images --format '{{.Repository}}:{{.Tag}}' 'python:3*' 2>/dev/null | head -n 1 || true)"
    if [[ -n "$local_py" && "$local_py" != "<none>:<none>" ]]; then
      HELPER_IMAGE="$local_py"
    else
      HELPER_IMAGE="python:3.12-slim"
    fi
  fi
fi

echo "[migrate] Volume:      $VOLUME"
echo "[migrate] Transition:  /home/${FROM_USER} -> /home/${TO_USER}"
echo "[migrate] Helper img:  $HELPER_IMAGE"
if [[ "$DRY_RUN" == "1" ]]; then
  echo "[migrate] Mode:        DRY RUN (read-only; no backup or changes will be made)"
fi

BACKUP_FILE=""
if [[ "$DRY_RUN" == "0" ]]; then
  mkdir -p "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
  BACKUP_FILE="${BACKUP_DIR}/${VOLUME}_${FROM_USER}-to-${TO_USER}_${TIMESTAMP}.tar.gz"
  echo "[migrate] Creating backup at $BACKUP_FILE ..."
  if ! (
    umask 077
    docker run --rm --user 1000:1000 --entrypoint tar \
      -v "${VOLUME}:/vol:ro" "$HELPER_IMAGE" \
      -czf - -C /vol . > "$BACKUP_FILE"
  ); then
    rm -f "$BACKUP_FILE"
    echo "Error: backup failed; aborting migration before making any edits." >&2
    exit 1
  fi
  chmod 600 "$BACKUP_FILE"
  if ! tar -tzf "$BACKUP_FILE" >/dev/null 2>&1; then
    echo "Error: backup archive verification failed ($BACKUP_FILE); aborting migration." >&2
    exit 1
  fi
  echo "[migrate] Backup verified: $BACKUP_FILE"
fi

MOUNT_MODE="rw"
if [[ "$DRY_RUN" == "1" ]]; then
  MOUNT_MODE="ro"
fi

docker run -i --rm --user 1000:1000 \
  -e "MIGRATE_FROM_USER=${FROM_USER}" \
  -e "MIGRATE_TO_USER=${TO_USER}" \
  -e "MIGRATE_DRY_RUN=${DRY_RUN}" \
  --entrypoint python3 \
  -v "${VOLUME}:/vol:${MOUNT_MODE}" \
  "$HELPER_IMAGE" - <<'PYEOF'
from __future__ import annotations

import glob
import hashlib
import json
import os
import re
import shutil
import sqlite3
import stat
import sys
import tempfile
import time

VOL = os.environ.get("MIGRATE_VOL", "/vol")
FROM_USER = os.environ["MIGRATE_FROM_USER"]
TO_USER = os.environ["MIGRATE_TO_USER"]
DRY_RUN = os.environ["MIGRATE_DRY_RUN"] == "1"

OLD_HOME = f"/home/{FROM_USER}"
NEW_HOME = f"/home/{TO_USER}"
HOME_RE = re.compile(
    r"(?<![A-Za-z0-9_.-])/home/" + re.escape(FROM_USER) + r"(?![A-Za-z0-9_-])"
)

NO_MACHINE_ID_HASH = hashlib.sha256(b"no-machine-id").hexdigest()[:16]

changes = 0
actions: list[str] = []


def record(msg: str) -> None:
    global changes
    changes += 1
    actions.append(msg)
    prefix = "[dry-run] " if DRY_RUN else "[applied] "
    print(f"  {prefix}{msg}")


def sha256_hex(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def file_sha256(path: str) -> str | None:
    if not os.path.isfile(path):
        return None
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def rewrite_str(text: str) -> tuple[str, int]:
    return HOME_RE.subn(NEW_HOME, text)


def rewrite_json_value(value):
    if isinstance(value, str):
        return rewrite_str(value)
    if isinstance(value, list):
        total = 0
        out = []
        for item in value:
            new_item, count = rewrite_json_value(item)
            out.append(new_item)
            total += count
        return out, total
    if isinstance(value, dict):
        total = 0
        out = {}
        for k, v in value.items():
            new_k, kc = rewrite_str(k) if isinstance(k, str) else (k, 0)
            new_v, vc = rewrite_json_value(v)
            out[new_k] = new_v
            total += kc + vc
        return out, total
    return value, 0


def reconstruct_parts(rows: list[tuple[str, str]]) -> str:
    """Mirror Orca's SpA()/bpA() split-document serializer verbatim."""
    chunks: list[str] = []
    prev_path: list[str] = []
    depth = 0
    count = 0
    root_payload: str | None = None
    for part_key_str, payload in rows:
        path = json.loads(part_key_str)
        if not isinstance(path, list) or not all(isinstance(x, str) for x in path):
            raise ValueError(f"Invalid profile_state_document_parts key: {part_key_str!r}")
        common = 0
        while common < depth and common < len(path) - 1 and prev_path[common] == path[common]:
            common += 1
        if count == 0:
            if len(path) == 0:
                root_payload = payload
                count += 1
                continue
            chunks.append("{")
        else:
            if root_payload is not None:
                chunks.append("{" + root_payload)
                root_payload = None
            chunks.append("}" * (depth - common) + ",")
        for seg in path[common:-1]:
            chunks.append(json.dumps(seg, ensure_ascii=False) + ":{")
        if len(path) > 0:
            chunks.append(json.dumps(path[-1], ensure_ascii=False) + ":")
        chunks.append(payload)
        prev_path = path
        depth = max(len(path) - 1, 0)
        count += 1
    if count == 0:
        return "{}"
    if root_payload is not None:
        return root_payload
    chunks.append("}" * (depth + 1))
    return "".join(chunks)


def write_file_atomic(path: str, content: bytes, mode: int) -> None:
    d = os.path.dirname(path)
    fd, tmp_path = tempfile.mkstemp(dir=d, prefix=".migrate.tmp.")
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(content)
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def migrate_profile_db(db_path: str) -> None:
    rel = os.path.relpath(db_path, VOL)
    tmp_dir_ctx = None
    work_db = db_path
    try:
        if DRY_RUN:
            tmp_dir_ctx = tempfile.TemporaryDirectory(prefix="orca-migrate-ro-")
            work_db = os.path.join(tmp_dir_ctx.name, "profile-state.db")
            shutil.copy2(db_path, work_db)
            for suffix in ("-wal", "-shm"):
                src_sidecar = db_path + suffix
                if os.path.exists(src_sidecar):
                    shutil.copy2(src_sidecar, work_db + suffix)

        conn = sqlite3.connect(work_db)
        try:
            cur = conn.cursor()
            if not DRY_RUN:
                cur.execute("PRAGMA wal_checkpoint(TRUNCATE);")

            tables = {
                r[0]
                for r in cur.execute(
                    "SELECT name FROM sqlite_master WHERE type='table'"
                ).fetchall()
            }
            if "profile_state_meta" not in tables or "profile_state_documents" not in tables:
                return

            has_parts = (
                "profile_state_document_parts_meta" in tables
                and "profile_state_document_parts" in tables
            )
            has_auto_runs = "profile_state_automation_runs" in tables
            has_auto_meta = "profile_state_automation_runs_meta" in tables

            row = cur.execute(
                "SELECT value FROM profile_state_meta WHERE key = 'revision'"
            ).fetchone()
            meta_rev = int(row[0]) if row and str(row[0]).isdigit() else 0

            rev_queries = ["SELECT MAX(revision) FROM profile_state_documents"]
            if has_auto_runs:
                rev_queries.append("SELECT MAX(revision) FROM profile_state_automation_runs")
            if has_auto_meta:
                rev_queries.append("SELECT MAX(revision) FROM profile_state_automation_runs_meta")
            if has_parts:
                rev_queries.append("SELECT MAX(revision) FROM profile_state_document_parts_meta")

            max_table_rev = 0
            for q in rev_queries:
                val = cur.execute(q).fetchone()[0]
                if isinstance(val, (int, float)) and int(val) > max_table_rev:
                    max_table_rev = int(val)

            base_rev = max(meta_rev, max_table_rev)
            target_rev = base_rev + 1
            now_ms = int(time.time() * 1000)
            db_modified = False

            parts_meta_map: dict[str, tuple[int, str]] = {}
            if has_parts:
                for domain, legacy_rev, p_hash in cur.execute(
                    "SELECT domain, legacy_revision, content_hash "
                    "FROM profile_state_document_parts_meta"
                ).fetchall():
                    if legacy_rev is not None:
                        parts_meta_map[domain] = (int(legacy_rev), p_hash)

            docs = cur.execute(
                "SELECT domain, payload, domain_version, revision, content_hash "
                "FROM profile_state_documents ORDER BY rowid"
            ).fetchall()

            for domain, doc_payload, domain_ver, doc_rev, doc_hash in docs:
                used_parts = False
                source_payload = doc_payload
                if has_parts and domain in parts_meta_map:
                    legacy_rev, parts_hash = parts_meta_map[domain]
                    if legacy_rev == int(doc_rev):
                        part_rows = cur.execute(
                            "SELECT part_key, payload, content_hash "
                            "FROM profile_state_document_parts "
                            "WHERE domain = ? ORDER BY ordinal",
                            (domain,),
                        ).fetchall()
                        if part_rows:
                            for pk, pp, ph in part_rows:
                                if sha256_hex(pp) != ph:
                                    raise RuntimeError(
                                        f"{rel}: corrupt part hash in domain '{domain}' key={pk}"
                                    )
                            reconstructed = reconstruct_parts([(pk, pp) for pk, pp, _ in part_rows])
                            if sha256_hex(reconstructed) != parts_hash:
                                raise RuntimeError(
                                    f"{rel}: corrupt reconstructed parts hash in domain '{domain}'"
                                )
                            source_payload = reconstructed
                            used_parts = True

                # Try structured JSON rewrite; fall back to raw regex for non-JSON scalars
                replacements = 0
                new_payload = source_payload
                try:
                    parsed = json.loads(source_payload)
                    new_parsed, replacements = rewrite_json_value(parsed)
                    if replacements > 0:
                        new_payload = json.dumps(
                            new_parsed, separators=(",", ":"), ensure_ascii=False
                        )
                except json.JSONDecodeError:
                    new_payload, replacements = rewrite_str(source_payload)

                if replacements > 0:
                    new_hash = sha256_hex(new_payload)
                    suffix = " (collapsed split parts)" if used_parts else ""
                    record(
                        f"{rel}: domain '{domain}' ({replacements} path ref(s), rev {doc_rev} -> {target_rev}){suffix}"
                    )
                    if not DRY_RUN:
                        cur.execute(
                            "UPDATE profile_state_documents "
                            "SET payload = ?, content_hash = ?, revision = ?, updated_at = ? "
                            "WHERE domain = ?",
                            (new_payload, new_hash, target_rev, now_ms, domain),
                        )
                        if used_parts:
                            cur.execute(
                                "DELETE FROM profile_state_document_parts WHERE domain = ?",
                                (domain,),
                            )
                            cur.execute(
                                "DELETE FROM profile_state_document_parts_meta WHERE domain = ?",
                                (domain,),
                            )
                    db_modified = True

            if has_auto_runs:
                run_rows = cur.execute(
                    "SELECT run_id, payload, revision FROM profile_state_automation_runs ORDER BY ordinal"
                ).fetchall()
                auto_runs_modified = False
                ordered_payloads: list[str] = []
                for run_id, payload, run_rev in run_rows:
                    replacements = 0
                    new_payload = payload
                    try:
                        parsed = json.loads(payload)
                        new_parsed, replacements = rewrite_json_value(parsed)
                        if replacements > 0:
                            new_payload = json.dumps(
                                new_parsed, separators=(",", ":"), ensure_ascii=False
                            )
                    except json.JSONDecodeError:
                        new_payload, replacements = rewrite_str(payload)
                    ordered_payloads.append(new_payload)
                    if replacements > 0:
                        new_hash = sha256_hex(new_payload)
                        record(
                            f"{rel}: automationRun '{run_id}' ({replacements} path ref(s), rev {run_rev} -> {target_rev})"
                        )
                        if not DRY_RUN:
                            cur.execute(
                                "UPDATE profile_state_automation_runs "
                                "SET payload = ?, content_hash = ?, revision = ?, updated_at = ? "
                                "WHERE run_id = ?",
                                (new_payload, new_hash, target_rev, now_ms, run_id),
                            )
                        auto_runs_modified = True
                        db_modified = True
                if auto_runs_modified and has_auto_meta:
                    agg_hash = sha256_hex("[" + ",".join(ordered_payloads) + "]")
                    record(
                        f"{rel}: sync profile_state_automation_runs_meta (rev -> {target_rev})"
                    )
                    if not DRY_RUN:
                        cur.execute(
                            "UPDATE profile_state_automation_runs_meta "
                            "SET content_hash = ?, revision = ?, updated_at = ? "
                            "WHERE domain = 'automationRuns'",
                            (agg_hash, target_rev, now_ms),
                        )

            desired_meta_rev = target_rev if db_modified else base_rev
            if meta_rev != desired_meta_rev:
                record(
                    f"{rel}: align profile_state_meta.revision {meta_rev} -> {desired_meta_rev}"
                )
                if not DRY_RUN:
                    cur.execute(
                        "INSERT INTO profile_state_meta (key, value) VALUES ('revision', ?) "
                        "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                        (str(desired_meta_rev),),
                    )

            if not DRY_RUN and (db_modified or meta_rev != desired_meta_rev):
                conn.commit()
                chk = cur.execute("PRAGMA integrity_check;").fetchone()[0]
                if chk != "ok":
                    raise RuntimeError(f"{rel}: SQLite integrity_check failed: {chk}")
                cur.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        finally:
            conn.close()
    finally:
        if tmp_dir_ctx is not None:
            tmp_dir_ctx.cleanup()


def main() -> int:
    print("[migrate] Checking preserved Orca secret store, bots, and device pairing...")
    protected_paths = [
        ".orca/telegram/bots.enc",
        ".config/orca/orca-devices.json",
        ".config/orca/orca-e2ee-keypair.json",
    ]
    before_hashes = {
        rel: file_sha256(os.path.join(VOL, rel)) for rel in protected_paths
    }
    bots_dir = os.path.join(VOL, ".orca", "bots")
    if os.path.isdir(bots_dir):
        bot_names = sorted(
            e for e in os.listdir(bots_dir) if os.path.isdir(os.path.join(bots_dir, e))
        )
        print(f"  [info] Found {len(bot_names)} bot dir(s) under .orca/bots/")
    for rel, digest in before_hashes.items():
        if digest:
            print(f"  [info] Preserving {rel} (sha256={digest[:12]}...)")

    # 1. Check / preserve orcad-secret-store-*.json
    # Orca derives the hash from /etc/machine-id (or "no-machine-id" -> cde918bd54e15d74),
    # NOT from $HOME. Still handle defensive path-derived hash renaming if ever encountered.
    orca_dir = os.path.join(VOL, ".orca")
    if os.path.isdir(orca_dir):
        path_hash_map = {
            hashlib.sha256(p.encode("utf-8")).hexdigest()[:16]: hashlib.sha256(
                p.replace(OLD_HOME, NEW_HOME, 1).encode("utf-8")
            ).hexdigest()[:16]
            for p in (OLD_HOME, f"{OLD_HOME}/.orca", f"{OLD_HOME}/.config/orca")
        }
        for name in sorted(os.listdir(orca_dir)):
            m = re.fullmatch(r"orcad-secret-store-([0-9a-f]{16})\.json", name)
            if not m:
                continue
            h = m.group(1)
            full_path = os.path.join(orca_dir, name)
            if h == NO_MACHINE_ID_HASH:
                print(
                    f"  [info] .orca/{name} is machine-id/no-machine-id derived (valid after HOME move)"
                )
            elif h in path_hash_map:
                new_name = f"orcad-secret-store-{path_hash_map[h]}.json"
                new_path = os.path.join(orca_dir, new_name)
                if not os.path.exists(new_path):
                    record(f"rename .orca/{name} -> .orca/{new_name} (path-derived hash)")
                    if not DRY_RUN:
                        os.rename(full_path, new_path)
                        full_path = new_path
                else:
                    print(f"  [info] Target .orca/{new_name} already exists; keeping both.")
            if os.path.exists(full_path):
                mode = stat.S_IMODE(os.stat(full_path).st_mode)
                if mode != 0o600:
                    record(f"chmod 0600 .orca/{os.path.basename(full_path)} (was {oct(mode)})")
                    if not DRY_RUN:
                        os.chmod(full_path, 0o600)

    # 2. Migrate profile-state.db SQLite databases
    for db_path in sorted(glob.glob(os.path.join(VOL, ".config/orca/profiles/*/profile-state.db"))):
        migrate_profile_db(db_path)

    # 3. Retarget symlinks inside /vol
    prune_dirs = {"orcad-artifacts", "node_modules", ".cache", "jl-wiki", ".migration-backups"}
    for root, dirs, files in os.walk(VOL):
        dirs[:] = [d for d in dirs if d not in prune_dirs]
        for entry in dirs + files:
            p = os.path.join(root, entry)
            if not os.path.islink(p):
                continue
            target = os.readlink(p)
            new_target, count = rewrite_str(target)
            if count > 0:
                rel = os.path.relpath(p, VOL)
                record(f"symlink {rel}: {target} -> {new_target}")
                if not DRY_RUN:
                    tmp_link = os.path.join(
                        os.path.dirname(p), f".migrate.link.{os.getpid()}.{time.time_ns()}"
                    )
                    try:
                        os.symlink(new_target, tmp_link)
                        os.replace(tmp_link, p)
                    except Exception:
                        try:
                            os.unlink(tmp_link)
                        except OSError:
                            pass
                        raise

    # 4. Update targeted dotfiles, config files, and CLI wrapper scripts
    candidate_rels = [
        ".bashrc",
        ".profile",
        ".gitconfig",
        ".taskrc",
        ".config/opencode/opencode.json",
        ".config/opencode/tui.json",
        ".gemini/config/hooks.json",
        ".gemini/antigravity-cli/settings.json",
        ".config/orca/orca-runtime.json",
        ".config/orca/orca-usage-worktree-history.json",
        ".config/orca/cli/bin/orca",
        ".config/orca/cli/bin/orca-ide",
    ]
    candidate_paths = [os.path.join(VOL, rel) for rel in candidate_rels]
    candidate_paths.extend(
        sorted(glob.glob(os.path.join(VOL, ".config/orca/agy-sessions/*/settings.json")))
    )

    for p in candidate_paths:
        if not os.path.isfile(p) or os.path.islink(p):
            continue
        with open(p, "rb") as fh:
            raw = fh.read()
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        new_text, count = rewrite_str(text)
        if count > 0:
            rel = os.path.relpath(p, VOL)
            record(f"file {rel} ({count} path ref(s))")
            if not DRY_RUN:
                mode = stat.S_IMODE(os.stat(p).st_mode)
                write_file_atomic(p, new_text.encode("utf-8"), mode)

    # 5. Verify protected files stayed byte-for-byte intact
    for rel, old_digest in before_hashes.items():
        if old_digest is None:
            continue
        new_digest = file_sha256(os.path.join(VOL, rel))
        if new_digest != old_digest:
            raise RuntimeError(f"Protected file unexpectedly modified: {rel}")

    if changes == 0:
        print("[migrate] 0 changes needed (already migrated).")
    elif DRY_RUN:
        print(f"[migrate] Dry run complete: {changes} planned change(s). No edits made.")
    else:
        print(f"[migrate] Migration complete: {changes} change(s) applied.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF

if [[ "$DRY_RUN" == "0" ]]; then
  echo ""
  echo "[migrate] Done. Backup saved at: $BACKUP_FILE"
  echo "[migrate] Next step: PERSONAL_USER=${TO_USER} docker compose -f docker-compose.yml -f docker-compose.personal.yml up -d --build orca-personal"
fi
