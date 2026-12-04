#!/usr/bin/env bash
# Call-depth guard for the EVM payment floor (2.30.0).
#
# Gateway.evmPaymentFloor(path) is EvmSender.MIN_INBOUND_CYCLES plus ASYNC_LEVEL_HOLD_CYCLES for
# each local `async` call between the message that calls settle or openSession and the sender's
# inbound-reserve check. Each such call is a self-send, so the balance the check reads is lower by
# the cycles the caller holds for it. An `async*` call is inlined and holds nothing. The level
# counts are the constants SETTLE_RESERVE_DEPTH and SESSION_OPEN_RESERVE_DEPTH, and `mops test`
# cannot measure them: the interpreter traps on Cycles.balance() and makes no inter-canister calls.
# If a refactor adds an async wrapper, turns an `async*` into an `async`, or adds another route to
# the check, the floor goes stale without a sound: a router that passed the floor quotes a payment
# the sender then refuses after the buyer signed. So the call chains are pinned here, in CI.
#
# The gate reads, for each function on the two chains, whether it is `async` (one level) or
# `async*` (none). It requires every call site of each next function to sit inside a function
# listed as its caller, and each listed caller to have one. Then it counts the `async` functions on
# each chain and requires the count to equal the constant in Gateway.mo. A call site's function is
# found by indentation: the nearest line above it, indented less, that declares a `func`. An
# anonymous `func` counts as an unlisted caller. Run with --self-test to prove the gate still fails
# on the drift it exists to catch.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SELF_TEST=0
[ "${1:-}" = "--self-test" ] && SELF_TEST=1

GW="src/ic402/Gateway.mo"
SS="src/ic402/Sessions.mo"
ES="src/ic402/EvmSender.mo"

# The awk programs below are single-quoted on purpose: their `$0` and friends are awk's, not bash's.
# shellcheck disable=SC2016
# Print "<line>\t<enclosing function>" for each code line of FILE matching the ERE `pat` (comments
# stripped; lines declaring a func are skipped, so a function's own declaration is not a call).
SITES_AWK='
function indent(s) { match(s, /^ */); return RLENGTH }
function enclosing(t,   i, min, s) {
  min = indent(line[t])
  for (i = t - 1; i >= 1; i--) {
    s = line[i]
    if (s ~ /^ *$/ || s ~ /^ *\/\// || s ~ /^ *\)/) continue
    if (indent(s) >= min) continue
    min = indent(s)
    s = " " s
    if (s ~ /[^A-Za-z0-9_]func([^A-Za-z0-9_]|$)/) {
      sub(/.*[^A-Za-z0-9_]func */, "", s)
      if (match(s, /^[A-Za-z_][A-Za-z0-9_]*/)) return substr(s, 1, RLENGTH)
      return "<anonymous func>"
    }
  }
  return "<top level>"
}
{ line[NR] = $0 }
END {
  for (n = 1; n <= NR; n++) {
    code = line[n]; sub(/\/\/.*/, "", code)
    if (code !~ pat) continue
    if ((" " code) ~ /[^A-Za-z0-9_]func[ ]+[A-Za-z_]/) continue
    print n "\t" enclosing(n)
  }
}'

# shellcheck disable=SC2016
# Print "<declarations>\t<kind>" for the func NAME in FILE; kind is async, async* or sync, read
# from the return type of the first declaration.
KIND_AWK='
{
  code = $0; sub(/\/\/.*/, "", code)
  if (!insig && (" " code) ~ ("[^A-Za-z0-9_]func[ ]+" name "([^A-Za-z0-9_]|$)")) {
    count++
    if (count == 1) { insig = 1 }
  }
  if (insig) {
    sig = sig " " code
    if (code ~ /\{ *$/ || ++siglines > 30) { insig = 0 }
  }
}
END {
  kind = "sync"
  if (sig ~ /\) *: *async\*/) kind = "async*"
  else if (sig ~ /\) *: *async([^A-Za-z0-9_*]|$)/) kind = "async"
  print count + 0 "\t" kind
}'

FAIL=0
err() { echo "RESERVE DEPTH: $*" >&2; FAIL=1; }

# kind_of VAR ROOT FILE NAME: set VAR to async / async* / sync; a missing or repeated declaration
# is a failure (and sets VAR to "missing").
kind_of() {
  local out count
  if ! out="$(awk -v name="$4" "$KIND_AWK" "$2/$3")"; then
    err "awk failed reading $3 for func $4."
    printf -v "$1" '%s' missing
    return 0
  fi
  count="${out%%$'\t'*}"
  if [ "$count" != "1" ]; then
    err "$3 declares func $4 $count times (expected once), so the gate cannot tell which is on the chain."
    printf -v "$1" '%s' missing
    return 0
  fi
  printf -v "$1" '%s' "${out#*$'\t'}"
}

# callers ROOT FILE PATTERN LABEL ALLOWED...: every call site matching PATTERN in FILE must sit in
# one of ALLOWED, and each of ALLOWED must hold at least one.
callers() {
  local root="$1" file="$2" pat="$3" label="$4"
  shift 4
  local sites a ln fn found ok
  if ! sites="$(awk -v pat="$pat" "$SITES_AWK" "$root/$file")"; then
    err "awk failed reading $file for the $label."
    return 0
  fi
  if [ -z "$sites" ]; then
    err "$file has no $label. A chain to the sender's check changed; update this gate and the depth constants together."
    return 0
  fi
  while IFS=$'\t' read -r ln fn; do
    ok=0
    for a in "$@"; do [ "$fn" = "$a" ] && ok=1; done
    if [ "$ok" -eq 0 ]; then
      err "$file:$ln has a $label in '$fn', which is not on the chain (expected: $*)."
      echo "  A new route or wrapper to the sender's check changes how many local async levels sit" >&2
      echo "  above it, so Gateway.evmPaymentFloor no longer covers it. Count the levels from the" >&2
      echo "  message, update SETTLE_RESERVE_DEPTH / SESSION_OPEN_RESERVE_DEPTH, then this gate." >&2
    fi
  done <<< "$sites"
  for a in "$@"; do
    found=0
    while IFS=$'\t' read -r ln fn; do [ "$fn" = "$a" ] && found=1; done <<< "$sites"
    [ "$found" -eq 1 ] || err "$file: '$a' no longer has a $label. The chain changed; update this gate and the depth constants together."
  done
}

# levels KIND...: the number of `async` kinds among the arguments.
levels() {
  local n=0 k
  for k in "$@"; do [ "$k" = "async" ] && n=$((n + 1)); done
  echo "$n"
}

# constant VAR ROOT NAME: set VAR to the value of Gateway.mo's `public let NAME : Nat = <n>;`.
constant() {
  local v
  v="$(sed -n "s/^ *public let $3 : Nat = \([0-9][0-9]*\);.*/\1/p" "$2/$GW")"
  if [ -z "$v" ]; then
    err "$GW no longer declares 'public let $3 : Nat = <n>;'."
    v="missing"
  fi
  printf -v "$1" '%s' "$v"
}

run_checks() {
  local root="$1"
  FAIL=0

  # Who may call each function on the chains.
  callers "$root" "$GW" '(^|[^A-Za-z0-9_.])settleCore[(]' "call to settleCore" settle settleFrom settleToSplit
  callers "$root" "$GW" '[.]openSession[(]' "call to Sessions.openSession" openSession
  callers "$root" "$SS" '(^|[^A-Za-z0-9_.])openEvmSession[(]' "call to openEvmSession" openSession
  callers "$root" "$GW" 'executeTransferWithAuthorization[(]' "call to the sender" settleCore
  callers "$root" "$SS" 'executeTransferWithAuthorization[(]' "call to the sender" openEvmSession
  callers "$root" "$ES" 'Cycles[.]balance[(][)] *< *MIN_INBOUND_CYCLES' "inbound-reserve check (Cycles.balance() < MIN_INBOUND_CYCLES)" executeTransferWithAuthorization
  local f other
  for f in "$root"/src/ic402/*.mo; do
    case "${f#"$root"/}" in "$GW" | "$SS" | "$ES") continue ;; esac
    if ! other="$(awk -v pat='executeTransferWithAuthorization[(]' "$SITES_AWK" "$f")"; then
      err "awk failed reading ${f#"$root"/}."
    elif [ -n "$other" ]; then
      err "${f#"$root"/} calls the sender's executeTransferWithAuthorization: a route this gate does not know."
    fi
  done

  # Count the levels on each chain.
  local entry core sender gw_open ss_open evm_open want got e
  kind_of core "$root" "$GW" settleCore
  kind_of sender "$root" "$ES" executeTransferWithAuthorization
  constant want "$root" SETTLE_RESERVE_DEPTH
  for e in settle settleFrom settleToSplit; do
    kind_of entry "$root" "$GW" "$e"
    got="$(levels "$entry" "$core" "$sender")"
    [ "$got" = "$want" ] || err "$e -> settleCore -> the sender has $got local async level(s); SETTLE_RESERVE_DEPTH is $want."
  done
  kind_of gw_open "$root" "$GW" openSession
  kind_of ss_open "$root" "$SS" openSession
  kind_of evm_open "$root" "$SS" openEvmSession
  constant want "$root" SESSION_OPEN_RESERVE_DEPTH
  got="$(levels "$gw_open" "$ss_open" "$evm_open" "$sender")"
  [ "$got" = "$want" ] || err "Gateway.openSession -> Sessions.openSession -> openEvmSession -> the sender has $got local async level(s); SESSION_OPEN_RESERVE_DEPTH is $want."

  return "$FAIL"
}

if [ "$SELF_TEST" -eq 1 ]; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  copy() { rm -rf "$tmp/src"; mkdir -p "$tmp/src/ic402"; cp "$ROOT"/src/ic402/*.mo "$tmp/src/ic402/"; }
  # mutate NAME FILE SED-EXPRESSION EXPECTED: apply the edit to a copy and require the gate to fail
  # with EXPECTED in its message (so it fails for this reason, not some other).
  st_fail=0
  mutate() {
    local name="$1" file="$2" expr="$3" expected="$4" out
    copy
    sed -e "$expr" "$ROOT/$file" > "$tmp/$file"
    if cmp -s "$ROOT/$file" "$tmp/$file"; then
      echo "SELF-TEST BROKEN: '$name' did not change $file; the mutation no longer matches the source." >&2
      st_fail=1
      return 0
    fi
    if out="$(run_checks "$tmp" 2>&1)"; then
      echo "SELF-TEST FAILED: the gate passed with '$name'." >&2
      st_fail=1
    elif ! grep -qF -- "$expected" <<< "$out"; then
      echo "SELF-TEST FAILED: '$name' failed, but not with '$expected':" >&2
      printf '%s\n' "$out" >&2
      st_fail=1
    else
      echo "OK: self-test — fails on: $name"
    fi
  }
  copy
  if ! run_checks "$tmp" >/dev/null 2>&1; then
    echo "SELF-TEST BROKEN: the gate fails on an unchanged copy of the source." >&2
    exit 1
  fi
  mutate "settleCore made async (a third level)" "$GW" \
    's/) : async\* Types.PaymentResult {/) : async Types.PaymentResult {/' \
    "SETTLE_RESERVE_DEPTH is 2"
  mutate "the session open's sender call moved into a helper" "$SS" \
    's/^\( *\)await sender.executeTransferWithAuthorization(/\1func depositLeg() : async {\
\1  await sender.executeTransferWithAuthorization(/' \
    "in 'depositLeg'"
  mutate "the sender call wrapped in an anonymous func" "$GW" \
    's/^\( *\)await sender.executeTransferWithAuthorization(/\1await (func () : async {\
\1  await sender.executeTransferWithAuthorization(/' \
    "in '<anonymous func>'"
  mutate "a new entry point into settleCore" "$GW" \
    's/^\( *\)public func settle(signature/\1public func settleAgain(s : Types.PaymentSignature) : async Types.PaymentResult {\
\1  await* settleCore(s, null, false, null);\
\1};\
\1public func settle(signature/' \
    "in 'settleAgain'"
  mutate "SETTLE_RESERVE_DEPTH changed without the code" "$GW" \
    's/public let SETTLE_RESERVE_DEPTH : Nat = 2;/public let SETTLE_RESERVE_DEPTH : Nat = 3;/' \
    "SETTLE_RESERVE_DEPTH is 3"
  mutate "SESSION_OPEN_RESERVE_DEPTH changed without the code" "$GW" \
    's/public let SESSION_OPEN_RESERVE_DEPTH : Nat = 4;/public let SESSION_OPEN_RESERVE_DEPTH : Nat = 3;/' \
    "SESSION_OPEN_RESERVE_DEPTH is 3"
  mutate "the inbound-reserve check removed from the sender" "$ES" \
    '/Cycles.balance() < MIN_INBOUND_CYCLES/d' \
    "has no inbound-reserve check"
  [ "$st_fail" -eq 0 ] || exit 1
  exit 0
fi

if ! run_checks "$ROOT"; then
  echo "Reserve-depth check failed: Gateway.evmPaymentFloor's level counts no longer match the code." >&2
  exit 1
fi
settle_depth="" open_depth=""
constant settle_depth "$ROOT" SETTLE_RESERVE_DEPTH
constant open_depth "$ROOT" SESSION_OPEN_RESERVE_DEPTH
echo "OK: the settle chains have $settle_depth local async levels and the EVM session open has $open_depth, matching Gateway.mo."
