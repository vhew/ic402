#!/bin/bash
set -euo pipefail

# =============================================================================
# build-example.sh [output.wasm] — compile + optimize the example canister Wasm.
#
# Compiles example/main.mo with moc, then runs `wasm-opt -O` to coalesce locals.
# This is REQUIRED, not cosmetic: moc unrolls SHA-256 (mo:sha2) into ~2081 locals
# in one function, over the IC's 2000-per-function install limit (IC0505); the
# optimize pass drops it to <150. The inlining cap below keeps the start function
# under the IC's complexity limit. Finally it asserts headroom on both via
# check-wasm-locals.js so a regression fails the build instead of the install.
#
# Used by scripts/setup.sh (then `icp canister install --wasm <out>`) and by CI
# as a portable, replica-free regression gate.
#
# Usage:  scripts/build-example.sh [out.wasm]   (default: .icp/example.wasm)
#         scripts/build-example.sh --self-test  (prove the guardrail still discriminates)
#         IC402_LOCALS_BUDGET=1900  (override the locals headroom)
# =============================================================================

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"

# Drop FOREIGN node_modules/.bin from PATH (keep ours + $PNPM_HOME) so a sibling repo's toolchain
# can't shadow this project's mops/node. See scripts/lib/toolchain-path.sh.
# shellcheck source=scripts/lib/toolchain-path.sh
. "$PROJECT_ROOT/scripts/lib/toolchain-path.sh"
sanitize_project_path "$PROJECT_ROOT"

SELF_TEST=0
if [ "${1:-}" = "--self-test" ]; then
  SELF_TEST=1
  SELF_TEST_DIR="$(mktemp -d)"
  trap 'rm -rf "$SELF_TEST_DIR"' EXIT
  OUT="$SELF_TEST_DIR/example.wasm"
else
  OUT="${1:-.icp/example.wasm}"
fi
RAW="$(dirname "$OUT")/.example-raw.wasm"
LOCALS_BUDGET="${IC402_LOCALS_BUDGET:-1900}"

WASM_OPT="$(scripts/fetch-binaryen.sh)"
MOC="$(mops toolchain bin moc)"

mkdir -p "$(dirname "$OUT")"

echo "  moc compile -> $RAW" >&2
# -E M0145: treat a non-exhaustive `switch` as a hard ERROR, not a warning. moc 1.x only WARNS on a
# missing case (moc 2 makes it an error by default; the flag keeps that explicit), so a
# settle-result switch that forgot a variant —
# e.g. dropping #settlementPending and reporting a flat "settlement failed" that invites a double-pay
# — would otherwise ship silently. This makes every PaymentResult (and any other) switch prove it
# covers all variants at build time. Adding a variant to a matched type now fails CI until handled.
# `mops sources` must word-split into separate --package args (it is a multi-line list).
# shellcheck disable=SC2046
"$MOC" $(mops sources) -E M0145 --public-metadata candid:service example/main.mo -o "$RAW"

echo "  wasm-opt -O -> $OUT" >&2
# --disable-compact-imports: since binaryen version_132, `--all-features` writes the import section
# in the compact encoding whenever imports share a module name, and a Motoko canister imports
# everything from `ic0`. The IC does not turn that proposal on. The local replica of 2026-12
# installed and ran such a module all the same, while wasmtime at its defaults refuses the same
# file, so acceptance is not something to rely on and can differ between replica versions. The
# classic encoding is read everywhere, so the build keeps it; check-wasm-locals.js below fails the
# build if the import section is anything else.
#
# --one-caller-inline-max-function-size: by default `-O` inlines every function that has one caller,
# whatever its size. The actor's init code is such a chain, so all of it ended up in the module's
# start function: 240 kB in v2.33.1, 245 kB with the code of v2.34.0, which the IC refuses at
# install ("function … with complexity 1017357 which exceeds the maximum complexity 1000000").
# With the cap the largest function is about 25 kB, and the module is no bigger.
INLINE_CAP=(--one-caller-inline-max-function-size=2000)
"$WASM_OPT" -O "${INLINE_CAP[@]}" --all-features --disable-compact-imports "$RAW" -o "$OUT"
# The self-test below optimizes the raw module a second time; its trap removes the directory.
[ "$SELF_TEST" = 1 ] || rm -f "$RAW"

# Guardrail: fail loudly if any function still exceeds the locals budget or the size budget, or if
# the import section is not in the classic encoding.
node scripts/check-wasm-locals.js "$OUT" "$LOCALS_BUDGET"

if [ "$SELF_TEST" = 1 ]; then
  # The guardrail must refuse what it exists to refuse, on this exact moc and binaryen.
  # 1. The same module optimized WITHOUT --disable-compact-imports: refused for its imports.
  BAD="$SELF_TEST_DIR/compact-imports.wasm"
  "$WASM_OPT" -O "${INLINE_CAP[@]}" --all-features "$RAW" -o "$BAD"
  if msg="$(node scripts/check-wasm-locals.js "$BAD" "$LOCALS_BUDGET" 2>&1)"; then
    echo "✗ self-test: a module with compact imports PASSED the check" >&2
    exit 1
  fi
  case "$msg" in
    *"import section is not in the classic encoding"*) ;;
    *) echo "✗ self-test: the compact-imports module failed for another reason:" >&2
       echo "$msg" >&2; exit 1 ;;
  esac
  # 2. A budget of 1: refused for its locals, so the check does read the code section.
  if msg="$(node scripts/check-wasm-locals.js "$OUT" 1 2>&1)"; then
    echo "✗ self-test: the optimized module PASSED a locals budget of 1" >&2
    exit 1
  fi
  case "$msg" in
    *"budget 1 -> FAIL"*) ;;
    *) echo "✗ self-test: the budget-1 run failed for another reason:" >&2
       echo "$msg" >&2; exit 1 ;;
  esac
  # 3. The same module optimized WITHOUT the inlining cap: refused for its start function's size.
  BIG="$SELF_TEST_DIR/uncapped.wasm"
  "$WASM_OPT" -O --all-features --disable-compact-imports "$RAW" -o "$BIG"
  if msg="$(node scripts/check-wasm-locals.js "$BIG" "$LOCALS_BUDGET" 2>&1)"; then
    echo "✗ self-test: a module with an oversized function PASSED the check" >&2
    exit 1
  fi
  case "$msg" in
    *"a function body is "*) ;;
    *) echo "✗ self-test: the uncapped module failed for another reason:" >&2
       echo "$msg" >&2; exit 1 ;;
  esac
  echo "✓ self-test passed: the check refuses compact imports, too many locals and an oversized function." >&2
  exit 0
fi

echo "  build-example: optimized wasm ready at $OUT" >&2
