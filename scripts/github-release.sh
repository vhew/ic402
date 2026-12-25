#!/usr/bin/env bash
# Create the GitHub Release for the version in mops.toml, or update its notes on a re-run.
# release.yml runs it before the publishing jobs: mops takes a version's release notes from the
# GitHub Release, so that must exist first. The notes are the version's CHANGELOG.md section.
# Needs GH_TOKEN with contents: write. The tag must exist (the guard has matched it to mops.toml).
# --dry-run (ci.yml): prints the notes and changes nothing.
set -euo pipefail

cd "$(dirname "$0")/.."
V="$(grep '^version' mops.toml | head -1 | sed 's/.*= *"\(.*\)"/\1/')"
NOTES="$(mktemp)"
trap 'rm -f "$NOTES"' EXIT

# Body of the "## v<version> — ..." section, up to the next "## v" heading.
awk -v h="## v$V " 'index($0,h)==1{f=1;next} f&&/^## v/{exit} f{print}' CHANGELOG.md > "$NOTES"
if [ ! -s "$NOTES" ]; then
  echo "::warning::no CHANGELOG section for v$V: the release gets a minimal note"
  printf 'ic402 v%s\n' "$V" > "$NOTES"
fi

if [ "${1:-}" = "--dry-run" ]; then
  echo "OK (dry run): the notes of v$V would be"
  cat "$NOTES"
elif gh release view "v$V" >/dev/null 2>&1; then
  gh release edit "v$V" --notes-file "$NOTES"
else
  gh release create "v$V" --verify-tag --title "ic402 v$V" --notes-file "$NOTES"
fi
