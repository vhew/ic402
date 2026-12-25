# ic402 costs & rail selection

**Who this is for**

- **Integrators** — read §3: pick the payment rail by payment size. This is the decision that most affects your economics.
- **Operators** — read §1, §2, §4: what a settle actually costs, the cycle buffer you must hold, and how to budget top‑ups.

## TL;DR

- Cost is **bimodal**: everything is cheap *except* signing **and** broadcasting an EVM transaction.
- A single **EVM settle nets ~17B cycles** (measured, local replica) — far below the `~100B` you'll see in code comments. That `~100B` / `MIN_BROADCAST_CYCLES = 120B` is a **safety reserve**, not consumption.
- **Per‑call EVM settle is underwater below ~$0.05–0.10.** For micropayments, use the **ICP rail** (settle ≈ <$0.001 in canister cycles; the payer also pays the ledger fee, 0.01 ckUSDC per transfer and per approve) or **sessions** (one settle amortized over thousands of calls). A session call costs the canister ~8M cycles when made as the session key (SDK/MCP ≥ 2.17.0), or ~420M (~$0.0006) on the legacy signed‑voucher path; price session calls above that, plus the session's open and close legs spread over its calls.
- There is also a **fixed, per‑canister idle cost** that has nothing to do with payments — recurring timers. Since **2.11.0** ic402's expiry sweeps arm only while there is something to sweep; see §5, and read it before embedding ic402 in a many‑small‑canisters topology.

## 1. Measured cost per operation

Measured on a local replica (`dfx_test_key`, network‑launcher), **net of EVM‑RPC refunds** (see §2). Conversion: 1T cycles = 1 XDR ≈ **$1.33**.

| Operation | Net cycles | ≈ USD | What dominates |
|-----------|-----------:|------:|----------------|
| 402 challenge (query) | <1M – ~10M | ~$0 | keccak / HMAC; no outcall, no sign |
| **Content delivery** — decrypting a stored chunk | ~0.5B instructions a MB | ~$0.0007 a MB in an update call; a query is free | ChaCha20‑Poly1305 (`ChunkCipher`, measured: 721M for a 1.5 MB chunk). Before 2.34.0 about 17B a MB, more than a query may use |
| **EVM signature check** — per request that reaches it (`verifyPayment`, EVM settle, EVM session open) | **~14M instructions** | ~$0.00002–0.00005 | the pure‑Motoko `ecRecover` (2.29.0: 13.6M instructions, 12.0M for a forged signature; 2.28 was 82.8M and 2.27 179M; measured with the performance counter on a local replica); parsing an x402 payment header adds ~22M. Metered by the global facilitator bucket (2 a second by default; 2.27.0: `setSignatureCheckRate`, so the signature checks of a forged flood cost up to about perMinute × 1,440 × the cost of one forged message a day: 0.10B cycles each since 2.29.0, ~17T a day at the default 120 a minute; 0.24B under 2.28.0, ~41T; both measured by an integrator for a whole message). The bucket does not meter parsing: a flood above its rate still costs each message's parse, up to about 190M instructions for a header at the 8,192‑character cap, or 260M in the example, where the legacy parser then reads it too (estimated from the 22M, not measured on a replica). Only the cycle floor stops that, so do not size a cycle buffer from the bucket alone; `precheckEvmPayment`'s cheap checks run before it. Earlier versions of this table put it under 10M |
| **ICP settle** (ICRC‑2 `transfer_from`) | ~10–500M | <$0.001 | 1–2 inter‑canister ledger calls |
| **Session voucher** — called as the session key (`consumeVoucherFrom`, SDK/MCP ≥ 2.17.0) | **~8M** | ~$0.00001 | the IC authenticates the caller; no in‑canister signature check, **zero outcalls**, no gas |
| **Session voucher** — legacy signed path (per voucher reaching the signature check, accepted or not) | **~420M** | ~$0.0006 | the Ed25519 signature check (~200M instructions, ~96% of it); in‑canister, **zero outcalls**, no gas |
| ZK Groth16 verify (inter‑canister) | ~1–5B | ~$0.005 | proof verification in the Rust canister |
| **EVM settle** — content (sign + sendRawTx + confirm, 1 leg) | **~17.5B** | ~$0.023 | tECDSA sign + RPC outcalls |
| **EVM session open** (1 leg) | **~17.1B** | ~$0.023 | same as a settle |
| **EVM session close** (2 legs: settle consumed + refund remainder) | **~63.7B** | ~$0.085 | two confirmed legs |
| EVM sign + nonce/gas RPC reads (e.g. agent register; **no broadcast**) | ~10.5B | ~$0.014 | `eth_getTransactionCount` + `eth_feeHistory` + 1 sign |

*Method:* snapshot `health().cyclesBalance` (a `query`, so polling doesn't itself burn balance) at **quiet points** before and after each operation. Two independent single‑leg settles both netted ~17B.

*Inbound EVM since 2.23.1:* an EVM settle or session open first simulates the transfer with one `eth_call`, and signs only when the providers agree it succeeds. That adds one RPC read to the rows above (not re‑measured; one estimate puts a 3‑provider read at ~1.7B on mainnet). A payment the simulation refuses, such as one from an unfunded wallet, costs that one read and nothing else: no signature, no broadcast, no receipt polls, no gas. Before 2.23.1 such a payment cost a full signed broadcast, plus an `authorizationState` read after it reverted. Each read takes a token from a budget of 10, refilled one every 6 s, and gives it back only when the transfer goes out; with none left, a payment is refused without a read. A flood of unfunded payments therefore costs at most 10 reads at once and about 10 a minute. New inbound work also stops below 500B cycles. That is a floor, not a reserve that guarantees closes: a close ties up more than that in flight (§2), so keep the canister well above it.

*Fund gas on every chain you list (2.23.2).* No send knows before its broadcast whether the canister can pay the gas, and the inbound simulation runs without a gas price. Before 2.23.2, on a listed chain where the canister's EVM address held no native token, any wallet holding the token got a payment signed (~26B with `key_1`) that failed at the broadcast, as often as the simulation budget allowed, and a session payer could repeat a failing close at will. Since 2.23.2 a broadcast that reports the canister short of gas stops every send on that chain for 10 minutes, refused before signing, so an unfunded chain costs one signature (and that send's reads) per 10 minutes; `liftEvmGasStop(chainId)` lifts the stop once the address is funded.

*Session voucher:* re‑measured for 2.16.1 (2026‑09‑29) with the same method: 40 vouchers through `@ic402/client`, median ~415M each (~420M mean, which includes the odd timer tick), on network‑launcher v16, a 13‑node subnet at normal pricing. Application subnets bill wasm64 execution — what Motoko's default enhanced orthogonal persistence compiles to — at **2 cycles per instruction**, and wasm32 at 1 (`WASM64_INSTRUCTION_COST_OVERHEAD` in the IC's `subnet_config.rs`), so this is the mainnet price on a 13‑node subnet too, scaling with subnet size. A voucher that fails the check costs the same; one rejected before it (sequence, deposit, session state) nets ~8M. Since 2.17.0 a voucher submitted by the session key itself skips the check — the IC verified the call's signature before the canister ran — and nets ~8.3M (median of 40 through `@ic402/client`, same method, 2026‑09‑30); the ~420M applies only to the signed fallback, which the example turns off. The figure replaces an earlier `<1M`, which cannot have included the signature check: before 2.16.1 that check alone ran ~4.96B instructions, so a voucher cost ~10B cycles. The other rows date from 2026‑06 and were not re‑measured.

## 2. Net cost ≠ the balance you must hold (operators)

The EVM‑RPC canister requires generous cycle margins attached to each outcall and **refunds the unused remainder**. So during an EVM op the canister's balance **dips hard then recovers**: a single settle leg ties up ~340–500B in flight, and a 2‑leg session **close transiently ties up ~800B** — even though it *nets* only ~17B / ~64B.

Consequences:

- `EvmSender` refuses to broadcast below `MIN_BROADCAST_CYCLES = 120B`. That is a **floor**, not the cost.
- **The freezing threshold is on top of every floor (2.33.0).** The canister cannot spend the cycles its freezing threshold reserves, but its balance includes them. Pass that reserve to `gate.setFreezingReserve(cycles)`: idle cycles burned per day × freezing threshold in seconds ÷ 86,400, both from `icp canister status`. Without it a balance can be above a floor and still be too low for the call. Set it at init, since an upgrade forgets it.
- Before each EVM session payout and each job payout the library reads the canister's change history (2.33.0): about 6M cycles.
- **Keep the canister funded well above the in‑flight peak of your heaviest EVM op** (hundreds of billions of cycles), plus headroom — not just above the net cost.
- Budget **top‑ups** against *net* consumption (~17–64B per EVM settle, ~8M per session voucher as the session key or ~420M on the signed path, plus ~11B/day idle burn for the example), but size the **minimum balance** against the *in‑flight peak*.

## 3. Rail selection by payment size (integrators)

The choice that matters most:

| Payment | Use | Why |
|---------|-----|-----|
| **Micropayment (< ~$0.05)** | **ICP** ckUSDC, or EVM via **sessions** | A per‑call EVM settle (~$0.05+ in cycles + EVM gas) costs more than the charge. |
| **One‑off ≥ ~$0.10, payer on EVM** | **EVM charge** (EIP‑3009) | Settle cost is a small fraction of the payment; self‑custodial, no bridge. |
| **High‑frequency from one payer** | **Sessions** (either rail) | Deposit once, stream vouchers (no ledger call, no gas; ~8M cycles each sent as the session key, ~420M on the signed fallback, §1), settle once on close → on‑chain transactions per call → ~0. Price calls above the voucher's cost (~$0.00001, or ~$0.0006 on the signed fallback), plus the open and close legs spread over the session's calls. (The example's 500‑unit demo price, $0.0005, covers the session‑key path only — the example turns the fallback off; it is a demo value, not a template.) |
| **High‑value / reorg‑sensitive** | **ICP**, or EVM with caution | EVM finality is depth‑0 and RPC is 2‑of‑N — see [`security-model.md`](security-model.md) §3. |

What sessions save, grounded in §1's local figures: 10,000 EVM per‑call settles ≈ 10,000 × ~17B = ~170T cycles (~$226) + 10,000 gas txns. The same traffic as **one session** is 3 legs (open ~17B + close ~64B, settle and refund) plus 10,000 vouchers × ~8M ≈ ~0.08T cycles as the session key (~0.16T, ~$0.21, in all), or × ~0.42B ≈ ~4.2T on the signed fallback (~4.3T, ~$5.70, in all), + 3 gas txns. That is **~3,300× fewer on‑chain transactions and ~1,000× fewer cycles** locally (~40× on the fallback); on mainnet, where a settle leg is ~40–80B (§4), the cycle saving is larger. On the **ICP rail**, on the signed fallback, the cycle comparison can invert: a voucher (~420M) can cost the canister more than a per‑call ICP settle (§1's older ~10–500M range; the session deposit's `transfer_from` update netted ~60–70M in the 2.16.1 run). There a session mainly saves the payer's per‑call ledger fees (0.01 ckUSDC, i.e. $0.01, per transfer and per approve) and the ledger transactions and round trips.

## 4. Local vs mainnet

The figures above are **local**. On mainnet, expect **higher** per‑EVM‑settle cost:

- **tECDSA `key_1` signatures cost ~26B cycles each** (system‑priced). Local `dfx_test_key` signing is ~free, which is why a local settle nets only ~17B — that ~17B is mostly outcalls.
- **HTTPS outcalls scale with subnet replication.** The EVM‑RPC canister runs on a 34‑node subnet, so each `sendRawTransaction` / confirm poll costs more than locally.
- **Estimate: ~40–80B net per EVM settle leg on mainnet** (sign‑dominated), **plus the EVM gas the canister pays in ETH** (~80k–120k gas for an EIP‑3009 transfer). Sessions amortize the settle toward ~0 per call; what remains per call is the voucher (~8M as the session key, ~420M on the signed fallback, §1).
- **Re‑measure on your target subnet** before relying on a number — the method (`health().cyclesBalance` net at quiet points, §1) is reproducible against the interactive demo.

## 5. Fixed idle cost: recurring timers

Everything above is **per operation**. A canister embedding ic402 also burns cycles doing
*nothing*, because a recurring timer is billed **per tick** — the message‑execution base fee —
regardless of what its callback finds. Guarding inside the callback saves nothing; the timer
itself has to stop.

**Measured on mainnet** by a consumer running one canister per user (two independent production
canisters agreeing to four significant figures, attributed by tick count): **~23.6M cycles per
tick**, i.e. **~1.4B cycles/hour for a 60‑second timer** that never finds any work. Before 2.11.0
ic402 armed two such timers unconditionally — session expiry and job expiry — so **~2.8B
cycles/hour (~2T/month, ~$2.7/month) per canister** was fixed cost, whether or not that canister
had ever opened a session or created a job. In a one‑canister‑per‑user topology that multiplies
by the fleet, and it is invisible to a consumer reading only their own source.

**Since 2.11.0** the sweeps arm only while there is state to sweep:

| Timer | Idle (no unfinished sessions / jobs) | While work exists |
| --- | --- | --- |
| Session expiry (`Gateway.startTimers`) | **disarmed** — 0 ticks | 60s (`setSessionExpiryIntervalSeconds`) |
| Job expiry (`ServiceRegistry.startTimers`) | **1 tick/hour** idle poll (`setExpiryIdlePollSeconds`) | 60s (`setExpiryIntervalSeconds`) |
| Policy/grant GC (`Gateway.startTimers`) | 1 tick/hour — real work, unchanged; **off** with `startTimersWith({ hourlyGc = false })` (2.19.0) | — |

That takes ic402's fixed cost on an idle canister from **~121 ticks/hour to 2** (~47M cycles/hour,
~$0.05/month). Verify on a live canister with `health().timers`: steady state is
`sessionExpiryArmed = false`, `jobExpiryActive = false`.

**Since 2.19.0** a host with its own schedule can drop the hourly GC tick too. It starts the gateway
with `startTimersWith<system>({ hourlyGc = false })` and calls `gate.runMaintenance()` from its own
check-in, at least once a day and more often under heavy inbound traffic. While
`rateLimitPerMinute` is set, every session-open attempt records its caller (principals cost nothing
to mint), so the rate-limit log only shrinks when a clean-up runs (SEC-1). `runMaintenance` is
synchronous and removes at most 10,000 entries per map per call; `more = true` means call again.
Each call can scan each whole map, so a longer cadence means a bigger scan. `maintenanceTimerArmed()` reports which mode a gateway
is in. An EngramX measurement put the hourly tick at 24 wakes and ~0.68B cycles a day per canister.

**Since 2.34.1** a host that stops its timers when it is low on cycles calls `gate.stopTimers()` (and
`stopTimers()` on a `ContentStore`), and starts them again with `startTimers` or `startTimersWith`.
Cancelling timer ids yourself is not enough: a read of the random seed or of the EVM address that is out
at that moment sets a new timer when it fails, and in 2.34.0 it goes on doing so at most an hour apart.
Call it while the canister can still make calls: built with moc 2.1.0 or earlier, it keeps a timer that
it had no cycles to start under id 0, which only `Timer.cancelTimer(0)` reaches (once for each). Start
again once, not at every wake, since each start begins the intervals anew. A `ServiceRegistry` has no
such retries and no stop; its sweep, if it is running at that moment, can set one more timer.

**Since 2.17.5** "idle" includes finished state. Before, a `#closed` session (kept 24 h so the payer
can still `recoverEscrow`) or a terminal job (kept 24 h before GC) counted as work, so every close
kept the 60s sweep ticking for a day: ~1,440 ticks, measured by a consumer at ~3.4B cycles/hour
while one closed session was retained. Now only unfinished state counts (sessions not `#closed`;
jobs not `#Settled`/`#Refunded`/`#Expired`). Closed sessions are deleted by the first sweep after
their 24 h (the next session opened arms one), and terminal jobs by the hourly idle poll. Each tick
is also one message cheaper: the timer runs the sweep inline (`async*`) instead of sending the
canister a message to run it (measured on a local replica: 39.8M → 28.2M cycles per tick, −29%).

Give it one interval before you read it. `startTimers()` arms **unconditionally** at install and at
every upgrade — it has to, because a `persistent actor` re-runs its init body *before*
`postupgrade` restores stable sessions, so an arm that asked "are there sessions?" would skip
exactly the canisters that have them. The first tick is what disarms. So `sessionExpiryArmed = true`
with no unfinished sessions (`sessions.open + closing + expired = 0`) is **expected for up to one
interval** (60s by default) after a deploy or after the last session closes;
if it is still true a few minutes later, that is a bug — please report it.

**Why the job sweep polls instead of disarming.** Its only job‑creating entry point,
`createJobFromReceipt`, is **synchronous**, and a synchronous Motoko function cannot hold the
`system` capability, so it cannot arm a timer. The hourly poll is the safety net for a job created
by a caller that did not arm the sweep itself. If your call sites do arm it — one
`registry.armExpiryTimer<system>()` on the job-creating path, from the async context you are
already in — you can set `setExpiryIdlePollSeconds(0)` and pay **nothing** when idle. The arm
keeps the working cadence for at least the next tick (2.17.5), so arming just before the settle
that creates the job is enough unless that settle outlasts a whole interval; with the poll off,
such a job then waits for the next arm.
`example/main.mo` places that call **before** `gate.settle` rather than next to
`createJobFromReceipt`, so the arm cannot trap in the window between the funds moving and the job
existing; copy that ordering.

**Tuning the cadence is a different trade.** Self‑arming is free: an idle canister has no sessions
to expire, so nothing is delayed. Raising the *interval* is not free — expiry latency is bounded
by it, and until a session expires it holds its slice of `maxConcurrentSessions` and of the EVM
pool cap (a timed‑out job likewise stays escrowed until refunded). Nothing about settlement or
refund **correctness** depends on the cadence — a close settles from the canister's own escrow
with its own signature, so there is no external deadline to miss — so raise it only if you hold
sessions continuously and want to trade latency for cycles.

## Where these figures come from

Empirical: `health().cyclesBalance` deltas captured across the interactive demo (Base Sepolia, this repo), net of refunds. Cross‑checked against in‑source constants (`RPC_CYCLES = 10B`, `MIN_BROADCAST_CYCLES = 120B`) and the IC cost model. Pinning *mainnet* numbers against a funded end‑to‑end run remains an optional periodic live‑testnet smoke (B3 itself is **closed** — the outbound rail is now CI‑gated hermetically); see [`production-readiness.md`](production-readiness.md).
