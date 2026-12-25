#!/usr/bin/env bash
# Publish the two packed npm packages. release.yml runs it in the only job that may ask npm for a
# publish token, so that job installs, builds and imports nothing: the tarballs come from the
# uncredentialed jobs of release-build.yml (packed by scripts/check-npm-pack.sh with pnpm, which
# rewrites @ic402/mcp's "workspace:*"; `npm publish <dir>` did not).
#
# Usage: publish-npm.sh [--dry-run] <dir with the tarballs>
# Each tarball must hold the package and the version this commit names. @ic402/client goes first,
# because @ic402/mcp depends on exactly that version. A version already on npm is skipped, so a
# re-run is safe.
# --dry-run (release-build.yml): npm reads and checks each tarball and uploads nothing.
# --self-test: every branch against a stub `npm`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VER="$(grep '^version' "$ROOT/mops.toml" | head -1 | sed 's/.*= *"\(.*\)"/\1/')"

if [ "${1:-}" = "--self-test" ]; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  mkdir -p "$TMP/bin"
  # Stub npm: `view` succeeds iff the spec is listed in $TMP/registry; `publish` records its file
  # and fails with $PUBLISH_ERROR if that is set.
  cat > "$TMP/bin/npm" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  view) grep -qxF "$2" "$TMP/registry" ;;
  publish)
    echo "$(basename "$2")${4:+ $4}" >> "$TMP/published"
    [ -z "$PUBLISH_ERROR" ] || { echo "npm error $PUBLISH_ERROR" >&2; exit 1; } ;;
  *) echo "stub npm: unsupported $*" >&2; exit 2 ;;
esac
STUB
  chmod +x "$TMP/bin/npm"
  export TMP
  tarball() { # <dir> <file> <name> <version>
    mkdir -p "$TMP/$1" "$TMP/src/package"
    echo "{\"name\":\"$3\",\"version\":\"$4\"}" > "$TMP/src/package/package.json"
    tar -czf "$TMP/$1/$2-$VER.tgz" -C "$TMP/src" package
  }
  tarball good ic402-client @ic402/client "$VER"; tarball good ic402-mcp @ic402/mcp "$VER"
  tarball stale ic402-client @ic402/client 0.0.1; tarball stale ic402-mcp @ic402/mcp "$VER"
  tarball swapped ic402-client @ic402/mcp "$VER"; tarball swapped ic402-mcp @ic402/mcp "$VER"
  tarball half ic402-client @ic402/client "$VER"
  C="ic402-client-$VER.tgz" M="ic402-mcp-$VER.tgz"
  fail=0
  # case_ <name> <expected exit> <expected publish calls> <on the registry> <npm's error> <args...>
  case_() {
    local name="$1" want="$2" calls="$3"
    printf '%s\n' "$4" > "$TMP/registry"; export PUBLISH_ERROR="$5"; shift 5
    : > "$TMP/published"
    local out got rc=0
    out="$(PATH="$TMP/bin:$PATH" bash "$0" "$@" 2>&1)" || rc=$?
    got="$(tr '\n' ',' < "$TMP/published")"
    if [ "$rc" = "$want" ] && [ "$got" = "$calls" ]; then
      echo "  ok   $name (exit $rc)"
    else
      echo "  FAIL $name: exit $rc (want $want), published '$got' (want '$calls'): $out"; fail=1
    fi
  }
  echo "publish-npm.sh self-test:"
  case_ publishes-client-first 0 "$C public,$M public," '' '' "$TMP/good"
  case_ skips-client  0 "$M public," "@ic402/client@$VER" '' "$TMP/good"
  case_ skips-both    0 '' "@ic402/client@$VER"$'\n'"@ic402/mcp@$VER" '' "$TMP/good"
  case_ npm-fails     1 "$C public," '' 'code E403' "$TMP/good"
  case_ stale-version 1 '' '' '' "$TMP/stale"
  case_ wrong-package 1 '' '' '' "$TMP/swapped"
  case_ missing-tarball 1 '' '' '' "$TMP/half"
  case_ dry-run       0 "$C public,$M public," "@ic402/client@$VER" '' --dry-run "$TMP/good"
  case_ dry-run-of-a-published-version 0 "$C public,$M public," '' \
    "You cannot publish over the previously published versions: $VER." --dry-run "$TMP/good"
  case_ dry-run-fails 1 "$C public," '' 'code EUSAGE' --dry-run "$TMP/good"
  [ "$fail" -eq 0 ] && echo "self-test passed" || { echo "self-test FAILED"; exit 1; }
  exit 0
fi

DRY=no
if [ "${1:-}" = "--dry-run" ]; then DRY=yes; shift; fi
DIR="$(cd "${1:?usage: publish-npm.sh [--dry-run] <dir with the tarballs>}" && pwd)"

# Check both before publishing either.
for pkg in client mcp; do
  tgz="$DIR/ic402-$pkg-$VER.tgz"
  [ -f "$tgz" ] || { echo "::error::no $(basename "$tgz") in $DIR" >&2; exit 1; }
  holds="$(tar -xOzf "$tgz" package/package.json \
    | node -p 'const p = JSON.parse(require("fs").readFileSync(0, "utf8")); `${p.name}@${p.version}`')"
  if [ "$holds" != "@ic402/$pkg@$VER" ]; then
    echo "::error::$(basename "$tgz") holds $holds, not @ic402/$pkg@$VER" >&2
    exit 1
  fi
done

for pkg in client mcp; do
  tgz="$DIR/ic402-$pkg-$VER.tgz" # absolute: npm reads a bare `a/b.tgz` as a GitHub shorthand
  if [ "$DRY" = yes ]; then
    # npm's dry run ends in this error once the version is out, after reading the tarball.
    out="$(npm publish "$tgz" --access public --dry-run 2>&1)" \
      || grep -q "You cannot publish over the previously published versions" <<< "$out" \
      || { echo "$out"; echo "::error::npm would not publish $(basename "$tgz")" >&2; exit 1; }
    echo "OK (dry run): npm accepts $(basename "$tgz")"
  elif npm view "@ic402/$pkg@$VER" version >/dev/null 2>&1; then
    echo "@ic402/$pkg@$VER already on npm - skipping"
  else
    npm publish "$tgz" --access public
  fi
done
