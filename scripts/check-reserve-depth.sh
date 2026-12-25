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
# the sender then refuses after the buyer signed. So the call chains are checked here, in CI.
#
# What it checks, on the source text:
#   - each function on the two chains is `async` (one level) or `async*` (none), read from the
#     return type after its parameter list; anything else fails;
#   - every call of the next function on a chain sits inside a function listed as its caller, and
#     each listed caller still has one;
#   - nothing in the library calls the chains' entry points (settle, settleFrom, settleToSplit,
#     openSession), EvmSender does not call its own executeTransferWithAuthorization, and no other
#     file calls it; any of these would add a level on some route;
#   - no `async { }` block (a self-send) sits in a function on the chains;
#   - each chain's count of `async` functions equals its constant in Gateway.mo.
# A call's function is the `func` earlier on the same line, if any; otherwise the nearest line
# above it, indented less, that declares a `func` (an anonymous `func` is an unlisted caller).
# String literals and `//` comments are ignored.
#
# Limits: it reads text, not types. It assumes a block's contents are indented more than the line
# that opens it, as everywhere in src/ (a multi-line wrapper formatted otherwise is not seen), and
# does not follow `/* */` comments. Run with --self-test to plant one drift per rule, plus one
# harmless edit, and require the right result for each.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SELF_TEST=0
[ "${1:-}" = "--self-test" ] && SELF_TEST=1

GW="src/ic402/Gateway.mo"
SS="src/ic402/Sessions.mo"
ES="src/ic402/EvmSender.mo"

# The awk programs below are single-quoted on purpose: their `$0` and friends are awk's, not bash's.
# Patterns use bracket expressions (`[(]`) because `awk -v` turns `\(` into `(`.

# Print "<line>\t<enclosing function>" for each code line of a file matching the ERE `pat`. A
# function's own declaration (`func NAME`) is not a call of NAME. With blocks=1, `: async` and
# `-> async` (types) are blanked first, so `pat` can match `async {` block expressions only.
# shellcheck disable=SC2016
SITES_AWK='
function indent(s) { match(s, /^ */); return RLENGTH }
function blank(s, re,   r, k) {
  while (match(s, re)) {
    r = ""; for (k = 0; k < RLENGTH; k++) r = r "#"
    s = substr(s, 1, RSTART - 1) r substr(s, RSTART + RLENGTH)
  }
  return s
}
function strip(s) {
  gsub(/"([^"\\]|\\.)*"/, "\"\"", s)
  sub(/\/\/.*/, "", s)
  return s
}
function lastfunc(s,   name) {
  s = " " s
  if (s !~ /[^A-Za-z0-9_]func([^A-Za-z0-9_]|$)/) return ""
  sub(/.*[^A-Za-z0-9_]func */, "", s)
  if (match(s, /^[A-Za-z_][A-Za-z0-9_]*/)) return substr(s, 1, RLENGTH)
  return "<anonymous func>"
}
function enclosing(t, prefix,   i, min, s, f) {
  f = lastfunc(prefix)
  if (f != "") return f
  min = indent(line[t])
  for (i = t - 1; i >= 1; i--) {
    s = code[i]
    if (s ~ /^ *$/ || s ~ /^ *\)/) continue
    if (indent(s) >= min) continue
    min = indent(s)
    f = lastfunc(s)
    if (f != "") return f
  }
  return "<top level>"
}
{ line[NR] = $0; code[NR] = strip($0) }
END {
  for (n = 1; n <= NR; n++) {
    scan = blank(code[n], "func[ ]+[A-Za-z_][A-Za-z0-9_]*")
    if (blocks) scan = blank(scan, "(:|->)[ ]*async")
    if (!match(scan, pat)) continue
    print n "\t" enclosing(n, substr(code[n], 1, RSTART - 1))
  }
}'

# Print "<declarations>\t<kind>" for the func `name` in a file. The kind is read from the return
# type after the parameter list closes: async, async*, or unknown.
# shellcheck disable=SC2016
KIND_AWK='
function strip(s) {
  gsub(/"([^"\\]|\\.)*"/, "\"\"", s)
  sub(/\/\/.*/, "", s)
  return s
}
{
  c = strip($0)
  if ((" " c) ~ ("[^A-Za-z0-9_]func[ ]+" name "([^A-Za-z0-9_]|$)")) {
    count++
    if (count == 1) {
      state = 1; depth = 0; lines = 0
      match(c, "func[ ]+" name); c = substr(c, RSTART + RLENGTH)
    }
  }
  if (state == 1) {
    for (i = 1; i <= length(c); i++) {
      ch = substr(c, i, 1)
      if (ch == "(") depth++
      else if (ch == ")" && depth > 0 && --depth == 0) { state = 2; c = substr(c, i + 1); break }
    }
  }
  if (state == 2 && c ~ /[^ ]/) {
    state = 3
    if (c ~ /^ *: *async\*/) kind = "async*"
    else if (c ~ /^ *: *async([^A-Za-z0-9_*]|$)/) kind = "async"
  }
  if ((state == 1 || state == 2) && ++lines > 40) state = 3
}
END { print count + 0 "\t" (kind == "" ? "unknown" : kind) }'

FAIL=0
err() { echo "RESERVE DEPTH: $*" >&2; FAIL=1; }

# sites VAR ROOT FILE PATTERN [BLOCKS]: set VAR to the "<line>\t<function>" list.
sites() {
  local out
  if ! out="$(awk -v pat="$4" -v blocks="${5:-0}" "$SITES_AWK" "$2/$3")"; then
    err "awk failed reading $3."
    out=""
  fi
  printf -v "$1" '%s' "$out"
}

# kind_of VAR ROOT FILE NAME: set VAR to async or async*; anything else is a failure ("missing").
kind_of() {
  local out count kind
  if ! out="$(awk -v name="$4" "$KIND_AWK" "$2/$3")"; then
    err "awk failed reading $3 for func $4."
    out="0	unknown"
  fi
  count="${out%%$'\t'*}"
  kind="${out#*$'\t'}"
  if [ "$count" != "1" ]; then
    err "$3 declares func $4 $count times (expected once), so the gate cannot tell which is on the chain."
    kind="missing"
  elif [ "$kind" != "async" ] && [ "$kind" != "async*" ]; then
    err "cannot read whether func $4 in $3 is async or async* (its return type after the parameter list)."
    kind="missing"
  fi
  printf -v "$1" '%s' "$kind"
}

# callers ROOT FILE PATTERN LABEL ALLOWED...: every match of PATTERN in FILE must sit in one of
# ALLOWED, and each of ALLOWED must hold at least one.
callers() {
  local root="$1" file="$2" pat="$3" label="$4"
  shift 4
  local list a ln fn found ok
  sites list "$root" "$file" "$pat"
  if [ -z "$list" ]; then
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
  done <<< "$list"
  for a in "$@"; do
    found=0
    while IFS=$'\t' read -r ln fn; do [ "$fn" = "$a" ] && found=1; done <<< "$list"
    [ "$found" -eq 1 ] || err "$file: '$a' no longer has a $label. The chain changed; update this gate and the depth constants together."
  done
}

# none ROOT FILE PATTERN LABEL [BLOCKS] [ONLY_IN...]: no match of PATTERN may sit in FILE (with
# ONLY_IN, in one of those functions).
none() {
  local root="$1" file="$2" pat="$3" label="$4" blocks="${5:-0}"
  shift 4
  [ "$#" -gt 0 ] && shift
  local list ln fn a hit
  sites list "$root" "$file" "$pat" "$blocks"
  [ -n "$list" ] || return 0
  while IFS=$'\t' read -r ln fn; do
    hit=1
    if [ "$#" -gt 0 ]; then
      hit=0
      for a in "$@"; do [ "$fn" = "$a" ] && hit=1; done
    fi
    [ "$hit" -eq 1 ] || continue
    err "$file:$ln: $label in '$fn'."
    echo "  That adds a local async level on a route to the sender's check, which" >&2
    echo "  Gateway.evmPaymentFloor does not count. Keep the chains as they are, or count the levels" >&2
    echo "  from the message and update the depth constants and this gate together." >&2
  done <<< "$list"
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

SENDER='executeTransferWithAuthorization[(]'
ASYNC_BLOCK='(^|[^A-Za-z0-9_])async *[{]'

run_checks() {
  local root="$1"
  FAIL=0

  # Who may call each function on the chains.
  callers "$root" "$GW" '(^|[^A-Za-z0-9_.])settleCore[(]' "call to settleCore" settle settleFrom settleToSplit
  callers "$root" "$GW" '[.]openSession[(]' "call to Sessions.openSession" openSession
  callers "$root" "$SS" '(^|[^A-Za-z0-9_.])openEvmSession[(]' "call to openEvmSession" openSession
  callers "$root" "$GW" "$SENDER" "call to the sender" settleCore
  callers "$root" "$SS" "$SENDER" "call to the sender" openEvmSession
  callers "$root" "$ES" 'Cycles[.]balance[(][)] *< *MIN_INBOUND_CYCLES' \
    "inbound-reserve check (Cycles.balance() < MIN_INBOUND_CYCLES)" executeTransferWithAuthorization

  # Calls that would put a level above a chain's entry or inside the sender.
  none "$root" "$GW" '(^|[^A-Za-z0-9_])(settle|settleFrom|settleToSplit)[(]' "call to a settle entry point"
  none "$root" "$GW" '(^|[^A-Za-z0-9_.])openSession[(]' "local call to openSession"
  none "$root" "$SS" '(^|[^A-Za-z0-9_.])openSession[(]' "local call to openSession"
  none "$root" "$ES" "$SENDER" "call to executeTransferWithAuthorization"
  local f
  for f in "$root"/src/ic402/*.mo; do
    case "${f#"$root"/}" in "$GW" | "$SS" | "$ES") continue ;; esac
    none "$root" "${f#"$root"/}" "$SENDER" "call to the sender's executeTransferWithAuthorization"
  done
  none "$root" "$GW" "$ASYNC_BLOCK" "async block" 1 settle settleFrom settleToSplit settleCore openSession
  none "$root" "$SS" "$ASYNC_BLOCK" "async block" 1 openSession openEvmSession
  none "$root" "$ES" "$ASYNC_BLOCK" "async block" 1 executeTransferWithAuthorization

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
  st_fail=0
  # plant NAME FILE SED-EXPRESSION: apply the edit to a fresh copy; it must change the file.
  plant() {
    copy
    sed -e "$3" "$ROOT/$2" > "$tmp/$2"
    if cmp -s "$ROOT/$2" "$tmp/$2"; then
      echo "SELF-TEST BROKEN: '$1' did not change $2; the edit no longer matches the source." >&2
      st_fail=1
      return 1
    fi
  }
  # mutate NAME FILE SED-EXPRESSION EXPECTED: the gate must fail, with EXPECTED in its message.
  mutate() {
    local out
    plant "$1" "$2" "$3" || return 0
    if out="$(run_checks "$tmp" 2>&1)"; then
      echo "SELF-TEST FAILED: the gate passed with '$1'." >&2
      st_fail=1
    elif ! grep -qF -- "$4" <<< "$out"; then
      echo "SELF-TEST FAILED: '$1' failed, but not with '$4':" >&2
      printf '%s\n' "$out" >&2
      st_fail=1
    else
      echo "OK: self-test — fails on: $1"
    fi
  }
  # harmless NAME FILE SED-EXPRESSION: an edit that keeps the depth; the gate must still pass.
  harmless() {
    local out
    plant "$1" "$2" "$3" || return 0
    if ! out="$(run_checks "$tmp" 2>&1)"; then
      echo "SELF-TEST FAILED: the gate failed on a harmless edit, '$1':" >&2
      printf '%s\n' "$out" >&2
      st_fail=1
    else
      echo "OK: self-test — passes: $1"
    fi
  }
  copy
  if ! run_checks "$tmp" >/dev/null 2>&1; then
    echo "SELF-TEST BROKEN: the gate fails on an unchanged copy of the source." >&2
    exit 1
  fi

  # Kinds and constants.
  mutate "settleCore made async (a third level)" "$GW" \
    '/func settleCore(/s/) : async\* Types.PaymentResult {/) : async Types.PaymentResult {/' \
    "SETTLE_RESERVE_DEPTH is 2"
  mutate "openEvmSession made async* (one level fewer)" "$SS" \
    '/func openEvmSession(/,/) : async {/s/) : async {/) : async* {/' \
    "SESSION_OPEN_RESERVE_DEPTH is 4"
  mutate "SETTLE_RESERVE_DEPTH changed without the code" "$GW" \
    's/public let SETTLE_RESERVE_DEPTH : Nat = 2;/public let SETTLE_RESERVE_DEPTH : Nat = 3;/' \
    "SETTLE_RESERVE_DEPTH is 3"
  mutate "SESSION_OPEN_RESERVE_DEPTH changed without the code" "$GW" \
    's/public let SESSION_OPEN_RESERVE_DEPTH : Nat = 4;/public let SESSION_OPEN_RESERVE_DEPTH : Nat = 3;/' \
    "SESSION_OPEN_RESERVE_DEPTH is 3"
  mutate "settleCore's return type no longer async or async*" "$GW" \
    '/func settleCore(/s/) : async\* Types.PaymentResult {/) : Types.PaymentResult {/' \
    "cannot read whether func settleCore"
  mutate "a second settleCore declared" "$GW" \
    's/^\( *\)func settleCore(/\1func settleCore(x : Nat) : async* () {};\
\1func settleCore(/' \
    "declares func settleCore 2 times"
  # Callers on the chains.
  mutate "the session open's sender call moved into a helper" "$SS" \
    's/^\( *\)await sender.executeTransferWithAuthorization(/\1func depositLeg() : async {\
\1  await sender.executeTransferWithAuthorization(/' \
    "in 'depositLeg'"
  mutate "the settle sender call wrapped in an anonymous func" "$GW" \
    's/^\( *\)await sender.executeTransferWithAuthorization(/\1await (func () : async {\
\1  await sender.executeTransferWithAuthorization(/' \
    "in '<anonymous func>'"
  mutate "an anonymous wrapper on the sender call's own line" "$SS" \
    's/await sender.executeTransferWithAuthorization(/await (func () : async R { await sender.executeTransferWithAuthorization(/' \
    "in '<anonymous func>'"
  mutate "a new entry point into settleCore" "$GW" \
    's/^\( *\)public func settle(signature/\1public func settleAgain(s : Types.PaymentSignature) : async Types.PaymentResult {\
\1  await* settleCore(s, null, false, null);\
\1};\
\1public func settle(signature/' \
    "in 'settleAgain'"
  mutate "a one-line entry point into settleCore" "$GW" \
    's/^\( *\)public func settle(signature/\1public func settleOnce(s : Types.PaymentSignature) : async Types.PaymentResult { await* settleCore(s, null, false, null) };\
\1public func settle(signature/' \
    "in 'settleOnce'"
  mutate "settleToSplit no longer through settleCore" "$GW" \
    's/await\* settleCore(signature, expectedAmount, false, ?split)/await* settleSplitCore(signature, expectedAmount, ?split)/' \
    "'settleToSplit' no longer has a call to settleCore"
  mutate "Gateway.openSession reaches Sessions through a helper" "$GW" \
    's/await sessionsMgr.openSession(/await openViaHelper(/' \
    "has no call to Sessions.openSession"
  mutate "openEvmSession called from a new Sessions helper" "$SS" \
    's/^\( *\)func openEvmSession(/\1func openEvmChecked(c : Principal) : async () {\
\1  ignore await openEvmSession(c, i, cfg, s);\
\1};\
\1func openEvmSession(/' \
    "call to openEvmSession in 'openEvmChecked'"
  mutate "the inbound-reserve check removed from the sender" "$ES" \
    '/Cycles.balance() < MIN_INBOUND_CYCLES/d' \
    "has no inbound-reserve check"
  # Calls that add a level elsewhere.
  mutate "settleFrom delegates to settle" "$GW" \
    's/^\( *\)try { await\* settleCore(signature, expectedAmount, not isEvmNetwork/\1if (isEvmNetwork(signature.network)) { return await settle(signature, expectedAmount) };\
\1try { await* settleCore(signature, expectedAmount, not isEvmNetwork/' \
    "call to a settle entry point in 'settleFrom'"
  mutate "a Gateway wrapper around openSession" "$GW" \
    's/^\( *\)public func openSession(/\1public func openOfferedSession(c : Principal, i : Types.SessionIntent, s : Types.PaymentSignature) : async () {\
\1  ignore await openSession(c, i, defaultConfig, s);\
\1};\
\1public func openSession(/' \
    "local call to openSession in 'openOfferedSession'"
  mutate "a Sessions wrapper around openSession" "$SS" \
    's/^\( *\)func openEvmSession(/\1func reopen(c : Principal) : async () {\
\1  ignore await openSession(c, i, cfg, s);\
\1};\
\1func openEvmSession(/' \
    "local call to openSession in 'reopen'"
  mutate "a wrapper around the sender inside EvmSender" "$ES" \
    's/^\( *\)public func executeTransferWithAuthorization(/\1public func executeSplitTransfer() : async () {\
\1  ignore await executeTransferWithAuthorization(0);\
\1};\
\1public func executeTransferWithAuthorization(/' \
    "in 'executeSplitTransfer'"
  mutate "another module calls the sender" "src/ic402/EvmEscrow.mo" \
    '1s/^/func stray() : async () { ignore await s.executeTransferWithAuthorization(0) }; /' \
    "call to the sender's executeTransferWithAuthorization in 'stray'"
  mutate "an async block around the settle sender call" "$GW" \
    's/await sender.executeTransferWithAuthorization(/await async { await sender.executeTransferWithAuthorization(/' \
    "async block in 'settleCore'"
  mutate "an async block around the session open's sender call" "$SS" \
    's/await sender.executeTransferWithAuthorization(/await async { await sender.executeTransferWithAuthorization(/' \
    "async block in 'openEvmSession'"
  mutate "an async block around the sender's reserve check" "$ES" \
    's/if (Cycles.balance() < MIN_INBOUND_CYCLES/await async { if (Cycles.balance() < MIN_INBOUND_CYCLES/' \
    "async block in 'executeTransferWithAuthorization'"
  # A harmless edit: a record-typed parameter must not be misread as the return type.
  harmless "a record-typed parameter on openEvmSession" "$SS" \
    's/^\( *\)func openEvmSession(/\1func openEvmSession(\
\1  chain : {\
\1    id : Nat;\
\1  },/'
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
