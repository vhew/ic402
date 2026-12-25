#!/bin/bash
set -euo pipefail

# =============================================================================
# check-npm-pack.sh — pack @ic402/client and @ic402/mcp as a release publishes them, and prove
# the pair installs with npm.
#
#   check-npm-pack.sh pack <dir>      pack both into <dir>; fail if a packed manifest still names a
#                                     "workspace:" version. Needs both packages built (pnpm build:mcp).
#   check-npm-pack.sh install <dir>   install both tarballs into a clean directory with npm and
#                                     import the client
#   check-npm-pack.sh                 both, in a temp dir
#
# @ic402/mcp depends on @ic402/client through pnpm's workspace protocol ("workspace:*").
# `pnpm pack` rewrites that to the exact version; `npm publish ./integrations/mcp` did not, so
# every @ic402/mcp from 2.5.2 to 2.17.0 shipped "workspace:*" and `npm install` failed with
# EUNSUPPORTEDPROTOCOL. scripts/publish-npm.sh publishes the tarballs that `pack` builds.
#
# Two halves, because `install` runs code no lockfile pins: npm resolves the packages' whole
# dependency tree from the registry at that minute and runs its install scripts. In
# release-build.yml it is a job of its own, so that code never sees the tarballs that ship.
# =============================================================================

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

pack() {
  rm -f "$OUT"/ic402-*.tgz
  for pkg in packages/client integrations/mcp; do
    (cd "$PROJECT_ROOT/$pkg" && pnpm pack --pack-destination "$OUT" >/dev/null)
  done
  for tgz in "$OUT"/ic402-*.tgz; do
    if grep -q '"workspace:' <<< "$(tar -xOzf "$tgz" package/package.json)"; then
      echo "FAIL: $(basename "$tgz") still depends on a workspace: version" >&2
      exit 1
    fi
  done
  echo "OK: $(cd "$OUT" && ls ic402-*.tgz | tr '\n' ' ')pack without workspace: versions"
}

install() {
  SMOKE="$(mktemp -d)"
  (
    cd "$SMOKE"
    npm init -y >/dev/null
    npm install --no-audit --no-fund "$OUT"/ic402-client-*.tgz "$OUT"/ic402-mcp-*.tgz >/dev/null
    node --input-type=module -e "await import('@ic402/client')"
  )
  echo "OK: $(cd "$OUT" && ls ic402-*.tgz | tr '\n' ' ')install with npm"
}

MODE="${1:-both}"
if [ "$MODE" = both ]; then OUT="$(mktemp -d)"; else OUT="${2:?usage: check-npm-pack.sh [pack|install <dir>]}"; fi
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
case "$MODE" in
  pack) pack ;;
  install) install ;;
  both) pack; install ;;
  *) echo "usage: check-npm-pack.sh [pack|install <dir>]" >&2; exit 2 ;;
esac
