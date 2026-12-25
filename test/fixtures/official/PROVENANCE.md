# Official Candid interfaces (vendored, pinned)

These are byte-for-byte copies of the OFFICIAL Candid interfaces of the external
canisters ic402 calls. They are the ground truth for the candid-mirror drift gate
(`scripts/check-candid-mirrors.sh`), which proves — hermetically, offline — that the
repo's Motoko mirror types (`Types.LedgerActor` in `src/ic402/Types.mo`,
`EvmRpc.EvmRpcCanister` in `src/ic402/EvmRpc.mo`) stay decode-safe against them.
Do NOT hand-edit; refresh deliberately (see below) so every change is a reviewed diff.

## Files

| File | Source | Pinned at | sha256 |
| --- | --- | --- | --- |
| `ICRC-1.did` | [dfinity/ICRC-1](https://github.com/dfinity/ICRC-1) `standards/ICRC-1/ICRC-1.did` (normative standard) | `main` @ `f8c39bec71b1ac7f6cdb1a6c9844726efc58be38` (fetched 2026-07-10) | `bcefc2af41745128fb295a895cc63aa0f1931918472afca4007d5adce65734f4` |
| `ICRC-2.did` | [dfinity/ICRC-1](https://github.com/dfinity/ICRC-1) `standards/ICRC-2/ICRC-2.did` (normative standard) | `main` @ `1daa045ed4dc53ffd37fc45a3188220e4d0e5cd2`, the last commit to the file (fetched 2026-07-10; unchanged at `main` on 2026-12-24) | `f436b04176b81f7c86948a200a4474b5d8be45e0bed05005434a6085db4fa6a5` |
| `evm_rpc.did` | [dfinity/evm-rpc-canister](https://github.com/dfinity/evm-rpc-canister) `candid/evm_rpc.did` | release tag `evm_rpc-v2.9.0` (fetched 2026-12-24) | `ff64d5d3bb9225cf864157a5838924e82903df0226596458d71edc4fe2afe15b` |

## Why evm_rpc.did is pinned to the deployed release (not repo `main`)

ic402 talks to the deployed mainnet EVM-RPC canister `7hfb6-caaaa-aaaar-qadga-cai`, so
the deployed interface is the contract the mirrors must decode against. Tracking `main`
would gate against methods and types that do not exist on the wire yet.

- **`evm_rpc-v2.9.0`, the current pin.** Mainnet has run v2.9.0 since 2026-11-09. On
  2026-12-24 the canister's module hash, read from the public dashboard API, was
  `f78a511c02440ce698342fef144ca48128e41f4a887bb3b8ac41103a59fb81cd`: the sha256 of the
  release's `evm_rpc.wasm.gz`. The file vendored here is the release's `evm_rpc.did`
  asset, byte-identical to `candid/evm_rpc.did` at the tag. The live `candid:service`
  metadata was not fetched this time; the module-hash match stands in for it.
  Against v2.8.0 the interface adds one comment line and five types that no method uses
  (`GetLogsBatchArgs`, `BatchRequest`, `BatchResult`, `BatchItemResult`,
  `MultiBatchItemResult`). No method and no existing type changed, so the mirrors are
  untouched and the fixtures in `test/candid-mirrors.test.mo`, encoded against v2.8.0,
  stay valid.
- **`evm_rpc-v2.8.0`, the pin until 2026-12-24.** Its interface was sha256-identical
  (`11735568…`) to the deployed canister's `candid:service` metadata, fetched live on
  2026-07-10.

The `ICRC-2.did` row named commit `f8c39bec…` until 2026-12-24. That was wrong: at that commit
the file is an older draft (sha256 `18861460…`, no `spender_subaccount`). The vendored bytes were
always the current standard; only the recorded commit was off. `ICRC-1.did` is identical at both
commits.

The ICRC dids come from the normative standard (the interface every compliant ledger,
including the ICP ledger and the ICRC-1 ledger suite, must serve). The generation run
also cross-checked the mirrors against the `dfinity/ic` ledger-suite dids
(`rs/ledger_suite/icp/ledger.did`, `rs/ledger_suite/icrc1/ledger/ledger.did`) with
zero decode discrepancies.

## Refresh instructions

Refreshing is a deliberate, reviewed act — a drifted upstream interface may require
mirror-type changes in `src/ic402/` first (that is exactly what the gate exists to
catch). To refresh:

```bash
cd test/fixtures/official

# ICRC (normative standard; record the commit you pinned)
git ls-remote https://github.com/dfinity/ICRC-1 refs/heads/main   # note the SHA
curl -fsSL "https://raw.githubusercontent.com/dfinity/ICRC-1/<SHA>/standards/ICRC-1/ICRC-1.did" -o ICRC-1.did
curl -fsSL "https://raw.githubusercontent.com/dfinity/ICRC-1/<SHA>/standards/ICRC-2/ICRC-2.did" -o ICRC-2.did

# EVM-RPC: pin the release matching the DEPLOYED canister. Verify BEFORE bumping the pin,
# either by fetching the live candid:service metadata and comparing hashes:
#   dfx canister --network ic metadata 7hfb6-caaaa-aaaar-qadga-cai candid:service | shasum -a 256
# or by comparing the canister's module hash (the public dashboard API reports it) with
# the sha256 of the release's evm_rpc.wasm.gz. Release tags are named evm_rpc-vX.Y.Z.
curl -fsSL "https://raw.githubusercontent.com/dfinity/evm-rpc-canister/evm_rpc-v<X.Y.Z>/candid/evm_rpc.did" -o evm_rpc.did

shasum -a 256 *.did   # update the table above with new hashes + commit/tag + date
bash ../../../scripts/check-candid-mirrors.sh              # gate must still pass
bash ../../../scripts/check-candid-mirrors.sh --self-test  # gate must still discriminate
```

If the gate fails after a refresh, the official interface drifted in a way the mirrors
cannot decode — fix `src/ic402/Types.mo` / `src/ic402/EvmRpc.mo` (and their probes in
`test/candid-probes/`) before landing the refreshed fixtures.
