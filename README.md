# ic402

Motoko payment and service marketplace library for ICP canisters. [x402](https://www.x402.org/) charges, streaming sessions, encrypted content, paid services with a coordinator pattern, multi-token EVM settlement across 5 chains, and ERC-8004 agent identity on Base.

## Three modes

1. **Content** — Upload encrypted blobs, gate with x402, deliver on payment
2. **Charges** — Synchronous paid API calls (HTTP 402 → pay → 200)
3. **Services** — Async coordinator: canister escrows funds, operator computes off-chain, canister verifies and settles

## Quick start

```bash
mops add ic402
```

```motoko
import Ic402 "mo:ic402/ic402/lib";
import Principal "mo:base/Principal";

persistent actor MyService {
  transient let gate = Ic402.Gateway(
    {
      recipient = { owner = Principal.fromActor(MyService); subaccount = null };
      tokens = [{
        ledger = Principal.fromText("xevnm-gaaaa-aaaar-qafnq-cai"); // ckUSDC
        symbol = "ckUSDC"; decimals = 6;
      }];
      evmChains = [];
      evmRpcCanister = null;
      ecdsaKeyName = null;
      nonceExpirySeconds = null;
    },
    Principal.fromActor(MyService),
  );

  // Charge for a service call
  public shared(msg) func search(searchQuery : Text, sig : ?Ic402.PaymentSignature) : async {
    #paymentRequired : [Ic402.PaymentRequirement];
    #ok : Text;
    #error : Text;
  } {
    switch (sig) {
      case (null) { #paymentRequired(gate.requireAll(1_000)) };
      case (?s) {
        switch (await gate.settleFrom(msg.caller, s, ?1_000)) { // the caller must be the payer (ICP)
          case (#ok(_)) { #ok("Results for: " # searchQuery) };
          // Funds may have moved. Never answer this with a fresh 402: a new nonce invites a second
          // payment. @ic402/client reads "do NOT retry payment" as "do not pay again".
          case (#settlementPending(r)) { #error("Settlement pending — do NOT retry payment with a new nonce: " # r) };
          case (_) { #paymentRequired(gate.requireAll(1_000)) };
        };
      };
    };
  };

  var stableGateway : ?Ic402.StableGatewayState = null;
  var stableRefundOwed : [Ic402.RefundOwed] = []; // owed refunds, kept outside the gateway snapshot (required since 2.22.0)
  do {
    switch (stableGateway) { case (?d) { gate.loadStable(d) }; case (null) {} };
    gate.loadRefundOwed(stableRefundOwed);
  };
  system func preupgrade() { stableGateway := ?gate.toStable(); stableRefundOwed := gate.refundOwedToStable() };
  system func postupgrade() { stableGateway := null; stableRefundOwed := [] };
  gate.startTimers<system>();
};
```

See [`example/main.mo`](example/main.mo) for the full working example with all features.

## Architecture

```
┌─────────────────────────────────────────────────────────┐
│                      Your Canister                       │
│                                                          │
│  ┌──────────┐  ┌──────────┐  ┌────────────────────┐    │
│  │  Charge  │  │ Session  │  │  Service Registry  │    │
│  │  (x402)  │  │ (Escrow +│  │  (Jobs, Verify,    │    │
│  │          │  │ Vouchers)│  │   Settle)           │    │
│  └────┬─────┘  └────┬─────┘  └────────┬───────────┘    │
│       │              │                 │                 │
│  ┌────▼──────────────▼─────────────────▼─────────────┐  │
│  │             Settlement (dual-chain)               │  │
│  │  ICP:  ICRC-2 transfer_from                       │  │
│  │  EVM:  EVM RPC canister → getTransactionReceipt   │  │
│  └───────────────────────────────────────────────────┘  │
│                                                          │
│  ┌ ─ ─ ─ ─ ─ ─ ─ ─ ┐  ┌ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ┐  │
│  │ContentStore (opt)│  │EvmSigner + Identity (opt)│  │
│  │Encrypted storage │  │Remote signing + ERC-8004 │  │
│  └ ─ ─ ─ ─ ─ ─ ─ ─ ┘  └ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ┘  │
└─────────────────────────────────────────────────────────┘
```

### Payment flows

**x402 charge over HTTP:**
```
Client → GET /content/x → 402 (EVM payment options; ICP too if setIcpOverHttp is on)
Client → pay USDC (any chain)
Client → GET + X-PAYMENT header → 200 + content
```

**Streaming sessions:** deposit once → stream Ed25519 vouchers × N → close (settle + refund). A fixed few on-chain transactions (deposit, settle, refund), however many calls the deposit covers.

**Paid services (coordinator):**
```
Buyer ──[pay]──> Canister ──[assign]──> Your Client
                    │                      │
                    │ escrow                │ compute off-chain
                    │                      │
                 [verify] <──[result+proof]─┘
                    │
              [settle payment]
              [refund remainder to buyer]
```

### EVM: remote signing

For outbound EVM operations (paying external x402 APIs, transfers, agent registration), the canister signs with tECDSA and the client handles RPC. This eliminates EVM RPC calls from the canister, reducing cycles 40-85%.

```
Client probes URL → canister signs → client retries with payment header
Client provides nonce+gas → canister signs tx → client broadcasts
```

## Features

| Feature | Description |
|---------|-------------|
| **x402 charges** | Standard HTTP 402, works with any x402 client |
| **Streaming sessions** | Escrow + Ed25519 vouchers: a fixed few on-chain transactions (deposit, settle, refund), however many calls the deposit covers |
| **Paid services** | Coordinator pattern: escrow, assign, verify (ZK/hash/buyer), settle |
| **Cross-rail settlement** | Marketplace jobs and streaming sessions settle/refund on their native rail — ICP from the pool, or on-chain to the EVM payout address (confirmed broadcast) |
| **EIP-712 signing** | Generic typed data signing — DEX agent wallets, permits, any EIP-712 protocol |
| **5 EVM chains** | Base, Ethereum, Avalanche, Optimism, Arbitrum — multiple tokens per chain, settlement keyed to the paid asset |
| **Remote signing** | Canister signs, client broadcasts — no EVM RPC dependency for outbound |
| **Encrypted content** | ChaCha20-Poly1305 at rest, 3 delivery patterns |
| **ZK verification** | Groth16/BN254 via reference Rust canister (~$0.005, 100-1000x cheaper than Ethereum) |
| **Policy engine** | Per-caller limits, rate limiting, session caps, daily budgets |
| **Agent discovery** | ERC-8004 on Base for cross-chain service registration |

## Why ICP

An ICP canister replaces the HTTP server, the wallet, the escrow, and the payment processor. ic402 makes this a one-line import.

- **HTTPS outcalls** — verify EVM payments directly, no oracle or bridge
- **tECDSA** — native EVM address, remote signing for outbound operations
- **HTTP serving** — canister IS the server, standard x402 responses
- **Persistent state** — escrow, jobs, encrypted content survive upgrades
- **Coordinator model** — the canister IS the smart contract, no external escrow needed

## Costs

Costs are bimodal — everything is cheap except signing **and** broadcasting an EVM transaction.

| Operation | Net cost |
|-----------|----------|
| x402 verify / 402 / content delivery | trivial (query, no outcall) |
| ICP settle (ICRC‑2) | ~10–500M cycles (≈ <$0.001) |
| Session voucher | ~8M cycles when the call is made as the session key (SDK/MCP ≥ 2.17.0); ~420M on the legacy signed‑voucher path (≈ $0.0006, the in‑canister Ed25519 check); no outcall, no gas |
| EVM settle (sign + broadcast + confirm) | **~17B cycles** local / ~40–80B mainnet est. (≈ $0.02–0.10) + EVM gas |

Per‑call EVM settle is **underwater below ~$0.05–0.10** — use the ICP rail or sessions for micropayments. Measured numbers, the cycle buffer to hold, and rail‑selection guidance: **[docs/costs-and-rails.md](docs/costs-and-rails.md)**.

## Security

The money paths are sound — recipient binding, exact `value == amount`, single‑use nonces, confirm‑before‑deliver. But three things you must know before deploying with real funds:

- **The library is not secure‑by‑default.** Five checks (policy‑mutation auth, roster redaction, cross‑resource underpayment, content gating, the per‑call session price) live only in [`example/main.mo`](example/main.mo) — copy them or inherit a price‑bypass / roster‑leak / content‑leak.
- **ICP payments over HTTP are off by default.** HTTP requests have no authenticated caller, so `settle` refuses the ICP rail unless you call `setIcpOverHttp(true)`; with it on, anyone can spend any ICRC‑2 approval given to your canister by naming the approver. ICP payers use your Candid methods (`settleFrom`).
- **One trust root.** Every admin/signer/recovery power is `Principal.isController`, so a single stolen controller key = total EVM drain + arbitrary signing.

Read **[docs/security-model.md](docs/security-model.md)** (integration checklist + key‑custody guidance) before going to mainnet.

## Demo

```bash
git clone https://github.com/vhew/ic402.git && cd ic402
pnpm setup:local    # install, start replica, deploy, fund
pnpm demo           # interactive walkthrough (10 steps)
```

<details>
<summary>Demo steps</summary>

1. **Configure** — connect, derive tECDSA EVM address
2. **ADD Encrypted Content** — upload, encrypt at rest
3. **SELL Content over x402** — hit paywall, pay with ICP or EVM, receive content
4. **DELETE Content** — lifecycle management
5. **SELL Services over x402** — register service, buyer pays, your client computes, canister verifies (ZK/auto), settles
6. **BUY over x402** — canister signs, client pays external API (GoldRush)
7. **Streaming Micropayments** — sessions: a fixed few on-chain transactions for many calls
8. **Agent Identity** — ERC-8004 on Base
9. **EIP-712 Delegate Signing** — generic typed data signing for DEX agent wallets (Hyperliquid, Vertex, Aevo)
10. **Policy + Summary** — dual-sided spending limits

</details>

## Testing

| Command | Covers |
|---------|--------|
| `mops test` | Motoko unit suites (50, one per `test/*.test.mo`: gateway, sessions, escrow, serviceregistry, the EVM rail, nonce, policy, grant, contentstore, httphandler, utils, and the per-release guard suites) |
| `pnpm test:client` | TypeScript client SDK (`@ic402/client`, vitest) |
| `pnpm exec vitest run` | Root vitest — the MCP server, its guards and SSRF/security units (source-imported; needs `pnpm build:client`), plus the integration suite |
| `pnpm test:integration` | Replica-backed end-to-end (needs `pnpm setup:local`) |
| `bash scripts/setup-evm-outbound.sh` then `IC402_REQUIRE_EVM_OUTBOUND=1 pnpm exec vitest run test/evm-outbound.test.ts` | Hermetic EVM-outbound rail (sign → broadcast → confirm/park) against a scriptable EVM-RPC mock — no funded testnet |

The replica-backed suites return early (green) when their fixture isn't reachable. CI enforces them in dedicated jobs: `test-integration` runs with `IC402_REQUIRE_REPLICA=1`, and `test-evm-outbound` deploys the EVM-RPC mock and runs with `IC402_REQUIRE_EVM_OUTBOUND=1`, so a missing fixture is a hard failure rather than a silent skip.

## API Reference

### Gateway

| Method | Description |
|--------|-------------|
| `requireAll(amount)` | Generate ICP + all EVM payment requirements |
| `requireForHttp(amount)` / `describeForHttp(amount)` | `requireAll` / `describeAll` for an HTTP 402 or discovery listing: the ICP entry only while `setIcpOverHttp` is on |
| `settle(signature, expectedAmount?)` | Settle via ICRC-2 (ICP) or HTTPS outcall (EVM); `expectedAmount` binds the on-chain amount: pass your own price, never an amount from the request (an EVM payment is broadcast at the canister's gas cost). Candid endpoints: use `settleFrom(msg.caller, …)`, which refuses an ICP payment the caller does not make. 2.31.0: an EVM payment that already settled answers `#settlementPending` "already broadcast by this canister in tx … and settled there": final, no second receipt, deliver nothing (`EvmSender.alreadySettledTx` reads the tx, and is null for one still pending) |
| `verifyPayment(signature, expectedAmount, payTo, asset)` | Off-chain x402 verify verdict (`{isValid, invalidReason?, payer?}`) — no nonce, no broadcast, EVM only. For `settle` only: a `payTo` other than the canister's own derived EVM address is refused, a referral split included (use `precheckEvmPayment` with the split, then `settleToSplit`). **Trusted caller only:** see [x402 facilitator](#x402-facilitator-library-functions) |
| `precheckEvmPayment(signature, expectedAmount, split)` | 2.26.0: the cheap checks `settle` makes before the signature (no signature, no rate token), as a pure `#ok` / `#err(reason)` — fits `system func inspect`, to drop malformed EVM payments before they execute (`settle` checks everything again) |
| `offerSession(intent)` | Create session offer |
| `openSession(...)` | Deposit escrow, create session. 2.31.0: refuses the anonymous principal as the payer; on EVM the intent's `recipient` must be the canister's own address (`evmSessionParams` returns it) |
| `consumeVoucherFromAtLeast(msg.caller, voucher, minDelta)` | `consumeVoucherFrom` with the per‑call price enforced: a voucher raising `cumulativeAmount` by less than `minDelta` is refused (`#policyDenied`) and consumes nothing |
| `consumeVoucher(voucher)` | Verify + consume session voucher (deprecated: prefer `consumeVoucherFrom(msg.caller, voucher)`; refuses every voucher once `setSignedVoucherFallback(false)`) |
| `closeSession(caller, id)` | Settle consumed, refund remainder |
| `setPolicy(caller?, policy)` | Set spending policy. It is **kept across upgrades**: a call before `loadStable` in the actor body only sets the policy of a first install. Restrict to controllers |
| `cyclesBelowFloor()` / `evmPaymentBelowFloor(…)` | Whether the canister's cycles are too low to take a payment. **You must check them** before each paid route: no library method does ([security model](docs/security-model.md), checklist row 5) |
| `pauseMoney(on)` / `moneyMovesInFlight()` | 2.34.0, operator: refuse every new charge, session open, close and recovery before an upgrade, and see when the running ones have finished. Transient. `ServiceRegistry` has its own pair ([upgrade guide](docs/upgrade-safety.md)). Restrict to controllers |
| `unconfirmedCharges()` / `unfinishedSessions()` | 2.34.0, operator: EVM payments that were sent but got no receipt, and sessions that are closing or still owe their payer, each with its transaction. The transaction hashes do not survive an upgrade |
| `settledReceipt(signature)` | 2.34.0: the receipt of a payment this canister already settled, when the same payment comes again with the server nonce it settled under. Deliver again what it bought, for the same resource only ([why](docs/x402-compliance.md)) |
| `sweepIcp(ledger, from, to, amount)` | 2.34.0, operator: an ICRC-1 transfer from the canister's account or a session's escrow, for the recovery steps done by hand ([runbook](docs/recovery-runbook.md)). Restrict to controllers |
| `setEvmChains(chains)` / `getEvmChains()` | Swap the accepted EVM chain/token set at runtime (e.g. Base Sepolia ↔ Base mainnet) — no redeploy; open sessions drain on their original chains. Transient: persist your choice consumer-side and re-apply after upgrade |
| `getGlobalPolicy()` | Read back the live global spending policy (example exposes it as the `getPolicyConfig` query) |
| `issueGrant(...)` / `verifyGrant(caller, grant)` | HMAC access grants (non-transferable — `caller` must equal `grant.grantee`). No grant verifies until `initHmacSeed` has run, and `issueGrant` traps until then or for a content id with a `|` in it: check `grantsReady()` and the id **before** you settle, or the payer is charged and gets a trap |
| `startTimers<system>()` | Start background timers (session expiry is **self-arming**: it runs only while a session is not yet `#closed` and disarms itself, so an idle canister burns no per-tick cycles — see [costs §5](docs/costs-and-rails.md#5-fixed-idle-cost-recurring-timers)) |
| `startTimersWith<system>({ hourlyGc })` | 2.19.0: `startTimers` with the hourly policy/grant clean-up optional. With `hourlyGc = false` the host **must** call `runMaintenance()` at least daily |
| `stopTimers()` | 2.34.1: cancel every timer of the gateway and arm none until the next `startTimers` or `startTimersWith`, whatever finishes meanwhile. For a host that stops its timers when it is low on cycles; open sessions do not expire until the next start. A start replaces the timers of an earlier one, so call it once after a stop, not at every wake. `ContentStore` has its own. [More](docs/costs-and-rails.md#5-fixed-idle-cost-recurring-timers). Restrict to controllers |
| `runMaintenance()` | 2.19.0: the hourly clean-up, run by the host — synchronous, at most 10,000 removals per map per call, `more = true` to call again |
| `setEvmSessionLimits({ reopenDelaySeconds; maxPerHour })` / `evmSessionLimits()` | 2.33.0: how long an address waits after closing an EVM session before it can open another (default 600 seconds, up to a day; 0 for no wait), and how many EVM sessions the canister opens in any hour (default `?30`; `null` for no limit, `?0` for no EVM sessions). A refused open charges nothing. Transient: set it at init. Restrict to controllers |
| `setFreezingReserve(cycles)` | 2.33.0: cycles the freezing threshold keeps the canister from spending, added to every cycle floor ([costs §2](docs/costs-and-rails.md)). Transient: set it at init. Restrict to controllers |
| `checkPayouts()` / `resumePayouts()` | 2.33.0, operator: whether EVM session payouts are held because a snapshot of the canister was loaded, and let them go out again ([recovery runbook §8](docs/recovery-runbook.md)). `ServiceRegistry` has its own pair. Restrict to controllers |
| `setReadWaits({ evmSecs; ledgerSecs })` | 2.27.0: bound how long the library's EVM‑RPC reads and ledger fee/balance reads wait (1–300 s, 30 s or more for EVM‑RPC; `null`, the default, waits). A timed‑out read is handled as a rejected one; sends, transfers and signatures are never bounded. Transient: set it at init |
| `setSignatureCheckRate({ burst; perMinute })` | 2.27.0: the global rate limit on EVM signature checks (defaults 60 and 120). A forged flood costs up to about perMinute × 1,440 × 0.1B cycles a day (2.29.0; about 0.24B in 2.28 and 0.4B before), plus the parse of each payment header, which comes first and is not metered ([costs](docs/costs-and-rails.md)); honest EVM payers share the same rate. Transient: set it at init |
| `setIcpOverHttp(on)` | Default off. On: `settle` (the caller‑less path HTTP handlers use) accepts ICP payments, authenticated only by the payer's allowance, so anyone can spend any approval to this canister by naming the approver. Off: ICP is refused there with `#networkNotSupported`; `settleFrom` is unaffected. Controller‑only. Transient: set it at init |
| `setLedgerDedup(on)` | 2.21.0, default off: each ICP charge queries the ledger fee first (a stopped ledger refuses it cleanly), and a pending charge made through `settleFrom` is resolved by the payer's `settleFrom` with the same payment, through the ledger's deduplication. Turn on **only** if every configured ledger deduplicates on `created_at_time` + `memo` (DFINITY's ICP and ICRC-1 ledgers do); on any other, the re-send charges twice. Transient: set it at init |
| `liftEvmPayerCooldown(chainId, token, from)` / `clearEvmPayerCooldowns()` | 2.23.1, operator: lift one EVM payer's cooldown, or every one. A payer whose sent inbound transfer reverted is refused for an hour, and one whose transfer had not confirmed within the polls for 5 minutes; lift it early once the cause is fixed. Restrict to controllers |
| `liftEvmGasStop(chainId)` | 2.23.2, operator: lift a chain's gas stop. After a broadcast on a chain reports the canister's EVM address short of gas, every send there (inbound payments, closes, refunds, sweeps, payouts) is refused before signing for 10 minutes; lift it once the address is funded. Expired-session closes and job payouts the stop refused wait, and go through on the first tick after it ends or is lifted; lift only once the top-up is confirmed. Fund gas on every chain in `evmChains`. Restrict to controllers |
| `settleToSplit(sig, expected, { finder; finderShareBps })` | 2.24.0: settle an EVM charge paid to a 0xSplits referral split (Base, Base Sepolia) that pays `finder` its share and the canister the rest; the canister recomputes the split and accepts only that `to`. **Trusted caller only:** take the finder and share from your own records, never from the payment; not on a public facilitator route; not for sessions; never fund a job from its receipt (the amount is the full payment) |
| `setEvmSplitCeiling(?bps)` / `evmSplitCeiling()` | 2.24.0, operator: the ceiling on a split payee's finder share (1–9,999 basis points), or null for off (the default). Transient. Restrict to controllers |
| `maintenanceTimerArmed()` | 2.19.0: whether the hourly clean-up timer is armed |
| `sessionExpiryTimerArmed()` | Whether the session sweep is ticking (`false` on an idle canister is the expected steady state) |
| `setSessionExpiryIntervalSeconds<system>(n)` | Sweep cadence, default 60s — bounds expiry latency and how long a stale session holds pool/concurrency capacity |
| `toStable()` / `loadStable(data)` | Upgrade persistence |
| `sessionCounts()` | Session counts by status, plus `refundOwed` (2.18.0): closed ICP sessions that left the payer a remainder in escrow (a failed refund leg; also `reconcileSession` and, since 2.22.0, `forceResolveSession`) and that the payer has not yet emptied with `recoverEscrow` (or `recoverEscrowReceipt`, 2.23.0, which also reports the amount paid and what is still owed). Their records are kept past the 24h GC until then |
| `refundOwedToStable()` / `loadRefundOwed(data)` | 2.18.0: the owed refunds behind `refundOwed`. Persist them in **their own** stable variable (they are not in `toStable()`), restoring after `loadStable`. **Required since 2.22.0:** `recoverEscrow` pays only against an entry (never more than it in total), so entries an upgrade drops leave those payers with no in-band recovery |

### ServiceRegistry (optional)

| Method | Description |
|--------|-------------|
| `registerService(caller, def)` | Register a paid service |
| `enableService(caller, id)` | Activate for purchases |
| `listServices(enabledOnly)` | Service discovery |
| `ledgerFee()` | The ledger fee every job payment must cover on top of the price (the registry's `config.ledgerFee`) |
| `validateSubmittable(buyer, serviceId, expectedAmount)` | **Before settling:** every check job creation can fail on (buyer form, service exists and is enabled, amount; since 2.33.0 also an EVM payer for a `#BuyerConfirm` service, who could not dispute the result). `expectedAmount` is what the settle will charge: `price + ledgerFee()`. A rejection moves nothing |
| `validatePayload(params)` | 2.33.0, **before settling:** refuses job parameters over 256 KiB. A job is stored with whatever it is given |
| `checkPayouts()` / `resumePayouts()` | 2.33.0, operator: as on the Gateway, for job payouts and refunds. Restrict to controllers |
| `createJobFromReceipt(buyer, serviceId, params, receipt, callback?)` | **After a `#ok` settle:** create the job. Infallible, so money moved ⇒ job exists. Pass only the receipt your own settle returned in the same message, and only once (`buyer : Text` — principal for ICP, the payer's 0x address, `receipt.sender`, for EVM) |
| `submitRequest(buyer, serviceId, params, receipt, callback?)` | **Not recommended** for settle-first use: it validates only after the funds have moved, so an underpayment or a service disabled during the settle leaves the payment with no job and no in-band refund. Use `validateSubmittable` → settle → `createJobFromReceipt`. It takes an EVM payer for a `#BuyerConfirm` service, which `validateSubmittable` refuses |
| `setEvmTransfer(fn)` | Wire the confirmed on-chain ERC-20 transfer that pays out and refunds EVM-paid jobs (the example passes `gate.sendErc20TransferConfirmed`). Call once at init |
| `setEvmConfirm(fn)` | Wire the read-only receipt check `reconcileJob` uses on a parked EVM transfer (the example passes `gate.confirmEvmTransaction`). Call once at init |
| `setOperatorEvmPayout(caller, address)` | Record an operator's 0x payout address for EVM-paid jobs (pass `msg.caller`). Refused unless `caller` operates a registered service |
| `claimJob(caller, jobId)` | Operator claims work. 2.33.0: refused once the job has expired, as is `submitResult` (its buyer is then refunded) |
| `submitResult(caller, jobId, result, proof?, actualCost?)` | Submit + auto-verify. 2.33.0: refuses a result and proof of more than 1 MiB together; deliver a larger result elsewhere and submit its hash or address |
| `confirmJob(buyer, jobId)` | Buyer confirms (BuyerConfirm) |
| `disputeJob(buyer, jobId, reason)` | Buyer disputes |
| `resolveDispute(jobId, refundBuyer)` | Admin: settle to operator or refund buyer (gate access). Also retries a job left `#Verified` by a failed operator payment (2.17.6) |
| `expireJobs()` | Timer: refund stale/disputed jobs. 2.22.0: also pays the operator for a `#BuyerConfirm` job whose dispute window (> 0) has passed with no dispute, and settles a `#Verified` job an earlier settle left; a definite failure is retried at every tick 5 times, then at most once an hour, and a reverted transfer is never re-sent automatically |
| `startTimers<system>()` | **Required at init.** Arms the sweep that refunds expired jobs and pays operators whose dispute window has passed. Timers do not survive an upgrade and nothing else arms this one until the next sale, so without it jobs open across an upgrade can wait for ever |
| `pauseMoney(on)` / `moneyMovesInFlight()` | 2.34.0, operator: as on the Gateway, for job payouts and refunds. Restrict to controllers |
| `setEvmBuyerConfirm(on)` | 2.34.0, default off: sell `#BuyerConfirm` services to EVM payers. Turn it on only if you expose the three methods below. Transient: set it at init |
| `disputeJobEvm` / `confirmJobEvm` / `getJobResultEvm(jobId, …signature)` | A buyer who paid from an EVM address disputes, confirms or reads its job with a signature of that wallet: EIP-712 typed data (`buyerActionDigest`, 2.34.0) or the older message. Check `gate.admitSignatureCheck()` first in an update call |
| `armExpiryTimer<system>()` | Not a substitute for `startTimers`. Call on the job-creating path (the example calls it just **before** `settle`, keeping it out of the money-moved ⇒ job-exists window) so expiry starts at the 60s cadence instead of waiting for the hourly idle poll — `createJobFromReceipt` is sync and cannot arm it itself |
| `expiryTimerArmed()` / `expiryTimerActive()` | Whether the job sweep is armed at all / at its working cadence |
| `setExpiryIntervalSeconds<system>(n)` / `setExpiryIdlePollSeconds<system>(n)` | Working cadence (default 60s) and idle cadence (default 3600s; `0` disarms when there are no unfinished jobs — only if every call site arms it) |
| `toStable()` / `loadStable(data)` | Upgrade persistence |

Funds are custodied at the platform recipient account; the registry pays the operator and refunds the buyer from there.

**`recipient` must be the canister's own account.** Construct the registry with the same `recipient` your Gateway settles into, with `owner = Principal.fromActor(self)`, as the example does. The registry sends ICP payouts and refunds from (canister, `recipient.subaccount`) and never reads `owner`, so nothing catches a wrong one. With another owner (a treasury, say), job payments land at the treasury while payouts draw on the canister's own account: if that is empty, every payout and refund fails with `InsufficientFunds` and the job sweep keeps retrying it; if it holds other funds, those pay for the jobs.

**Wire the registry in the actor body**, after `loadStable`:

```motoko
registry.setEvmTransfer(gate.sendErc20TransferConfirmed); // only if you sell jobs on EVM
registry.setEvmConfirm(gate.confirmEvmTransaction);
registry.startTimers<system>();
```

**EVM-paid jobs need `setEvmTransfer`, `setEvmConfirm` and `setOperatorEvmPayout` wired.** A job goes on the EVM rail whenever its receipt's network is `eip155:…`. Without the transfer hook, its refund and its operator payout fail as `#unavailable` and are retried hourly: neither moves until the hook is wired (an upgrade) or a controller refunds the buyer by hand ([recovery runbook §6](docs/recovery-runbook.md)). Without an operator payout address the operator cannot be paid on-chain, and without the confirm hook `reconcileJob` cannot check a parked transfer. A registry without them is ICP-only: offer ICP requirements for jobs, and refuse a payment whose `network` starts with `eip155:` before settling.

**Creating a paid job: validate, then settle, then create.** Mint the 402 for `price + registry.ledgerFee()`, not the price. `#Session`-priced services are billed through a session; `validateSubmittable` accepts them, so refuse them yourself first, as the example does.

```motoko
// Candid route; `charge` = price + registry.ledgerFee(), the amount the 402 asked for.
// The payer as the job will record it: for an EVM payment the paying address, not msg.caller.
let payer = switch (Text.startsWith(sig.network, #text "eip155:"), sig.authorization) {
  case (true, ?a) { a.from };
  case (_, _) { Principal.toText(msg.caller) };
};
switch (registry.validateSubmittable(payer, serviceId, charge)) {
  case (#err(e)) { return #error(e) }; // nothing has moved
  case (#ok) {};
};
switch (registry.validatePayload(params)) {
  case (#err(e)) { return #error(e) };
  case (#ok) {};
};
registry.armExpiryTimer<system>();
switch (await gate.settleFrom(msg.caller, sig, ?charge)) {
  case (#ok(receipt)) {
    // An EVM payer is receipt.sender (its 0x address), not msg.caller.
    let buyer = if (Text.startsWith(receipt.network, #text "eip155:")) { receipt.sender } else { Principal.toText(msg.caller) };
    #ok(registry.createJobFromReceipt(buyer, serviceId, params, receipt, null)); // this receipt, once
  };
  case (#settlementPending(r)) { #error("Settlement pending — do NOT retry payment with a new nonce: " # r) };
  case (_) { #error("Payment not settled") };
};
```

**Verification methods:** `#AutoSettle`, `#HashMatch`, `#BuyerConfirm`, `#ZkGroth16` (external Rust verifier canister).

### ContentStore (optional)

| Method | Description |
|--------|-------------|
| `startTimers<system>()` | Seed the encryption key from canister randomness (call once after deploy) |
| `stopTimers()` | 2.34.1: cancel the seeding until the next `startTimers` |
| `initExternalSeed(seed)` | Manually seed the key (alternative to `startTimers`) |
| `put(id, mimeType, data)` | Encrypt + store |
| `get(id)` | Decrypt + retrieve |
| `list()` | Content metadata |

> **Seeding is required.** Writes trap until the master key is seeded with canister
> randomness (`startTimers()` or `initExternalSeed(await raw_rand())`). The key is then
> persisted across upgrades. This replaces the v1 deterministic key derived from the
> (public) canister principal.

### EvmSigner (optional)

| Method | Description |
|--------|-------------|
| `signTypedData(domainSep, structHash)` | **Sign arbitrary EIP-712 typed data** (DEX agents, permits, any protocol) |
| `signErc20Transfer(...)` | Sign ERC-20 tx (client broadcasts) |
| `signEthTransfer(...)` | Sign ETH tx (client broadcasts) |
| `signEip3009Authorization(...)` | Sign x402 payment header |
| `signRegistration(...)` | Sign ERC-8004 registration tx |
| `getEvmAddress()` | Canister's tECDSA-derived EVM address |

**No access control, no policy.** The signer checks no caller and enforces no cap, recipient or
amount limit: a public wrapper lets anyone sign a transfer of everything the canister's EVM
address holds. Gate every sign method you expose to the controller, as the example does, and
put any limits in that wrapper. The same holds for the Gateway's `sendErc20Transfer` and
`sendErc20TransferConfirmed`.

Construct it one of two ways:

```motoko
// The canister's own root key — the library default.
transient let signer = Ic402.EvmSigner.EvmSigner("key_1");

// A labelled derivation path — one key per purpose.
transient let payments = switch (
  Ic402.EvmSigner.EvmSignerAt("key_1", [
    Text.encodeUtf8("myapp"), Text.encodeUtf8("payments"),
    Text.encodeUtf8("secp256k1"), Text.encodeUtf8("1"),
  ])
) { case (#ok(s)) { s }; case (#err(e)) { Debug.trap(e) } };
```

The same applies to the other deriving sites — since 2.16.0 each has an `…At` form beside its
default, and **all of them must use the same path** for one address:

```motoko
Ic402.EvmSender.EvmSenderAt("key_1", rpc, path)  // outbound settlement
identity.getPublicKeyAt("key_1", path)           // ERC-8004 agent identity
gate.setEvmDerivationPath(path)                  // the gateway's sender AND recipient
await gate.deriveEvmRecipientAt("key_1", path)   // the inbound recipient payers are told
```

`setEvmDerivationPath` is **not persisted**: after an upgrade the gateway is back on `[]`.
Re-apply it on every upgrade in the init block that calls `loadStable`, **after**
`loadStable` (the order `setEvmChains` uses), and call `startTimers`:

```motoko
switch (stableGateway) { case (?d) { gate.loadStable(d) }; case (null) {} };
switch (gate.setEvmDerivationPath(path)) { case (#ok) {}; case (#err(e)) { Debug.trap(e) } };
gate.startTimers<system>();  // may also come earlier in the init body
```

The restored recipient does not refuse that first re-apply, since the setter cannot tell which
path derived it. The derive that `startTimers` arms checks it instead (call `deriveEvmRecipient`
yourself if you do not use `startTimers`). If the restored recipient is not the address the path
derives, every EVM send is refused before signing and the reason is logged (`ic402 CRITICAL`),
until an upgrade re-applies the path that derived it. Once a path is applied, or a derive has
begun, the setter refuses to move a gateway whose recipient exists. `deriveEvmRecipientAt`
refuses a path the sender is not already on. Together these keep the recipient and the sender
on one path.

Derive the recipient under one path and sign under another and the canister signs from an
address nothing funds, while deposits pile up at an address it never spends from. A CI gate
(`scripts/check-derivation-paths.sh`) fails the build if any library site reverts to a
hardcoded empty path.

One key per purpose; the empty path is the library default, not a decision. **The choice is
permanent** — the address derived under a path is published to payers, and a published
address must never move, so pick the path before anyone sends funds to it. There is no
setter and no per-call override for that reason. `EvmSignerAt` validates against
`SchnorrSigner`'s own `MAX_DERIVATION_PATH_ELEMENTS` / `MAX_DERIVATION_PATH_BYTES` and
returns `#err` rather than trapping.

### SchnorrSigner (optional)

Threshold Schnorr beside `EvmSigner`'s threshold ECDSA — Ed25519 (Solana, RFC8032) and
BIP340-secp256k1 (Bitcoin taproot, Nostr). A low-level primitive: no policy, no caps, no
audit log. Wrap it and enforce your own policy check and log entry before signing.

| Method | Description |
|--------|-------------|
| `getPublicKey(algorithm, path)` | Derive a threshold public key + chain code. Costs no cycles |
| `sign(algorithm, path, message, aux)` | Sign a message. `aux` carries the BIP341 taproot tweak |
| `getBip340XOnlyKey(path)` | The 32-byte x-only key BIP340 verification needs |
| `signatureCost(algorithm)` | Cycles the next `sign` will attach, read from the replica |

The derivation path is a **required parameter, never a default** — a published key is
permanent once a customer uses it, so the choice is the caller's. Pass `[]` for the
canister's own root key.

```motoko
transient let schnorr = Ic402.SchnorrSigner.SchnorrSigner("key_1");

switch (await schnorr.sign(#ed25519, [Text.encodeUtf8("agent-1")], message, null)) {
  case (#ok(sig)) { /* 64 bytes */ };
  case (#err(e)) { /* fails closed */ };
};
```

Things that bite:

- **Key names are shared with ECDSA** — `dfx_test_key` (local), `test_key_1`, `key_1`. The
  algorithm is a separate field, so one name serves both variants.
- **`bip340secp256k1` returns a 33-byte SEC1-compressed key.** BIP340 verification needs the
  32-byte x-only form — drop the leading parity byte, or use `getBip340XOnlyKey`.
- **With `aux = #bip341`, the signature verifies against the TWEAKED output key**, not the key
  `getPublicKey` returns (that is BIP341's `internal_pubkey`). Apply the taproot tweak first.
  `#bip341` is rejected for `#ed25519`.
- **Ed25519 signatures are non-deterministic** — the same message signs to different bytes each
  time. Verify; never compare signature bytes.
- **Messages are signed whole, not hashed** — unlike `sign_with_ecdsa`'s mandatory 32-byte
  digest, both Schnorr algorithms take arbitrary-length input.
- **No internal retry.** A `SYS_UNKNOWN`/`CANISTER_ERROR` reject does not prove no signature was
  produced, so retrying could yield two signatures for one authorised request.

Cost per signature is set by the subnet the KEY lives on, not the caller's, and is the same for
both algorithms (and for ECDSA): 10,000,000,000 cycles for `test_key_1`, 26,153,846,153 for
`key_1`. `getPublicKey` is free.

### Eip712 (hashing utilities)

| Method | Description |
|--------|-------------|
| `domainSeparator(name, version, chainId, contract)` | Build EIP-712 domain separator |
| `digest(domainSep, structHash)` | Compute EIP-712 message digest |
| `encodeTypeString(name, fields)` / `typeHashOf(name, fields)` | Canonical type string + typeHash from an ordered `[(fieldName, solidityType)]` — the reviewable artifact an audit layer should store |
| `encodeData(name, fields, values)` / `hashStructOf(name, fields, values)` | Field-driven struct encoding (`FieldValue` variants) — flat atomic types only (`address`/`bool`/`string`/`bytes`/`bytes1..32`/`uint8..256`); arrays, nested structs, and `int*` are rejected fail-closed, so what gets signed is auditable field-by-field, never an opaque hash |

### EvmAddress / EvmUtils (crypto primitives)

| Method | Description |
|--------|-------------|
| `EvmAddress.keccak256(bytes)` | Keccak-256 hash |
| `EvmAddress.keccak256Text(text)` | Keccak-256 of UTF-8 string |
| `EvmUtils.abiEncodeUint256(n)` | ABI encode a uint256 |
| `EvmUtils.hexToBytes(hex)` / `bytesToHex(bytes)` | Hex conversion |

These primitives enable consumers to build EIP-712 messages for any protocol (Hyperliquid, Vertex, Aevo, ERC-2612 permits) and sign them with the canister's tECDSA key.

### Identity (optional)

| Method | Description |
|--------|-------------|
| `getCard()` | Agent card metadata |
| `getEvmAddress()` | Canister's EVM address via tECDSA |

### HttpHandler

| Method | Description |
|--------|-------------|
| `http402(requirements, resourceUrl)` | Build HTTP 402 response (x402 v2 `PaymentRequired`) |
| `paymentRequiredJson(requirements, resourceUrl, errorMsg?)` | Render the v2 `PaymentRequired` JSON object |
| `http402WithSettlement(settlementJson)` | 402 carrying a v2 `SettlementResponse` (settlement failure on a paid request) |
| `settlementResponseJson(success, txHash?, network, payer, amount, errorReason?)` | Render the v2 `SettlementResponse` (emitted in `PAYMENT-RESPONSE`) |
| `parseFacilitatorRequest(json)` | Parse a facilitator `/verify` or `/settle` body. **Trusted caller only** (below). Refuses a body unless `paymentRequirements` occurs in it exactly once, as a member of its own |
| `verifyResponseJson(isValid, invalidReason?, payer?)` | Render the facilitator `/verify` response |
| `discoveryItemJson(resourceUrl, resType, acceptsJson)` | One entry in the `GET /discovery/resources` listing |
| `http200Json(json)` / `http200(body, mimeType)` | Build HTTP 200 |
| `http202Json(json)` | Build HTTP 202 Accepted (async services) |
| `httpUpgrade()` | Signal upgrade to update call |
| `parseX402PaymentHeader(base64)` | Parse x402 v2 header (at most `MAX_PAYMENT_HEADER_CHARS`, 8,192 characters) |
| `oversizedRequest(request, maxBodyBytes)` | The 431 or 413 to answer when a request's URL and headers pass 16,384 characters or its body passes your limit; call it first in both `http_request` and `http_request_update` |

Every response carries `Cache-Control: no-store`: these are answers about one payment, and no cache may replay them.

### x402 facilitator (library functions)

The canister IS its own facilitator: it verifies and settles its own payments, no third party, on its paid routes. The example serves no `/supported`, `/verify` or `/settle` route. On a public route the caller names the price, so anyone could have the canister sign, send and pay the gas for a payment of one unit.

To act as the facilitator for resource servers you run, build the routes from these functions, and answer only callers you authenticate:

| Endpoint | Functions |
|----------|-------------|
| `/supported` | `Gateway.supportedJson`: the `(x402Version, scheme, network)` kinds it can settle + signer address |
| `/verify` | `parseFacilitatorRequest` → `Gateway.verifyPayment` → `verifyResponseJson` |
| `/settle` | `parseFacilitatorRequest` → `Gateway.settle` → `settlementResponseJson` |

Both check that the payment is to the canister's own derived EVM address. The example does serve `GET /discovery/resources`, the list of its paid resources with their v2 `accepts[]` (Bazaar discovery, non-minting).

See [`docs/x402-compliance.md`](docs/x402-compliance.md) for the full v2 conformance status of the EVM rail.

## Project structure

```
src/ic402/               Motoko library (published to mops)
  Gateway.mo             Charges, settlement, sessions, policy
  ServiceRegistry.mo     Paid services: jobs, verification, settlement
  EvmSigner.mo           Remote EVM + EIP-712 signing (client broadcasts)
  SchnorrSigner.mo       Threshold Schnorr: Ed25519 + BIP340-secp256k1
  Eip712.mo              EIP-712 typed data hashing (domain separators, digests)
  EvmAddress.mo          EVM address derivation + keccak256
  EvmUtils.mo            ABI encoding, hex conversion, byte utilities
  EvmSender.mo           EVM execution (internal, for inbound settlement)
  HttpHandler.mo         x402 HTTP response helpers
  ContentStore.mo        Encrypted blob storage (optional)
  Identity.mo            ERC-8004 agent metadata (optional)
  Types.mo               Shared types
example/                 Example canister + interactive demo
  main.mo                Reference implementation (all features, 10-step demo)
  client/                Interactive demo client
  zk-verifier/           Reference Groth16 verifier (Rust, optional)
  evm-rpc-mock/          Scriptable EVM-RPC mock (hermetic EVM-outbound tests)
packages/client/         TypeScript SDK (@ic402/client)
integrations/mcp/        MCP server (@ic402/mcp)
```

## EIP-712 Signing (DEX Integration)

ic402 provides a generic `signTypedData` primitive for any protocol using EIP-712 typed data signatures. This is the building block for:

- **Hyperliquid** agent wallet registration + phantom agent order signing
- **Vertex** linked signer + order signing
- **Aevo** signing key registration + order signing
- **ERC-2612** permit signatures for gasless token approvals
- **Any EIP-712 protocol** — the canister signs, your client submits

```motoko
// Build domain separator and struct hash client-side (keccak256 + ABI encoding)
// Only the signing call goes to the canister
let result = await signer.signTypedData(domainSeparator, structHash);
// → { signature, signer, digest, v, r, s }
```

The consuming canister (e.g., EngramX) computes EIP-712 messages for the target protocol and calls `signTypedData` for the tECDSA signature. ic402 provides the crypto primitives (`Eip712`, `EvmAddress.keccak256`, `EvmUtils`), the consumer provides the protocol-specific message formatting.

## ZK Verification

For services requiring trustless verification, deploy a Groth16 verifier canister alongside your ic402 canister. See [`example/zk-verifier/`](example/zk-verifier/) for a reference implementation using arkworks.

- Cost: ~$0.005 per Groth16 verification (100-1000x cheaper than Ethereum)
- The ic402 library defines the `ZkVerifierActor` interface; you provide the verifier canister
- Test fixtures included: proof + verification key for circuit "x² = 25, x = 5"

## Contributing

Dev setup, project layout, and conventions: **[CONTRIBUTING.md](CONTRIBUTING.md)**. Cutting a
release — version bump, the stable-schema gate, publishing to mops + npm: **[RELEASING.md](RELEASING.md)**.

## Community

- **Questions, integration help, design discussion:** [Discord](https://discord.gg/dxQMw7Rc6)
- **Bugs and feature requests:** [GitHub Issues](https://github.com/vhew/ic402/issues)
- **Security vulnerabilities:** never in a public issue — use the private process in
  [SECURITY.md](SECURITY.md)

Participation is governed by our [Code of Conduct](CODE_OF_CONDUCT.md).

## License

[Apache 2.0](LICENSE)
