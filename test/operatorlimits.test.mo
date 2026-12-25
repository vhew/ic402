/// 2.27.0 — operator limits: the global signature-check rate (setSignatureCheckRate) and the wait
/// bounds on read calls (setReadWaits). 2.30.0: the cycle floor on a supplied balance
/// (cyclesBelowFloorAt), and the EVM payment floor that covers the sender's reserve
/// (evmPaymentBelowFloorAt).
///
/// Each test names the mutation that turns it red. What a timed-out read does on each path needs
/// a canister that does not answer, so it is in the replica suites (test/evm-outbound.test.ts,
/// test/ledger-faults.test.ts); here the setters, their bounds, and the bucket arithmetic.
import Gateway "../src/ic402/Gateway";
import Ic402 "../src/ic402/lib";
import Types "../src/ic402/Types";
import EvmUtils "../src/ic402/EvmUtils";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";
import Array "mo:base/Array";
import Text "mo:base/Text";
import Nat8 "mo:base/Nat8";
import { test; suite } "mo:test/async";

let canisterP = Principal.fromText("aaaaa-aa");
let canisterEvm = "0x1111111111111111111111111111111111111111";
// The EIP-3009 fields of test/noncebinding.test.mo, with a forged signature: well-formed, so it
// passes every cheap check, takes a rate token and fails the signature check. Its r has no curve
// point (2.29.0), so the check refuses it after a square root: the same answer, without a whole
// recovery, which takes ~3.5 s in the test interpreter since recovery moved to limb arithmetic.
let signer = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
let tokenA = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
let network = "eip155:84532";
let realS = Blob.fromArray(EvmUtils.hexToBytes("3d4668f36cee6112718e6d84883a841dd1bc4601d1007b00c35a05addcb65ef0"));
let forgedR = Blob.fromArray(Array.tabulate<Nat8>(32, func(i : Nat) : Nat8 { Nat8.fromNat(i + 8) }));
let b32 = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 1 }));
let SEC : Int = 1_000_000_000;

let config : Types.Config = {
  recipient = { owner = canisterP; subaccount = null };
  tokens = [];
  evmChains = [{
    chainId = 84532;
    recipient = canisterEvm;
    tokens = [{ address = tokenA; symbol = "AAA"; decimals = 6; name = ?"Token A"; version = ?"1" }];
  }];
  evmRpcCanister = null;
  ecdsaKeyName = null;
  nonceExpirySeconds = null;
};

let forged : Types.PaymentSignature = {
  scheme = "exact";
  network;
  signature = Blob.fromArray([]);
  publicKey = null;
  asset = null;
  sender = signer;
  nonce = Blob.fromArray([]);
  authorization = ?{
    from = signer; to = canisterEvm; value = 5000; validAfter = 0; validBefore = 9_999_999_999;
    nonce = b32; v = 27; r = forgedR; s = realS;
  };
};

func gateway() : Gateway.Gateway {
  let g = Gateway.Gateway(config, canisterP);
  g.loadStable({ g.toStable() with evmRecipient = ?canisterEvm });
  g;
};
func isInvalidSig(r : Types.PaymentResult) : Bool { switch (r) { case (#invalidSignature(_)) { true }; case (_) { false } } };
func isRateLimited(r : Types.PaymentResult) : Bool {
  switch (r) { case (#policyDenied(m)) { Text.contains(m, #text "Rate limited") }; case (_) { false } };
};
func isErr(r : { #ok; #err : Text }) : Bool { switch (r) { case (#err(_)) { true }; case (#ok) { false } } };

await suite("2.27.0: tokenBucketStepEvery, a bucket that can refill slower than one a second", func() : async () {
  await test("one token every 2 s: nothing after 1 s, one after 2 s", func() : async () {
    // Mutation: credit whole seconds x 1 (tokenBucketStep's arithmetic) — 1 s would admit.
    let a = Gateway.tokenBucketStepEvery(0, 0, 1 * SEC, 10, 2_000_000_000);
    assert not a.admit and a.tokens == 0 and a.lastRefill == 0;
    let b = Gateway.tokenBucketStepEvery(a.tokens, a.lastRefill, 2 * SEC, 10, 2_000_000_000);
    assert b.admit and b.tokens == 0 and b.lastRefill == 2 * SEC;
  });

  await test("a partial interval carries over", func() : async () {
    // Mutation: advance lastRefill to now — the half interval would be lost.
    let r = Gateway.tokenBucketStepEvery(0, 0, 3 * SEC, 10, 2_000_000_000);
    assert r.admit and r.lastRefill == 2 * SEC;
    let r2 = Gateway.tokenBucketStepEvery(r.tokens, r.lastRefill, 4 * SEC, 10, 2_000_000_000);
    assert r2.admit; // 3 s + 1 s = the second interval
  });

  await test("capped at the capacity", func() : async () {
    // Mutation: no cap.
    let r = Gateway.tokenBucketStepEvery(0, 0, 1_000 * SEC, 5, 1_000_000_000);
    assert r.admit and r.tokens == 4;
  });

  await test("a clock behind lastRefill credits nothing and does not trap", func() : async () {
    let r = Gateway.tokenBucketStepEvery(0, 10 * SEC, 5 * SEC, 5, 1_000_000_000);
    assert not r.admit and r.lastRefill == 10 * SEC;
  });

  await test("an interval of 0 is read as 1 ns, not a division by zero", func() : async () {
    let r = Gateway.tokenBucketStepEvery(0, 0, 3, 10, 0);
    assert r.admit and r.tokens == 2;
  });

  await test("tokenBucketRefill credits time at the capacity it is given, and takes no token", func() : async () {
    let idle = Gateway.tokenBucketRefill(60, 0, 3_600 * SEC, 60, 500_000_000);
    assert idle.tokens == 60 and idle.lastRefill == 3_600 * SEC;
    let part = Gateway.tokenBucketRefill(0, 0, 1_250_000_000, 60, 500_000_000);
    assert part.tokens == 2 and part.lastRefill == 1_000_000_000;
  });
});

// setSignatureCheckRate's arithmetic. The test interpreter's clock reads 42 ns and does not move,
// so a gateway never has idle time to credit; the change is checked here with an explicit clock.
await suite("2.27.0: tokenBucketRateChange, the bucket when the rate changes", func() : async () {
  await test("an hour idle, then a raised burst: 60 tokens, not the hour credited against the new burst", func() : async () {
    // Mutation: clamp only, without crediting the idle time at the old burst first (the next step
    // would credit the hour at 10,000: 7,260 tokens at once).
    let c = Gateway.tokenBucketRateChange(0, 0, 3_600 * SEC, 60, 500_000_000, 10_000);
    assert c.tokens == 60 and c.lastRefill == 3_600 * SEC;
    let next = Gateway.tokenBucketStepEvery(c.tokens, c.lastRefill, 3_600 * SEC, 10_000, 60_000_000_000);
    assert next.admit and next.tokens == 59;
  });

  await test("a lowered burst clamps the tokens", func() : async () {
    // Mutation: no clamp.
    let c = Gateway.tokenBucketRateChange(50, 0, 0, 60, 500_000_000, 5);
    assert c.tokens == 5 and c.lastRefill == 0;
  });

  await test("time before the change is credited at the old interval, and a partial interval carries over", func() : async () {
    // Mutation: credit at the new interval, or drop the partial interval.
    let c = Gateway.tokenBucketRateChange(0, 0, 1_250_000_000, 60, 500_000_000, 60);
    assert c.tokens == 2 and c.lastRefill == 1_000_000_000;
  });
});

await suite("2.27.0: setSignatureCheckRate", func() : async () {
  await test("the defaults are today's: 60 at once, 120 a minute", func() : async () {
    let g = gateway();
    let r = g.signatureCheckRate();
    assert r.burst == 60 and r.perMinute == 120;
    assert Gateway.DEFAULT_SIGNATURE_CHECK_BURST == 60 and Gateway.DEFAULT_SIGNATURE_CHECKS_PER_MINUTE == 120;
  });

  await test("out-of-range values are refused and change nothing", func() : async () {
    // Mutations: accept 0 (a bucket that never admits, or a division by zero); accept above the cap.
    let g = gateway();
    assert isErr(g.setSignatureCheckRate({ burst = 0; perMinute = 10 }));
    assert isErr(g.setSignatureCheckRate({ burst = 10_001; perMinute = 10 }));
    assert isErr(g.setSignatureCheckRate({ burst = 10; perMinute = 0 }));
    assert isErr(g.setSignatureCheckRate({ burst = 10; perMinute = 60_001 }));
    let r = g.signatureCheckRate();
    assert r.burst == 60 and r.perMinute == 120;
    assert g.setSignatureCheckRate({ burst = 10_000; perMinute = 60_000 }) == #ok;
    assert g.setSignatureCheckRate({ burst = 1; perMinute = 1 }) == #ok;
    let r2 = g.signatureCheckRate();
    assert r2.burst == 1 and r2.perMinute == 1;
  });

  await test("a lower burst limits the next signature checks", func() : async () {
    // Mutation: the bucket keeps the constant 60 (the setter changes only what the getter says).
    // The test interpreter's clock does not move, so nothing refills here.
    let g = gateway();
    assert g.setSignatureCheckRate({ burst = 3; perMinute = 1 }) == #ok;
    var i = 0;
    while (i < 3) { assert isInvalidSig(await g.settle(forged, ?5000)); i += 1 };
    assert isRateLimited(await g.settle(forged, ?5000));
  });

  await test("2.34.0: disputes have a limit of their own, at the same rate as payments", func() : async () {
    // Mutations: admitSignatureCheck takes from the payments' bucket, which a flood of payments
    // empties until a buyer's dispute window has closed; or it admits everything.
    let g = gateway();
    assert g.setSignatureCheckRate({ burst = 3; perMinute = 1 }) == #ok;
    var i = 0;
    while (i < 3) { ignore await g.settle(forged, ?5000); i += 1 };
    assert isRateLimited(await g.settle(forged, ?5000));
    while (i > 0) { assert g.admitSignatureCheck(); i -= 1 };
    assert not g.admitSignatureCheck();
  });

  await test("lowering the burst drops the tokens above it at once", func() : async () {
    // Mutation: the bucket keeps refilling to the old burst (the setter or the step ignoring it).
    let g = gateway();
    assert isInvalidSig(await g.settle(forged, ?5000)); // the bucket is full: 59 left
    assert g.setSignatureCheckRate({ burst = 2; perMinute = 1 }) == #ok;
    assert isInvalidSig(await g.settle(forged, ?5000));
    assert isInvalidSig(await g.settle(forged, ?5000));
    assert isRateLimited(await g.settle(forged, ?5000));
  });

  await test("raising the burst adds no tokens: they come at the rate", func() : async () {
    // Mutation: fill the bucket to the new burst on a change.
    let g = gateway();
    var i = 0;
    while (i < 60) { ignore await g.settle(forged, ?5000); i += 1 };
    assert isRateLimited(await g.settle(forged, ?5000));
    assert g.setSignatureCheckRate({ burst = 100; perMinute = 120 }) == #ok;
    assert isRateLimited(await g.settle(forged, ?5000));
  });

  await test("a burst raised before any check, as at init after an upgrade, starts from the default 60", func() : async () {
    // Behaviour only: with the interpreter's clock at 42 ns there is no idle time to credit, so
    // tokenBucketRateChange's tests above are what pin the arithmetic.
    let g = gateway();
    assert g.setSignatureCheckRate({ burst = 100; perMinute = 120 }) == #ok;
    var i = 0;
    while (i < 60) { assert isInvalidSig(await g.settle(forged, ?5000)); i += 1 };
    assert isRateLimited(await g.settle(forged, ?5000));
  });

  await test("verifyPayment shares the same limit", func() : async () {
    // Mutation: verifyPayment on a bucket of its own, or on the old constants.
    let g = gateway();
    assert g.setSignatureCheckRate({ burst = 1; perMinute = 1 }) == #ok;
    assert g.verifyPayment(forged, 5000, canisterEvm, tokenA).invalidReason == ?"invalid_exact_evm_payload_authorization_signature";
    assert g.verifyPayment(forged, 5000, canisterEvm, tokenA).invalidReason == ?"rate_limited";
    assert isRateLimited(await g.settle(forged, ?5000));
  });
});

await suite("2.27.0: setReadWaits", func() : async () {
  await test("by default every read waits for its answer", func() : async () {
    let w = gateway().readWaits();
    assert w.evmSecs == null and w.ledgerSecs == null;
  });

  await test("it stores each bound, and null goes back to waiting", func() : async () {
    // Mutation: swap the two fields, or ignore one.
    let g = gateway();
    assert g.setReadWaits({ evmSecs = ?60; ledgerSecs = ?30 }) == #ok;
    let w = g.readWaits();
    assert w.evmSecs == ?60 and w.ledgerSecs == ?30;
    assert g.setReadWaits({ evmSecs = null; ledgerSecs = ?300 }) == #ok;
    let w2 = g.readWaits();
    assert w2.evmSecs == null and w2.ledgerSecs == ?300;
  });

  await test("0 and more than 300 s are refused, and nothing changes", func() : async () {
    // Mutations: accept 0 (every read would time out at once); accept above the IC's 300 s cap;
    // apply the valid field before refusing the other.
    let g = gateway();
    assert g.setReadWaits({ evmSecs = ?60; ledgerSecs = ?30 }) == #ok;
    assert isErr(g.setReadWaits({ evmSecs = ?0; ledgerSecs = ?10 }));
    assert isErr(g.setReadWaits({ evmSecs = ?10; ledgerSecs = ?301 }));
    let w = g.readWaits();
    assert w.evmSecs == ?60 and w.ledgerSecs == ?30;
    assert g.setReadWaits({ evmSecs = ?1; ledgerSecs = ?300 }) == #ok;
  });

  await test("readWaitSeconds names the field it refuses", func() : async () {
    switch (Gateway.readWaitSeconds("ledgerSecs", ?301)) {
      case (#err(e)) { assert Text.contains(e, #text "ledgerSecs") and Text.contains(e, #text "300") };
      case (#ok(_)) { assert false };
    };
    assert Gateway.readWaitSeconds("evmSecs", null) == #ok(null);
    assert Gateway.readWaitSeconds("evmSecs", ?300) == #ok(?300);
  });
});

await suite("2.30.0: cyclesBelowFloorAt, the cycle floor on a balance the caller supplies", func() : async () {
  await test("below 500B is below the floor; 500B and above are not", func() : async () {
    // Mutations: `<=` (500B itself refused); the comparison reversed; the argument ignored for this
    // message's own balance (the test interpreter traps on Cycles.balance(), so that fails too).
    let g = gateway();
    assert g.cyclesBelowFloorAt(0);
    assert g.cyclesBelowFloorAt(499_999_999_999);
    assert not g.cyclesBelowFloorAt(500_000_000_000);
    assert not g.cyclesBelowFloorAt(581_000_000_000);
  });
});

await suite("setFreezingReserve", func() : async () {
  await test("is added to both floors, and can be taken away again", func() : async () {
    // Mutation: either floor ignores it.
    let g = gateway();
    g.setFreezingReserve(1_000);
    assert g.cyclesBelowFloorAt(500_000_000_999);
    assert not g.cyclesBelowFloorAt(500_000_001_000);
    assert g.evmPaymentBelowFloorAt(670_000_000_999, #settle);
    assert not g.evmPaymentBelowFloorAt(670_000_001_000, #settle);
    g.setFreezingReserve(0);
    assert not g.cyclesBelowFloorAt(500_000_000_000);
  });
});

await suite("2.30.0: evmPaymentBelowFloorAt, the floor that covers the EVM sender's reserve at its depth", func() : async () {
  await test("settle: 500B + 2 levels x 85B = 670B", func() : async () {
    // Mutations: one level, or the paths swapped; another hold; `<=`; `or` read as `and`.
    let g = gateway();
    assert Gateway.evmPaymentFloor(#settle) == 670_000_000_000;
    assert g.evmPaymentBelowFloorAt(669_999_999_999, #settle);
    assert not g.evmPaymentBelowFloorAt(670_000_000_000, #settle);
  });

  await test("EVM session open: 500B + 4 levels x 85B = 840B", func() : async () {
    let g = gateway();
    assert Gateway.evmPaymentFloor(#sessionOpen) == 840_000_000_000;
    assert Ic402.evmPaymentFloor(#sessionOpen) == 840_000_000_000; // the facade exports it
    assert g.evmPaymentBelowFloorAt(839_999_999_999, #sessionOpen);
    assert not g.evmPaymentBelowFloorAt(840_000_000_000, #sessionOpen);
  });

  await test("below the cycle floor is below it too", func() : async () {
    // Mutation: the argument ignored for this message's own balance (the interpreter traps on it).
    let g = gateway();
    assert g.evmPaymentBelowFloorAt(0, #settle);
    assert g.evmPaymentBelowFloorAt(499_999_999_999, #sessionOpen);
  });
});
