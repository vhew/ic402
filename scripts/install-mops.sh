#!/usr/bin/env bash
# Install the pinned mops CLI: every workflow's mops, in CI and in a release.
#
# Not caffeinelabs/setup-mops: it pipes a downloaded script into sh, checks no hash, puts a Node of
# its own first on the PATH, and restores a cache of compilers that any earlier CI job may have
# written. This
# takes the archive attached to the mops release (byte for byte the one setup-mops installs),
# checks its hash, and restores nothing. The archive is a bundle that runs as unpacked, so npm
# resolves nothing here.
#
# Usage: install-mops.sh [dir]   (default: a fresh temp dir). Puts <dir>/bin on the PATH of the
# job's later steps through $GITHUB_PATH. It needs Node >= 22 and touches no global install.
#
# Bump deliberately: version and hash together (the hash is the `digest` GitHub shows for cli.tgz),
# and keep the local mops in step.
# 3.9.0 since 2026-12-24 (3.5.1 ran 2.18.1-2.30.0). 3.7.1 and 3.8.1 update the CLI's own glob,
# minimatch and tar (tar unpacks the moc and wasmtime archives); 3.9.0 reads mops.toml with a
# different TOML parser and keeps comments when a command edits the file.
set -euo pipefail

MOPS_VERSION=3.9.0
MOPS_SHA256=13a39ee37389800185183483dcd2dc7d8c799d1b16288fb53ccf8505f0931030

DEST="${1:-$(mktemp -d)}"
mkdir -p "$DEST/bin"
curl -fsSL --retry 3 -o "$DEST/cli.tgz" \
  "https://github.com/caffeinelabs/mops/releases/download/cli-v$MOPS_VERSION/cli.tgz"
got="$(shasum -a 256 "$DEST/cli.tgz" | awk '{print $1}')"
if [ "$got" != "$MOPS_SHA256" ]; then
  echo "::error::mops CLI $MOPS_VERSION has sha256 $got, pinned $MOPS_SHA256 - not installing it" >&2
  rm -f "$DEST/cli.tgz"
  exit 1
fi
tar -xzf "$DEST/cli.tgz" -C "$DEST"
ln -sf ../bundle/bin/mops.js "$DEST/bin/mops"
[ -n "${GITHUB_PATH:-}" ] && echo "$DEST/bin" >> "$GITHUB_PATH"

version="$("$DEST/bin/mops" --version | awk '/^CLI/{print $2}')"
if [ "$version" != "$MOPS_VERSION" ]; then
  echo "::error::installed mops $MOPS_VERSION, but it reports '$version'" >&2
  exit 1
fi
echo "mops $version in $DEST/bin"
