/// 2.34.0: the pause before an upgrade (src/ic402/MoneyOps.mo), the list of unfinished sessions, and
/// moving ICP-ledger money by hand (Gateway.sweepIcp).
///
/// The fake ledger is an in-file `persistent actor` (as in test/closeledger.test.mo). It records each
/// transfer's arguments; `hops` makes it yield before it answers, so a test can act on a payment that
/// is still running. Each test names the mutation that turns it red.
import MoneyOps "../src/ic402/MoneyOps";
import Gateway "../src/ic402/Gateway";
import Sessions "../src/ic402/Sessions";
import ServiceRegistry "../src/ic402/ServiceRegistry";
import RestoreGuard "../src/ic402/RestoreGuard";
import Escrow "../src/ic402/Escrow";
import Types "../src/ic402/Types";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";
import Array "mo:base/Array";
import Error "mo:base/Error";
import Text "mo:base/Text";
import { test; suite } "mo:test/async";

let canisterP = Principal.fromText("aaaaa-aa");
let payerP = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
let operatorP = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
let elsewhere : Types.Account = { owner = operatorP; subaccount = null };

let ledger = persistent actor {
  var hops = 0; var fee = 10; var reject = false; var refuse = false;
  var sent : [Types.TransferArg] = []; var pulled = 0;
  public func script(h : Nat, f : Nat, rej : Bool, ref : Bool) : async () { hops := h; fee := f; reject := rej; refuse := ref; sent := []; pulled := 0 };
  public func setHops(h : Nat) : async () { hops := h };
  public func transfers() : async [Types.TransferArg] { sent };
  public func pulls() : async Nat { pulled };
  public func icrc1_fee() : async Nat { fee };
  public func icrc1_balance_of(_ : Types.Account) : async Nat { 0 };
  public func icrc1_transfer(a : Types.TransferArg) : async Types.TransferResult {
    var i = 0; while (i < hops) { await async {}; i += 1 };
    if (reject) { throw Error.reject("ledger trapped") };
    if (refuse) { return #Err(#TemporarilyUnavailable) };
    if (a.fee != null and a.fee != ?fee) { return #Err(#BadFee({ expected_fee = fee })) };
    sent := Array.append(sent, [a]);
    #Ok(sent.size());
  };
  public func icrc2_transfer_from(_ : Types.TransferFromArg) : async Types.TransferFromResult {
    pulled += 1;
    var i = 0; while (i < hops) { await async {}; i += 1 };
    if (reject) { throw Error.reject("ledger trapped") };
    if (refuse) { return #Err(#TemporarilyUnavailable) };
    #Ok(pulled);
  };
};
let ledgerP = Principal.fromActor(ledger);

func config(recipient : Principal) : Types.Config = {
  recipient = { owner = recipient; subaccount = ?Blob.fromArray([9]) };
  tokens = [{ ledger = ledgerP; symbol = "TKN"; decimals = 6 : Nat8 }];
  evmChains = []; evmRpcCanister = null; ecdsaKeyName = null; nonceExpirySeconds = null;
};

func gateway() : Gateway.Gateway {
  let g = Gateway.Gateway(config(canisterP), canisterP);
  g.setIcpOverHttp(true); // drives an ICP charge through settle
  g;
};

func payment(g : Gateway.Gateway) : Types.PaymentSignature = {
  scheme = "exact"; network = "icp:1"; signature = Blob.fromArray([]); publicKey = null; asset = null;
  sender = Principal.toText(payerP); authorization = null;
  nonce = g.require({ token = ledgerP; amount = 5_000; network = "icp:1" }).nonce;
};

func session(id : Text, status : Types.SessionStatus, consumed : Nat, idle : ?Int) : Types.StableSession = {
  id; payer = payerP; payerPublicKey = Blob.fromArray([]); deposited = 50_000; consumed; remaining = 50_000 - consumed;
  voucherCount = 0; status; openedAt = 0; lastActivityAt = 0; lastSequence = 0; lastCumulativeAmount = consumed;
  subaccount = Escrow.EscrowManager(canisterP).deriveSubaccount(id); network = "icp:1"; token = Principal.toText(ledgerP);
  recipient = Principal.toText(canisterP); autoClose = false; maxDuration = null; idleTimeout = idle; evmDeposit = null;
};

func load(g : Gateway.Gateway, sessions : [Types.StableSession]) { g.loadStable({ g.toStable() with sessions }) };

// Until the ledger has been asked for a payment (a trap, not a hang, when it never is).
func untilPulled() : async* () {
  var i = 0;
  while ((await ledger.pulls()) == 0) { assert i < 1_000; i += 1; await async {} };
};

func status(g : Gateway.Gateway, id : Text) : Types.SessionStatus {
  switch (g.getSession(id)) { case (?s) { s.status }; case (null) { assert false; loop {} } };
};

func refusedWith(r : { #ok : Nat; #err : Text }, part : Text) : Bool {
  switch (r) { case (#err(e)) { Text.contains(e, #text part) }; case (#ok(_)) { false } };
};

await suite("MoneyOps", func() : async () {

  await test("counts what runs; while paused nothing new starts, except a reconcile", func() : async () {
    // Mutations: enter ignores the pause, or counts a refused one; leave does not count down.
    let ops = MoneyOps.MoneyOps();
    assert ops.enter();
    ops.pause(true);
    assert ops.paused();
    assert not ops.enter();
    assert ops.inFlight() == 1; // what already ran goes on
    ops.enterAlways();
    assert ops.inFlight() == 2;
    ops.leave(); ops.leave();
    assert ops.inFlight() == 0;
    ops.leave(); // one too many is not a trap
    assert ops.inFlight() == 0;
    ops.pause(false);
    assert ops.enter();
  });
});

await suite("Gateway.pauseMoney", func() : async () {

  await test("a charge is refused before anything is sent, and the same payment settles after the pause", func() : async () {
    // Mutations: drop the check in settle, settleFrom or settleToSplit; or take the nonce before it.
    await ledger.script(0, 10, false, false);
    let g = gateway();
    let sig = payment(g);
    g.pauseMoney(true);
    assert g.moneyPaused();
    assert (await g.settle(sig, ?5_000)) == #settlementFailed(MoneyOps.PAUSED_PAYMENT);
    assert (await g.settleFrom(payerP, sig, ?5_000)) == #settlementFailed(MoneyOps.PAUSED_PAYMENT);
    let evm = { sig with network = "eip155:8453" };
    assert (await g.settleToSplit(evm, ?5_000, { finder = "0x2222222222222222222222222222222222222222"; finderShareBps = 100 })) == #settlementFailed(MoneyOps.PAUSED_PAYMENT);
    assert (await ledger.pulls()) == 0;
    // The text is what tells a client it may send this payment again (example: settlement_retry).
    assert Text.contains(MoneyOps.PAUSED_PAYMENT, #text "retry this same payment");
    g.pauseMoney(false);
    switch (await g.settle(sig, ?5_000)) { case (#ok(_)) {}; case (_) { assert false } };
  });

  await test("a charge that runs when the pause begins is counted until it ends, also when the ledger rejects it", func() : async () {
    // Mutations: do not count in settle; or leave outside a finally (the rejected one counts for ever).
    for (reject in [false, true].values()) {
      await ledger.script(5, 10, reject, false);
      let g = gateway();
      let running = g.settle(payment(g), ?5_000);
      await* untilPulled();
      assert g.moneyMovesInFlight() == 1;
      g.pauseMoney(true);
      switch (await running, reject) {
        case (#ok(_), false) {};
        case (#settlementPending(_), true) {};
        case (_) { assert false };
      };
      assert g.moneyMovesInFlight() == 0;
    };
  });

  await test("while paused, a payment that may already have been sent is never told that nothing was charged", func() : async () {
    // Mutations: answer PAUSED_PAYMENT whatever is known of the payment (pausedAnswer); or answer a
    // different payer's nonce, or an unused one, as sent before.
    for (reject in [false, true].values()) {
      await ledger.script(5, 10, reject, false);
      let g = gateway();
      let sig = payment(g);
      let unused = payment(g);
      let other = { sig with sender = Principal.toText(operatorP) };
      let running = g.settle(sig, ?5_000);
      await* untilPulled();
      g.pauseMoney(true);
      assert (await g.settle(sig, ?5_000)) == #settlementPending(MoneyOps.PAUSED_EARLIER_ATTEMPT);
      assert (await g.settleFrom(payerP, sig, ?5_000)) == #settlementPending(MoneyOps.PAUSED_EARLIER_ATTEMPT);
      assert (await g.settle(other, ?5_000)) == #settlementFailed(MoneyOps.PAUSED_PAYMENT);
      assert (await g.settle(unused, ?5_000)) == #settlementFailed(MoneyOps.PAUSED_PAYMENT);
      ignore await running;
      // The rejected one is still unknown when it has ended.
      let after = await g.settle(sig, ?5_000);
      assert not reject or after == #settlementPending(MoneyOps.PAUSED_EARLIER_ATTEMPT);
      assert (await ledger.pulls()) == 1;
    };
  });

  await test("while paused, a caller whose session open is still running is told so", func() : async () {
    // Mutation: pausedOpenAnswer does not look at the caller's open.
    await ledger.script(5, 10, false, true); // refused in the end: an open session would arm a timer, which traps here
    let g = gateway();
    let intent : Types.SessionIntent = { network = "icp:1"; token = Principal.toText(ledgerP); recipient = Principal.toText(canisterP); suggestedDeposit = 50_000; minDeposit = null; expiry = 1_000_000; costPerCall = null; description = null };
    let sig = { payment(g) with publicKey = ?Blob.fromArray(Array.tabulate<Nat8>(32, func(_) { 3 })) };
    func open(who : Principal) : async* Types.PaymentResult {
      switch (await g.openSession(who, intent, { maxDeposit = 50_000; autoClose = false; idleTimeout = null }, sig)) {
        case (#err(e)) { e };
        case (#ok(_)) { assert false; loop {} };
      };
    };
    let running = g.openSession(payerP, intent, { maxDeposit = 50_000; autoClose = false; idleTimeout = null }, sig);
    await* untilPulled();
    g.pauseMoney(true);
    assert (await* open(payerP)) == #settlementPending(MoneyOps.PAUSED_EARLIER_ATTEMPT);
    assert (await* open(operatorP)) == #settlementFailed(MoneyOps.PAUSED_PAYMENT);
    switch (await running) { case (#err(#settlementFailed(_))) {}; case (_) { assert false } };
    assert (await* open(payerP)) == #settlementFailed(MoneyOps.PAUSED_PAYMENT);
  });

  await test("an open, a close, the sweep and a recovery move nothing and change nothing; a reconcile still works", func() : async () {
    // Mutations: drop the check in openSession, closeSessionInternal, sweepExpiredSessions or
    // recoverEscrow(Receipt); leave a session the sweep had marked #expired; or refuse the reconcile.
    await ledger.script(0, 10, false, false);
    let g = gateway();
    load(g, [session("live", #open, 1_000, null), session("idle", #open, 0, ?1), session("parked", #closing, 1_000, null)]);
    g.pauseMoney(true);
    let intent : Types.SessionIntent = { network = "icp:1"; token = Principal.toText(ledgerP); recipient = Principal.toText(canisterP); suggestedDeposit = 50_000; minDeposit = null; expiry = 1_000_000; costPerCall = null; description = null };
    switch (await g.openSession(payerP, intent, { maxDeposit = 50_000; autoClose = false; idleTimeout = null }, payment(g))) {
      case (#err(#settlementFailed(e))) { assert e == MoneyOps.PAUSED_PAYMENT };
      case (_) { assert false };
    };
    assert (await g.closeSession(payerP, "live")) == #settlementFailed(MoneyOps.PAUSED_PAYOUT);
    assert (await g.forceCloseSession("live")) == #settlementFailed(MoneyOps.PAUSED_PAYOUT);
    assert (await g.closeExpiredSessions()).size() == 0;
    assert refusedWith(await g.recoverEscrow(payerP, ledger, "live", 1), MoneyOps.PAUSED_PAYOUT);
    switch (await g.recoverEscrowReceipt(payerP, ledger, "live", 1)) { case (#err(e)) { assert e == MoneyOps.PAUSED_PAYOUT }; case (#ok(_)) { assert false } };
    assert status(g, "live") == #open;
    assert status(g, "idle") == #open;
    // The escrow is empty, so the settle of the parked session had landed.
    switch (await g.reconcileSession("parked")) { case (#ok(_)) {}; case (#err(_)) { assert false } };
    assert status(g, "parked") == #closed;
    assert (await ledger.transfers()).size() == 0;
    assert g.moneyMovesInFlight() == 0;

    g.pauseMoney(false);
    assert (await g.closeExpiredSessions()).size() == 1;
    assert status(g, "idle") == #closed;
    switch (await g.closeSession(payerP, "live")) { case (#ok(_)) {}; case (_) { assert false } };
    assert g.moneyMovesInFlight() == 0; // Mutation: a close that is never counted down
  });

  await test("a pause that begins during the sweep leaves the sessions it had not reached open", func() : async () {
    // Mutation: do not put #expired back to #open in closeSessionInternal: the sweep skips an
    // #expired session, and nothing closes it again.
    await ledger.script(3, 10, false, false);
    let g = gateway();
    load(g, [session("a", #open, 0, ?1), session("b", #open, 0, ?1)]);
    let sweep = g.closeExpiredSessions();
    while (g.moneyMovesInFlight() == 0) { await async {} };
    g.pauseMoney(true);
    ignore await sweep;
    let ended = Array.map<Text, Types.SessionStatus>(["a", "b"], func(id) { status(g, id) });
    assert ended == [#closed, #open] or ended == [#open, #closed];
  });
});

await suite("ServiceRegistry.pauseMoney", func() : async () {
  func registry(jobs : [(Text, Types.Job)]) : ServiceRegistry.ServiceRegistry {
    let r = ServiceRegistry.ServiceRegistry(canisterP, { recipient = { owner = canisterP; subaccount = null }; tokens = [{ ledger = ledgerP; symbol = "TKN"; decimals = 6 : Nat8 }]; ledgerFee = 10 });
    r.restoreGuard.setHistorySource(func() : async* RestoreGuard.History { { total_num_changes = 0; recent_changes = [] } });
    r.loadStable({ services = []; jobs; serviceCounter = 1; jobCounter = jobs.size(); evmRails = null; operatorPayouts = null });
    r;
  };
  func job(id : Text, status : Types.JobStatus) : (Text, Types.Job) = (id, {
    id; serviceId = "svc-1"; buyer = Principal.toText(payerP); operator = ?operatorP; params = Blob.fromArray([]);
    paymentReceiptId = "r"; amount = 1_010; actualCost = null; status; result = null; proof = null;
    createdAt = 0; expiresAt = 0; completedAt = null; deliveryCallback = null; parkedTx = null;
  });

  await test("paused: no refund, no payment, and the sweep leaves the jobs for later", func() : async () {
    // Mutations: drop the check in settleJob or in resolveDispute's refund; let the sweep try (it
    // would expire the job, then refuse its refund); or count a refused one.
    await ledger.script(0, 10, false, false);
    let r = registry([job("verified", #Verified), job("disputed", #Disputed), job("late", #Pending)]);
    r.pauseMoney(true);
    assert (await r.resolveDispute("verified", false)) == #err(MoneyOps.PAUSED_PAYOUT);
    assert (await r.resolveDispute("disputed", true)) == #err(MoneyOps.PAUSED_PAYOUT);
    ignore await r.expireJobs();
    assert r.getJobStatus("verified") == ?#Verified;
    assert r.getJobStatus("disputed") == ?#Disputed;
    assert r.getJobStatus("late") == ?#Pending;
    assert (await ledger.transfers()).size() == 0;
    assert r.moneyMovesInFlight() == 0;

    r.pauseMoney(false);
    ignore await r.expireJobs();
    assert r.getJobStatus("verified") == ?#Settled;
    assert r.getJobStatus("disputed") == ?#Refunded;
    assert r.getJobStatus("late") == ?#Refunded;
    assert r.moneyMovesInFlight() == 0;
  });

  await test("each payout is counted while it runs, also one the ledger rejects", func() : async () {
    // Mutations: do not count in settleJob, in resolveDispute's refund or in the sweep's; or leave
    // outside a finally.
    for (reject in [false, true].values()) {
      for (which in ["settle", "refund", "sweep"].values()) {
        await ledger.script(8, 10, reject, false);
        let r = registry([job("j", if (which == "settle") { #Verified } else { #Disputed })]);
        let running = async {
          try {
            if (which == "sweep") { ignore await r.expireJobs() } else { ignore await r.resolveDispute("j", which == "refund") };
          } catch (_) {};
        };
        var n = 0; while (r.moneyMovesInFlight() == 0 and n < 40) { await async {}; n += 1 };
        assert r.moneyMovesInFlight() == 1;
        await running;
        assert r.moneyMovesInFlight() == 0;
      };
    };
  });

  await test("a payout never takes more than the ledger fee its buyer prepaid", func() : async () {
    // Mutations: send `fee = null` (a raised fee comes out of the account all jobs share); or give up
    // on a lower fee.
    await ledger.script(0, 25, false, false);
    let raised = registry([job("j", #Disputed)]);
    switch (await raised.resolveDispute("j", true)) { case (#err(e)) { assert Text.contains(e, #text "The ledger's fee is now 25, above the 10") }; case (#ok) { assert false } };
    assert raised.getJobStatus("j") == ?#Disputed;
    assert (await ledger.transfers()).size() == 0;
    await ledger.script(0, 4, false, false);
    assert (await registry([job("j", #Disputed)]).resolveDispute("j", true)) == #ok;
    let sent = await ledger.transfers();
    assert sent.size() == 1 and sent[0].fee == ?4 and sent[0].amount == 1_000;
  });
});

await suite("an ICP session's deposit", func() : async () {

  await test("must be more than the ledger's fee, or nothing could ever take it out of escrow", func() : async () {
    // Mutations: drop the check; or `<` instead of `<=` (a deposit of one fee has nothing left).
    let key = Blob.fromArray(Array.tabulate<Nat8>(32, func(i) { if (i == 0) { 3 } else { 1 } }));
    for ((deposit, pulled) in [(10, 0), (11, 1)].values()) {
      await ledger.script(0, 10, false, true); // a deposit that is sent is refused: the open ends there
      let g = gateway();
      let intent : Types.SessionIntent = { network = "icp:1"; token = Principal.toText(ledgerP); recipient = Principal.toText(canisterP); suggestedDeposit = deposit; minDeposit = null; expiry = 1_000_000; costPerCall = null; description = null };
      let r = await g.openSession(payerP, intent, { maxDeposit = deposit; autoClose = false; idleTimeout = null }, { payment(g) with publicKey = ?key });
      assert (r == #err(#depositBelowMinimum(11))) == (pulled == 0);
      assert (await ledger.pulls()) == pulled;
    };
  });
});

await suite("Gateway.unfinishedSessions", func() : async () {

  await test("lists every session that has not ended and every one that owes its payer, with what a hand settlement needs", func() : async () {
    // Mutations: list a clean #closed session; or leave out one that still owes a refund.
    await ledger.script(0, 10, false, true); // the ledger refuses: the forced one stays owed
    let g = gateway();
    load(g, [session("open", #open, 1_000, null), session("closing", #closing, 1_000, null), session("clean", #closed, 1_000, null), session("forced", #closing, 1_000, null)]);
    assert g.forceResolveSession("forced") == #ok;
    let found = g.unfinishedSessions();
    func one(id : Text) : ?Types.UnfinishedSession { Array.find<Types.UnfinishedSession>(found, func(s) { s.id == id }) };
    assert found.size() == 3 and one("clean") == null;
    assert one("open") == ?{
      id = "open"; status = #open; network = "icp:1"; token = Principal.toText(ledgerP); recipient = Principal.toText(canisterP);
      payer = payerP; payerEvmAddress = null; deposited = 50_000; consumed = 1_000;
      escrowSubaccount = Escrow.EscrowManager(canisterP).deriveSubaccount("open"); parked = null; refundOwed = null;
    };
    switch (one("forced")) { case (?s) { assert s.status == #closed and s.refundOwed == ?49_000 }; case (null) { assert false } };
  });
});

await suite("Gateway.sweepIcp", func() : async () {

  await test("moves only from the account it says, on a configured ledger", func() : async () {
    // Mutations: accept any ledger; sweep #main while charges are paid to somebody else; or drop the
    // recipient's subaccount.
    await ledger.script(0, 10, false, false);
    let g = gateway();
    assert refusedWith(await g.sweepIcp(ledgerP, #main, elsewhere, 0), "amount is 0");
    assert refusedWith(await g.sweepIcp(operatorP, #main, elsewhere, 5), "not configured");
    assert refusedWith(await Gateway.Gateway(config(operatorP), canisterP).sweepIcp(ledgerP, #main, elsewhere, 5), "does not control");
    assert (await ledger.transfers()).size() == 0;
    assert (await g.sweepIcp(ledgerP, #main, elsewhere, 700)) == #ok(1);
    let sent = await ledger.transfers();
    assert sent[0].from_subaccount == ?Blob.fromArray([9]) and sent[0].to == elsewhere and sent[0].amount == 700;
    assert g.moneyMovesInFlight() == 0;
  });

  await test("takes a session's escrow only when the session has ended and owes its payer nothing", func() : async () {
    // Mutations: drop the status check (a live session's deposit); or the refundOwed check (the
    // payer's own remainder).
    await ledger.script(0, 10, false, false);
    let g = gateway();
    load(g, [session("open", #open, 0, null), session("closing", #closing, 0, null), session("clean", #closed, 0, null), session("forced", #closing, 1_000, null)]);
    assert g.forceResolveSession("forced") == #ok;
    for (id in ["open", "closing"].values()) { assert refusedWith(await g.sweepIcp(ledgerP, #session(id), elsewhere, 5), "has not ended") };
    assert refusedWith(await g.sweepIcp(ledgerP, #session("forced"), elsewhere, 5), "clearRefundOwed");
    assert (await ledger.transfers()).size() == 0;
    // One that ended, one whose record is gone, and the forced one once its entry is dropped.
    assert g.clearRefundOwed("forced") == #ok;
    let subaccount = Escrow.EscrowManager(canisterP).deriveSubaccount;
    var n = 0;
    for (id in ["clean", "gone", "forced"].values()) {
      n += 1;
      assert (await g.sweepIcp(ledgerP, #session(id), elsewhere, 5)) == #ok(n);
      assert (await ledger.transfers())[n - 1].from_subaccount == ?subaccount(id);
    };
  });

  await test("tells a refusal from an answer that never came", func() : async () {
    // Mutation: answer a rejected call as "nothing moved": it may have been sent, and is sent again.
    let g = gateway();
    for (from in [#main, #session("gone")].values()) {
      await ledger.script(0, 10, false, true);
      assert refusedWith(await g.sweepIcp(ledgerP, from, elsewhere, 5), "TemporarilyUnavailable");
      await ledger.script(0, 10, true, false);
      assert refusedWith(await g.sweepIcp(ledgerP, from, elsewhere, 5), "may have been sent");
      assert g.moneyMovesInFlight() == 0;
    };
  });
});
