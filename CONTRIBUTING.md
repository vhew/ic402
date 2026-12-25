# Contributing to ic402

## Prerequisites

- [ICP SDK](https://internetcomputer.org/docs/building-apps/getting-started/install) — `icp` CLI for building and deploying canisters
- [mops](https://mops.one) — Motoko package manager (like npm for Motoko)
- [Node.js](https://nodejs.org/) >= 22.22.1
- [pnpm](https://pnpm.io/) >= 10 (it switches itself to the version `package.json` pins)
- [Foundry](https://book.getfoundry.sh/getting-started/installation) — for Solidity contract development (optional)

## Setup

```bash
git clone https://github.com/vhew/ic402.git && cd ic402
pnpm setup:local    # installs deps, starts local replica, deploys canisters, funds test accounts
```

This starts a local ICP replica, deploys the example canister and a local ckUSDC ledger, creates test identities, and funds them with ckUSDC.

## Build

```bash
mops test                 # Motoko unit tests
icp build                 # build the canister
pnpm build:client         # TypeScript client SDK
pnpm build:demo           # MCP server + demo client
pnpm demo                 # interactive demo (requires local replica)
```

## Project Layout

```
src/ic402/          Motoko library — the core package published to mops
example/            Example canister + interactive demo
  main.mo           Reference implementation (all features)
  client/           Interactive demo client
  evm-rpc-mock/     Scriptable EVM-RPC mock (hermetic EVM-outbound tests)
packages/client/    TypeScript SDK published to npm as @ic402/client
integrations/mcp/   MCP server for AI agent access
contracts/src/      IdentityRegistry.sol (ERC-8004 on Base)
test/               Motoko unit tests + TypeScript integration tests
scripts/            Dev tooling (setup, deployment, version bump)
```

## Making Changes

1. Create a branch from `master`
2. Make your changes
3. Run `mops test` — all Motoko tests must pass
4. Run `pnpm build:demo` — all TypeScript must compile
5. Run `icp build` — canister must build
6. If you changed Solidity: `cd contracts && forge test`
7. Test the demo if you changed anything user-facing: `pnpm demo`

## Code Style

- Motoko: no enforced formatter — follow existing patterns in `src/ic402/`
- TypeScript: `pnpm lint` (ESLint) and `pnpm format:check` (Prettier)
- Solidity: standard Foundry conventions

## Key Conventions

- **Mainnet values in source** — `example/main.mo` contains mainnet chain IDs, USDC addresses, and ledger principals. Deploy scripts patch these to testnet for local development. Do not commit testnet values to source.
- **Stable state** — every module with persistent state has `toStable()` / `loadStable()` methods. If you add state, add these methods.
- **No secrets in source** — private keys, PEM files, and `.env.development` are gitignored. Use `.env.example` as a template.

## Tests

| Type | Location | Run with |
|------|----------|----------|
| Motoko unit tests | `test/*.test.mo` | `mops test` |
| TypeScript integration | `test/integration.test.ts` | `pnpm test:integration` (needs local replica) |
| EVM-outbound (hermetic) | `test/evm-outbound.test.ts` | `bash scripts/setup-evm-outbound.sh` then `IC402_REQUIRE_EVM_OUTBOUND=1 pnpm exec vitest run test/evm-outbound.test.ts` |
| Solidity | `contracts/test/*.t.sol` | `cd contracts && forge test` |

## Pull Requests

- Keep PRs focused — one concern per PR
- Update tests if you change behavior
- If you change the Motoko library API, update `packages/client/src/types.ts` to match
- If you change the example canister's Candid interface, run `bash scripts/gen-did.sh`

## Releasing

ic402 has two version numbers — the package version and the library's `STABLE_SCHEMA_VERSION`. The
full runbook (bump, the stable-schema gate, tag, publish to mops + npm) is in
[`RELEASING.md`](RELEASING.md); how consumers handle an ic402 bump is in
[`docs/upgrade-safety.md`](docs/upgrade-safety.md).

## ICP Concepts for Non-ICP Developers

| Term | What it means |
|------|---------------|
| **Canister** | A smart contract on ICP. Runs WebAssembly, has persistent memory, serves HTTP. |
| **ICRC-2** | ICP's token standard with approve/transferFrom (like ERC-20 approve). |
| **tECDSA** | Threshold ECDSA — the canister derives a native secp256k1 key without holding a private key. Used to get an EVM address. |
| **HTTPS outcall** | Canisters can make outbound HTTP requests to external APIs (like EVM RPC nodes). |
| **Stable memory** | Persistent storage that survives canister upgrades. |
| **HTTP gateway** | ICP infrastructure that routes HTTP requests to canisters. Enables `https://<id>.icp0.io`. |
| **mops** | Motoko package manager. `mops add ic402` is like `npm install`. |
| **Candid** | ICP's interface description language (like ABI for Ethereum). `.did` files define the canister API. |

## Rollback Procedure

ICP canisters support in-place upgrades with stable memory preservation. If a deployment introduces a regression, run each step as the canister's controller, named with `--identity`. icp's default identity is machine-wide, so another project on the same machine may have changed it.

1. **Check canister status:** `icp canister status example -e ic --identity <controller>`
2. **Check how far back you may go:** the example's own stable variables changed in 2.26.0, so an
   upgrade from 2.26.0 or later to an earlier tag is refused (the canister keeps running the newer
   build, with its state). [`docs/upgrade-safety.md`](docs/upgrade-safety.md), "Going back to an earlier
   release", lists what an earlier release would get wrong. When neither fits, fix forward.
3. **Redeploy the previous version:**
   ```bash
   git checkout <previous-tag>
   pnpm install && icp build
   icp canister install example --mode upgrade -e ic --identity <controller>
   ```
   **Compiler.** If the deployed module was built with moc 2.2.1 or later (the pin in `mops.toml`
   after 2.30.0) and `<previous-tag>` pins moc 2.2.0 or earlier, build the old source with the
   compiler the deployed module was built with before `icp build`, for example
   `mops toolchain use moc 2.3.1` in the checkout (do not commit it). A build from moc 2.2.0 or
   earlier is refused with `Memory-incompatible program upgrade` (caffeinelabs/motoko#6452). A
   refused upgrade leaves the canister on the newer module with its state intact; it is not the
   stuck case of step 5.

   icp 1.9.0 and later compare the Candid interface you are installing with the deployed one, and
   stop for confirmation when the change is breaking. A rollback usually is breaking, because it
   removes the methods the newer release added. Read the reported changes, then confirm, or re-run
   with `--yes`, which skips that check.
4. **Verify:** call `getAgentCard()` or hit the HTTP endpoint to confirm rollback.
5. **If the canister is stuck (trap loop):** use the recovery controller to reinstall:
   ```bash
   icp canister install example --mode reinstall -e ic --identity <recovery-controller>  # WARNING: clears stable memory
   ```
   This forgets every open session, deposit and owed refund, so list them first. Do not restore an older
   snapshot instead: the canister would pay again what it has already paid. See
   [`docs/upgrade-safety.md`](docs/upgrade-safety.md), "Never bring back old state once anything was
   paid out".

**Stable state compatibility:** all stateful modules (`Gateway`, `Sessions`, `Policy`, `ContentStore`, `Identity`, `EvmEscrow`) use `toStable()`/`loadStable()`. Upgrades preserve state automatically. If a new version changes the stable state schema, document it as a breaking change in `CHANGELOG.md` and provide migration steps.

## Production Monitoring

After deploying to mainnet, monitor:

| What | How | Frequency |
|------|-----|-----------|
| Canister status & cycles | `icp canister status example -e ic --identity <controller>` | Daily |
| HTTP endpoint health | `curl -s -o /dev/null -w '%{http_code}' https://<id>.raw.icp0.io/` | Every 5 min |
| Cycles burn rate | Compare cycles balance over 24h | Daily |
| EVM address derived | Call `getEvmRecipient()` — should return non-null | After deploy |
| Session cleanup | Check canister logs for `closeExpiredSessions` activity | Weekly |

**Cycle top-up:** `icp canister top-up example --amount 1t -e ic --identity <identity-holding-the-cycles>` (the cycles come from that identity's account)

**Alerting:** configure a cron job or external monitor to check the HTTP endpoint and cycles balance. If cycles drop below 1T, top up immediately to prevent canister freeze.

## License

By contributing, you agree that your contributions will be licensed under the [Apache 2.0](LICENSE) license.
