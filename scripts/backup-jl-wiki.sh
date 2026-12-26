#!/usr/bin/env bash
# Create a verifiable local git bundle backup of ~/jl-wiki outside the container mount.
# Usage: ./scripts/backup-jl-wiki.sh [source_repo] [backup_dir]
set -euo pipefail

SRC="${1:-${JL_WIKI_PATH:-$HOME/jl-wiki}}"
BACKUP_DIR="${2:-${JL_WIKI_BACKUP_DIR:-$HOME/.backups/jl-wiki}}"
KEEP="${JL_WIKI_BACKUP_KEEP:-14}"

if [[ ! "$KEEP" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: JL_WIKI_BACKUP_KEEP must be a positive integer (got '$KEEP')" >&2
  exit 1
fi

if [[ ! -d "$SRC" ]]; then
  echo "Error: jl-wiki directory not found at '$SRC'" >&2
  exit 1
fi

if ! git -C "$SRC" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Error: '$SRC' is not a Git repository" >&2
  exit 1
fi

if ! git -C "$SRC" rev-parse --verify HEAD >/dev/null 2>&1; then
  echo "Error: '$SRC' has no commits to back up yet" >&2
  exit 1
fi

mkdir -p "$BACKUP_DIR"
BACKUP_DIR="$(cd "$BACKUP_DIR" && pwd)"
STAMP="$(date -u +%Y%m%d-%H%M%S)"
BUNDLE_PATH="$BACKUP_DIR/jl-wiki-${STAMP}.bundle"

git -C "$SRC" bundle create "$BUNDLE_PATH" --all >/dev/null
if ! git -C "$SRC" bundle verify "$BUNDLE_PATH" >/dev/null; then
  rm -f -- "$BUNDLE_PATH"
  echo "Error: bundle verification failed; removed '$BUNDLE_PATH'" >&2
  exit 1
fi

# Prune older bundles beyond KEEP
old_bundles=()
while IFS= read -r bundle; do
  old_bundles+=("$bundle")
done < <(ls -1t "$BACKUP_DIR"/jl-wiki-*.bundle 2>/dev/null | tail -n +"$((KEEP + 1))" || true)

if (( ${#old_bundles[@]} > 0 )); then
  rm -f -- "${old_bundles[@]}"
fi

SIZE="$(du -h "$BUNDLE_PATH" | awk '{print $1}')"
echo "Backup verified: $BUNDLE_PATH ($SIZE)"
