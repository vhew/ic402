#!/bin/bash
# =============================================================================
# probe-evm-rpc-providers.sh — ask every provider in EvmRpc.rpcServices for its chain id
#
# The custom provider lists in src/ic402/EvmRpc.mo are static, compiled into every consumer, and
# contacted by no test or CI job, so a dead provider is otherwise found in production. Run this
# before a release (RELEASING.md, pre-release checklist).
#
# Reads the URLs from the source, so there is no second list to keep in step. Exit 0 when every
# provider answers with the chain id of its list, 1 otherwise. Needs the network, which is why it
# is not a CI job: a third party's outage must not turn a pull request red.
#
# Covers the #Custom lists only. The other mainnets use the EVM RPC canister's own default
# providers, which this script cannot see.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

SRC="src/ic402/EvmRpc.mo"
PAIRS="$(awk '
  /chainId = [0-9]+ : Nat64/ { match($0, /[0-9]+/); id = substr($0, RSTART, RLENGTH) }
  /url = "https:/           { match($0, /https:[^"]+/); print id, substr($0, RSTART, RLENGTH) }
' "$SRC")"

if [ -z "$PAIRS" ]; then
  echo "ERROR: found no provider URLs in $SRC; has the table moved?" >&2
  exit 1
fi

failed=0
count=0
while read -r id url; do
  count=$((count + 1))
  want="$(printf '0x%x' "$id")"
  body="$(curl -sS -m 15 -X POST -H 'content-type: application/json' \
    --data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' "$url" 2>&1 || true)"
  got="$(printf '%s' "$body" | grep -oE '"result" *: *"0x[0-9a-fA-F]+"' | grep -oE '0x[0-9a-fA-F]+' | head -1 || true)"
  if [ "$got" = "$want" ]; then
    echo "ok    $id  $url"
  else
    failed=$((failed + 1))
    echo "FAIL  $id  $url: wanted $want, got ${got:-$(printf '%s' "$body" | tr -d '\n' | cut -c1-80)}"
  fi
done <<< "$PAIRS"

if [ "$failed" -gt 0 ]; then
  echo "$failed of $count provider(s) did not answer correctly." >&2
  exit 1
fi
echo "all $count providers answered with their chain id."
