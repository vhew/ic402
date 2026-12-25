/// Payouts are held after a snapshot of the canister was loaded (src/ic402/RestoreGuard.mo).
///
/// The interpreter has no management canister, so the history is passed in here; the shape of the
/// real one, and a real snapshot, were tried on a local replica. Each test names the mutation that
/// turns it red.
import RestoreGuard "../src/ic402/RestoreGuard";
import Gateway "../src/ic402/Gateway";
import Sessions "../src/ic402/Sessions";
import ServiceRegistry "../src/ic402/ServiceRegistry";
import Types "../src/ic402/Types";
import Policy "../src/ic402/Policy";
import Escrow "../src/ic402/Escrow";
import EvmEscrow "../src/ic402/EvmEscrow";
import EvmSender "../src/ic402/EvmSender";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";
import Array "mo:base/Array";
import Error "mo:base/Error";
import Nat64 "mo:base/Nat64";
import Text "mo:base/Text";
import { test; suite } "mo:test/async";

let canisterP = Principal.fromText("aaaaa-aa");
let payerP = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
let operatorP = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
let canisterEvm = "0x1111111111111111111111111111111111111111";
let tokenA = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
let b32 = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 1 }));

// ── Histories ──
type Kind = { #install; #load; #other; #unknown };
let DAY : Nat = 86_400_000_000_000;
func change(k : Kind, at : Nat) : RestoreGuard.Change = {
  timestamp_nanos = Nat64.fromNat(at);
  details = switch (k) {
    case (#install) { ?#code_deployment(()) };
    case (#load) { ?#load_snapshot(()) };
    case (#other) { ?#controllers_change(()) };
    case (#unknown) { null };
  };
};
func history(total : Nat64, cs : [(Kind, Nat)]) : RestoreGuard.History = {
  total_num_changes = total;
  recent_changes = Array.map<(Kind, Nat), RestoreGuard.Change>(cs, func((k, at)) { change(k, at) });
};

// A history that can change, counting how often it is read.
class Source(first : RestoreGuard.History) {
  public var now = first;
  public var reads = 0;
  public var broken = false;
  public var slow = false; // while true, a read waits before it answers
  public func get() : async* RestoreGuard.History {
    reads += 1;
    if (broken) { throw Error.reject("no answer") };
    let answer = now;
    while (slow) { await async {} };
    answer;
  };
};
let clean = history(2, [(#other, 1), (#install, 2)]);
let loaded = history(3, [(#other, 1), (#install, 2), (#load, 3_000_000_000)]);

await suite("RestoreGuard.newLoad", func() : async () {

  await test("first look: a load after the install counts, whatever came later that is not an install", func() : async () {
    // Mutations: look only at the last change; or only at changes after the one seen last (none here).
    assert RestoreGuard.newLoad(clean, null) == null;
    assert RestoreGuard.newLoad(history(0, []), null) == null;
    assert RestoreGuard.newLoad(loaded, null) == ?3_000_000_000;
    assert RestoreGuard.newLoad(history(5, [(#install, 1), (#load, 2), (#other, 3), (#unknown, 4)]), null) == ?2;
    // The install is no longer in the list: a load in it is newer than the install.
    assert RestoreGuard.newLoad(history(90, [(#load, 7), (#other, 8)]), null) == ?7;
  });

  await test("first look after an upgrade: a load up to 30 days before the install counts, an older one does not", func() : async () {
    // Mutations: a load before the install never counts (restore, then upgrade: paid twice); or
    // always does (every upgrade after a restore dealt with long ago holds payouts).
    assert RestoreGuard.newLoad(history(9, [(#load, 5), (#install, 5 + 30 * DAY)]), null) == ?5;
    assert RestoreGuard.newLoad(history(9, [(#load, 5), (#install, 6 + 30 * DAY)]), null) == null;
    // Measured from the latest install.
    assert RestoreGuard.newLoad(history(9, [(#load, 5), (#install, 6), (#install, 6 + 30 * DAY)]), null) == null;
  });

  await test("later looks: only changes since the last one count", func() : async () {
    // Mutations: count a load already seen (resuming would not last until the next payout); or miss
    // the change right after the last one seen.
    let h = history(12, [(#install, 10), (#load, 11), (#other, 12)]); // changes 10, 11 and 12
    assert RestoreGuard.newLoad(h, ?10) == ?11;
    assert RestoreGuard.newLoad(h, ?11) == null;
    assert RestoreGuard.newLoad(h, ?12) == null;
    assert RestoreGuard.newLoad(h, ?9) == ?11;
    // An install since the last look does not hide the load before it.
    assert RestoreGuard.newLoad(history(12, [(#load, 11), (#install, 11 + 31 * DAY)]), ?10) == ?11;
  });
});

await suite("RestoreGuard", func() : async () {

  await test("holds from the first look that finds a load until resumed, and does not find it again", func() : async () {
    // Mutations: do not keep the hold; read the history again while held; do not record what was
    // seen, so that resuming lasts for one look; or answer resume the same whether held or not.
    let src = Source(clean);
    let g = RestoreGuard.RestoreGuard(canisterP);
    g.setHistorySource(src.get);
    assert (await* g.refusal()) == null and g.heldSince() == null;
    src.now := loaded;
    assert (await* g.refusal()) == ?RestoreGuard.heldText(3_000_000_000);
    assert (await* g.refusal()) == ?RestoreGuard.heldText(3_000_000_000);
    assert src.reads == 2;
    assert g.heldSince() == ?3_000_000_000;
    assert g.resume() and not g.resume();
    assert (await* g.refusal()) == null;
    // A second load is a new one.
    src.now := history(4, [(#install, 2), (#load, 3), (#load, 4)]);
    assert (await* g.refusal()) == ?RestoreGuard.heldText(4);
  });

  await test("two looks at once: both refuse, and one that ends after a resume refuses without holding again", func() : async () {
    // Mutations: judge a look by what was seen when it ends, not when it began (the first of the two
    // takes the discovery, and the other lets its payout through); or hold on every find.
    for (first in [true, false].values()) {
      let src = Source(clean);
      let g = RestoreGuard.RestoreGuard(canisterP);
      g.setHistorySource(src.get);
      if (not first) { assert (await* g.refusal()) == null };
      src.now := loaded;
      let held = ?RestoreGuard.heldText(3_000_000_000);
      src.slow := true;
      let a = async { await* g.refusal() };
      let b = async { await* g.refusal() };
      await async {};
      src.slow := false;
      assert (await a) == held;
      assert (await b) == held;
      assert g.heldSince() != null;
    };
    let src = Source(loaded);
    let g = RestoreGuard.RestoreGuard(canisterP);
    g.setHistorySource(src.get);
    src.slow := true;
    let late = async { await* g.refusal() };
    while (src.reads == 0) { await async {} };
    src.slow := false;
    let quick = await* g.refusal();
    assert quick != null;
    ignore g.resume();
    assert (await late) != null;
    assert (await* g.refusal()) == null;
  });

  await test("a history that cannot be read refuses that payout only", func() : async () {
    // Mutations: let the payout through; or hold until a controller resumes.
    let src = Source(clean);
    let g = RestoreGuard.RestoreGuard(canisterP);
    g.setHistorySource(src.get);
    src.broken := true;
    switch (await* g.refusal()) { case (?m) { assert Text.contains(m, #text "could not be read") }; case (null) { assert false } };
    assert g.heldSince() == null;
    src.broken := false;
    assert (await* g.refusal()) == null;
  });
});

// ── EVM sessions ──
let config : Types.Config = {
  recipient = { owner = canisterP; subaccount = null }; tokens = [];
  evmChains = [{ chainId = 84532; recipient = canisterEvm; tokens = [{ address = tokenA; symbol = "AAA"; decimals = 6; name = ?"Token A"; version = ?"1" }] }];
  evmRpcCanister = null; ecdsaKeyName = null; nonceExpirySeconds = null;
};
func session(id : Text, deposited : Nat, consumed : Nat) : Types.StableSession = {
  id; payer = payerP; payerPublicKey = b32; deposited; consumed; remaining = deposited - consumed;
  voucherCount = 0; status = #open; openedAt = -1_000; lastActivityAt = 0; lastSequence = 0;
  lastCumulativeAmount = consumed; subaccount = Blob.fromArray([]); network = "eip155:84532"; token = tokenA;
  recipient = canisterEvm; autoClose = false; maxDuration = ?1; idleTimeout = null;
  evmDeposit = ?{ txHash = "0x01"; chainId = 84532; payerEvmAddress = "0x2222222222222222222222222222222222222222"; tokenAddress = tokenA };
};

await suite("EVM session closes ask first", func() : async () {

  await test("held: nothing is sent, the session stays open, the sweep leaves it, and a controller can close it unpaid", func() : async () {
    // The sender is stopped, so a close that got past the guard answers with the stop instead.
    // Mutations: drop the check in closeEvmSessionInternal; leave the session #closing on the
    // refusal; let the sweep keep trying; refuse forceResolveSession for an open session while held;
    // or accept it when nothing is held.
    let snd = EvmSender.EvmSender("k", null);
    snd.stopSends("test");
    let m = Sessions.Sessions(canisterP, config, Policy.Engine(), Escrow.EscrowManager(canisterP), EvmEscrow.EvmEscrowManager(), ?snd, { get = func() : ?Text { ?canisterEvm } });
    let src = Source(clean);
    m.restoreGuard.setHistorySource(src.get);
    m.loadStable([session("sess-1", 5000, 1000), session("sess-2", 5000, 5000)]);
    switch (await m.closeSession(payerP, "sess-1")) {
      case (#settlementFailed(e)) { assert Text.contains(e, #text(EvmSender.SENDS_STOPPED_PREFIX)) };
      case (_) { assert false };
    };
    switch (m.forceResolveSession("sess-1")) { case (#err(_)) {}; case (#ok) { assert false } };

    src.now := loaded;
    switch (await m.closeSession(payerP, "sess-1")) {
      case (#settlementFailed(e)) { assert Text.contains(e, #text(RestoreGuard.heldText(3_000_000_000))) };
      case (_) { assert false };
    };
    assert m.sessionCounts().open == 2;
    assert (await m.closeExpiredSessions()).size() == 0;
    assert m.forceResolveSession("sess-1") == #ok;
    assert m.sessionCounts().closed == 1;
    switch (m.forceResolveSession("sess-1")) { case (#err(_)) {}; case (#ok) { assert false } };

    // Resumed, the sweep closes the other one. It owes nothing, so the guard is not asked.
    assert m.restoreGuard.resume();
    let reads = src.reads;
    switch ((await m.closeExpiredSessions())[0]) { case (#ok(_)) {}; case (_) { assert false } };
    assert src.reads == reads;
  });
});

// ── Jobs ──
let ledger = persistent actor {
  var transfers = 0;
  public func icrc1_transfer(_a : Types.TransferArg) : async Types.TransferResult { transfers += 1; #Ok(transfers) };
  public func count() : async Nat { transfers };
};

await suite("Job payouts and refunds ask first", func() : async () {
  func registryWith(src : Source) : ServiceRegistry.ServiceRegistry {
    let r = ServiceRegistry.ServiceRegistry(canisterP, {
      recipient = { owner = canisterP; subaccount = null };
      tokens = [{ ledger = Principal.fromActor(ledger); symbol = "TST"; decimals = 6 : Nat8 }];
      ledgerFee = 10;
    });
    r.restoreGuard.setHistorySource(src.get);
    r;
  };
  func job(status : Types.JobStatus) : Types.Job = {
    id = "job-1"; serviceId = "svc-1"; buyer = Principal.toText(payerP); operator = ?operatorP; params = Blob.fromArray([]);
    paymentReceiptId = "r"; amount = 1_010; actualCost = null; status; result = null; proof = null;
    createdAt = 0; expiresAt = 0; completedAt = null; deliveryCallback = null; parkedTx = null;
  };
  func load(r : ServiceRegistry.ServiceRegistry, status : Types.JobStatus) {
    r.loadStable({ services = []; jobs = [("job-1", job(status))]; serviceCounter = 1; jobCounter = 1; evmRails = null; operatorPayouts = null });
  };

  await test("held: a refund, a payment to the operator and the sweep send nothing and change nothing", func() : async () {
    // Mutation: drop the check in refundOnRail or in settleToOperator (the ledger counts a transfer).
    let src = Source(loaded);
    let r = registryWith(src);
    load(r, #Disputed);
    for (refund in [true, false].values()) {
      load(r, #Disputed);
      switch (await r.resolveDispute("job-1", refund)) {
        case (#err(e)) { assert Text.contains(e, #text "Payouts are on hold") };
        case (#ok) { assert false };
      };
    };
    assert r.getJobStatus("job-1") == ?#Verified;
    ignore await r.expireJobs();
    assert r.getJobStatus("job-1") == ?#Verified;
    assert (await ledger.count()) == 0;
    // One already paid before the load is closed unpaid.
    assert r.resolveJob("job-1", #Settled) == #ok;
    switch (r.resolveJob("job-1", #Refunded)) { case (#err(_)) {}; case (#ok) { assert false } };
  });

  await test("a history that cannot be read for a while costs a job nothing: the sweep pays it once it can", func() : async () {
    // Mutation: answer the refusal as #err (either helper): the sweep counts it as a failed payout,
    // and after five of them tries only once an hour.
    let src = Source(clean);
    let r = registryWith(src);
    let before = await ledger.count();
    for ((status, paid) in [(#Verified, #Settled), (#Pending, #Refunded)].values()) {
      load(r, status);
      src.broken := true;
      for (_ in [1, 2, 3, 4, 5, 6].values()) { ignore await r.expireJobs() };
      assert r.getJobStatus("job-1") == ?status;
      src.broken := false;
      ignore await r.expireJobs();
      assert r.getJobStatus("job-1") == ?paid;
    };
    assert (await ledger.count()) == before + 2;
  });

  await test("not held: they go out, with one look per settle, and resolveJob takes only a parked job", func() : async () {
    // Mutations: the guard always refuses; look again between the operator's payment and the
    // buyer's remainder (a history unreadable just then leaves the buyer short); or resolveJob takes
    // any unfinished job.
    let src = Source(clean);
    let r = registryWith(src);
    load(r, #Verified);
    switch (r.resolveJob("job-1", #Settled)) { case (#err(_)) {}; case (#ok) { assert false } };
    r.loadStable({ services = []; jobs = [("job-1", { job(#Verified) with actualCost = ?400 })]; serviceCounter = 1; jobCounter = 1; evmRails = null; operatorPayouts = null });
    let before = await ledger.count();
    ignore await r.expireJobs();
    assert r.getJobStatus("job-1") == ?#Settled;
    assert (await ledger.count()) == before + 2; // the operator, and the buyer's remainder
    assert src.reads == 1;
  });
});

await suite("Gateway", func() : async () {
  await test("a gateway holds nothing until it has looked", func() : async () {
    // Mutation: resumePayouts answers true with nothing held.
    assert not Gateway.Gateway(config, canisterP).resumePayouts();
  });
});
