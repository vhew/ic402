# Stuck-funds recovery runbook (operators)

**Who this is for:** operators (or agents acting for them) of a canister embedding ic402, when a
payment ends in a **non-final** state. Companion docs: [`security-model.md`](security-model.md)
(who may call what — every recovery method here is controller-gated at the consumer unless noted)
and [`upgrade-safety.md`](upgrade-safety.md) (why some recovery state is transient and must be
drained before an upgrade).

The code-derived claims here were verified against source at **v2.5.6**. They have **not** been
exercised end-to-end with real funds, and one caveat is token-contract-dependent, not ic402's
(EIP-3009 `validBefore` — golden rule 3). Confirm both before relying on a procedure in a live
incident.

## Golden rules

1. **`#settlementPending` is NOT final.** No receipt was issued. **Do not deliver value** on it,
   and do not treat it as a failure either — the broadcast tx may still mine.
2. **Never re-broadcast a parked transaction.** A tx that is "broadcast but unconfirmed" may have
   landed. Recovery is always **confirm-first**: re-poll the tx hash (`reconcileSession`,
   `reconcileEvmDeposit`, `confirmEvmTransaction` are confirm-driven), then act on what actually
   happened on-chain. Re-driving a maybe-landed transfer double-pays from the shared EVM pool.
3. **Do not ask the payer to re-sign while the old payment can still land.** An EIP-3009
   authorization is single-use *on-chain*, but a *fresh* authorization is a *new* payment — if the
   original tx later mines too, the payer paid twice. Resolve the pending tx to a terminal outcome
   first. For a spec-conformant EIP-3009 token (USDC), once the authorization's `validBefore`
   timestamp has passed the old tx can no longer execute (the token's `transferWithAuthorization`
   enforces `require(block.timestamp < validBefore)`), so a fresh payment is safe from then on. This
   is the token contract's behavior, not ic402's — confirm your token honors it.
4. **`force*` methods move no funds** (`forceResolveSession` is a state assertion only). Anything
   still owed after forcing must be returned manually with `sweepEvm` — which is the
   controller-only "drain anything" hatch ([`security-model.md`](security-model.md) §4). Verify the
   on-chain facts (block explorer or `confirmEvmTransaction`) **before** forcing, and compute the
   owed amounts from the session record **before** it becomes GC-eligible.
5. **Watch `health()` / `sessionCounts()`.** `sessions.closing` is the parked-session count and
   `pendingEvmDepositCount()` the parked-inbound-deposit count. Non-zero and non-decreasing means
   client funds are parked and need one of the procedures below.

## Triage: symptom → section

| You see | State of funds | Go to |
|---|---|---|
| `settle()` / charge returned `#settlementPending("EIP-3009 transfer broadcast but not yet confirmed (tx …)")` | Payer's USDC may or may not have landed at the canister's EVM address; **no receipt issued** | §1 |
| Session status `#closing` and not resolving (`sessions.closing` non-decreasing) | Deposit (or its remainder) parked mid-close in the shared EVM pool | §2 |
| ICP close returned `#settlementFailed("Refund leg failed (session marked #closed): …")` or `"Refund leg rejected (…)"`, or `sessionCounts().refundOwed` / `health().sessions.refundOwed` > 0 | Remainder sits in the session's **ICP escrow subaccount** | §3 |
| `openSession` returned `#err(#settlementPending("EVM deposit broadcast but not yet confirmed (tx …) — no session was created…"))` | Deposit may or may not have landed in the shared pool; **no session exists** | §4 |
| A close or a job payout returned "Payouts are on hold: a snapshot of this canister was loaded at …" (2.33.0) | Nothing was sent. The canister's records are older than what it may already have paid | §8 |
| EVM close or job payout returned "Payouts wait: the canister's history could not be read …" (2.33.0) | Nothing was sent | Not stuck — the sweeps try again at their next tick, or retry it |
| You are about to upgrade the canister | Transient recovery state (parked txs, pending-deposit tracker) would be wiped | §5 |
| A payment, open, close or payout answers "Payments are paused for an upgrade …" (2.34.0) | Nothing was sent | Not stuck — a controller called `pauseMoney(true)` (§5). It ends with the upgrade or `pauseMoney(false)`; the payer retries the same payment |
| A marketplace job returned `"Settlement failed: …"` and rests in `#Verified` | Nothing moved; the buyer's payment is still in the pool | §6 |
| EVM charge or `openSession` returned `#settlementPending("This EIP-3009 authorization was already broadcast by this canister …")` (2.22.0) | Nothing new was sent; the earlier broadcast named in the text may have paid, and may have been refunded or delivered since | §4 if the earlier tx was a session deposit (the answer does not say; §1, step 1 tells how to see it), else §1 |
| The same, but the text goes on "… in tx … **and settled there**: a receipt was already issued for it …" (2.31.0). Over HTTP the text is not sent: `settlement_pending` with a tx in `transaction` is this, or since 2.34.0 a payment that is still pending: look the tx up. Since 2.34.0 the example serves the same request again instead of answering this | The payer paid once, in that tx, and a receipt was issued for it (or a session opened on it) | Not stuck — never refund or deliver on this answer alone. If the payer says it got nothing, look that tx up in your own records (§1, step 1) |
| EVM charge returned `#settlementPending("EIP-3009 transfer tx … reverted, but the authorization is already used on chain …")` (2.22.0), or `openSession` the same for its deposit | Another tx may have moved the payer's funds to the canister's EVM address; **no receipt, no session** | §1 (charge), §4 (deposit) |
| EVM charge returned `#settlementPending("EIP-3009 broadcast call rejected (…)…")`, or `openSession` `#err(#settlementPending("EIP-3009 deposit call failed and whether it was broadcast is unknown …"))` (2.22.0) | **Unknown**, and there is **no tx hash**: the authorization may or may not have been broadcast | §1 (charge), §4 (deposit) |
| ICP charge `settle()`/`settleFrom()` returned `#settlementPending("Ledger call rejected (…)")` (2.20.0) | **Unknown**: the payer may have been charged; no receipt; the nonce stays locked. 2.21.0, with `setLedgerDedup` on and a `settleFrom` charge: the payer's `settleFrom` with the same payment resolves it | §7 |
| A charge returned `#policyDenied("A settlement with this payment is already in progress — retry this same payment …")` (2.22.0) | Nothing of this payer's is known to have moved: an attempt naming a **different** payer holds this payment | Not stuck — retry the same payment shortly (preferred), or pay anew |
| An EVM charge or session open returned `#policyDenied("Another payment from this payer … is still settling … retry this same payment …")`, or a "Could not check this transfer …" / "The canister's budget for checking payments … is spent …" refusal (2.23.1; over HTTP, `errorReason: "settlement_retry"`) | Nothing was signed or sent | Not stuck — retry the same payment shortly |
| An EVM payer is refused with "This payer's last transfer, sent by this canister, reverted on chain … or has not confirmed yet … refused until …" (2.23.1) | Its sent transfer reverted with the authorization unused (funds moved, a payer with code, or a token paused), or cancelled by the payer (the token's events show it, 2.26.0), or its events could not tell which (2.26.0; before, 5 minutes): an hour. Or the authorization was used and executed first by another transaction (the funds arrived), or the transfer had not confirmed within the polls: 5 minutes | Read the answer the payment got (§1/§4): if another transaction executed the authorization, the payment arrived without a receipt; if it says the events "could not tell which", check the chain. Then wait, or once the cause is fixed lift it with `Gateway.liftEvmPayerCooldown(chainId, token, from)`, or every one with `Gateway.clearEvmPayerCooldowns()` (the example's controller-only methods) |
| An EVM charge, session open, close or sweep failed with "Insufficient ETH for gas …", or is refused with "This canister cannot pay gas on chain … refused until …" (2.23.2) | A stop's refusal sent nothing. The canister's EVM address holds too little of the chain's native token, and every send on that chain is stopped for 10 minutes. The send that failed with "Insufficient ETH for gas" was signed, and a provider may have accepted it | Fund the address (`getEvmAddress()` / the gateway recipient) with the chain's native token, then lift the stop with `Gateway.liftEvmGasStop(chainId)` (the example's controller-only method), or wait 10 minutes; lift only once the top-up is confirmed, since the next send signs. Expired sessions and job payouts the stop refused are retried by their sweeps and go through on the first tick after. The send that failed with "Insufficient ETH for gas" names its signed tx ("refused signed tx 0x…"). Since 2.25.0 a close leg or job payout that failed this way is parked under that tx (the close returns `#settlementPending("EVM … was signed, but the providers refused it for lack of gas …")`): reconcile it with `reconcileSession` (§2) or `reconcileJob` (§6), not by sending it again. Usually it never lands: pay it by hand only once it is shown dead, that is, the hash is not on chain, and the canister's account nonce has moved past it (a transaction the canister sent after it has been mined) or no provider knows the hash (§2, "appears not to have landed"; §6, *A parked tx that never landed*). Earlier versions reopened a payer's close and retried a payout, and a timer close rested in `#closing` with no parked tx: make the same check on that hash first, then §2, "no parked tx". A sweep or other send that failed this way: make the same check before sending the same transfer again. A chain you do not mean to fund belongs out of `evmChains` |
| ICP `openSession` returned `#err(#settlementPending("Deposit rejected (…) … Session … is parked #closing …"))` (2.21.0) | **Unknown**: the deposit is in that session's escrow subaccount, or never arrived | §7 |
| ICP close returned `#settlementPending("Settle leg rejected (…)")` (2.20.0), session rests `#closing` | **Unknown**: the escrow is either intact or already settled to the recipient | §7 |
| ICP close returned `#settlementFailed("Settle: …")` | Nothing moved; session was reverted to `#open` | Not stuck — retry `closeSession` |
| EVM charge returned `#settlementFailed("EIP-3009 transfer reverted on-chain …")` | Nothing moved, nonce unlocked (since 2.22.0 only when the token reports the authorization still unused) | Not stuck — fix the cause (payer balance / paused token), client re-signs fresh |
| A marketplace job rests in `#Settling` after the expiry sweep's refund or settle (2.22.0) | **Unknown**: the transfer call was rejected, and the transfer may have landed | §6 |
| Canister log: "ic402 job …: … failed (…); nothing moved. The sweep tries again at most once an hour; a controller can act sooner." (2.22.0) | Nothing moved; the sweep's retries for that job are backing off | §6 |
| Canister log: "… not sent again — the job is parked #Expired …" (2.22.0) | A refund reverted on-chain: nothing moved, and it is not sent again | §6 |
| A marketplace job's settle returned `#err("Operator paid but buyer remainder refund failed: …")`, or the canister log shows "ic402 job …: settle to the operator: Operator paid but buyer remainder refund failed: …" | The operator was paid; the buyer's remainder is still in the canister's account (EVM: its EVM address). The job is `#Settled`, nothing records the remainder, and GC deletes the job 24 h after it settled | §6 |
| EVM close returned `#settlementFailed("EVM settle failed — nothing broadcast, session reopened (safe to retry)")` | Nothing moved; session is `#open` again | Not stuck — retry `closeSession` |

---

## §1 Charge `settle()` returned `#settlementPending` (EVM broadcast, unconfirmed)

**What happened:** the canister broadcast the payer's EIP-3009 `transferWithAuthorization` and
could not confirm it within the poll budget (or the confirmation RPC failed). The tx hash is in
the error text (2.34.0: over HTTP in the answer's `transaction` field, and controllers can list every
such payment with `Gateway.unconfirmedCharges()`, the example's `listUnconfirmedCharges`: for about a
day after its authorization ran out, and not past an upgrade, so an empty list is no proof that all is
well). The server nonce stays **locked** so that the same challenge cannot be broadcast again: for
24 hours past its expiry since 2.26.0, during which the payer's re-send keeps hearing
`#settlementPending` (after an upgrade the lock goes at the nonce's expiry, default 5 minutes; §7). The
daily-spend reservation was already released.

Since 2.22.0 three more answers land here:

- **A replayed authorization.** The canister broadcasts each EIP-3009 authorization once. A settle
  (or session open) of one it already broadcast sends nothing and answers `#settlementPending`
  naming the earlier tx ("This EIP-3009 authorization was already broadcast by this canister in tx
  …"); the server nonce that call came with is unlocked, since nothing of it moved. Resolve the
  named tx with the steps below. If the text says the broadcast is still in flight (no hash), wait
  for the first attempt's answer.
  2.31.0: this answer, without "and settled there", means no receipt had been issued and no session
  opened for that tx when it was given (the first attempt may still be running). It stays the same after you refund or deliver
  by hand, so it is no sign that something is still owed (step 1).
  A replay of an authorization that ended in a receipt or a session is final, and says so: "… in tx …
  **and settled there**: a receipt was already issued for it …". Anyone can send that replay (the
  authorization is public on chain), so it is not a claim to be paid back. Before, a settled
  payment's replay did not say that it had settled, or, with its nonce used or its window
  closed, asked for a new payment. The canister remembers this in memory: after an upgrade (or once
  10,000 newer authorizations have pushed the entry out, a day past its window at the earliest
  unless all of them came within a day) a replay gets those older answers, or a
  failed simulation, whatever the first payment became. So check your own records first (step 1).
- **A broadcast call that was itself rejected** ("EIP-3009 broadcast call rejected (…): the
  transfer may or may not have been broadcast …"). There is no tx hash to poll. The daily
  reservation is released and the authorization stays claimed, so the canister never sends it
  again. Check the authorization (*Checking an authorization on chain*, below): used → step 4;
  unused → a broadcast copy can still execute until its `validBefore`, so the payer re-pays only
  after that (golden rule 3).
- **A revert after another tx used the authorization.** Anyone can submit
  `transferWithAuthorization`, so the canister's tx can revert because another tx executed the
  same authorization first. When a transfer reverts, settle reads the token's `authorizationState`:
  still unused → `#settlementFailed`, nothing moved; unreadable ("… could not be checked …") →
  `#settlementPending`, go to *Checking an authorization on chain* below. When it reads used,
  settle then reads the token's events for that payer and nonce (2.26.0; before, every "used"
  was the pending answer below):
  - `#settlementFailed("… the payer cancelled the authorization on chain (AuthorizationCanceled),
    so nothing moved …")` → final: nothing moved and nothing can (a cancelled authorization never
    executes). The payer is refused for an hour; it pays again with a fresh authorization after
    that, or once you lift its cooldown.
  - `#settlementPending("… reverted because another transaction had already executed the same
    authorization …: the payment ARRIVED through that transaction …")` → the funds are at the
    canister's EVM address (or the split it settled to), with no receipt: step 4 directly, no
    re-poll needed.
  - `#settlementPending("… reverted, but the authorization is already used on chain … and the
    token's events could not tell which (…). Funds may have arrived …")` → the event read failed,
    found nothing in its window, or found the nonce used without the signed transfer. Go to
    *Checking an authorization on chain* below.

**Do:**

1. **Look for what this payment already got**, before anything else. The payer may have sent it twice
   and lost the first answer, or someone may be replaying a payment that was dealt with. Take the tx in
   the answer, the payer and the amount, and check:
   - **A receipt or a session**, in your own records (receipts, orders, grants, jobs by receipt;
     sessions by `evmDeposit.txHash`). If it has one, the payment is complete: do not refund it or
     deliver it a second time. To resend what was bought, send it only to the account or address it
     was first delivered to, or to someone who signs a message you choose with the paying address.
     Knowing the tx or the authorization proves nothing: both are public on chain.
   - **A session deposit**: the tx is in `listPendingEvmDeposits()`, or the payer was opening a
     session with it (the replay may have come in as a charge). Stop here and go to §4. Never
     `sweepEvm` it from this section: `reconcileEvmDeposit` may have refunded it already, or would
     refund it again.
   - **An earlier refund or delivery by hand**: in your notes, a `#refunded` answer from
     `reconcileEvmDeposit`, or on a block explorer a transfer of that amount from the canister's EVM
     address to `authz.from` after the tx (it may also be another payment's: compare it with your
     records). If there is one, stop: nothing more is owed.
2. **None of these: do not deliver value yet.** Nothing is owed to the payer yet either.
   **Re-poll by tx hash** — `confirmEvmTransaction(chainId, txHash)` (read-only, never
   broadcasts), or a block explorer. `confirmEvmTransaction` is a `Gateway` library method — a
   receipt poll; the reference example calls it internally for job reconciliation (its
   `evmConfirmHook`) but does **not** expose a public endpoint — expose one controller-gated, or use
   an explorer. `#pending` means the providers agree it is not mined yet; `#err` (2.26.0: also
   when the last poll ended in a provider error or a disagreement, which used to be `#pending`)
   means the chain could not be read. Both mean "status unknown": poll again, never re-send.
3. **If it stays pending**: keep polling. Only after the authorization's `validBefore` has passed
   (golden rule 3) is it safe to have the payer re-pay with a fresh signature.
4. **If it confirmed** (`status == 1`): the payment arrived, but no receipt was issued and there is
   **no in-band API to mint one retroactively**. First see where it went: the `to` of the tx's
   `Transfer` event.
   - **To the canister's EVM address** (`settle`, `settleFrom`): operator decision, out-of-band:
     deliver the value manually, or refund the payer via `sweepEvm(chainId, token, authz.from,
     amount)`. Do not do both.
   - **To a split** (`settleToSplit`): the canister never held the payment. The whole amount is at the
     split's address; when someone distributes the split, the finder gets its share and the canister
     only the rest. **Never `sweepEvm` the full amount**: it would come out of other payers' session
     deposits in the canister's address. Deliver the value manually; that is the right end in most
     cases. If you must refund: have the split distributed (anyone can, on the 0xSplits push split),
     check on chain that the canister's share arrived, and `sweepEvm` at most that share to
     `authz.from`. The finder's share never reaches the canister: agree with the payer who returns it,
     and never take it out of the canister's address beyond revenue you know is yours.
5. **If it reverted**: the canister's tx moved nothing, but another tx may have executed the same
   authorization. Check the authorization (below). Unused: no funds moved, but the old authorization
   is public and anyone can still submit it, so the payer signs a fresh one only once the old one's
   `validBefore` has passed, or after cancelling it on chain (golden rule 3). Used: handle it as step 4.

**Checking an authorization on chain (2.22.0).** Read the token contract's view
`authorizationState(address authorizer, bytes32 nonce)` (a block explorer's *Read Contract* tab,
or an `eth_call`). `authorizer` is the payer's address (`authorization.from`); `nonce` is the
authorization's 32-byte nonce, from the payer's signed payment.
- `false`: no tx has executed it. Nothing moved; it can still execute until `validBefore`.
- `true`: a tx executed it, or the payer cancelled it. After a revert ic402 now reads the token's
  events itself (2.26.0) and answers cancelled or arrived when they are clear; you need the
  steps below only when its answer says the events "could not tell which". Read the token's
  events for that authorizer and nonce: USDC emits `AuthorizationUsed` for an execution and
  `AuthorizationCanceled` for a cancellation (confirm your token does).
  - `AuthorizationCanceled`: nothing moved.
  - `AuthorizationUsed`: look at the `Transfer` the same transaction emits right after it. From the
    payer to the signed `to` (the canister's EVM address, or for `settleToSplit` the split), of the
    signed value: the payment arrived. Check for a receipt first (step 1); if there is none, it is
    step 4 (deliver or refund, not both; a payment to a split is never refunded in full from the
    canister's address).
    Anything else: the payer used that nonce with another authorization it signed (an EIP-3009
    nonce belongs to the payer, not to one authorization), so nothing reached the canister through
    this payment.
  ic402's own read covers the 500 blocks up to the reverted transaction's block; an execution
  mined after the revert, or a transfer that waited longer than that to be mined, falls outside
  it.

**Do NOT:** re-submit the same authorization (single-use on-chain), or hand out a fresh 402
challenge to the same payer for the same purchase while the original tx can still mine.

## §2 Session stuck in `#closing` (parked EVM close)

**What happened:** an EVM session close is two legs — settle `consumed` → recipient, then refund
the remainder → payer — and one leg broadcast without confirming (parked, tx hash recorded
in-heap), had its send call rejected after it may have broadcast (parked with no hash, since the
2.25.0), reverted, or failed pre-broadcast on a path that couldn't safely reopen. The session is
deliberately parked in `#closing` (since 2.33.0 a close that sent nothing at all always reopens
the session, whoever asked for it): `closeSession`/`forceCloseSession` reject it (re-closing risks
a double-pay from the shared pool), and `#closing` sessions are never GC'd.

**Decision tree:**

1. **First, always:** `reconcileSession(sessionId)` — **confirm-only**; it re-polls the parked tx
   and **never broadcasts**. Outcomes:
   - `#ok("Refund confirmed …")` or `#ok("Settle confirmed … (no remainder)")` → done. The
     session is `#closed`, the EVM pool allocation is released, and the payer's daily-spend
     reservation is credited back. Nothing else to do.
   - `#err("Settle confirmed on-chain but the remainder refund is unsent — forceResolveSession +
     sweepEvm to return it")` → the settle leg landed but the refund was **never sent** and
     cannot be auto-broadcast by a confirm-only tool. Record `deposited − consumed` and the
     payer's EVM address from the session **now**, then `forceResolveSession(sessionId)`, then
     `sweepEvm(chainId, token, payerEvmAddress, deposited − consumed)` to return the remainder.
   - `#err("Parked close tx still pending …")` → wait and re-run. Stays parked; safe. 2.22.0: an
     ambiguous send (e.g. "nonce too low", an RPC error after dispatch) also parks here, and a tx
     that never reached a mempool never confirms. Before `forceResolveSession` + `sweepEvm` on a
     parked tx, check on chain that the canister's account nonce has moved past it, or that no
     provider knows the hash; otherwise the parked tx can still land and the sweep pays twice.
   - `#err("Parked settle tx appears not to have landed (…) — verify on chain before forcing. Only
     if a block explorer shows it never landed: forceResolveSession, then sweepEvm what is owed: …")`
     (or "Parked refund tx …"; 2.22.0) → the account nonce the parked tx was signed with has been
     used by another tx, and the providers **agree** there is no receipt for it. It is reported only
     on that agreed answer: providers that disagree, an RPC error or no answer leave it "still
     pending". It is still not proof — a lagging pair of providers can agree on "no receipt" for a
     mined tx — so the session stays parked and the decision is yours. Confirm on a block explorer
     that the hash was never mined, then `forceResolveSession` + `sweepEvm` the amounts the answer
     names (settle leg: `consumed` → recipient and the remainder → payer; refund leg: the remainder
     → payer).
   - `#err("A close of this session is still in flight — call again once it returns")` (2.22.0) →
     a close of this session is running. Nothing changed; wait for it to return and re-run.
     `forceResolveSession` gives the same answer.
   - `#err("Parked close tx reverted on-chain; no funds moved — use forceResolveSession")`, or (2.34.0)
     `#err("Parked refund tx reverted on-chain: the remainder is still here and owed to the payer. …")` →
     the parked leg reverted: whatever that leg was moving is still in the pool. Work out what is owed
     from the session record (settle leg reverted ⇒ `consumed` → recipient AND remainder → payer
     both still owed; refund leg reverted ⇒ only the remainder → payer is owed — the settle leg
     had already confirmed), then `forceResolveSession` + `sweepEvm` each owed amount.
   - `#err("Confirm RPC failed …")` → transient; retry later. Since 2.26.0 this also covers a
     receipt read that ended in a provider error or a disagreement (it used to read "still
     pending").
   - `#err("Session is #closing with its settle leg parked, but that leg's send was rejected and no
     tx hash came back …")` (or "refund leg"; 2.25.0) → the close's send call was
     rejected after the transfer may have been broadcast (for example, the canister could not
     decode the EVM-RPC canister's reply), so nothing tells whether it went out. On a block
     explorer, look for a transfer from the canister's EVM address to the leg's destination sent
     at or after the close (settle: `consumed` to the session's recipient; refund:
     `deposited − consumed` to the payer's EVM address). If none landed, wait until the canister's
     account nonce has moved past the rejected send (a transaction the canister sent after the
     close has been mined): until then that transfer can still land. Then `forceResolveSession`,
     and `sweepEvm` only what did not land of the amounts the answer names (after a settle leg, the
     payer's remainder was never sent).
   - `#err("Session is #closing but has no parked tx — use forceResolveSession")` → since 2.22.0
     a close still in flight gets the answer above instead, so no close is running. No leg is
     parked, which does **not** prove that nothing was broadcast: the close ended on a path that
     records no tx (a settle that reverted, a refund that failed before broadcast after a
     confirmed settle, or before 2.33.0 a timer close whose leg failed before broadcast), or the parked hash was
     lost across an upgrade (§5), or, before 2.25.0, a leg's send call was
     rejected after it may have broadcast. Determine on-chain what DID happen (the deposit tx and
     any confirmed settle tx are in the session record / prior receipts; look for transfers from
     the canister's EVM address to the recipient and to the payer since the close), then
     `forceResolveSession` + `sweepEvm` only the amounts still owed. If the missing leg failed with
     "Insufficient ETH for gas" (before 2.25.0, which parks it under its signed
     tx), check the canister's EVM address for that transfer before sweeping: a provider may have
     accepted the signed tx the error names while two refused it. Sweep only once that tx is not on
     chain and the account nonce has moved past it (or no provider knows it), as above.
2. **`forceResolveSession(sessionId)`** — controller-only state assertion: flips `#closing` →
   `#closed` so GC can reclaim the record. It **moves no funds** — every owed amount must be
   returned via `sweepEvm` by hand. Extract `deposited`, `consumed`, `payerEvmAddress`,
   `tokenAddress`, `chainId` from the session **before** forcing (the record becomes GC-eligible
   ~24 h after).
   - As of **v2.5.5**, `forceResolveSession` releases the session's EVM pool allocation
     (`EvmEscrowManager.deallocate`) and credits back the payer's unconsumed daily-spend reservation
     — the same finalize path (`finalizeClosedSession`) that `reconcileSession` uses — so it no
     longer leaks pool headroom under a live `setEvmPoolCap`. It still moves **no on-chain funds**:
     any owed USDC must be returned with `sweepEvm` (above). Earlier versions DID leak the allocation
     permanently (`gcClosedSessions` only deletes the record); upgrade before relying on this hatch
     at scale.
   - As of **v2.17.3**, forcing a **live ICP close** (one suspended between its ledger awaits) no
     longer double-credits the daily limit when that close then succeeds: its transfers still run,
     and it skips its own `#closed` + daily release. If its settle fails, it reopens the session as
     before. Forcing also refreshes `lastActivityAt`, so the record keeps a full 24 h
     before GC.
   - As of **2.22.0**, `forceResolveSession` refuses a session whose close is still in flight, on
     either rail ("A close of this session is still in flight — call again once it returns"), so
     the live-close case above no longer arises. On an **ICP** session it records `deposited −
     consumed` as owed to the payer: the payer recovers it with `recoverEscrow` (§3), and the
     record is kept until then.

**Do NOT:** call `closeSession`/`forceCloseSession` on a `#closing` session (rejected by design),
or manually re-send a transfer for a leg whose parked tx is still `#pending` on-chain.

## §3 ICP close: refund leg failed (`recoverEscrow`)

**What happened:** an ICP session close settled `consumed` to the recipient, but the refund
transfer back to the payer failed (a transient ledger error) or, since v2.17.4, was rejected (the
ledger unreachable, for example mid-upgrade). The session was still marked `#closed` and (since v2.17.4)
the payer's daily reservation released; the remainder sits in the session's **per-session ICRC-1 escrow subaccount**
(`sha256("ic402-escrow" ++ sessionId)` under the canister's principal). The error text says so
explicitly. When the expiry sweep made the close, nobody sees that text: since v2.18.0 the session is
counted in `sessionCounts().refundOwed` (in the example, `health().sessions.refundOwed`), and
`refundOwedToStable()` lists the session ids with the escrow balance the close left. It is a library
method; the reference example does not expose it, so wire a controller-gated query returning
`gate.refundOwedToStable()` if you need the ids in-band. Contact those payers.

**Do:** `recoverEscrow(ledger, sessionId, amount)` — refunds from the escrow subaccount **to the
payer only** (the library hard-codes the destination and requires `caller == session.payer`; it
caps `amount` at `deposited − consumed`). To tell the payer what moved, use
`recoverEscrowReceipt` (2.23.0) instead: the same call, returning the amount actually paid, the
fee, and what the entry still owes (`owedLeft`; 0 means nothing more can be recovered). Do not
recompute the caps yourself.

> **Changed in 2.22.0:** `recoverEscrow` pays only against the session's **refund-owed entry**
> (the list `refundOwedToStable()` returns). No entry, nothing to recover. Each recovery is capped
> at the entry less the ledger's **current** fee (and at `deposited − consumed`), and reduces the
> entry by what it paid plus that fee, so the payer's total never exceeds the entry. One recovery
> per session runs at a time. `ledger` must be the session's own ledger (resolved from its token);
> any other is refused. Entries are written by a close whose refund failed, by `reconcileSession`
> (§7) and by `forceResolveSession` (`deposited − consumed`, fee 0, since it cannot ask the
> ledger).

> **Changed in v2.17.3:** `recoverEscrow` accepts **`#closed` only**. `#closing` and `#expired` are
> refused: a close is in progress for them, and a recovery that lands mid-close drains the escrow
> under the close's settle (which then fails and reopens the session; repeated, the merchant's
> consumed share is recoverable too). Exits:
> - **ICP `#closing` at rest** (a settle rejected with an unknown outcome, since 2.20.0; a close
>   interrupted by a trap; or one left by an earlier version): controller **`reconcileSession(sessionId)`
>   first** (§7). It reads the escrow and either reopens the session (the settle never landed) or
>   closes it with the remainder owed, after which the payer runs `recoverEscrow`. Use
>   `forceResolveSession` only if reconcile cannot decide (the ledger stays unreachable), and only
>   after checking the ledger yourself (2.22.0: forcing records `deposited − consumed` as owed, so the
>   payer can then `recoverEscrow` it). **If the settle did not land, `forceResolveSession` strands the
>   recipient's `consumed` share**: `recoverEscrow` returns at most `deposited − consumed` to the
>   payer. Move the rest to the recipient with `sweepIcp` from that session (2.34.0; before, no
>   library call could), **after** the payer has recovered theirs: until then `sweepIcp` refuses. If the
>   payer cannot act, see "Moving ICP by hand".
> - **`#expired` at rest with its escrow intact** (a sweep close that never ran before 2.17.3, or
>   one restored across an upgrade): the payer's `closeSession` or the controller's
>   `forceCloseSession` closes it normally — the close guard refuses only `#closed`/`#closing`. Do
>   NOT do this to an `#expired` an earlier version already settled: its settle fails on the drained
>   escrow and reopens it into the sweep loop — leave those to GC. **2.22.0:** the GC no longer
>   deletes `#expired` records (one can still hold funds), so such a record now stays, and keeps
>   the session sweep's timer running. If you upgrade from a version before 2.17.2, let the old
>   version's GC remove them first (24 h after their last activity).

Practical notes, all code-derived:

- **Scope: `recoverEscrow` is ICP-escrow ONLY.** EVM session deposits live in the canister's
  **shared EVM pool** (one tECDSA address for everything — [`security-model.md`](security-model.md)
  §6); there is no per-session EVM account to recover from. For EVM use §2 (`reconcileSession` /
  `forceResolveSession` + `sweepEvm`) or §4 (`reconcileEvmDeposit`).
- **Exposure:** `Gateway.recoverEscrow` is a library method. Since 2.22.0 the reference example
  (`example/main.mo`) exposes it as `recoverEscrow(sessionId, amount)`, for the payer: it passes
  `msg.caller` as `caller` and its one ICP ledger, and the library enforces payer-only and the
  session's own ledger from there. Before 2.22.0 it did not; a consumer adds it the same way.
- **From a client:** `SessionHandle.recoverEscrow(amount?)` or `Ic402Client.recoverEscrow(sessionId,
  amount?)` in `@ic402/client`, and the MCP tool `recover_escrow`, call the method the example
  exposes. Without an amount they ask for all that is owed, which the library caps.
- **Amount vs. ledger fee:** the refund is an `icrc1_transfer` with `fee = null` (`Escrow.refund`),
  so the
  ledger deducts its fee **on top of** `amount` from the subaccount. The subaccount holds
  `deposited − consumed − settleFee` (one fee was already spent settling, when `consumed > 0`) —
  so requesting the full `deposited − consumed` cap will typically fail with `InsufficientFunds`.
  Query `icrc1_balance_of({ owner = <canister>; subaccount = ?sha256("ic402-escrow" ++
  sessionId) })` and request `balance − fee`. Since 2.22.0 the most one call can recover is the
  entry less the current fee. An entry a close or `reconcileSession` wrote is the escrow balance the
  close left, so `entry − fee` empties it in one call, whatever the fee was at the close. An entry
  `forceResolveSession` wrote is `deposited − consumed`, one settle fee more than the escrow holds
  when the settle had landed: request `balance − fee` there. Either way, a recovery that leaves one
  fee or less of the entry clears it, and an entry already at one fee or less (a forced session's
  remainder the fee exceeds, or one the fee rose past) is cleared by the next recovery attempt,
  which answers "Nothing left to recover: …" and moves nothing.
- **Time window:** `recoverEscrow` needs the session record and its refund-owed entry. Since
  2.22.0 `gcClosedSessions` removes `#closed` records only (never `#expired`, a close not yet
  finished), **24 h after `lastActivityAt`**, and never one that still has an entry, so a record is
  kept until its payer has recovered. **Persisting `refundOwedToStable()` and restoring it with
  `loadRefundOwed` is required since 2.22.0** (the reference example does; see
  [`upgrade-safety.md`](upgrade-safety.md)): entries an upgrade drops leave those payers'
  remainders in the (deterministically derivable) subaccount with **no in-band method left to move
  them**; `recoverEscrow`'s "Nothing is owed" answer names that case. A controller holding a copy of
  the lost entries can put them back with `loadRefundOwed` (it replaces the whole set). The same
  holds, with no entry to begin with, for:
  - a refund that failed before the canister ran 2.18.0 (not retroactive), and an ICP session
    forced before 2.22.0. Those `#closed` sessions cannot use `recoverEscrow` from 2.22.0 on;
    settle them by hand (§5, *Upgrading from before 2.22.0*).
- **An entry whose escrow is empty (`clearRefundOwed`, 2.22.0):** a refund the close reported as
  failed can have landed after all (a reject with an unknown outcome). Its entry then stays in
  `sessionCounts().refundOwed` and keeps the record from the GC for good. Query the escrow balance
  first; only if it holds no more than one ledger fee (which no transfer can move), the controller
  calls `clearRefundOwed(sessionId)`. It moves no funds; afterwards `recoverEscrow` refuses the
  session and its record is GC-eligible. It is a library method; since 2.22.0 the reference
  example exposes it, controller-only. Wire it controller-gated.

## §4 Inbound EVM deposit broadcast-but-unconfirmed at `openSession` (no session)

**What happened:** `openSession` on an EVM rail broadcast the deposit's
`transferWithAuthorization` but could not confirm it. **No session was created**, the pool
reservation was released, and the deposit was recorded in the (transient, in-heap)
pending-deposit tracker keyed by tx hash. If the tx later mines, the payer's USDC lands
**unattributed in the shared pool**.

**Do:** `reconcileEvmDeposit(txHash)` — note this one, unlike `reconcileSession`, **does
broadcast** (the refund leg) on confirmation. Outcomes:

- `#refunded(refundTxHash)` → the deposit had mined; the full amount was refunded (confirmed
  on-chain) to the payer's EVM address. Done — the payer can open a fresh session.
- `#reverted` → the deposit never landed; nothing to refund. The tracker entry is dropped, so note the
  deposit first: its authorization is unused but public, and anyone can still submit it until its
  `validBefore`. The payer re-signs and opens a new session once that has passed, or after cancelling the
  old authorization on chain (golden rule 3); a deposit that arrives after the entry is gone has to be
  returned with `sweepEvm`. It covers a deposit tx that reverted and, since
  2.22.0, one that appears not to have landed (its account nonce was used by another tx, and the
  providers agree there is no receipt); either way only while the token reports the deposit's
  authorization unused. (Before 2.25.0 a revert alone dropped the entry, even
  when another tx had executed the authorization and the deposit had arrived.)
- `#reverted` also when the deposit tx reverted, its authorization reads used, and the token's
  events show the payer cancelled it (2.26.0): nothing arrived and nothing can.
- `#err("deposit tx reverted because another transaction had already executed its authorization:
  the deposit ARRIVED through that transaction …")` (2.26.0) → the events show the deposit
  arrived at the canister's EVM address. Return it with `sweepEvm` to the payer's EVM address. The
  entry is kept, as below: note the tx hash as handled.
- `#err("deposit tx reverted, but its authorization is used on chain … and the token's events could
  not tell which …")` (2.26.0; 2.25.0 without the last part)
  or `#err("deposit tx appears not to have landed (…), but its authorization is used on chain …")`
  (2.22.0; the events are not read here, since there is no reverted tx to anchor the window) →
  the canister's deposit tx moved nothing, but another tx executed the
  authorization (anyone can submit it) or the payer cancelled it. The entry is kept. Check the authorization (§1, *Checking
  an authorization on chain*): if the deposit arrived, return it with `sweepEvm` to the payer's
  EVM address. The tracker has no delete, so the entry keeps answering this way and counting in
  `pendingEvmDepositCount()` until an upgrade wipes the tracker: note the tx hash as handled.
  `#err("deposit tx reverted; whether its authorization was executed by another transaction could
  not be checked …")` or `#err("deposit tx appears not to have landed (…); whether its
  authorization was executed by another transaction could not be checked …")` → the entry is
  kept; retry later.
- `#err("receipt poll failed: Receipt read failed (…) …")` (2.26.0) → the receipt reads ended
  in a provider error or a disagreement: the chain could not be read. Before, this answered
  `#stillPending`. The entry is kept; retry later.
- `#err("receipt poll rejected: … — the entry is kept; retry reconcile")` (2.25.0) →
  the receipt read was itself rejected (for example, a reply the canister could not decode). The
  entry is kept; retry later. Before, such a reject lost the entry: a retry answered `#notFound`
  and `pendingEvmDepositCount()` dropped, so check the deposits listed before an upgrade against
  what you reconciled.
- `#stillPending` → deposit tx not yet mined; entry retained — retry later.
- `#notFound` → not tracked: wrong hash, already reconciled by an earlier or concurrent call (the
  entry is claimed synchronously exactly so two reconciles can't double-refund), or the tracker was
  wiped by an upgrade (§5). If the hash comes from an "already broadcast" answer (§1), it was not
  wiped: an upgrade forgets those answers too. Then the deposit was refunded already, its refund is
  the parked tx of an `#err` below, its tx reverted (below), its open is still running, or it was a
  charge (§1, step 2): do not `sweepEvm` before you know which. For the upgrade case: the tx hash
  from the client's `#settlementPending` error is the only trace — verify it on-chain; if it mined
  and you have not refunded it, refund manually via `sweepEvm` to the payer's EVM address.
- `#err("refund reverted on-chain …")` / `#err("refund failed (nothing broadcast): …")` → entry
  restored; retry `reconcileEvmDeposit` later.
- `#err("refund broadcast but not confirmed (tx …) — verify on-chain before retrying to avoid
  double refund")` → **fund-safety branch**: the refund itself is now the parked tx, and the
  tracker entry is deliberately **not** restored (a retry returning `#notFound` is intentional —
  restoring would risk a double refund). Poll the *refund* tx hash on-chain: if it landed, done;
  only if it is terminally dead may you `sweepEvm` the amount to the payer manually.
- `#err("refund send was rejected (…) and may have been broadcast; no tx hash came back …")`
  (2.25.0; also in the canister log) → the same **fund-safety branch** with no hash:
  the deposit had mined, and the refund's send call was rejected after the refund may have gone
  out. The entry is deliberately not restored. On a block explorer, look for a transfer of the
  deposit's amount from the canister's EVM address to the payer's, sent at or after the call; only
  if none landed and the canister's account nonce has moved past the rejected send (a transaction
  the canister sent after the call has been mined), `sweepEvm` it to the payer. Until then the
  refund can still land.
- `#err("refund tx 0x… was signed, but the providers refused it for lack of gas; … the refund may
  have gone out …")` (2.25.0; also in the canister log) → the same branch, with the
  hash: two providers refused the signed refund, but a third may have accepted it. The entry is not
  restored. Fund the canister's EVM address and lift the gas stop (triage), then check that hash on
  chain; only if it never landed and the canister's account nonce has moved past it (a transaction
  the canister sent after it has been mined) or no provider knows the hash, `sweepEvm` the amount
  to the payer. Before, this answered "refund failed (nothing broadcast)" and restored the entry,
  so a retry signed the refund again.

`listPendingEvmDeposits()` enumerates tracked entries (payer, EVM address, chain, token, amount,
age) for triage; `pendingEvmDepositCount()` is the watch metric.

**A deposit that reverted after another tx used its authorization (2.22.0).** No session exists
and the deposit is **not** tracked, so `reconcileEvmDeposit` cannot reach it. Since 2.26.0 the
open reads the token's events when the authorization reads used:
- `#err(#settlementFailed("EVM deposit reverted on-chain (tx …) and the payer cancelled the deposit
  authorization on chain …: no funds moved …"))` → nothing arrived; nothing to do.
- `#err(#settlementPending("EVM deposit tx … reverted because another transaction had already
  executed the deposit authorization …: the deposit ARRIVED …"))` → the deposit is in the shared
  pool: return it with `sweepEvm` to the payer's EVM address.
- `#err(#settlementPending("EVM deposit tx … reverted, but the deposit authorization is already
  used on chain … the token's events could not tell which …"))` (or "… could not be checked …")
  → check the authorization (§1, *Checking an authorization on chain*) with the payer's address and
  the deposit authorization's nonce. If it was executed, return the deposit with `sweepEvm` as
  above. If it was cancelled, nothing arrived; if it is unused, nothing has arrived yet, but it can
  still execute until its `validBefore` (golden rule 3).

**A deposit call that failed with an unknown outcome (2.22.0).** `openSession` returned
`#err(#settlementPending("EIP-3009 deposit call failed and whether it was broadcast is unknown …"))`.
Before 2.22.0 this was `#settlementFailed`. No session exists, nothing is tracked and there is no
tx hash; the authorization stays claimed, so the canister never broadcasts it again. Check the
authorization as above and handle it the same way. A confirm call that is itself rejected during
the open is "confirmation unavailable": the deposit is tracked, and `reconcileEvmDeposit` handles
it as above. A rejected `authorizationState` call after a revert answers "could not be checked".

**Do NOT:** have the payer re-sign the same or a fresh deposit authorization while the original
deposit tx is still pending (golden rule 3), and do not `sweepEvm` a "refund" for a deposit that
`reconcileEvmDeposit` can still handle — the in-band path is double-refund-safe; the manual path
is not.

## §5 Before an upgrade

An upgrade wipes the **transient** recovery state (it is not in the stable snapshots): the EVM deposits
waiting for confirmation (§4), the transaction hashes that session closes wait on (§2), the list of
payments that got no receipt (§1), the record of which EIP-3009 authorizations were already broadcast
(2.22.0: after an upgrade each can be broadcast once more; the token refuses a used one) or settled
(2.31.0, §1), and the pause and drain switches themselves. Session **records**, including those in
`#closing`, owed refunds and EVM pool allocations survive.

**Before every upgrade** (2.34.0; the reasons are in [`upgrade-safety.md`](upgrade-safety.md), "Before
every upgrade"). The example exposes each step to its controllers under these names:

1. `pauseMoney(true)`. Nothing new is charged, opened, closed or paid out, on either rail.
2. Poll `moneyInFlight()` until `payments` and `jobPayouts` are **0**: what was running has finished.
3. `reconcileEvmDeposit(txHash)` for each of `listPendingEvmDeposits()` until `evmDeposits` is **0**. A
   deposit §4 reports as "appears not to have landed … used on chain" stays counted after you have
   handled it; upgrading drops it.
4. `listUnfinishedSessions()`: run `reconcileSession` on each EVM session with a `parked` transaction.
   **Leave ICP sessions in `#closing` alone**: they survive the upgrade, and `reconcileSession` finishes
   them once the ledger answers. Do not use `forceResolveSession` to get the count to zero: on an ICP
   session it records only the unspent part as owed, and the consumed part stays in the escrow until you
   move it with `sweepIcp`, which you can do only once the payer has recovered theirs.
5. Save the output of `listUnfinishedSessions()` and `listUnconfirmedCharges()`. The upgrade forgets the
   hashes in them, and §1 and §2 start from those.
6. Upgrade. The pause ends with it. To call the upgrade off: `pauseMoney(false)`.

The IC gives the canister no warning of an upgrade, so this is for you to run; nothing does it for you.

On a version before 2.34.0 there is no pause. `setEvmDrainMode(true)` refuses new EVM session deposits
only: charges, closes and payouts go on, so also stop your own routes or wait for a quiet moment.

If you upgraded **without** this: pending deposits are recoverable only via the tx hash in each client's
`#settlementPending` error (§4 `#notFound` branch); `#closing` EVM sessions via §2's no-parked-tx branch.

**Upgrading from before 2.22.0.** Read the CHANGELOG's 2.22.0 upgrade notes first. Two of them
concern funds that may need moving by hand:
- **ICP sessions `#closed` without a refund-owed entry** cannot use `recoverEscrow` any more (§3).
  Before upgrading, compare `refundOwedToStable()` with your `#closed` ICP sessions whose escrow
  still holds funds, and settle those by hand. From now on, persist the entries (§3).
- **If you called `setEvmDerivationPath` before 2.22.0,** session deposits, refunds and reconciles
  were signed from the **empty-path** address, not your configured one (sessions kept the sender
  built at construction). Check the empty-path address for funds and gas left there.

Sessions opened before 2.22.0 with a symbol, `icp:*` or other text keep closing on the ledger
they did: the stored token resolves to the first configured ledger, as 2.21.0 opened it. A stored
principal text that is not a configured ledger fails closed at close, reconcile and `recoverEscrow`
(the session stays as it was). That has two causes, and the refusal names both: the ledger was
removed from the configuration, or the session was opened before 2.22.0 with a principal that was
never configured, so its deposit is on the ledger that was then first. **Close the second kind
before upgrading.** After the upgrade, check which ledger holds the session's escrow subaccount
before changing the configuration; do not simply configure the stored ledger, or the close reads
an empty escrow. Marketplace jobs: §6, *Upgrading to 2.22.0*.

## §6 Marketplace job stuck in `#Verified` (operator payment failed)

**What happened:** `settleJob` reserved `#Settling`, the payment to the operator failed (an ICRC-1
error such as a short pool, or an EVM job whose operator never called `setEvmPayout`; only the
operator of a registered service can), and the job was rolled back to `#Verified`. No funds moved. (An EVM payment that was signed but refused for gas
is not rolled back: a provider may have accepted it, so the job parks `#Settling` under its tx,
for `reconcileJob`; see below.) Before v2.17.6 nothing could move a `#Verified` job.
Since 2.22.0 the expiry sweep settles a `#Verified` job on its own (one whose dispute window
just ended, or one an earlier settle left behind), with the retries below; a job needs you when
its retries are backing off, or its payment reverted on-chain.

**Do:** fix the cause, then the controller calls `resolveDispute(jobId, false)` to retry the
settle, or `resolveDispute(jobId, true)` to refund the buyer instead (net of the ledger fee). Each
path reserves `#Settling` before its transfer, so a concurrent call aborts rather than paying twice.
`resolveDispute` is a library method; since 2.22.0 the reference example exposes it,
controller-only. Wire it the same way in your canister.

**The sweep's automatic retries (2.22.0).** A refund or operator payment that fails definitely
(an ICP ledger `#Err`, or an EVM send refused before broadcast) is retried at every sweep tick,
5 times in all, then at most once per hour of the job's age. A failure no retry can fix as things
are (no transfer hook, an unparseable chain, no operator payout address, no token, no assigned
operator, a buyer with no rail, an EVM-rail buyer that is not a 20-byte address) goes straight to
the hourly retry. A busy EVM sender is retried at the next tick and not counted, and so (2.23.2)
is a send refused by a chain's gas stop ("This canister cannot pay gas on chain …"). The signed send
that failed with "Insufficient ETH for gas" and set the stop is neither counted nor retried: a
provider may have accepted it, so the job parks under that tx (`#Settling`; an expiry refund
`#Expired`), for `reconcileJob` (usually it never lands: *A parked tx that never landed*, below).
Before 2.25.0 it was counted, and the sweep sent it again. Every outcome
other than success is logged; a counted failure reads "ic402 job …: … failed (…); nothing moved.
The sweep tries again at most once an hour; a controller can act sooner." (or names the next tick
while under 5). The retry state is in memory: an upgrade, or `resolveDispute` on the job, clears
it. A job still waiting keeps the sweep at its 60 s cadence. To act sooner, fix the cause, then:
- `#Verified`, `#Submitted` or `#Disputed`: `resolveDispute` (above).
- `#Pending`, `#Assigned` or `#Computing` past its `expiresAt` (its expiry refund keeps failing):
  `resolveDispute(jobId, true)`, the controller's "refund now". With `false`, or before expiry,
  those states are refused ("Job (status: …) can only be refunded, and only once past its
  expiry").

**A controller refund that fails (2.22.0).** It puts the job back as it was, except that a
`#Verified` job comes back `#Disputed`: you chose the refund, so the sweep must not pay the
operator; it refunds a `#Disputed` job at `expiresAt`, and `resolveDispute` accepts it again.
A refund that cannot work as configured ("Refund unavailable: …" — no transfer hook or chain, or a
buyer with no refundable rail) is the exception: nothing could ever move the job again, so it stays
`#Settling`. Nothing moved; refund the buyer by hand (EVM: `sweepEvm`; ICP: `sweepIcp` from `#main`), then
`resolveJob(jobId, #Refunded)`.

**A transfer that reverted on-chain is never sent again automatically (2.22.0).** Whatever made it
revert would most likely do so again, and each try signs and pays gas. `health().jobs.parked`
counts these jobs with the parked ones.
- **A refund that reverted** (at expiry, or a controller's `resolveDispute(jobId, true)` on a job
  in any status): the job is parked `#Expired` carrying the reverted tx (the log says "… not sent
  again — the job is parked #Expired …"). Refund the buyer by hand (`sweepEvm`), then
  `resolveJob(jobId, #Refunded)`.
- **An operator payment that reverted:** the job goes back to `#Verified` carrying the reverted tx,
  and the sweep skips it. `resolveDispute(jobId, false)` sends the payment again (your decision; it
  drops the record), `resolveDispute(jobId, true)` refunds the buyer instead, and `resolveJob`
  closes it if you have paid by hand. This survives an upgrade: the record is on the job.

**A job parked `#Settling` by the expiry sweep (2.22.0).** A refund at expiry, or a settle to the
operator, whose transfer call is *rejected* has an unknown outcome: the transfer may have landed.
The sweep parks the job `#Settling` and goes on. Check the ledger (or chain) for the transfer, then
`resolveJob(jobId, …)` with the status that matches what happened (`#Refunded` / `#Settled`); if
it did not land, pay it by hand first (EVM: `sweepEvm`; ICP: `sweepIcp` from `#main`). `resolveJob` moves no funds. `expireJobs()` returns only the
jobs it refunded, or left `#Expired` with a pending refund parked on them. If the operator payment
did land, also refund the buyer's remainder before `resolveJob(jobId, #Settled)` (next paragraph):
a rejected payment stops the settle before that refund too.

**A parked operator payment that confirms while the buyer is owed a remainder.** `settleJob` refunds
the buyer what is left after the operator's cost (`amount − fee − actualCost − fee`, when positive:
an Upto job, or any job whose `actualCost` is below its price) only after the operator payment
confirms. A payment that parked (`#Settling` with a parked tx) stopped before that refund, so
`reconcileJob` does not finalize it when the payment confirms. It answers
`#err("Settle confirmed on-chain, but the canister never sent the buyer's remainder (N). The job
stays #Settling until resolveJob: if you have already refunded it by hand, call resolveJob(jobId,
#Settled); if not, refund the buyer by hand first (tx …)")`, and the job keeps its parked tx, so GC
keeps it. The answer repeats on every call until `resolveJob`, so check your own records before
paying: send N to the buyer on the job's rail (EVM: `sweepEvm(chainId, token, buyer, N)`) once,
then `resolveJob(jobId, #Settled)`. Before 2.25.0
`reconcileJob` marked such a job `#Settled` with the remainder unsent, and GC deleted the job 24 h
later; the remainder stayed in the canister's EVM address.

**An operator payment that went through, then the buyer's remainder refund failed.** After the
operator is paid, `settleJob` refunds the buyer's remainder in the same call. When that refund fails
(a ledger `#Err`, an EVM send refused before broadcast or by a gas stop, a refund that reverted
on-chain, or a buyer with no refundable rail), the refund moved nothing, but the operator is paid,
so the job is marked `#Settled` and the settle answers `#err("Operator paid but buyer remainder
refund failed: …")`. The expiry sweep's settle logs the same text after "ic402 job …: settle to the
operator:". Nothing retries the refund or records it. The remainder stays in the canister's account (EVM: its
EVM address), and GC deletes the job 24 h after it settled. Within those 24 h:
1. Find the remainder: `getJob(jobId)` gives `amount`, `actualCost` and `buyer`, and the remainder
   is `amount − fee − actualCost − fee`, with `fee` the registry's `ledgerFee()`. An EVM job's
   chain and token are its payment receipt's network and token.
2. Refund it by hand on the job's rail (EVM: `sweepEvm(chainId, token, buyer, remainder)`; ICP:
   `sweepIcp` from `#main` to the buyer's account, 2.34.0).
3. Record it outside the canister (job id, buyer, amount, your transfer). The job never shows the
   refund, and GC deletes the record itself a day after the settle.

**A parked tx that reverted.** `reconcileJob` cannot finalize a parked tx that reverted on-chain.
Since 2.22.0 `resolveJob` accepts any job that carries a parked tx, not only `#Settling`: a refund
parked on an `#Expired` job, or an Upto remainder parked on a `#Settled` one. Verify the outcome,
settle what is owed by hand, then `resolveJob`; it clears the parked tx so the job becomes
GC-eligible.

**A parked tx that never landed (2.25.0).** A job transfer that was signed but
refused for gas ("Insufficient ETH for gas … refused signed tx 0x…") parks under that tx: an
operator payment or a controller's refund `#Settling`, an expiry refund `#Expired`, and a remainder
refund on its `#Settled` job. In the usual case no provider accepted it, and it never lands.
`reconcileJob` only polls the receipt and has no "not landed" answer (unlike `reconcileSession`),
so it answers `#err("Parked tx still pending — stay parked (tx …)")` for good. Resolve it by hand:
1. Check that the hash is not on chain, **and** that the canister's account nonce has moved past
   it (a transaction the canister sent after it has been mined) or that no provider knows the
   hash. Until then the parked tx can still land, and paying by hand pays twice.
2. Pay what it was moving, on the job's rail (EVM: `sweepEvm`, on the chain and token of the job's
   parked tx). An operator payment: the operator's cost (`actualCost`, or `amount − fee` without
   one) to its payout address (`getOperatorEvmPayout`), and the buyer's remainder if there is one,
   since the settle stopped before it. A refund: `amount − fee` to the buyer. A remainder refund:
   the remainder to the buyer.
3. `resolveJob(jobId, #Settled)` after an operator payment or a remainder refund,
   `resolveJob(jobId, #Refunded)` after a refund. It clears the parked tx, so GC can reclaim the
   job.

**Upgrading to 2.22.0.** On the first sweep after the upgrade, `#Submitted` `#BuyerConfirm` jobs
whose dispute window (> 0) has already passed are paid to the operator, and `#Verified` jobs an
earlier failed settle left behind are settled. Once a window has closed, a dispute is refused
("Dispute window has closed: the result was accepted"); a `#Disputed` job is still refunded at
`expiresAt` unless a controller rules first.


## §7 ICP ledger call rejected with an unknown outcome (2.20.0, 2.21.0)

A rejected ledger call does not prove the transfer failed. The DFINITY ledgers commit a transfer and
then await their archive inside the same call, and a stopped ledger answers with the same reject
code as a trap after commit. So ic402 treats any reject not raised before the ledger ran as
**unknown** (`Utils.rejectedBeforeExecution`).

**ICP session close: the settle leg was rejected.** The session rests in `#closing`; nothing re-closes it.
1. Once the ledger answers again, run **`reconcileSession(sessionId)`** (controller). It reads the
   session's escrow subaccount balance and moves no funds itself:
   - `#ok("Escrow still holds the full deposit …")`: the settle never landed, and the session is `#open`
     again. Close it (or let the expiry sweep); it settles once.
   - `#ok("The settle landed …")`: the session is `#closed` and the remainder is recorded as owed. The
     payer runs `recoverEscrow`.
   - `#err("… query failed …")`: the ledger is still unreachable. Nothing changed; run it again later.
   - `#err("A close of this session is still in flight …")`: wait for that close to return.
2. Only if reconcile can never decide, check the ledger yourself before `forceResolveSession` (see §3's
   warning: forcing a session whose settle did not land strands the recipient's share).

**ICP session open (2.21.0).** `openSession` first asks the ledger for its fee. If the ledger is
stopped (an upgrade) or unreachable, that query fails and the open is refused with
`#settlementFailed("Ledger fee query failed before the deposit (nothing moved; safe to retry) …")`:
nothing moved, nothing to recover; the payer retries.

**ICP session open: the deposit was rejected after that (2.21.0).** Rare: the ledger stopped between
the two calls, or rejected a transfer it had committed. `openSession` returned
`#err(#settlementPending("Deposit rejected (…) … Session <id> is parked #closing …"))`. The session record
exists, `#closing`, with nothing consumed and the payer's daily reservation held. Vouchers and closes
refuse it, the expiry sweep skips it (it keeps the sweep's timer running until it is resolved).
1. Once the ledger answers again, run **`reconcileSession(<id>)`** (controller). It reads the escrow:
   - `#ok("Escrow holds the full deposit … the deposit landed. Session opened.")`: the session is `#open`.
     Its open time is the original attempt's, so if you reconcile after its `maxDuration` has passed,
     the next sweep closes it and refunds the deposit less the ledger fee. Tell the payer.
   - `#ok("… nothing was consumed: the deposit did not land … nothing is owed.")`: the session is
     `#closed` and the daily reservation released. Nothing moved, and nothing is recorded as owed.
   - `#err(…)`: as for a close above; run it again later.
2. Tell the payer not to open another session for that deposit until it is reconciled.

**The concurrency refund at open.** If a deposit lands but the payer's concurrent-session limit was
reached meanwhile, `openSession` refunds it at once. Since 2.34.0 a refund that fails leaves a `#closed`
session with the deposit recorded as owed, so the payer takes it back with `recoverEscrow` (§3). Before,
the deposit sat in the session's escrow subaccount with no record: move it with `sweepIcp` (*Moving ICP
by hand*, below).

**ICP charge (`settle` / `settleFrom`).** It returned `#settlementPending("Ledger call rejected …")`. No
receipt was issued, and the nonce stays locked (so the same payment cannot be replayed). For a
`settleFrom` charge the payer's daily reservation stays held; since 2.22.0 an HTTP `settle` releases
it (its `sender` is only claimed). Since 2.26.0 the lock records its payment and is kept for 24 hours
past the nonce's expiry, so the payer's re-submit keeps hearing `#settlementPending` for that long;
after it, the re-submit is answered `#expired` (pay with a fresh challenge), so resolve a pending
charge within the day. A lock restored by an upgrade records no payment and goes at the nonce's
expiry. (Before 2.26.0 the clean-up ran only once the table held 10,000 live nonces, so a lock
lasted until then.)

*Busy vs pending (2.22.0; EVM 2.26.0).* **ICP:** if the attempt holding the nonce names a
**different** payer (`sender`), the charge answers `#policyDenied("A settlement with this payment is
already in progress — retry this same payment …")`; nothing of this payer's is known to have moved.
If it names the **same** payer, the answer is `#settlementPending`: wait for the first attempt's
result. An attempt whose outcome is unknown answers pending too. **EVM (2.26.0):** the nonce is
locked only after the payment's signature verifies, for that payment (its `from` and authorization
nonce). The same payment re-sent hears `#settlementPending`; any other payment presenting the nonce
gets `#policyDenied(NONCE_HELD_BY_ANOTHER_PAYMENT)`, which moved nothing. A lock restored after an
upgrade records no payment and answers pending until its nonce expires. The clean-up keeps a lock
whose settlement is in flight, or that ended unknown with its payment recorded, for 24 hours past
its expiry.

*With `setLedgerDedup(true)` (2.21.0).* Every charge first asks the ledger for its fee, so a stopped
ledger usually refuses the charge cleanly (`#settlementFailed`, nonce unlocked, nothing moved) and the
payer retries. A charge can still go pending if the ledger stops between the two calls, or rejects a
transfer it committed. Then:
- **Made through `settleFrom`** (the caller is the payer): the canister kept the transfer (fee, nonce as
  memo, `created_at_time`). **The payer calls `settleFrom` again with the same payment** once the ledger
  answers. The identical transfer is sent again, and the ledger's deduplication decides: it was charged
  (`#Duplicate`) or not yet (`#Ok`, charged now). Either way the payer gets one receipt. Another
  caller, network or price sends nothing. The nonce and the kept transfer survive the clean-up for 24
  hours past the nonce's expiry. It stays pending if:
  - the ledger still rejects, or answers a fixable error (allowance, funds): call again later. On
    DFINITY ledgers `#InsufficientAllowance`/`#InsufficientFunds` on a re-send also show the first
    transfer did not land (deduplication is checked first). The SDK's approvals expire after 5
    minutes, so after a longer outage the payer re-approves, then calls `settleFrom` again;
  - the ledger answers `#TooOld` (its 24-hour window has passed) or `#BadFee` (its fee changed): a
    re-send can no longer decide it. Use the manual steps below;
  - the canister was upgraded since (the kept transfer is not persisted): manual steps below.
- **Made through `settle`** (HTTP, only with `setIcpOverHttp` on; off, `settle` refuses ICP): nothing is
  kept, because over HTTP `sender` is only a claim and the nonce is not a secret. Use the manual steps
  below.

*Manual steps* (setting off, HTTP charges, or past the cases above):

**Not while the payer can still re-send the charge.** While the canister keeps the transfer of a
`settleFrom` charge made with `setLedgerDedup` on, the payer's re-send can still turn it into a
receipt (and move the funds, if the first transfer had not). A manual refund or delivery before then
lets the payer collect twice. Until the transfer is gone, the only resolution is the payer's own
`settleFrom` with the same payment. It is gone once a re-send answered that the charge is past the
ledger's 24-hour window (`#TooOld`) or that the ledger's fee changed (`#BadFee`), once the canister
was upgraded, or 24 hours past the nonce's expiry. With the setting off, or through `settle`, none
was kept.

1. Do not deliver, and tell the payer not to pay again yet.
2. Look on the ledger for an `icrc2_transfer_from` from the payer to the canister's recipient account
   for the charged amount, around the time of the call. With `setLedgerDedup` on, its memo is the
   payment's nonce.
3. If it landed, look for its block index in your receipts (`txHash`): a re-send may have issued one,
   and then the charge is complete. With no receipt, deliver or refund the payer out of band, not
   both. If it did not land, the payer pays again with a fresh 402 challenge.

## §8 A snapshot of the canister was loaded (2.33.0)

**What happened:** loading a snapshot puts the canister's memory back to the moment the snapshot was
taken. Everything it paid since is still paid, but its records say otherwise: a session closed since
then reads as open, a refunded job as waiting. Closing or refunding them again would pay a second time
out of money that belongs to others, and the sweeps do that by themselves.

**What the library does:** before each EVM session payout, deposit refund, job payout and job refund it
reads the canister's change history from the management canister, which does not go back with the
memory. When that shows a loaded snapshot, those payouts stop until a controller resumes them. ICP
session closes go on: each pays only from that session's own escrow account, which the first close
emptied.

**What to do:**

1. Call `checkPayouts` on the `Gateway` and on the `ServiceRegistry` (the example's `checkPayouts` does
   both). It looks now, and steps 3 and 4 need the hold it sets. An answer that starts with "Payouts
   wait" means the history could not be read: nothing is held yet, so call it again. Then
   `setEvmDrainMode(true)`: only payouts are held, and a payer who opened an EVM session now could not
   close it. If the loaded code is 2.34.0 or later, also `pauseMoney(true)`: it keeps new sessions from
   taking the ids of step 5. The steps below work while paused.
2. List every transfer the canister made since the snapshot was taken: from its EVM address on a block
   explorer, and from the registry's `recipient` account (with its subaccount) on the ledger.
3. Sessions (the example lists them: `listUnfinishedSessions`):
   - *EVM, with its refund (or settle) on that list:* `forceResolveSession(sessionId)`. While payouts are
     held it also takes a session that reads as open. It moves no funds: if only one of the two was
     paid, send the other with `sweepEvm`.
   - *ICP, with an empty escrow account:* it was closed already. `forceResolveSession(sessionId)`, then
     `clearRefundOwed(sessionId)`, because forcing an ICP session records its remainder as owed. Do it
     before step 6: afterwards an open session cannot be forced, and this one fails to close at every
     sweep and keeps its payer's place.
4. For each unfinished job that was already paid out or refunded, `resolveJob(jobId, #Settled)` or
   `resolveJob(jobId, #Refunded)`.
5. Look for money that arrived since the snapshot. Its records are gone, so nothing below happens by
   itself:
   - *An EVM session deposit:* return it with `sweepEvm`. The other way round, `listPendingEvmDeposits`
     may again show a deposit that was refunded since: do not call `reconcileEvmDeposit` for that one.
   - *An ICP session deposit:* it is in the escrow account of a session id the canister will use again.
     Return it with `sweepIcp` from `#session` with that id (2.34.0) before step 6, while no new session
     can take the id. If one already has it, do not touch that escrow, and do not reconcile that session
     by its balance: repay the payer from other funds.
   - *A payment for a job:* the job is gone, whether or not it was delivered. Pay the operator or repay
     the buyer: `sweepEvm`, or `sweepIcp` from `#main`. New jobs use the same ids again,
     so tell buyers to forget the old one.
6. `resumePayouts` on both, and `setEvmDrainMode(false)`, `pauseMoney(false)`. Do the last even if you did not
   pause in step 1: a snapshot taken while money was paused (step 1 of §5) comes back paused. Check that
   `moneyInFlight().paused` is `false`. The sweeps then pay what is still owed. A job that reads
   `#Settling` still waits for `resolveJob` (§6).

**Do not upgrade in between.** An upgrade forgets the hold. For 30 days after the load the new code finds
the load again and holds again (after an upgrade in that time, call `resumePayouts` once more); later
than that it does not.

**Not covered:** what a session buys (one that was closed since can be spent again until step 3 closes
it; grants and receipts issued since are gone); a canister that ran an older ic402 when the snapshot was
taken (the code comes back with the memory); a reinstall that loads an old copy of the state; and an
upgrade with `skip_pre_upgrade`.
See [`upgrade-safety.md`](upgrade-safety.md), "Never bring back old state once anything was paid out".

## Moving ICP by hand: `sweepIcp` (2.34.0)

`Gateway.sweepIcp(ledger, from, to, amount)` is the ICP counterpart of `sweepEvm`: a controller-only
transfer (the example gates it) from the canister's own account (`from = #main`) or from one session's
escrow (`from = #session "sess-12"`). Use it wherever this runbook says to pay or refund ICP by hand:

- a job's buyer or operator to be paid by hand (§6): from `#main`;
- the consumed part of a force-resolved ICP session, or a deposit whose session record is gone: from
  `#session` with that id.

It checks nothing about who is owed what. Look first: read the account's balance on the ledger, and make
sure nothing in the canister will pay the same amount (`listUnfinishedSessions`, the job's status). The
fee comes on top of `amount`. If the answer says the outcome is unknown, check the ledger before you send
it again: a rejected call can have gone through. Afterwards bring the record in line (`resolveJob`), since
`sweepIcp` does not.

**A session that still owes its payer is refused** ("The payer of session … is owed this escrow"), so
that a sweep cannot take the payer's money. To pay the consumed part of a force-resolved session:

- *The payer can act:* they call `recoverEscrow` first, which pays them and clears what is owed. Then
  `sweepIcp` the consumed part.
- *The payer cannot:* write down both amounts (`listUnfinishedSessions`: `consumed` is the recipient's,
  `refundOwed` the payer's), call `clearRefundOwed`, and `sweepIcp` **both** parts at once, each less one
  ledger fee. After `clearRefundOwed` nothing in the canister knows that the payer is owed anything:
  `recoverEscrow` answers "Nothing is owed on this session".

## Method reference

| Method | Gate | Broadcasts / moves funds? | Use for |
|---|---|---|---|
| `reconcileSession(sessionId)` | controller (consumer-gated) | **No** — confirm-only; finalize releases allocation + daily reservation | EVM session parked in `#closing` with a recorded tx (§2); ICP session resting in `#closing` — reads the escrow balance (§7, 2.20.0), including a session parked at open (2.21.0) |
| `setLedgerDedup(on)` | init-time setting (transient) | No | Lets the payer's `settleFrom` with the same payment resolve a pending ICP charge through the ledger's deduplication (§7, 2.21.0). Only for deduplicating ledgers |
| `forceResolveSession(sessionId)` | controller | **No** — moves no on-chain funds; releases the pool allocation + daily reservation (v2.5.5) | `#closing` with no parked tx / after out-of-band verification (§2). 2.22.0: refused while a close is in flight; on an ICP session it records `deposited − consumed` as owed (§3). 2.33.0: also an open session while payouts are held (§8) |
| `reconcileEvmDeposit(txHash)` | controller | **Yes** — refunds on confirmed deposit | Broadcast-but-unconfirmed inbound deposit, no session (§4) |
| `pendingEvmDepositCount()` / `listPendingEvmDeposits()` | controller | No | Drain / triage (§4, §5) |
| `setEvmDrainMode(on)` / `getEvmDrainMode()` | controller | No | Refuse new EVM session deposits only; before an upgrade use `pauseMoney` (§5) |
| `confirmEvmTransaction(chainId, txHash)` | library method — consumer must expose (controller-gated) | **No** — read-only receipt poll | Re-polling a charge's `#settlementPending` tx (§1) |
| `recoverEscrow(ledger, sessionId, amount)` / `recoverEscrowReceipt` (2.23.0: also returns the amount paid, the fee and what is still owed) | payer-only (library-enforced); consumer must expose (the example does since 2.22.0) | Yes — ICP escrow subaccount → payer only; 2.22.0: only against the refund-owed entry, never more than it in total, from the session's own ledger | ICP refund-leg failure, or a forced / reconciled ICP session with a remainder (§3). **ICP only** |
| `checkPayouts()` / `resumePayouts()`, on `Gateway` and on `ServiceRegistry` | controller; consumer must expose (the example does) | No — but resuming lets the sweeps pay | 2.33.0: payouts held after a snapshot was loaded (§8) |
| `clearRefundOwed(sessionId)` | controller; consumer must expose (the example does since 2.22.0) | No | 2.22.0: drop the refund-owed entry of a session whose escrow you have checked is empty (§3) |
| `resolveDispute(jobId, refundBuyer)` | controller; consumer must expose (the example does since 2.22.0) | **Yes** — settles to the operator or refunds the buyer | Marketplace job stuck in `#Verified` (§6), or a `#Submitted`/`#Disputed` job needing a decision; 2.22.0: also refunds (only) a `#Pending`/`#Assigned`/`#Computing` job past its expiry |
| `resolveJob(jobId, terminal)` | controller | No — state assertion | A job parked `#Settling`, or (2.22.0) any job carrying a parked tx, after you have checked the transfer's outcome (§6); 2.33.0: any unfinished job while payouts are held (§8) |
| `forceCloseSession(sessionId)` | controller | **Yes** — runs the full close (settle + refund) | Admin-closing an `#open`/`#expired` session. **Rejected on `#closing`** — not a recovery tool |
| `pauseMoney(on)` / `moneyInFlight()` | controller (example; on `Gateway` and `ServiceRegistry`: `pauseMoney`, `moneyMovesInFlight`) | No | 2.34.0: stop new money moves before an upgrade and see when the running ones are done (§5) |
| `listUnfinishedSessions()` / `listUnconfirmedCharges()` | controller (example; `Gateway.unfinishedSessions`, `unconfirmedCharges`) | No | 2.34.0: every session that is closing or owes its payer, with the tx it waits on; every EVM payment sent without a receipt, with its tx (§1, §2, §5) |
| `sweepIcp(ledger, from, to, amount)` | controller | **Yes** — arbitrary ICRC-1 transfer from the main account or a session's escrow | 2.34.0: paying ICP by hand, after checking the ledger (*Moving ICP by hand*, above) |
| `sweepEvm(chainId, token, to, amount)` | controller | **Yes** — arbitrary transfer from the shared pool | Last resort, manual amounts only, after on-chain verification (never sweep funds backing open sessions — [`security-model.md`](security-model.md) §6) |

Every controller-gated method above ships in the library **without** access control — the consumer
canister must gate it (`assert(Principal.isController(msg.caller))`; see
[`security-model.md`](security-model.md) §2 and the reference wiring in
[`example/main.mo`](../example/main.mo)).
