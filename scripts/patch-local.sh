#!/bin/bash
# =============================================================================
# patch-local.sh — Patch example/main.mo for local development
#
# Shared by: scripts/setup.sh and deploy/deploy.sh
# Source this file, then call patch_for_local / restore_source.
#
# Identity: its icp calls pass --identity="$IC402_LOCAL_IDENTITY" when the sourcing script sets it
# (setup.sh and setup-evm-outbound.sh do), because icp's default identity is machine-wide. When it
# is unset (deploy/deploy.sh), they run as before, as the default identity. The flag is one word
# (`--identity=VALUE`) so the expansion gives one argument under zsh too, which does not split it.
#
# What it patches:
#   - ckUSDC ledger principal (mainnet → local)
#   - EVM chain IDs (mainnet → testnet)
#   - USDC contract addresses (mainnet → testnet)
#   - EIP-712 token names (where testnet differs)
#   - EVM recipient address (placeholder → tECDSA-derived)
#   - EVM RPC canister principal (null → local canister ID)
#
# Run (not sourced) with --self-test, it checks what happens to a backup that a killed run left.
# =============================================================================

MAINNET_LEDGER="xevnm-gaaaa-aaaar-qafnq-cai"
EVM_PLACEHOLDER="0x0000000000000000000000000000000000000000"

# Mainnet markers that MUST be present in a pristine example/main.mo.
# Used to prove a file is unpatched before we trust it as a backup source,
# and to prove a restore actually brought back the mainnet source.
# The ledger is the first thing patch_for_local rewrites, so a run killed at any point shows here.
MAINNET_MARKERS=("$MAINNET_LEDGER" 'chainId = 8453;' '"key_1"')

# True if <file> holds every given marker.
has_markers() {
  local file="$1" marker
  shift
  for marker in "$@"; do grep -qF -- "$marker" "$file" 2>/dev/null || return 1; done
}

# Deal with <file>.local-bak if a killed run left one; the arguments after <file> are the markers of
# the unpatched file. Still patched: the backup is the good copy, so it goes back. Unpatched: the
# file was recovered some other way since (git checkout), and may be newer than the backup, which
# is ignored by git and would silently revert it. So the file stays and the backup goes.
recover_backup() {
  local file="$1"
  shift
  [ -f "$file.local-bak" ] || return 0
  if has_markers "$file" "$@"; then
    echo "  A killed run left $file.local-bak, but $file is unpatched — deleting the old backup."
    rm -f "$file.local-bak"
  else
    echo "  A killed run left $file patched — restoring it from $file.local-bak."
    mv "$file.local-bak" "$file"
  fi
}

assert_mainnet_markers() {
  local file="$1" context="$2"
  if ! has_markers "$file" "${MAINNET_MARKERS[@]}"; then
    echo "  ERROR: $file is missing expected MAINNET markers ($context)." >&2
    echo "         Expected all of these to be present: ${MAINNET_MARKERS[*]}" >&2
    echo "         The file appears to be testnet-patched or corrupt — refusing to proceed." >&2
    return 1
  fi
  return 0
}

# Backup source before patching.
# Guards against poisoning the backup with testnet-patched content:
#   1. If a backup already exists, a prior run did not restore cleanly: see recover_backup.
#   2. Only treat example/main.mo as a valid backup source if it still contains
#      the MAINNET markers. If not, abort loudly instead of capturing garbage.
backup_source() {
  recover_backup example/main.mo "${MAINNET_MARKERS[@]}"
  if ! assert_mainnet_markers example/main.mo "pre-backup pristine check"; then
    echo "  Aborting: refusing to back up testnet-patched content as the pristine source." >&2
    exit 1
  fi
  cp example/main.mo example/main.mo.local-bak
}

# Restore source after deploy.
# After restoring, assert the mainnet markers are back so a botched restore
# (e.g. a half-written backup) can never silently leave a testnet-patched
# example/main.mo in the working tree.
restore_source() {
  if [ -f example/main.mo.local-bak ]; then
    mv example/main.mo.local-bak example/main.mo
  fi
  if ! assert_mainnet_markers example/main.mo "post-restore verification"; then
    echo "  CRITICAL: restore did not produce a pristine mainnet example/main.mo." >&2
    echo "            Do NOT commit. Recover example/main.mo from git before continuing." >&2
    exit 1
  fi
}

# Register cleanup trap — call after sourcing to auto-restore on interrupt
register_patch_trap() {
  trap 'restore_source' EXIT INT TERM
}

# Verify a mainnet pattern was replaced (no longer present in the file).
# S20: HARD-FAIL (return 1) rather than warn — under `set -euo pipefail` this aborts the
# deploy. Previously this only printed a warning that scrolled past the (heavily
# output-suppressed) setup, so a failed ckUSDC/EVM-recipient patch silently shipped a
# LOCAL build still wired to MAINNET values.
assert_patched() {
  local file="$1" pattern="$2" label="$3"
  if grep -q "$pattern" "$file" 2>/dev/null; then
    echo "  ERROR: '$label' mainnet pattern still present after patch — refusing to build a local deployment with mainnet values." >&2
    return 1
  fi
  return 0
}

# Portable in-place sed. BSD/macOS needs `sedi` while GNU/Linux needs `sed -i` (no arg) — the
# same invocation can't satisfy both, and on Linux `sedi 's/x/y/' f` mis-reads the script as a
# filename ("can't read s/...: No such file"). Route every in-place edit through a temp file so it
# works on both and leaves no stray .bak. Usage mirrors sed: sedi [exprs/options...] <file> (last).
sedi() {
  # Collect every arg except the LAST (the target file) without array-index math, so it behaves
  # identically under bash and zsh. After the loop, $1 is the file.
  local exprs=() tmp
  while [ "$#" -gt 1 ]; do exprs+=("$1"); shift; done
  tmp="$(mktemp)"
  sed "${exprs[@]}" "$1" >"$tmp" && mv "$tmp" "$1"
}

# Patch ckUSDC ledger principal
patch_ledger() {
  local ckusdc_id="${1:-}"
  if [ -n "$ckusdc_id" ] && [ "$ckusdc_id" != "$MAINNET_LEDGER" ] && [ "$ckusdc_id" != "unknown" ]; then
    sedi "s/$MAINNET_LEDGER/$ckusdc_id/g" example/main.mo
    assert_patched example/main.mo "$MAINNET_LEDGER" "ckUSDC ledger"
    echo "  Patched ckUSDC ledger: $ckusdc_id"
  fi
}

# Patch mainnet EVM chain IDs + USDC addresses to testnet
patch_evm_testnet() {
  echo "  Patching EVM chains: mainnet → testnet..."
  sedi \
    -e 's/chainId = 8453;/chainId = 84532;/g' \
    -e 's/8453,           \/\/ Base (mainnet)/84532,          \/\/ Base Sepolia/g' \
    -e 's/chainId = 1;/chainId = 11155111;/g' \
    -e 's/chainId = 43114/chainId = 43113/g' \
    -e 's/chainId = 10;/chainId = 11155420;/g' \
    -e 's/chainId = 42161/chainId = 421614/g' \
    -e 's/0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913/0x036CbD53842c5426634e7929541eC2318f3dCF7e/g' \
    -e 's/0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48/0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238/g' \
    -e 's/0xB97EF9Ef8734C71904D8002F8b6Bc66Dd9c48a6E/0x5425890298aed601595a70AB815c96711a31Bc65/g' \
    -e 's/0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85/0x5fd84259d66Cd46123540766Be93DFE6D43130D7/g' \
    -e 's/0xaf88d065e77c8cC2239327C5EDb3A432268e5831/0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d/g' \
    example/main.mo

  if grep -q 'chainId = 8453;' example/main.mo; then
    echo "  WARNING: Base mainnet chainId still present — patch may have failed"
  fi

  # Patch EIP-712 token names where testnet differs from mainnet.
  # Base, Optimism and Ethereum Sepolia USDC use name="USDC" instead of "USD Coin"
  # (test/usdc-domain.test.ts holds the result to each contract's DOMAIN_SEPARATOR()).
  echo "  Patching EIP-712 token names for testnet..."
  sedi \
    -e '/0x036CbD53842c5426634e7929541eC2318f3dCF7e/s/name = null/name = ?"USDC"/' \
    -e '/0x5fd84259d66Cd46123540766Be93DFE6D43130D7/s/name = null/name = ?"USDC"/' \
    -e '/0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238/s/name = null/name = ?"USDC"/' \
    example/main.mo
}

# Patch EVM RPC canister principal for local dev
patch_evm_rpc() {
  local evm_rpc_id="${1:-}"
  if [ -z "$evm_rpc_id" ]; then
    local attempts=0
    while [ $attempts -lt 5 ]; do
      evm_rpc_id=$(icp canister status evm_rpc -e local ${IC402_LOCAL_IDENTITY:+--identity="$IC402_LOCAL_IDENTITY"} --id-only 2>/dev/null || echo "")
      if [ -n "$evm_rpc_id" ]; then break; fi
      attempts=$((attempts + 1))
      echo "  Waiting for EVM RPC canister... (attempt $attempts/5)"
      sleep 1
    done
  fi
  if [ -n "$evm_rpc_id" ]; then
    sedi "s/evmRpcCanister = null/evmRpcCanister = ?\"$evm_rpc_id\"/g" example/main.mo
    assert_patched example/main.mo "evmRpcCanister = null" "EVM RPC canister"
    echo "  EVM RPC canister: $evm_rpc_id"
  else
    echo "  WARNING: EVM RPC canister not found — skipping patch"
  fi
}

# Derive tECDSA EVM address and patch recipient
patch_evm_recipient() {
  EVM_ADDR=""
  local raw_output canister_addr
  # Ask the canister for its own address: it derives it from its tECDSA key the way it signs
  # (EvmAddress.fromCompressedPublicKey). This used to run the compressed key through viem's
  # publicKeyToAddress, which expects an uncompressed key: it returned a wrong address, and from
  # viem 2.57.20 it throws. The failure was swallowed, so the recipients silently stayed at the
  # placeholder. A failure here now stops the setup.
  # stderr is left alone so that icp's own error shows above the ERROR line below. Only stdout
  # is captured, so a 0x string in an error message cannot be taken for the address.
  raw_output=$(icp canister call example getEvmAddress '()' -e local ${IC402_LOCAL_IDENTITY:+--identity="$IC402_LOCAL_IDENTITY"} || echo "")
  canister_addr=$(echo "$raw_output" | grep -oE '0x[0-9a-fA-F]{40}' | head -1 || true)

  if [ -z "$canister_addr" ] || [ "$canister_addr" = "$EVM_PLACEHOLDER" ]; then
    echo "  ERROR: the example canister did not return its EVM address (getEvmAddress said: ${raw_output:-nothing})" >&2
    return 1
  fi

  # EIP-55 checksum form, as wallets show it. Cosmetic: fall back to the canister's lowercase form.
  EVM_ADDR=$(pnpm exec tsx -e "
    import { getAddress } from 'viem';
    console.log(getAddress('$canister_addr'));
  " 2>/dev/null || echo "")
  if [[ ! "$EVM_ADDR" =~ ^0x[0-9a-fA-F]{40}$ ]]; then EVM_ADDR="$canister_addr"; fi

  sedi "s/$EVM_PLACEHOLDER/$EVM_ADDR/g" example/main.mo
  assert_patched example/main.mo "$EVM_PLACEHOLDER" "EVM recipient"
  echo "  EVM recipient: $EVM_ADDR"
}

# Patch tECDSA key name: mainnet "key_1" → local "dfx_test_key"
patch_ecdsa_key() {
  sedi 's/"key_1"/"dfx_test_key"/g' example/main.mo
  echo "  Patched tECDSA key: dfx_test_key"
}

# Full local patching sequence
patch_for_local() {
  local ckusdc_id="${1:-}"
  backup_source
  patch_ledger "$ckusdc_id"
  patch_evm_testnet
  patch_ecdsa_key
  patch_evm_rpc
}

if [ "${BASH_SOURCE[0]:-}" = "$0" ] && [ "${1:-}" = "--self-test" ]; then
  set -euo pipefail
  MAIN="$(cd "$(dirname "$0")/.." && pwd)/example/main.mo"
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  mkdir -p "$TMP/example"
  cd "$TMP"
  F=example/main.mo
  # expect <name> <first line main.mo must have>: afterwards the backup is a copy of main.mo.
  expect() {
    if [ "$(head -1 "$F")" != "$2" ] || ! cmp -s "$F" "$F.local-bak"; then
      echo "SELF-TEST FAILED: $1: main.mo starts '$(head -1 "$F")', wanted '$2'" >&2
      exit 1
    fi
    echo "  ok   $1"
  }
  version() { { echo "// $1"; cat "$MAIN"; } }
  version new > "$F"
  backup_source >/dev/null; expect "no backup" "// new"
  version old > "$F.local-bak"
  backup_source >/dev/null; expect "an old backup beside an unpatched file is dropped" "// new"
  version old > "$F.local-bak"; patch_ledger aaaaa-aa >/dev/null
  backup_source >/dev/null; expect "killed after the first patch: restored" "// old"
  patch_evm_testnet >/dev/null
  backup_source >/dev/null; expect "killed after a later patch: restored" "// old"
  rm "$F.local-bak"; patch_evm_testnet >/dev/null
  if (backup_source) >/dev/null 2>&1; then
    echo "SELF-TEST FAILED: a patched file without a backup was backed up as pristine" >&2; exit 1
  fi
  echo "  ok   patched and no backup: refused"
  echo "self-test passed"
fi
