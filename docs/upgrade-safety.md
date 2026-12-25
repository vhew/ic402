# Upgrade safety for ic402 consumers

ic402 is a **library**. A consumer canister embeds ic402's four stable snapshots —
`StableGatewayState`, `StableContentStoreState`, `StableIdentityState`,
`StableServiceRegistryState` — in its own persisted state and restores them with `loadStable`
on every upgrade. If a future ic402 release changes one of those types **incompatibly** (removes
or retypes a field, or adds a field to an existing stable record), the consumer's old persisted
blob no longer decodes into the new type, and `loadStable` **traps at upgrade time on a live,
fund-holding canister** — the canister is stuck, with the funds and data inside it.

This is the one upgrade failure that bites *despite* the consumer's own orthogonal-persistence
checks, because the incompatibility is hidden inside a dependency's opaque snapshot. ic402 guards
against it on two sides.

## 1. Prevention — the CI gate (library side)

`scripts/check-stable-compat.sh` (CI job `stable-compat`) stops ic402 from *shipping* an
un-versioned breaking stable change.

- **Anchor.** `test/stable-anchor.mo` is a minimal `persistent actor` that persists exactly the
  four `Stable*State` types as mutable `var`s and nothing else. `moc --stable-types` emits its
  **fully-expanded** stable signature (every nested type — `Job`, `Session`, `ParkedTx`, … — is in
  scope), which *is* the library's stable contract. Using a dedicated anchor (rather than the
  example app) keeps application state out of the signature and guarantees all four types are
  always covered.
- **Oracle.** The gate compares that signature to the committed baseline (`test/stable-anchor.most`,
  stamped with the schema version it represents) with moc's own `--stable-compatible` — the *same*
  check the IC runtime runs at upgrade. No hand-rolled diff; subtle rules (a new variant case is
  fine; a new field on a `stable var` record is **not**) are inherited exactly.
- **Enforcement.** A change that stays upgrade-compatible passes with no bump. A change that is
  **incompatible** from the baseline fails **unless `Ic402.STABLE_SCHEMA_VERSION` was bumped above
  the baseline's stamp** — so a breaking change cannot ship silently; it must move the version that
  consumers watch. `--update` (the baseline-advance step) itself refuses to stamp a breaking advance
  without a bump. A `--self-test` run proves the gate still rejects a break and accepts an additive
  change, so a future toolchain change can't quietly turn it into a no-op.

Releasing across a breaking change therefore means: bump `STABLE_SCHEMA_VERSION`, ship a migration,
and run `./scripts/check-stable-compat.sh --update` to advance the baseline (commit the new
`.most`). The baseline represents the **last released** stable signature, so the gate proves head is
upgrade-compatible *from that release*, or the version moved.

> **Note:** the gate is **structural**, not semantic. Reinterpreting a same-typed field (e.g.
> changing `amount`'s units, or repurposing an opaque `Blob`) is upgrade-compatible to moc but still
> mis-maps live data — that judgement stays with the author. Bump the version for a semantic break too.
>
> **Trust boundary:** the gate trusts the committed baseline (`test/stable-anchor.most`) as the last
> released signature. Hand-editing it to embed a breaking change while leaving the stamp/version
> unchanged would defeat the gate — but the baseline carries a "do not hand-edit" header and any such
> edit is a conspicuous stable-contract diff with no version move (a clear review red flag). Advance
> it only with `--update`, which refuses a breaking advance without a version bump.

## 2. Detection — the schema version (consumer side)

`Ic402.STABLE_SCHEMA_VERSION : Nat` is a single, coarse "any library stable type changed" signal.
A consumer **persists it next to ic402's snapshots and checks it before `loadStable`**, turning a
cryptic decode trap into a clear, actionable error — or a migration branch.

`Ic402.checkSchemaVersion(persisted)` returns `#ok` (decode directly), `#migrate { from; to }`
(persisted state is older — migrate first), or `#ahead { persisted; current }` (persisted state is
from a *newer* ic402 — a downgrade; refuse).

The reference wiring is in [`example/main.mo`](../example/main.mo): a `stable var
stableSchemaVersion` initialised to `Ic402.STABLE_SCHEMA_VERSION`, checked in the load block before
`loadStable` (trap on `#migrate`/`#ahead` until a migration is written), and re-stamped after
loading.

```motoko
stable var stableSchemaVersion : Nat = Ic402.STABLE_SCHEMA_VERSION;

// in the post-upgrade load block, BEFORE loadStable:
switch (Ic402.checkSchemaVersion(stableSchemaVersion)) {
  case (#ok) {};
  case (#migrate({ from; to })) { /* migrate old -> new, or trap with a clear message */ };
  case (#ahead({ persisted; current })) { /* refuse the downgrade */ };
};
// ... loadStable each component ...
stableSchemaVersion := Ic402.STABLE_SCHEMA_VERSION;
```

### Why one global version (not per-component)

`STABLE_SCHEMA_VERSION` is a single `Nat` covering all four components, not one version each. It is
a deliberate coarse signal: a bump means "at least one ic402 stable type changed incompatibly —
consult the CHANGELOG for which." A consumer that persists only some components still treats any
bump as relevant and checks the CHANGELOG for the components it uses. (Per-component versions would
be finer but change the public contract; the single `Nat` keeps the consumer check trivial.)

## When you bump ic402

1. Read the CHANGELOG for the target release. If `STABLE_SCHEMA_VERSION` did **not** change, an
   in-place upgrade is stable-compatible — deploy normally.
2. If it **did** change, write a migration from your persisted version to the new layout (or accept a
   documented state-dropping fresh deploy), wire it into the `#migrate` branch, and upgrade.

## Owed refunds — persist them separately (2.18.0)

When an ICP close's refund leg fails, the payer's remainder stays in the session's escrow subaccount
until the payer calls `recoverEscrow`. ic402 tracks these owed refunds (`sessionCounts().refundOwed`)
and keeps their session records past the 24 h GC, because the record is what authorizes the recovery.
They are deliberately **not** part of `StableGatewayState` (no stored type changed, no schema bump):
persist them in their own stable variable.

```motoko
var stableRefundOwed : [Ic402.RefundOwed] = [];
// in the post-upgrade load block, AFTER gate.loadStable(...):
gate.loadRefundOwed(stableRefundOwed);
// in preupgrade:
stableRefundOwed := gate.refundOwedToStable();
```

Adding this variable to an existing persistent actor is upgrade-compatible (checked with
`moc --stable-compatible` against the 2.17.7 example). **Persisting it is required** (since 2.22.0): if you
do not, an upgrade drops the entries, `recoverEscrow` then tells those payers that nothing is owed, the
session records are deleted a day later, and only you can return the money, by hand
([runbook §3](recovery-runbook.md)). The
`Ic402.RefundOwed` record's shape is part of the stable contract from 2.18.0 on (the stable-compat
gate covers it). Not retroactive: a refund that failed before the canister ran 2.18.0 is not tracked.

## Never bring back old state once anything was paid out

A gateway's state says which sessions were closed, which refunds and payouts went out and which nonces
are used up. Ledger and chain transfers do not roll back with it. If older state comes back, the
canister pays again what it already paid.

Once a canister has paid anything out, do not:

- **load a canister snapshot** taken before that payout;
- **reinstall** it and load an old copy of the state, or upgrade it with `skip_pre_upgrade`, which skips
  the code that saves the state: the canister then starts from what it saved last time.

Since 2.33.0 the first of these is caught: the canister finds the loaded snapshot in its own change
history and holds the payouts that could go out twice until a controller resumes them
([recovery runbook §8](recovery-runbook.md)). That needs 2.33.0 or later in the snapshot itself. Finish
those steps before the next upgrade, which forgets the hold (the new code finds the load again only
within 30 days of it). The second is not caught.

A plain reinstall pays nothing twice, but it forgets every open session, deposit and owed refund. If you
have no other way, stop the canister first, list from the ledger and the chain every transfer it made
since the state you are bringing back, and settle or remove those records before you start it again.
Going back to an earlier release by a normal upgrade keeps the current state, but the earlier code does
not know what a later one stored for it to act on: drain first, as below.

## Before every upgrade: pause, wait, upgrade

Some short-lived recovery state is deliberately **transient** (in the heap, not in `toStable`), so an
upgrade wipes it. That keeps it out of the stable contract, and it means an upgrade at the wrong
moment loses track of money that is moving: the EVM deposits still waiting for confirmation
(`listPendingEvmDeposits`), the transactions a session close is waiting on, and the payments that were
sent but got no receipt (`unconfirmedCharges`).

Since 2.34.0 one switch stops new money from moving, on both rails. Pause the gateway, and the
registry if you use one; the example's controller-only `pauseMoney(on)` does both.

1. **Pause:** `gate.pauseMoney(true)` and `registry.pauseMoney(true)`. New charges, session opens,
   closes, escrow recoveries and job payouts are refused before anything is sent, with a text that
   says to retry the same payment shortly. The expiry sweeps skip their work. What was already running
   finishes. (`setEvmDrainMode(true)`, from before 2.34.0, only refuses new EVM session deposits.)
2. **Wait until nothing is moving:** poll `gate.moneyMovesInFlight()` and
   `registry.moneyMovesInFlight()` until both are **0** (the example's `moneyInFlight()` shows both and
   the count of step 3). An EVM payment can take a minute or more.
3. **Resolve pending EVM deposits:** `reconcileEvmDeposit(txHash)` for each entry of
   `listPendingEvmDeposits()` until `pendingEvmDepositCount()` is **0**. This works while paused.
4. **Look at what is unfinished:** `gate.unfinishedSessions()` lists every session that is closing or
   still owes its payer, with the transaction it waits on. Run `reconcileSession` on the EVM ones that
   name a transaction. An ICP session in `#closing` survives an upgrade: leave it, or reconcile it.
   **Do not force it** ([runbook §5](recovery-runbook.md)). Then **save the output** of
   `unfinishedSessions()` and `unconfirmedCharges()` off chain: an upgrade forgets the transaction
   hashes, and you may need them afterwards.
5. **Upgrade.** The pause is transient, so the canister starts unpaused. If you call the upgrade off,
   `pauseMoney(false)`. A canister snapshot taken while paused comes back **paused** when it is loaded:
   lift the pause then too ([runbook §8](recovery-runbook.md)).

Try the exact module on a local replica before you pause. A canister refuses a module it cannot run and
keeps its state, but it would stay paused meanwhile. See
[`production-readiness.md`](production-readiness.md) for the `wasm-opt` flag 2.34.0 can need.

The canister cannot see an upgrade coming (the IC gives no signal), so this is a procedure you run, not
something it does for you.

## Settings that an upgrade resets, and those it keeps

| | After an upgrade |
|---|---|
| **Set in code at every start.** On `Gateway`: `setEvmChains`, `setEvmDerivationPath`, `setEvmPoolCap`, `setEvmSplitCeiling`, `setEvmSessionLimits`, `setEvmDrainMode`, `pauseMoney`, `setIcpOverHttp`, `setLedgerDedup`, `setSignedVoucherFallback`, `setRequireCallerBoundSessions`, `setReadWaits`, `setSignatureCheckRate`, `setFreezingReserve`, `setSessionExpiryIntervalSeconds`. On `ServiceRegistry`: `setEvmTransfer`, `setEvmConfirm`, `setEvmBuyerConfirm`, `pauseMoney`, the expiry intervals. **All timers:** `startTimers` on the gateway, the content store **and the registry** | Back to the default. Call them in the actor body, which runs again on every upgrade. A change made at runtime is lost unless you keep it in your own stable variable |
| **Spending policy** (`setPolicy`, global and per caller) | **Kept**, in the gateway snapshot. A `setPolicy` in the actor body that runs *before* `loadStable`, as in the example, only sets the policy of a first install: after an upgrade the stored one wins, so a tighter limit you ship in code does **not** take effect. Change the policy of a running canister with a controller-only call to `setPolicy` |

## Going back to an earlier release

A normal upgrade to an earlier ic402 keeps the current state, and the earlier code reads it: the stable
schema has been version 1 throughout. But it does not know what later code relied on. Run the procedure
above first, and do not go below the floor of anything you use:

| If the canister has … | do not go back below | because the earlier code |
|---|---|---|
| closed ICP sessions that still owe their payer (`sessionCounts().refundOwed` > 0) | 2.22.0 | does not limit a recovery to what is owed; before 2.18.0 it drops the records |
| buyer-confirmed jobs whose result is delivered | 2.22.0 | refunds the buyer at the job's expiry, although the dispute window is still running and the operator is due |
| an EVM close or job payout that was refused for lack of gas and is parked under its transaction | 2.25.0 | can send it again while the first one can still land |
| had a snapshot loaded in the last 30 days | 2.33.0 | does not notice it, and pays again what it already paid |
| buyer-confirmed jobs paid from an EVM address (`setEvmBuyerConfirm`) | 2.34.0 | refuses the wallet signature those buyers dispute with |

No release is a safe place to go back to from a security fix: check
[`SECURITY.md`](../SECURITY.md) for the oldest version without a known problem.
