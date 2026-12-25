#!/usr/bin/env bash
# test-timers.sh — a host can stop the library's timers, and a start replaces those of the last one.
#
# WHY. The install steps (random seed, EVM address) are tried until they work. In 2.34.0 a host that
# cancelled its timers when low on cycles could not stop them: a try whose call was out set the next one.
# `mops test` has no timers, so this runs a fixture canister (test/fixtures/timers) on the local replica.
#
# PREREQUISITE: a local deploy (`pnpm setup:local`). Installs over the evm_rpc_mock canister: run
# scripts/setup-evm-outbound.sh again before test/evm-outbound.test.ts. Takes about 50 seconds.
#
# Usage: bash scripts/test-timers.sh
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"
# shellcheck source=scripts/lib/toolchain-path.sh
. "$PROJECT_ROOT/scripts/lib/toolchain-path.sh"
sanitize_project_path "$PROJECT_ROOT"

ICP=(-e local --identity local-dev)
WASM=.icp/timers_fixture.wasm
RAW=.icp/.timers-raw.wasm
mkdir -p .icp
# Optimised with the flags of build-example.sh: moc's own output has more locals than the IC allows.
# `mops sources` must word-split into separate --package args.
# shellcheck disable=SC2046
"$(mops toolchain bin moc)" $(mops sources) test/fixtures/timers/main.mo -o "$RAW"
"$(bash scripts/fetch-binaryen.sh)" -O --one-caller-inline-max-function-size=2000 --all-features \
  --disable-compact-imports "$RAW" -o "$WASM"
rm -f "$RAW"
icp canister create evm_rpc_mock "${ICP[@]}" >/dev/null 2>&1 || true
icp canister install evm_rpc_mock --wasm "$WASM" --mode reinstall "${ICP[@]}" >/dev/null

call() {
  local out
  out="$(icp canister call evm_rpc_mock "$1" "()" "${ICP[@]}" 2>&1)" || { echo "FAILED: call $1: $out" >&2; exit 1; }
  printf '%s' "$out" | tr -d ' \n_'
}
fail=0
expect() { # NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then echo "OK: $1"; else echo "FAILED: $1: expected $2, got $3" >&2; fail=1; fi
}

call timersSet >/dev/null
# A start sets three timers: the sweep, the seed read and the derive. With hourlyGc, a fourth.
call startTwice >/dev/null
sleep 8 # the derive fails at once and after 5 s, and sets its next try each time; the third is at 15 s
expect "two starts leave one chain of tries" "(9:nat)" "$(call timersSet)"
expect "the second start ended the hourly timer of the first" "(record{sweep=true;hourly=false})" "$(call armed)"

call stop >/dev/null
sleep 10
expect "after a stop no try sets another" "(0:nat)" "$(call timersSet)"
call armSweep >/dev/null
expect "and the sweep cannot be armed" "(record{sweep=false;hourly=false})" "$(call armed)"
expect "so nothing was set" "(0:nat)" "$(call timersSet)"

call startAndStopStore >/dev/null
call startAndStopDuringTheCall >/dev/null
sleep 7
# The start's three, the fixture's own, and the store's.
expect "a stop while the derive's call is out ends its tries" "(5:nat)" "$(call timersSet)"
expect "a stopped content store does not seed itself" "(false)" "$(call storeReady)"

call timersSet >/dev/null
call startAndRestartDuringTheCall >/dev/null
sleep 8
# Three for each start, the fixture's own, and two tries of the second start. The first one's failed
# call comes back when the second runs: it must see that it belongs to an earlier start.
expect "a call from before a stop and a start sets no try beside the new ones" "(9:nat)" "$(call timersSet)"

call cancelByIdAndStart >/dev/null
call startStore >/dev/null
sleep 4
# The sweep disarms itself at its first tick, as there is no session: still armed means it never ran.
expect "a start arms the sweep again after the host cancelled it by id" "(record{sweep=false;hourly=false})" "$(call armed)"
expect "a content store started again seeds itself" "(true)" "$(call storeReady)"
call stop >/dev/null
exit "$fail"
