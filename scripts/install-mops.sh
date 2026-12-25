#!/usr/bin/env bash
# Install the pinned mops CLI for the release workflow (release.yml and release-build.yml).
#
# Not caffeinelabs/setup-mops, which the other CI jobs use: it pipes a downloaded script into sh,
# checks no hash, and restores a cache of compilers that any earlier CI job may have written. This
# takes the archive attached to the mops release (byte for byte the one setup-mops installs),
# checks its hash, and restores nothing. The archive is a bundle that runs as unpacked, so npm
# resolves nothing here.
#
# Usage: install-mops.sh [dir]   (default: a fresh temp dir). Puts <dir>/bin on the PATH of the
# job's later steps through $GITHUB_PATH. It needs Node >= 22 and touches no global install.
#
# Bump deliberately: version and hash together (the hash is the `digest` GitHub shows for cli.tgz),
# with the mops-version in ci.yml.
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
