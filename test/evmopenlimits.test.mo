/// The limits on opening EVM sessions (Gateway.setEvmSessionLimits), and the retries of an expiry
/// close that failed with nothing sent.
///
/// Opening a session and closing it unused costs the payer nothing and the canister two EVM
/// transactions, so a paying address waits after a close, and the canister opens only so many
/// sessions an hour. The interpreter has no clock that moves, no tECDSA, and traps on
/// Cycles.balance(), so the limiter is tested on times passed in, and an open that gets past it is
/// stopped at the sender's send lock. The paths that send are in test/evm-outbound.test.ts.
/// Each test names the mutation that turns it red.
import Gateway "../src/ic402/Gateway";
import Sessions "../src/ic402/Sessions";
import Types "../src/ic402/Types";
import Policy "../src/ic402/Policy";
import Escrow "../src/ic402/Escrow";
import EvmEscrow "../src/ic402/EvmEscrow";
import EvmSender "../src/ic402/EvmSender";
import RestoreGuard "../src/ic402/RestoreGuard";
import EvmUtils "../src/ic402/EvmUtils";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";
import Array "mo:base/Array";
import Text "mo:base/Text";
import { test; suite } "mo:test/async";

let canisterP = Principal.fromText("aaaaa-aa");
let payerP = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
let canisterEvm = "0x1111111111111111111111111111111111111111";
// The real EIP-3009 signature of test/evmrail.test.mo (Hardhat key #0).
let signer = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
let tokenA = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
let b32 = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 1 }));
let signed : Types.PaymentSignature = {
  scheme = "exact"; network = "eip155:84532"; signature = Blob.fromArray([]); publicKey = ?b32; asset = null;
  sender = signer; nonce = Blob.fromArray([]);
  authorization = ?{
    from = signer; to = canisterEvm; value = 5000; validAfter = 0; validBefore = 9_999_999_999; nonce = b32; v = 0;
    r = Blob.fromArray(EvmUtils.hexToBytes("a5c642f694f8c9a6401f3f5a343eb3e108096cdc509a745a0e5afd8a90bc17da"));
    s = Blob.fromArray(EvmUtils.hexToBytes("3d4668f36cee6112718e6d84883a841dd1bc4601d1007b00c35a05addcb65ef0"));
  };
};
let config : Types.Config = {
  recipient = { owner = canisterP; subaccount = null }; tokens = [];
  evmChains = [{ chainId = 84532; recipient = canisterEvm; tokens = [{ address = tokenA; symbol = "AAA"; decimals = 6; name = ?"Token A"; version = ?"1" }] }];
  evmRpcCanister = null; ecdsaKeyName = null; nonceExpirySeconds = null;
};
let intent : Types.SessionIntent = {
  network = "eip155:84532"; token = tokenA; recipient = canisterEvm; suggestedDeposit = 5000; minDeposit = null;
  expiry = 9_999_999_999_000_000_000; costPerCall = null; description = null;
};
let clientCfg : Types.SessionConfig = { maxDeposit = 5000; autoClose = false; idleTimeout = null };

func evmSession(deposited : Nat, consumed : Nat) : Types.StableSession = {
  id = "sess-1"; payer = payerP; payerPublicKey = b32; deposited; consumed; remaining = deposited - consumed;
  voucherCount = 0; status = #open; openedAt = 0; lastActivityAt = 0; lastSequence = 0;
  lastCumulativeAmount = consumed; subaccount = Blob.fromArray([]); network = "eip155:84532"; token = tokenA;
  recipient = canisterEvm; autoClose = false; maxDuration = null; idleTimeout = null;
  evmDeposit = ?{ txHash = "0x01"; chainId = 84532; payerEvmAddress = Text.toLowercase(signer); tokenAddress = tokenA };
};

func mk(snd : EvmSender.EvmSender, pool : EvmEscrow.EvmEscrowManager) : Sessions.Sessions { mkWith(?snd, pool) };
func senderless() : Sessions.Sessions { mkWith(null, EvmEscrow.EvmEscrowManager()) };
func mkWith(snd : ?EvmSender.EvmSender, pool : EvmEscrow.EvmEscrowManager) : Sessions.Sessions {
  let m = Sessions.Sessions(canisterP, config, Policy.Engine(), Escrow.EscrowManager(canisterP), pool, snd, { get = func() : ?Text { ?canisterEvm } });
  m.restoreGuard.setHistorySource(func() : async* RestoreGuard.History { { total_num_changes = 0; recent_changes = [] } });
  m;
};
func denied(r : { #ok : Types.SessionState; #err : Types.PaymentResult }, text : Text) : Bool {
  switch (r) { case (#err(#policyDenied(m))) { m == text }; case (_) { false } };
};

await suite("EvmOpenLimiter", func() : async () {

  await test("an address waits out the delay after a close; others do not; its spelling does not matter", func() : async () {
    // Mutations: no wait, or one that never ends; key on the text; or make everyone wait.
    let l = Sessions.EvmOpenLimiter();
    assert l.get() == { reopenDelaySeconds = 600; maxPerHour = ?30 }; // the defaults
    l.closing(signer, 1_000);
    assert l.waitUntil(Text.toLowercase(signer), 1_000) == ?1_600;
    assert l.waitUntil(signer, 1_599) == ?1_600;
    assert l.waitUntil(signer, 1_600) == null;
    assert l.waitUntil(canisterEvm, 1_000) == null;
    l.closing(signer, 1_500); // a later close counts from itself
    assert l.waitUntil(signer, 1_600) == ?2_100;
    assert l.set({ l.get() with reopenDelaySeconds = 0 }) == #ok;
    assert l.waitUntil(signer, 1_501) == null;
  });

  await test("no more than maxPerHour opens in any 60 minutes", func() : async () {
    // Mutations: `>`; a window that starts afresh on the hour (or a bucket, which lets through twice
    // the number in the first hour); no place freed as time passes; or keep the count of an earlier
    // limit once there was none.
    let l = Sessions.EvmOpenLimiter();
    assert l.set({ reopenDelaySeconds = 600; maxPerHour = ?2 }) == #ok;
    assert l.take(1_000) == #ok;
    assert l.take(4_000) == #ok;
    assert l.take(4_001) == #full(?4_600); // when the first of the two is an hour old
    assert l.take(4_599) == #full(?4_600);
    assert l.take(4_600) == #ok;
    assert l.take(4_601) == #full(?7_600);
    // Lowered: a place frees only once enough of them have aged out.
    assert l.set({ reopenDelaySeconds = 600; maxPerHour = ?1 }) == #ok;
    assert l.take(4_602) == #full(?8_200);
    assert l.set({ reopenDelaySeconds = 600; maxPerHour = ?0 }) == #ok;
    assert l.take(99_999) == #full(null);
    assert l.set({ reopenDelaySeconds = 600; maxPerHour = null }) == #ok;
    assert l.take(99_999) == #ok;
    assert l.set({ reopenDelaySeconds = 600; maxPerHour = ?1 }) == #ok; // counts from here
    assert l.take(99_999) == #ok;
    assert l.take(99_999) == #full(?103_599);
  });

  await test("a place given back is free again, and only one is given back", func() : async () {
    // Mutations: giveBack does nothing; or frees every open of that second.
    let l = Sessions.EvmOpenLimiter();
    assert l.set({ reopenDelaySeconds = 600; maxPerHour = ?2 }) == #ok;
    assert l.take(5) == #ok and l.take(5) == #ok;
    l.giveBack(5);
    assert l.take(5) == #ok;
    assert l.take(5) == #full(?3_605);
  });

  await test("limits out of range are refused and change nothing", func() : async () {
    // Mutation: drop a bound (the lists behind the limits then grow without one).
    let gate = Gateway.Gateway(config, canisterP);
    for (bad in [{ reopenDelaySeconds = 86_401; maxPerHour = ?30 }, { reopenDelaySeconds = 600; maxPerHour = ?10_001 }].values()) {
      switch (gate.setEvmSessionLimits(bad)) { case (#err(_)) {}; case (#ok) { assert false } };
    };
    assert gate.evmSessionLimits() == Sessions.DEFAULT_EVM_OPEN_LIMITS;
    assert gate.setEvmSessionLimits({ reopenDelaySeconds = 86_400; maxPerHour = ?10_000 }) == #ok;
    assert gate.evmSessionLimits() == { reopenDelaySeconds = 86_400; maxPerHour = ?10_000 };
  });
});

await suite("openEvmSession applies them", func() : async () {

  await test("an address that just closed a session cannot open another yet, even for another principal; nothing is taken", func() : async () {
    // Mutations: do not note the close (closeEvmSessionInternal); note the principal, or the
    // canister's address; do not ask waitUntil at the open; or keep the open lock on the refusal.
    let snd = EvmSender.EvmSender("k", null);
    let m = mk(snd, EvmEscrow.EvmEscrowManager());
    m.loadStable([evmSession(5000, 5000)]); // fully used and settling to self: closes without a send
    switch (await m.closeSession(payerP, "sess-1")) { case (#ok(_)) {}; case (_) { assert false } };
    let other = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
    for (p in [payerP, other, payerP].values()) {
      assert denied(await m.openSession(p, intent, clientCfg, signed), Sessions.reopenDelayText(600));
    };
    // Without a wait the open goes on: to the payer's slot, which another transfer holds here.
    assert m.setEvmOpenLimits({ reopenDelaySeconds = 0; maxPerHour = ?30 }) == #ok;
    ignore snd.inFlightPayers.claim(snd.inFlightPayers.key(84532, tokenA, EvmUtils.hexToBytes(signer)), 0);
    assert denied(await m.openSession(payerP, intent, clientCfg, signed), EvmSender.PAYER_BUSY);
  });

  await test("once the hour's total is used up an open is refused before its deposit is sent, and gives back what it took", func() : async () {
    // Mutations: do not ask take (the open goes on to the send, and the interpreter traps); or keep
    // the payer's slot, the authorization, the pool allocation or the open lock on the refusal.
    let snd = EvmSender.EvmSender("k", null);
    let pool = EvmEscrow.EvmEscrowManager();
    let m = mk(snd, pool);
    assert m.setEvmOpenLimits({ reopenDelaySeconds = 600; maxPerHour = ?0 }) == #ok;
    for (_ in [1, 2].values()) {
      assert denied(await m.openSession(payerP, intent, clientCfg, signed), Sessions.opensFullText(null));
    };
    assert snd.inFlightPayers.size() == 0 and pool.totalAllocated(84532, tokenA) == 0;
    let ak = snd.broadcastAuthorizations.key(84532, tokenA, EvmUtils.hexToBytes(signer), Blob.toArray(b32));
    assert snd.broadcastAuthorizations.claim(ak, 9_999_999_999, 0) == #ok;
  });

  await test("an open whose deposit was not sent does not count", func() : async () {
    // Mutation: do not give the place back on a pre-broadcast #err. The stopped sender refuses the
    // deposit before it is simulated; the second open would then hear that the hour is used up.
    let snd = EvmSender.EvmSender("k", null);
    snd.stopSends("test");
    let m = mk(snd, EvmEscrow.EvmEscrowManager());
    assert m.setEvmOpenLimits({ reopenDelaySeconds = 600; maxPerHour = ?1 }) == #ok;
    for (_ in [1, 2].values()) {
      switch (await m.openSession(payerP, intent, clientCfg, signed)) {
        case (#err(#settlementFailed(e))) { assert Text.contains(e, #text(EvmSender.SENDS_STOPPED_PREFIX)) };
        case (_) { assert false };
      };
    };
  });
});

await suite("an expiry close that failed with nothing sent", func() : async () {

  await test("closeRetryDue: five tries at once, then one an hour", func() : async () {
    // Mutations: no end to the quick tries (each one can cost a threshold signature); or none after them.
    let HOUR : Int = 3_600_000_000_000;
    assert Sessions.closeRetryDue(1, 0, 1) and Sessions.closeRetryDue(4, 0, 1);
    assert not Sessions.closeRetryDue(5, 0, HOUR - 1);
    assert Sessions.closeRetryDue(5, 0, HOUR);
    assert not Sessions.closeRetryDue(6, HOUR, 2 * HOUR - 1);
  });

  await test("leaves the session open, and the sweep takes it up again at that pace; a refusal that clears by itself is not counted", func() : async () {
    // The refund is refused for its amount, before the balance is read: a failure that is tried and
    // sends nothing. Mutations: park the session #closing (before: it then waited for a controller for
    // good); do not count the failure (the sweep tries every tick for ever); count a stopped sender's
    // refusal; or count the payer's own close.
    let snd = EvmSender.EvmSender("k", null);
    let tooMuch = 2 ** 256;
    // On the refund leg, on the settle leg, and with no sender at all.
    for ((consumed, m, text) in [
      (0, mk(snd, EvmEscrow.EvmEscrowManager()), "refund failed — nothing broadcast"),
      (tooMuch, mk(snd, EvmEscrow.EvmEscrowManager()), "settle failed — nothing broadcast"),
      (0, senderless(), "sender not configured"),
    ].values()) {
      m.loadStable([{ evmSession(tooMuch, consumed) with openedAt = -1_000; maxDuration = ?1; recipient = "0x4444444444444444444444444444444444444444" }]);
      // A payer's own failed close is answered to the payer and is not one of the sweep's tries.
      switch (await m.closeSession(payerP, "sess-1")) { case (#settlementFailed(_)) {}; case (_) { assert false } };
      for (_ in [1, 2, 3, 4, 5].values()) {
        switch ((await m.closeExpiredSessions())[0]) {
          case (#settlementFailed(e)) { assert Text.contains(e, #text text) };
          case (_) { assert false };
        };
        assert m.sessionCounts().open == 1;
      };
      assert (await m.closeExpiredSessions()).size() == 0; // not due for an hour
      // The payer can still close it, any time, and is answered.
      switch (await m.closeSession(payerP, "sess-1")) { case (#settlementFailed(_)) {}; case (_) { assert false } };
    };

    let waits = mk(snd, EvmEscrow.EvmEscrowManager());
    waits.loadStable([{ evmSession(5000, 0) with openedAt = -1_000; maxDuration = ?1 }]);
    snd.stopSends("test");
    for (_ in [1, 2, 3, 4, 5, 6, 7].values()) { assert (await waits.closeExpiredSessions()).size() == 1 };
    assert waits.sessionCounts().open == 1;
  });
});
