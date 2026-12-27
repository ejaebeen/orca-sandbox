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

# Hermetic tests for embedded Python migration helpers (no Docker required)
if command -v python3 >/dev/null 2>&1; then
  PY_LOG="$(mktemp)"
  trap 'rm -f "$PY_LOG"' EXIT
  if python3 - "$SCRIPT" >"$PY_LOG" 2>&1 <<'PYTEST'
import hashlib
import json
import os
import re
import sqlite3
import stat
import sys
import tempfile

script_path = sys.argv[1]
with open(script_path, "r", encoding="utf-8") as fh:
    script_text = fh.read()

m = re.search(r"<<'PYEOF'\n(.*?)\nPYEOF(?:\n|$)", script_text, re.DOTALL)
assert m is not None, "Could not locate embedded PYEOF heredoc in migrate-personal-user.sh"
py_src = m.group(1)


def load_module(env_overrides):
    old_env = os.environ.copy()
    try:
        os.environ.update(env_overrides)
        ns = {"__name__": "migrate_embedded"}
        exec(compile(py_src, script_path, "exec"), ns)
        return ns
    finally:
        os.environ.clear()
        os.environ.update(old_env)


def sha256_hex(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def file_sha256(path):
    with open(path, "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()


def compact_json(obj):
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False)


base_env = {
    "MIGRATE_FROM_USER": "sandbox",
    "MIGRATE_TO_USER": "jl-personal",
    "MIGRATE_DRY_RUN": "1",
    "MIGRATE_VOL": "/nonexistent-test-vol",
}
mod = load_module(base_env)

# 1. HOME_RE / rewrite_str boundary matching
rewrite_cases = [
    ("/home/sandbox", "/home/jl-personal", 1),
    ("/home/sandbox/jl-wiki", "/home/jl-personal/jl-wiki", 1),
    ('"/home/sandbox/.config"', '"/home/jl-personal/.config"', 1),
    ("foo:/home/sandbox/bin", "foo:/home/jl-personal/bin", 1),
    ("/home/sandbox2", "/home/sandbox2", 0),
    ("/home/sandbox_extra", "/home/sandbox_extra", 0),
    ("/home/sandbox-2", "/home/sandbox-2", 0),
    ("/var/home/sandbox", "/var/home/sandbox", 0),
    ("a./home/sandbox", "a./home/sandbox", 0),
    ("my/home/sandbox", "my/home/sandbox", 0),
]
for src, expected, exp_count in rewrite_cases:
    got, count = mod["rewrite_str"](src)
    assert (got, count) == (expected, exp_count), (
        f"rewrite_str({src!r}) -> {(got, count)!r}, expected {(expected, exp_count)!r}"
    )
print("ok   - HOME_RE boundary matching")

# 2. reconstruct_parts() with empty, root, nested, and non-ASCII UTF-8 keys
assert mod["reconstruct_parts"]([]) == "{}"
assert mod["reconstruct_parts"]([(json.dumps([]), '{"a":1}')]) == '{"a":1}'

non_ascii_doc = {
    "groups": {
        "café-🚀": {"path": "/home/sandbox/jl-wiki"},
        "项目": {"path": "/home/sandbox/work", "other": "/home/sandbox2/work"},
    },
    "meta": {
        "label": "日本語",
    },
}
part_rows = [
    (json.dumps(["groups", "café-🚀"], ensure_ascii=False), compact_json(non_ascii_doc["groups"]["café-🚀"])),
    (json.dumps(["groups", "项目"], ensure_ascii=False), compact_json(non_ascii_doc["groups"]["项目"])),
    (json.dumps(["meta", "label"], ensure_ascii=False), compact_json(non_ascii_doc["meta"]["label"])),
]
expected_reconstructed = compact_json(non_ascii_doc)
got_reconstructed = mod["reconstruct_parts"](part_rows)
assert "\\u" not in got_reconstructed, f"Unexpected ASCII escape in {got_reconstructed!r}"
assert got_reconstructed == expected_reconstructed, (
    f"reconstruct_parts mismatch:\n  got:      {got_reconstructed!r}\n  expected: {expected_reconstructed!r}"
)
assert sha256_hex(got_reconstructed) == sha256_hex(expected_reconstructed)
print("ok   - reconstruct_parts handles empty, root, nested, and non-ASCII UTF-8 keys")

# 3. End-to-end fixture migration: dry-run -> live apply -> idempotent re-run
with tempfile.TemporaryDirectory(prefix="orca-migrate-test-") as vol:
    def write_file(rel, content, mode=0o644):
        full = os.path.join(vol, rel)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "wb") as fh:
            fh.write(content)
        os.chmod(full, mode)
        return full

    protected_contents = {
        ".orca/telegram/bots.enc": b"enc-bots-payload-\x00\xff",
        ".config/orca/orca-devices.json": b'{"devices":[{"id":"dev1"}]}\n',
        ".config/orca/orca-e2ee-keypair.json": b'{"publicKey":"pk","privateKey":"sk"}\n',
    }
    protected_hashes = {}
    for rel, data in protected_contents.items():
        p = write_file(rel, data, 0o600)
        protected_hashes[rel] = file_sha256(p)

    secret_store_path = write_file(
        ".orca/orcad-secret-store-cde918bd54e15d74.json",
        b'{"secret":"keep"}\n',
        0o644,
    )

    # Symlinks
    sym_migrate = os.path.join(vol, ".local/bin/tool-link")
    sym_keep = os.path.join(vol, ".local/bin/keep-link")
    os.makedirs(os.path.dirname(sym_migrate), exist_ok=True)
    os.symlink("/home/sandbox/.local/bin/tool", sym_migrate)
    os.symlink("/home/sandbox2/keep", sym_keep)

    # Dotfiles & CLI wrapper
    bashrc_path = write_file(
        ".bashrc",
        b'export MY_HOME="/home/sandbox"\nexport OTHER="/home/sandbox2"\n',
        0o644,
    )
    wrapper_path = write_file(
        ".config/orca/cli/bin/orca",
        b'#!/bin/sh\nexec /home/sandbox/.local/bin/orca-ide "$@"\n',
        0o755,
    )

    # SQLite fixture
    db_path = os.path.join(vol, ".config/orca/profiles/default/profile-state.db")
    os.makedirs(os.path.dirname(db_path), exist_ok=True)
    conn = sqlite3.connect(db_path)
    cur = conn.cursor()
    cur.executescript(
        """
        CREATE TABLE profile_state_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE profile_state_documents (
            domain TEXT PRIMARY KEY,
            payload TEXT NOT NULL,
            domain_version INTEGER NOT NULL,
            revision INTEGER NOT NULL,
            content_hash TEXT NOT NULL,
            updated_at INTEGER NOT NULL
        );
        CREATE TABLE profile_state_document_parts_meta (
            domain TEXT PRIMARY KEY,
            legacy_revision INTEGER,
            revision INTEGER NOT NULL,
            content_hash TEXT NOT NULL,
            updated_at INTEGER NOT NULL
        );
        CREATE TABLE profile_state_document_parts (
            domain TEXT NOT NULL,
            ordinal INTEGER NOT NULL,
            part_key TEXT NOT NULL,
            payload TEXT NOT NULL,
            content_hash TEXT NOT NULL
        );
        CREATE TABLE profile_state_automation_runs (
            run_id TEXT PRIMARY KEY,
            ordinal INTEGER NOT NULL,
            payload TEXT NOT NULL,
            revision INTEGER NOT NULL,
            content_hash TEXT NOT NULL,
            updated_at INTEGER NOT NULL
        );
        CREATE TABLE profile_state_automation_runs_meta (
            domain TEXT PRIMARY KEY,
            revision INTEGER NOT NULL,
            content_hash TEXT NOT NULL,
            updated_at INTEGER NOT NULL
        );
        """
    )
    cur.execute("INSERT INTO profile_state_meta (key, value) VALUES ('revision', '5')")

    pg_placeholder = '{"stale":true}'
    cur.execute(
        "INSERT INTO profile_state_documents VALUES (?, ?, ?, ?, ?, ?)",
        ("projectGroups", pg_placeholder, 1, 5, sha256_hex(pg_placeholder), 1000),
    )
    cur.execute(
        "INSERT INTO profile_state_document_parts_meta VALUES (?, ?, ?, ?, ?)",
        ("projectGroups", 5, 5, sha256_hex(expected_reconstructed), 1000),
    )
    for idx, (pk, pp) in enumerate(part_rows):
        cur.execute(
            "INSERT INTO profile_state_document_parts VALUES (?, ?, ?, ?, ?)",
            ("projectGroups", idx, pk, pp, sha256_hex(pp)),
        )

    fw_payload = compact_json({"notes": "/home/sandbox/notes", "other": "/home/sandbox2/other"})
    cur.execute(
        "INSERT INTO profile_state_documents VALUES (?, ?, ?, ?, ?, ?)",
        ("folderWorkspaces", fw_payload, 1, 4, sha256_hex(fw_payload), 1000),
    )

    unchanged_payload = compact_json({"flag": True})
    cur.execute(
        "INSERT INTO profile_state_documents VALUES (?, ?, ?, ?, ?, ?)",
        ("unchangedDomain", unchanged_payload, 1, 3, sha256_hex(unchanged_payload), 1000),
    )

    run1_payload = compact_json({"id": "r1", "cwd": "/home/sandbox/jl-wiki"})
    run2_payload = compact_json({"id": "r2", "cwd": "/home/sandbox2/keep"})
    cur.execute(
        "INSERT INTO profile_state_automation_runs VALUES (?, ?, ?, ?, ?, ?)",
        ("r1", 0, run1_payload, 4, sha256_hex(run1_payload), 1000),
    )
    cur.execute(
        "INSERT INTO profile_state_automation_runs VALUES (?, ?, ?, ?, ?, ?)",
        ("r2", 1, run2_payload, 3, sha256_hex(run2_payload), 1000),
    )
    initial_agg_hash = sha256_hex("[" + ",".join([run1_payload, run2_payload]) + "]")
    cur.execute(
        "INSERT INTO profile_state_automation_runs_meta VALUES (?, ?, ?, ?)",
        ("automationRuns", 4, initial_agg_hash, 1000),
    )
    conn.commit()
    conn.close()

    # 3a. Dry-run must plan changes without mutating anything
    dry_mod = load_module({
        "MIGRATE_FROM_USER": "sandbox",
        "MIGRATE_TO_USER": "jl-personal",
        "MIGRATE_DRY_RUN": "1",
        "MIGRATE_VOL": vol,
    })
    assert dry_mod["main"]() == 0
    assert dry_mod["changes"] > 0, "Expected planned changes during dry-run"
    assert os.readlink(sym_migrate) == "/home/sandbox/.local/bin/tool"
    assert stat.S_IMODE(os.stat(secret_store_path).st_mode) == 0o644
    with open(bashrc_path, "r", encoding="utf-8") as fh:
        assert "/home/sandbox" in fh.read()
    with sqlite3.connect(db_path) as check_conn:
        rev = check_conn.execute(
            "SELECT value FROM profile_state_meta WHERE key='revision'"
        ).fetchone()[0]
        parts_cnt = check_conn.execute(
            "SELECT COUNT(*) FROM profile_state_document_parts WHERE domain='projectGroups'"
        ).fetchone()[0]
        assert rev == "5", f"Dry-run mutated meta revision to {rev}"
        assert parts_cnt == 3, f"Dry-run mutated split parts count to {parts_cnt}"
    print("ok   - dry-run plans changes with zero mutations")

    # 3b. Live run collapses split parts, updates hashes/revisions, preserves protected files
    live_mod = load_module({
        "MIGRATE_FROM_USER": "sandbox",
        "MIGRATE_TO_USER": "jl-personal",
        "MIGRATE_DRY_RUN": "0",
        "MIGRATE_VOL": vol,
    })
    assert live_mod["main"]() == 0
    assert live_mod["changes"] > 0

    for rel, expected_digest in protected_hashes.items():
        assert file_sha256(os.path.join(vol, rel)) == expected_digest, f"Protected file changed: {rel}"

    assert stat.S_IMODE(os.stat(secret_store_path).st_mode) == 0o600
    assert os.readlink(sym_migrate) == "/home/jl-personal/.local/bin/tool"
    assert os.readlink(sym_keep) == "/home/sandbox2/keep"

    with open(bashrc_path, "r", encoding="utf-8") as fh:
        bashrc_text = fh.read()
    assert bashrc_text == 'export MY_HOME="/home/jl-personal"\nexport OTHER="/home/sandbox2"\n'
    assert stat.S_IMODE(os.stat(bashrc_path).st_mode) == 0o644

    with open(wrapper_path, "r", encoding="utf-8") as fh:
        wrapper_text = fh.read()
    assert wrapper_text == '#!/bin/sh\nexec /home/jl-personal/.local/bin/orca-ide "$@"\n'
    assert stat.S_IMODE(os.stat(wrapper_path).st_mode) == 0o755

    with sqlite3.connect(db_path) as check_conn:
        assert check_conn.execute("PRAGMA integrity_check;").fetchone()[0] == "ok"
        assert check_conn.execute(
            "SELECT value FROM profile_state_meta WHERE key='revision'"
        ).fetchone()[0] == "6"

        # Split parts deleted
        assert check_conn.execute(
            "SELECT COUNT(*) FROM profile_state_document_parts WHERE domain='projectGroups'"
        ).fetchone()[0] == 0
        assert check_conn.execute(
            "SELECT COUNT(*) FROM profile_state_document_parts_meta WHERE domain='projectGroups'"
        ).fetchone()[0] == 0

        # projectGroups collapsed and rewritten with UTF-8 keys intact
        pg_row = check_conn.execute(
            "SELECT payload, revision, content_hash FROM profile_state_documents WHERE domain='projectGroups'"
        ).fetchone()
        assert pg_row[1] == 6
        assert pg_row[2] == sha256_hex(pg_row[0])
        assert "\\u" not in pg_row[0]
        pg_obj = json.loads(pg_row[0])
        assert pg_obj["groups"]["café-🚀"]["path"] == "/home/jl-personal/jl-wiki"
        assert pg_obj["groups"]["项目"]["path"] == "/home/jl-personal/work"
        assert pg_obj["groups"]["项目"]["other"] == "/home/sandbox2/work"
        assert pg_obj["meta"]["label"] == "日本語"

        # folderWorkspaces rewritten
        fw_row = check_conn.execute(
            "SELECT payload, revision, content_hash FROM profile_state_documents WHERE domain='folderWorkspaces'"
        ).fetchone()
        assert fw_row[1] == 6
        assert fw_row[2] == sha256_hex(fw_row[0])
        assert json.loads(fw_row[0]) == {
            "notes": "/home/jl-personal/notes",
            "other": "/home/sandbox2/other",
        }

        # unchangedDomain untouched
        un_row = check_conn.execute(
            "SELECT payload, revision, content_hash FROM profile_state_documents WHERE domain='unchangedDomain'"
        ).fetchone()
        assert un_row == (unchanged_payload, 3, sha256_hex(unchanged_payload))

        # automationRuns and aggregate meta aligned
        r_rows = check_conn.execute(
            "SELECT run_id, payload, revision, content_hash FROM profile_state_automation_runs ORDER BY ordinal"
        ).fetchall()
        assert r_rows[0][0] == "r1"
        assert json.loads(r_rows[0][1]) == {"id": "r1", "cwd": "/home/jl-personal/jl-wiki"}
        assert r_rows[0][2] == 6
        assert r_rows[0][3] == sha256_hex(r_rows[0][1])
        assert r_rows[1][0] == "r2"
        assert r_rows[1][1] == run2_payload
        assert r_rows[1][2] == 3

        expected_agg = sha256_hex("[" + ",".join([r_rows[0][1], r_rows[1][1]]) + "]")
        meta_row = check_conn.execute(
            "SELECT revision, content_hash FROM profile_state_automation_runs_meta WHERE domain='automationRuns'"
        ).fetchone()
        assert meta_row == (6, expected_agg)
    print("ok   - live migration collapses split parts, updates hashes/revs, and preserves protected files")

    # 3c. Idempotent re-run makes 0 changes and leaves revision at 6
    rerun_mod = load_module({
        "MIGRATE_FROM_USER": "sandbox",
        "MIGRATE_TO_USER": "jl-personal",
        "MIGRATE_DRY_RUN": "0",
        "MIGRATE_VOL": vol,
    })
    assert rerun_mod["main"]() == 0
    assert rerun_mod["changes"] == 0, f"Expected 0 changes on re-run, got {rerun_mod['changes']}"
    with sqlite3.connect(db_path) as check_conn:
        assert check_conn.execute(
            "SELECT value FROM profile_state_meta WHERE key='revision'"
        ).fetchone()[0] == "6"
    print("ok   - idempotent re-run reports 0 changes and keeps revision stable")
PYTEST
  then
    while IFS= read -r line; do
      if [[ "$line" == "ok   -"* ]]; then
        ok "${line#ok   - }"
      fi
    done < "$PY_LOG"
  else
    cat "$PY_LOG" >&2
    fail "hermetic Python migration helper tests"
  fi
else
  fail "python3 is required for hermetic migration tests"
fi

echo ""
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
