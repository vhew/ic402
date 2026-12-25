#!/bin/bash
set -euo pipefail

# =============================================================================
# fetch-binaryen.sh — download a pinned binaryen (for `wasm-opt`) into .icp/tools/
#
# Why: moc fully unrolls SHA-256 (mo:sha2) into ~2081 Wasm locals in one function,
# over the IC's 2000-locals-per-function install limit (IC0505). `wasm-opt -O`
# coalesces it to <150. ic-wasm's *bundled* wasm-opt is too old (fails on moc's
# 64-bit table — "Tables may not be 64-bit"), so we pin a recent binaryen here.
#
# Prints the absolute path to `wasm-opt` on stdout (build scripts capture it):
#   WASM_OPT="$(scripts/fetch-binaryen.sh)"
# All progress/diagnostics go to stderr so stdout is just the path.
#
# --self-test: on every supported platform, a download that is not the pinned archive is refused.
# =============================================================================

if [ "${1:-}" = "--self-test" ]; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  mkdir -p "$TMP/bin" "$TMP/tree/scripts"
  cp "$0" "$TMP/tree/scripts/fetch-binaryen.sh"
  # Stubs: uname answers $STUB_OS / $STUB_ARCH; curl "downloads" an archive with a wasm-opt in it.
  printf '#!/bin/sh\n[ "$1" = -s ] && echo "$STUB_OS" || echo "$STUB_ARCH"\n' > "$TMP/bin/uname"
  printf '#!/bin/sh\nfor out; do :; done\ntar -czf "$out" -C "$TMP/fake" .\n' > "$TMP/bin/curl"
  chmod +x "$TMP/bin/uname" "$TMP/bin/curl"
  ver="$(sed -n 's/^BINARYEN_VERSION="\(.*\)"/\1/p' "$0")"
  mkdir -p "$TMP/fake/binaryen-$ver/bin"
  printf '#!/bin/sh\n' > "$TMP/fake/binaryen-$ver/bin/wasm-opt"
  chmod +x "$TMP/fake/binaryen-$ver/bin/wasm-opt"
  export TMP
  fail=0
  for platform in Darwin/arm64 Darwin/x86_64 Linux/x86_64 Linux/aarch64; do
    if out="$(STUB_OS="${platform%/*}" STUB_ARCH="${platform#*/}" PATH="$TMP/bin:$PATH" \
      bash "$TMP/tree/scripts/fetch-binaryen.sh" 2>&1)" || [[ "$out" != *"checksum mismatch"* ]]; then
      echo "SELF-TEST FAILED: $platform took an archive that is not the pinned one, or has no pin: $out" >&2
      fail=1
    fi
  done
  [ "$fail" -eq 0 ] || exit 1
  echo "self-test passed: a wrong archive is refused on all four platforms"
  exit 0
fi

# From version_132 on, `--all-features` includes the compact-imports encoding, which the IC does
# not turn on: scripts/build-example.sh passes `--disable-compact-imports` and says why. The two
# move together (version_130 does not know the flag).
BINARYEN_VERSION="version_134.a"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOLS_DIR="$PROJECT_ROOT/.icp/tools"
DEST="$TOOLS_DIR/binaryen-$BINARYEN_VERSION"
WASM_OPT="$DEST/bin/wasm-opt"

# Pinned SHA-256 per release asset (supply-chain defence; keep in sync with the version).
pinned_sha() {
  case "$1" in
    "binaryen-$BINARYEN_VERSION-arm64-macos.tar.gz")   echo "59b85a599916ea2956cf2cd83d7daf26911b3aa695c2102bb1daf39b818d732c" ;;
    "binaryen-$BINARYEN_VERSION-x86_64-macos.tar.gz")  echo "d79456af91d338282f04bce729445c84da569442b91fb1f0eab2c94175ed99ac" ;;
    "binaryen-$BINARYEN_VERSION-x86_64-linux.tar.gz")  echo "1d36402f83ccef82f7d53ed5cc4a1f55b73b4e9e141e469397cdcdc33d46f6dd" ;;
    "binaryen-$BINARYEN_VERSION-aarch64-linux.tar.gz") echo "9dee1c7735f4aaff2a18bd62b6087147f49dff66e709de436ffa7560a208c4df" ;;
    *) return 1 ;;
  esac
}

# Already fetched?
if [ -x "$WASM_OPT" ]; then echo "$WASM_OPT"; exit 0; fi

os="$(uname -s)"; arch="$(uname -m)"
case "$os/$arch" in
  Darwin/arm64)   asset="binaryen-$BINARYEN_VERSION-arm64-macos.tar.gz" ;;
  Darwin/x86_64)  asset="binaryen-$BINARYEN_VERSION-x86_64-macos.tar.gz" ;;
  Linux/x86_64)   asset="binaryen-$BINARYEN_VERSION-x86_64-linux.tar.gz" ;;
  Linux/aarch64)  asset="binaryen-$BINARYEN_VERSION-aarch64-linux.tar.gz" ;;
  *) echo "ERROR: unsupported platform $os/$arch for binaryen fetch" >&2; exit 1 ;;
esac

url="https://github.com/WebAssembly/binaryen/releases/download/$BINARYEN_VERSION/$asset"
mkdir -p "$TOOLS_DIR"
tmp="$TOOLS_DIR/$asset"
echo "Fetching binaryen $BINARYEN_VERSION ($asset)..." >&2
curl -fsSL "$url" -o "$tmp"

if ! want="$(pinned_sha "$asset")"; then
  echo "ERROR: no pinned SHA for $asset: add one to fetch-binaryen.sh" >&2
  rm -f "$tmp"; exit 1
fi
got="$(shasum -a 256 "$tmp" | awk '{print $1}')"
if [ "$got" != "$want" ]; then
  echo "ERROR: binaryen checksum mismatch for $asset" >&2
  echo "       got  $got" >&2
  echo "       want $want" >&2
  rm -f "$tmp"; exit 1
fi

tar xzf "$tmp" -C "$TOOLS_DIR"
rm -f "$tmp"
[ -x "$WASM_OPT" ] || { echo "ERROR: wasm-opt not found at $WASM_OPT after extract" >&2; exit 1; }
echo "$WASM_OPT"
