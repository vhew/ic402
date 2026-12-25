/// 2.26.0 — a server nonce's lock belongs to one payment; the global bucket is taken right before
/// the signature check, after every cheap check; the nonce store is collected as it goes; nonces
/// cannot be computed.
///
/// Each test names the mutation that turns it red. The in-flight case (a second payment while the
/// first holds the lock in its simulation) needs a held RPC answer, so it is in
/// test/evm-outbound.test.ts; here the decision itself (serverNonceLockedAnswer) and every path
/// that runs before a broadcast.
import Gateway "../src/ic402/Gateway";
import Nonce "../src/ic402/Nonce";
import Types "../src/ic402/Types";
import EvmUtils "../src/ic402/EvmUtils";
import Utils "../src/ic402/Utils";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";
import Array "mo:base/Array";
import Text "mo:base/Text";
import Time "mo:base/Time";
import Nat8 "mo:base/Nat8";
import SHA256 "mo:sha2/Sha256";
import { test; suite } "mo:test/async";

let canisterP = Principal.fromText("aaaaa-aa");
let canisterEvm = "0x1111111111111111111111111111111111111111";
// The real EIP-3009 signature of test/evmrail.test.mo (Hardhat key #0): from `signer`, to
// `canisterEvm`, value 5000, validAfter 0, validBefore 9_999_999_999, nonce 0x0101…01, token A.
let signer = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
let tokenA = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
let network = "eip155:84532";
let realR = Blob.fromArray(EvmUtils.hexToBytes("a5c642f694f8c9a6401f3f5a343eb3e108096cdc509a745a0e5afd8a90bc17da"));
let realS = Blob.fromArray(EvmUtils.hexToBytes("3d4668f36cee6112718e6d84883a841dd1bc4601d1007b00c35a05addcb65ef0"));
let b32 = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 1 }));
let SEC : Int = 1_000_000_000;

let chainA : Types.EvmChainConfig = {
  chainId = 84532;
  recipient = canisterEvm;
  tokens = [{ address = tokenA; symbol = "AAA"; decimals = 6; name = ?"Token A"; version = ?"1" }];
};

let config : Types.Config = {
  recipient = { owner = canisterP; subaccount = null };
  tokens = [];
  evmChains = [chainA];
  evmRpcCanister = null;
  ecdsaKeyName = null;
  nonceExpirySeconds = null;
};

/// The real payment, with server nonce `serverNonce` and signature `r` (realR verifies; anything
/// else is a forgery of the same fields).
func payment(serverNonce : Blob, r : Blob) : Types.PaymentSignature = {
  scheme = "exact";
  network;
  signature = Blob.fromArray([]);
  publicKey = null;
  asset = null;
  sender = signer;
  nonce = serverNonce;
  authorization = ?{
    from = signer;
    to = canisterEvm;
    value = 5000;
    validAfter = 0;
    validBefore = 9_999_999_999;
    nonce = b32;
    v = 27;
    r;
    s = realS;
  };
};
func withAuthz(p : Types.PaymentSignature, f : (Types.Eip3009Authorization) -> Types.Eip3009Authorization) : Types.PaymentSignature {
  switch (p.authorization) { case (?a) { { p with authorization = ?f(a) } }; case (null) { p } };
};
// The same authorization with validBefore = 100 (expired, whatever the interpreter's clock),
// signed by the same key (Hardhat #0) over the same domain: v = 28.
let expiredR = Blob.fromArray(EvmUtils.hexToBytes("29d7792b2963d08c1b4ea68d242d9f5967c8e37d5e0213195eaaf1182e744d8d"));
let expiredS = Blob.fromArray(EvmUtils.hexToBytes("15169517e202d25cd9a855845af24f2543534b0e4a37d2b0122f366e500aafe9"));
func expiredPayment(serverNonce : Blob) : Types.PaymentSignature {
  withAuthz(payment(serverNonce, realR), func(a) { { a with validBefore = 100; v = 28 : Nat8; r = expiredR; s = expiredS } });
};
let forgedR = Blob.fromArray(Array.tabulate<Nat8>(32, func(i : Nat) : Nat8 { Nat8.fromNat(i + 7) }));
// 2.29.0: an r with no curve point (x³ + 7 has no square root). The signature check refuses it
// at its first step, a square root, with the same answer as any forged signature. The metering
// loops below use it, because a whole recovery takes ~3.5 s in the test interpreter since
// recovery moved to limb arithmetic; the single forgeries keep forgedR, which runs all of it.
let offCurveR = Blob.fromArray(Array.tabulate<Nat8>(32, func(i : Nat) : Nat8 { Nat8.fromNat(i + 8) }));
let none = Blob.fromArray([]);

/// A gateway whose EVM recipient is derived (restored), so an EVM settle reaches the signature
/// check. With no RPC and no key there is no sender, so a verified payment ends
/// #settlementFailed("EVM sender not configured") right after the nonce lock: the first thing
/// past the signature check.
func gateway() : Gateway.Gateway {
  let g = Gateway.Gateway(config, canisterP);
  g.loadStable({ g.toStable() with evmRecipient = ?canisterEvm });
  g;
};
/// A gateway whose server nonce `n` is locked by an attempt from before an upgrade (outcome
/// unknown, no holder recorded), expiring at `expiry`.
func gatewayWithRestoredLock(n : Blob, expiry : Int) : Gateway.Gateway {
  let g = gateway();
  g.loadStable({
    g.toStable() with evmRecipient = ?canisterEvm;
    nonces = { nonces = [(n, (expiry, 5000, network, tokenA))]; counter = 1; lockedNonces = ?[n] };
  });
  g;
};
func noSender(r : Types.PaymentResult) : Bool {
  switch (r) { case (#settlementFailed(m)) { Text.contains(m, #text "EVM sender not configured") }; case (_) { false } };
};
func isPending(r : Types.PaymentResult) : Bool { switch (r) { case (#settlementPending(_)) { true }; case (_) { false } } };
func isInvalidSig(r : Types.PaymentResult) : Bool { switch (r) { case (#invalidSignature(_)) { true }; case (_) { false } } };
func isRateLimited(r : Types.PaymentResult) : Bool {
  switch (r) { case (#policyDenied(m)) { Text.contains(m, #text "Rate limited") }; case (_) { false } };
};

await suite("2.26.0: the lock on a server nonce belongs to one payment", func() : async () {

  await test("a locked nonce answers pending only to the payment holding it; another payment is refused", func() : async () {
    // Mutations: answer pending whatever the holder (the 2.25.0 behaviour: any request naming
    // the nonce read "maybe paid"); or refuse a lock with no recorded holder (one restored by an
    // upgrade), which would tell the payer whose payment may have landed to pay again.
    let k = "evm:aa:01";
    assert isPending(Gateway.serverNonceLockedAnswer(?k, k));
    assert Gateway.serverNonceLockedAnswer(?"evm:aa:02", k) == #policyDenied(Gateway.NONCE_HELD_BY_ANOTHER_PAYMENT);
    assert isPending(Gateway.serverNonceLockedAnswer(null, k));
  });

  await test("a payment's key is its from and its authorization nonce, whatever the hex case", func() : async () {
    // Mutation: key on `from` alone (the 2.25.0 holder): a payer's own second authorization, or
    // a copy with any other authorization nonce, then counts as the same payment and reads pending.
    let p = payment(none, realR);
    let upper = { p with authorization = ?{ (switch (p.authorization) { case (?a) { a }; case (null) { assert false; loop {} } }) with from = Text.toUppercase(signer) } };
    assert Gateway.chargePaymentKey(p) == Gateway.chargePaymentKey(upper);
    let other = { p with authorization = ?{ (switch (p.authorization) { case (?a) { a }; case (null) { assert false; loop {} } }) with nonce = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 2 })) } };
    assert Gateway.chargePaymentKey(p) != Gateway.chargePaymentKey(other);
    let icp = { p with network = "icp:1"; sender = "2vxsx-fae"; authorization = null };
    assert Gateway.chargePaymentKey(icp) == Gateway.chargePayerKey(icp);
  });

  await test("a forged payment presenting a locked nonce is refused for its signature and leaves the lock alone", func() : async () {
    // Mutations: unlock the server nonce on a refusal before the signature check (2.25.0 did,
    // having locked first: with the lock moved after the check, that unlock would free another
    // payment's lock); or answer a locked nonce before the signature check.
    let g = gateway();
    let n = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 9 }));
    // Restored by an upgrade: locked, outcome unknown, no holder recorded.
    g.loadStable({
      g.toStable() with evmRecipient = ?canisterEvm;
      nonces = { nonces = [(n, (Time.now() + 300 * SEC, 5000, network, tokenA))]; counter = 1; lockedNonces = ?[n] };
    });
    assert isInvalidSig(await g.settle(payment(n, forgedR), ?5000));
    assert isInvalidSig(await g.settle(payment(n, forgedR), ?5000));
    // Still locked: the real payment hears pending (it may be the one that landed).
    assert isPending(await g.settle(payment(n, realR), ?5000));
  });

  await test("no refusal before the lock touches a locked nonce, whatever the payment got wrong", func() : async () {
    // Mutations: unlock the server nonce on any one of these refusals (only the call that took the
    // lock may release it). After each, the real payment must still find the lock and hear pending.
    let n = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 8 }));
    let g = gatewayWithRestoredLock(n, Time.now() + 300 * SEC);
    let real = payment(n, realR);
    let variants : [Types.PaymentSignature] = [
      { real with authorization = null }, // no authorization
      withAuthz(real, func(a) { { a with nonce = Blob.fromArray([1, 2, 3]) } }), // fields out of range
      withAuthz(real, func(a) { { a with to = "0x2222222222222222222222222222222222222222" } }), // wrong recipient
      withAuthz(real, func(a) { { a with value = 4000 } }), // wrong value
      { real with asset = ?"0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" }, // a token this canister does not take
      withAuthz(real, func(a) { { a with validAfter = 9_000_000_000 } }), // not yet valid (time checks skipped: the signature fails)
      payment(n, forgedR), // signature
    ];
    for (v in variants.vals()) {
      switch (await g.settle(v, ?5000)) {
        case (#settlementPending(_)) { assert false }; // none of these is the payment holding the lock
        case (_) {};
      };
      assert isPending(await g.settle(real, ?5000));
    };
    // A split route is refused before the lock too: the ceiling is skipped for a held nonce, but
    // this payment is signed to the canister, not to the split.
    switch (await g.settleToSplit(real, ?5000, { finder = "0x3333333333333333333333333333333333333333"; finderShareBps = 1000 })) {
      case (#settlementPending(_)) { assert false };
      case (_) {};
    };
    assert isPending(await g.settle(real, ?5000));
  });

  await test("the same payment re-sent while its nonce is locked hears pending even when a policy now refuses it", func() : async () {
    // Mutation: apply the policy (or the validity window) to a payment whose nonce is already
    // locked: the payer whose first attempt may land is told the payment was refused, and pays
    // again. 2.25.0 answered the lock first; 2.26.0 verifies the signature first and skips only
    // the checks that depend on time or changeable state.
    let n = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 6 }));
    let g = gatewayWithRestoredLock(n, Time.now() + 300 * SEC);
    g.setPolicy(null, {
      maxPerTransaction = ?1000; maxPerDay = null; rateLimitPerMinute = null; maxSessionDeposit = null;
      maxConcurrentSessions = null; maxSessionDuration = null; sessionIdleTimeout = null;
      allowedCallers = null; blockedCallers = null;
    });
    assert isPending(await g.settle(payment(n, realR), ?5000));
    // A fresh nonce is still subject to the policy.
    let fresh = g.requireEvm(5000)[0].nonce;
    switch (await g.settle(payment(fresh, realR), ?5000)) { case (#policyDenied(_)) {}; case (_) { assert false } };
  });

  await test("the same payment re-sent with its nonce held skips the validity window; a fresh nonce does not", func() : async () {
    // Mutations: apply validAfter / expiresTooSoon to a held nonce (the payer whose first attempt
    // may land is told "sign a new one"); or skip them for a fresh nonce.
    let fresh = gateway();
    let fn = fresh.requireEvm(5000)[0].nonce;
    switch (await fresh.settle(expiredPayment(fn), ?5000)) { case (#expired(_)) {}; case (_) { assert false } };
    assert fresh.precheckEvmPayment(expiredPayment(fn), 5000, null) == #err("invalid_exact_evm_payload_authorization_valid_before");
    let n = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 4 }));
    let g = gatewayWithRestoredLock(n, Time.now() + 300 * SEC);
    assert g.precheckEvmPayment(expiredPayment(n), 5000, null) == #ok; // as settle: the filter does not refuse it
    assert isPending(await g.settle(expiredPayment(n), ?5000));
  });

  await test("an ICP request naming a nonce an EVM payment holds is refused as expired, not told pending", func() : async () {
    // Mutation: read the lock before the nonce's network binding on the ICP path (the EVM lock
    // then answers #settlementPending to anyone naming its nonce over ICP).
    let n = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 3 }));
    let g = gatewayWithRestoredLock(n, Time.now() + 300 * SEC);
    let caller = Principal.fromText("2vxsx-fae");
    let icp = { payment(n, realR) with network = "icp:1"; sender = Principal.toText(caller); authorization = null };
    switch (await g.settleFrom(caller, icp, ?5000)) { case (#expired(_)) {}; case (_) { assert false } };
  });

  await test("a lock that ended unknown is dead once its nonce expires, even before the clean-up runs", func() : async () {
    // Mutation: peek reads every lock as #locked (2.25.0: until the cap's clean-up, a restored
    // lock answered pending to anyone, days later).
    let n = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 5 }));
    let g = gatewayWithRestoredLock(n, Time.now() - SEC);
    switch (await g.settle(payment(n, realR), ?5000)) { case (#expired(_)) {}; case (_) { assert false } };
  });

  await test("a forged payment presenting a free nonce does not lock it", func() : async () {
    // Mutation: lock before the signature check and keep the lock on a refusal — the forgery
    // would then hold the honest payer's nonce, who would read pending.
    let g = gateway();
    let n = g.requireEvm(5000)[0].nonce;
    assert isInvalidSig(await g.settle(payment(n, forgedR), ?5000));
    assert noSender(await g.settle(payment(n, realR), ?5000)); // locked now, then released (no sender)
  });

  await test("a nonce bound to another price is refused before anything is locked", func() : async () {
    // Mutation: take the nonce-bound amount without comparing it to the resource's price.
    let g = gateway();
    let n = g.requireEvm(4000)[0].nonce;
    switch (await g.settle(payment(n, realR), ?5000)) {
      case (#policyDenied(m)) { assert Text.contains(m, #text "does not match the resource price") };
      case (_) { assert false };
    };
  });
});

await suite("2.26.0: the global bucket is taken right before the signature check, not first", func() : async () {
  // The signature check costs ~180M instructions (measured 2026-11-29; ~14M since 2.29.0), so it stays metered by the
  // global bucket (60 at once, +2 a second; the test interpreter's clock does not move, so no
  // refill here). 2.26.0 takes the token only after every cheap check: a malformed request spends
  // none, so it cannot empty the bucket. A flood of well-formed forgeries still can (known
  // residual until the signature check is cheaper).
  func wrongValue(n : Blob) : Types.PaymentSignature { withAuthz(payment(n, forgedR), func(a) { { a with value = 4000 } }) };

  await test("malformed payments spend no token: an honest settle after 70 of them is not rate limited", func() : async () {
    // Mutation: take the token before the cheap checks (2.25.0 took it first).
    let g = gateway();
    var i = 0;
    while (i < 70) { assert not isRateLimited(await g.settle(wrongValue(none), ?5000)); i += 1 };
    assert noSender(await g.settle(payment(none, realR), ?5000));
  });

  await test("well-formed payments are metered: the 61st signature check in a burst is refused", func() : async () {
    // Mutation: no token before the signature check (the check would run unmetered, ~14M
    // instructions each since 2.29.0, for anyone).
    let g = gateway();
    var i = 0;
    while (i < 60) { assert isInvalidSig(await g.settle(payment(none, offCurveR), ?5000)); i += 1 };
    assert isRateLimited(await g.settle(payment(none, forgedR), ?5000));
    assert isRateLimited(await g.settle(payment(none, realR), ?5000)); // the residual: honest payers wait too
  });

  await test("verifyPayment: malformed requests spend no token; well-formed ones are metered", func() : async () {
    // Mutations: the token before the cheap checks; or none at all.
    let g = gateway();
    var i = 0;
    while (i < 70) {
      let v = g.verifyPayment(wrongValue(none), 5000, canisterEvm, tokenA);
      assert v.invalidReason == ?"invalid_exact_evm_payload_authorization_value_mismatch";
      i += 1;
    };
    // A payment to someone else's address, checked against that address, is refused as cheaply.
    let elsewhere = "0x9999999999999999999999999999999999999999";
    let foreign = withAuthz(payment(none, forgedR), func(a) { { a with to = elsewhere } });
    i := 0;
    while (i < 70) {
      let v = g.verifyPayment(foreign, 5000, elsewhere, tokenA);
      assert v.invalidReason == ?"invalid_exact_evm_payload_recipient_mismatch";
      i += 1;
    };
    assert g.verifyPayment(payment(none, realR), 5000, canisterEvm, tokenA).isValid;
    i := 1;
    while (i < 60) { ignore g.verifyPayment(payment(none, offCurveR), 5000, canisterEvm, tokenA); i += 1 };
    assert g.verifyPayment(payment(none, realR), 5000, canisterEvm, tokenA).invalidReason == ?"rate_limited";
  });

  await test("EVM session opens: malformed opens spend no token; well-formed ones are metered", func() : async () {
    // Mutations: the token before the cheap checks (a missing session key was refused after it);
    // or none at all. A caller per open: the per-caller policy limit is not what this is about.
    let g = gateway();
    let intent : Types.SessionIntent = {
      network; token = tokenA; recipient = canisterEvm; suggestedDeposit = 5000; minDeposit = null;
      expiry = 9_999_999_999_000_000_000; costPerCall = null; description = null;
    };
    let cfg : Types.SessionConfig = { maxDeposit = 5000; autoClose = false; idleTimeout = null };
    let caller = func(i : Nat) : Principal { Principal.fromBlob(Blob.fromArray([Nat8.fromNat(i), 7, 7])) };
    var i = 0;
    while (i < 70) {
      switch (await g.openSession(caller(i), intent, cfg, { payment(none, forgedR) with publicKey = null })) {
        case (#err(r)) { assert isInvalidSig(r) };
        case (#ok(_)) { assert false };
      };
      i += 1;
    };
    i := 0;
    while (i < 60) {
      switch (await g.openSession(caller(100 + i), intent, cfg, { payment(none, offCurveR) with publicKey = ?b32 })) {
        case (#err(r)) { assert isInvalidSig(r) };
        case (#ok(_)) { assert false };
      };
      i += 1;
    };
    switch (await g.openSession(caller(200), intent, cfg, { payment(none, forgedR) with publicKey = ?b32 })) {
      case (#err(r)) { assert isRateLimited(r) };
      case (#ok(_)) { assert false };
    };
  });
});

await suite("2.26.0: precheckEvmPayment, for an integrator's inspect", func() : async () {

  await test("it passes a well-formed payment and refuses a wrong price and a wrong recipient, changing nothing", func() : async () {
    // Mutations: check the payment against its own `to` instead of this canister's address (a
    // payment to anyone would pass the filter); take a rate token; or lock the server nonce.
    let g = gateway();
    let n = g.requireEvm(5000)[0].nonce;
    assert g.precheckEvmPayment(payment(n, realR), 5000, null) == #ok;
    // No signature check (settle meters it; inspect alone would not cover calls from other
    // canisters): a forged signature on a well-formed payment passes the filter and is refused by
    // settle.
    assert g.precheckEvmPayment(payment(n, forgedR), 5000, null) == #ok;
    assert g.precheckEvmPayment(payment(n, realR), 4000, null) == #err("invalid_exact_evm_payload_authorization_value_mismatch");
    let elsewhere = { payment(n, realR) with authorization = ?{ (switch (payment(n, realR).authorization) { case (?a) { a }; case (null) { assert false; loop {} } }) with to = "0x2222222222222222222222222222222222222222" } };
    assert g.precheckEvmPayment(elsewhere, 5000, null) == #err("invalid_exact_evm_payload_recipient_mismatch");
    assert g.precheckEvmPayment({ payment(n, realR) with network = "icp:1" }, 5000, null) == #err("unsupported_scheme");
    // It takes no rate token (mutation: run verifyPayment, which does): 70 prechecks leave the
    // bucket full, and nothing is locked, so the settle that follows takes the nonce as usual.
    var i = 0;
    while (i < 70) { ignore g.precheckEvmPayment(payment(n, forgedR), 5000, null); i += 1 };
    assert noSender(await g.settle(payment(n, realR), ?5000));
    // With a split, the recipient is the split's address under the operator's ceiling: none set, so
    // refused (mutation: ignore `split` and compare with this canister's address — passes).
    switch (g.precheckEvmPayment(payment(n, realR), 5000, ?{ finder = "0x3333333333333333333333333333333333333333"; finderShareBps = 1000 })) {
      case (#err(_)) {};
      case (#ok) { assert false };
    };
    // Before the EVM address is derived there is nothing to compare the recipient with.
    let fresh = Gateway.Gateway(config, canisterP);
    assert fresh.precheckEvmPayment(payment(none, realR), 5000, null) == #err("evm_address_not_derived");
  });
});

await suite("2.26.0: the nonce store", func() : async () {
  let principal = Principal.fromText("aaaaa-aa");

  await test("peek reads a nonce without locking it", func() : async () {
    // Mutations: peek locks; or reads an expired, unknown or mismatched nonce as usable.
    let m = Nonce.NonceManager(principal);
    let now = Time.now();
    let a = m.generate(now + 300 * SEC, 7, network, tokenA);
    assert m.peek(a, network, tokenA) == #free(7);
    assert m.peek(a, network, tokenA) == #free(7); // still free: peek took nothing
    assert m.peek(a, "eip155:1", tokenA) == #invalid;
    assert m.peek(a, network, "0xbb") == #invalid;
    assert m.peek(Blob.fromArray([1]), network, tokenA) == #invalid;
    ignore m.lock(a, network, tokenA);
    assert m.peek(a, network, tokenA) == #locked(7);
    let old = m.generate(now - SEC, 7, network, tokenA);
    assert m.peek(old, network, tokenA) == #invalid;
  });

  await test("a holder is recorded under a lock; a lock restored by an upgrade has none", func() : async () {
    // Mutation: holderOf reads anything but the recorded holder.
    let m = Nonce.NonceManager(principal);
    let a = m.generate(Time.now() + 300 * SEC, 7, network, tokenA);
    assert m.holderOf(a) == null;
    ignore m.lock(a, network, tokenA);
    m.setHolder(a, "evm:x:1");
    assert m.holderOf(a) == ?"evm:x:1";
    let m2 = Nonce.NonceManager(principal);
    m2.loadStable(m.toStable());
    assert m2.isLocked(a) and m2.holderOf(a) == null;
  });

  await test("with a secret set, a nonce cannot be computed from the principal and counter", func() : async () {
    // Mutation: leave the secret out of the hash (2.25.0: sha256(principal ++ counter)).
    let legacy = SHA256.fromArray(#sha256, Array.append(Blob.toArray(Principal.toBlob(principal)), Utils.natToBytes8(0)));
    let plain = Nonce.NonceManager(principal);
    assert plain.generate(Time.now() + 300 * SEC, 7, network, tokenA) == legacy;
    let a = Nonce.NonceManager(principal);
    a.setSecret(Blob.fromArray([1, 2, 3]));
    let b = Nonce.NonceManager(principal);
    b.setSecret(Blob.fromArray([4, 5, 6]));
    let na = a.generate(Time.now() + 300 * SEC, 7, network, tokenA);
    let nb = b.generate(Time.now() + 300 * SEC, 7, network, tokenA);
    assert na != legacy and nb != legacy and na != nb;
  });

  await test("the gateway mixes in a secret once its seed is set", func() : async () {
    // Mutation: syncNonceSecret not called from initHmacSeed (or loadStable).
    let g = gateway();
    ignore g.initHmacSeed(Blob.fromArray([42, 42, 42, 42]));
    let n = g.requireEvm(5000)[0].nonce;
    let st = g.toStable();
    let legacyAt = func(c : Nat) : Blob {
      SHA256.fromArray(#sha256, Array.append(Blob.toArray(Principal.toBlob(canisterP)), Utils.natToBytes8(c)));
    };
    assert n != legacyAt(st.nonces.counter - 1);
    // Restored: the secret is derived again from the restored seed.
    let g2 = Gateway.Gateway(config, canisterP);
    g2.loadStable(st);
    let n2 = g2.requireEvm(5000)[0].nonce;
    assert n2 != legacyAt(st.nonces.counter);
  });

  await test("issuing nonces collects expired ones from the front, without waiting for the cap", func() : async () {
    // Mutation: no collection in generate (2.25.0 collected only at 10,000 nonces): expired
    // nonces, and a lock that ended unknown, then stay until the cap.
    let m = Nonce.NonceManager(principal);
    let now = Time.now();
    let e1 = m.generate(now - 10 * SEC, 7, network, tokenA);
    let e2 = m.generate(now - 9 * SEC, 7, network, tokenA);
    let e3 = m.generate(now - 8 * SEC, 7, network, tokenA);
    ignore m.generate(now + 300 * SEC, 7, network, tokenA);
    assert m.toStable().nonces.size() == 1;
    assert m.peek(e1, network, tokenA) == #invalid and m.peek(e2, network, tokenA) == #invalid and m.peek(e3, network, tokenA) == #invalid;
  });

  await test("the front collection removes a lock that ended unknown at its expiry, keeps one in flight, and stops at a live nonce", func() : async () {
    // Mutations: keep an unknown-outcome lock past its expiry (it answered pending until the cap);
    // remove an in-flight lock at expiry (its attempt's bookkeeping would be lost); or keep
    // collecting past the first live nonce.
    let m = Nonce.NonceManager(principal);
    let now = Time.now();
    let unknown = m.generate(now + 10 * SEC, 7, network, tokenA);
    let flight = m.generate(now + 10 * SEC, 7, network, tokenA);
    let live = m.generate(now + 600 * SEC, 7, network, tokenA);
    ignore m.lock(unknown, network, tokenA);
    m.markOutcomeUnknown(unknown);
    ignore m.lock(flight, network, tokenA);
    assert not m.gcStepAt(now + 11 * SEC, 100); // done: stopped at `live`
    assert not m.isLocked(unknown);
    assert m.isLocked(flight);
    assert m.peek(live, network, tokenA) == #free(7);
    // The kept lock went to the back; it is removed once its retention ends.
    ignore m.gcStepAt(now + 10 * SEC + Nonce.PENDING_RETENTION_NS + SEC, 100);
    assert not m.isLocked(flight);
  });

  await test("a lock that ended unknown and records its payment is kept for the retention, so a re-send still hears pending", func() : async () {
    // Mutation: remove it at its nonce's expiry, as a lock with no holder (the same payment's
    // re-send would be told "expired, pay with a fresh nonce" while its first attempt may land).
    let m = Nonce.NonceManager(principal);
    let now = Time.now();
    let a = m.generate(now + 10 * SEC, 7, network, tokenA);
    ignore m.lock(a, network, tokenA);
    m.setHolder(a, "evm:x:1");
    m.markOutcomeUnknown(a);
    ignore m.gcStepAt(now + 11 * SEC, 100);
    assert m.isLocked(a);
    ignore m.gcStepAt(now + 10 * SEC + Nonce.PENDING_RETENTION_NS + SEC, 100);
    assert not m.isLocked(a);
  });

  await test("the front collection stops at its step limit and says so", func() : async () {
    // Mutation: ignore maxSteps (runMaintenance's bound) or report no more work at the limit.
    let m = Nonce.NonceManager(principal);
    let now = Time.now();
    m.loadStable({
      nonces = Array.tabulate<(Blob, (Int, Nat, Text, Text))>(6, func(i : Nat) : (Blob, (Int, Nat, Text, Text)) {
        (Blob.fromArray([Nat8.fromNat(i)]), (now - SEC, 7, network, tokenA));
      });
      counter = 6;
      lockedNonces = null;
    });
    assert m.gcStepAt(now, 4); // more to do
    assert m.toStable().nonces.size() == 2;
    assert not m.gcStepAt(now, 4);
    assert m.toStable().nonces.size() == 0;
  });

  await test("a restored store is collected in expiry order, whatever order it was saved in", func() : async () {
    // Mutation: rebuild the ring in map order (2.25.0): the front collection then stops at a live
    // nonce that happens to come first and leaves expired ones behind it.
    let m = Nonce.NonceManager(principal);
    let now = Time.now();
    let live = Blob.fromArray([1]);
    let old1 = Blob.fromArray([2]);
    let old2 = Blob.fromArray([3]);
    m.loadStable({
      nonces = [(live, (now + 600 * SEC, 7, network, tokenA)), (old1, (now - 20 * SEC, 7, network, tokenA)), (old2, (now - 10 * SEC, 7, network, tokenA))];
      counter = 3;
      lockedNonces = null;
    });
    ignore m.gcStepAt(now, 100);
    assert m.toStable().nonces.size() == 1;
    assert m.peek(live, network, tokenA) == #free(7);
  });

  await test("a store holding only kept locks ends the collection at once and reports no more work", func() : async () {
    // Mutation: walk up to maxSteps whatever the store holds — a lone in-flight lock is moved to
    // the back 10,000 times and runMaintenance reports `more` for as long as it is kept (up to a
    // day for a stored transfer), so a host looping on `more` spins.
    let m = Nonce.NonceManager(principal);
    let a = m.generate(Time.now() + 300 * SEC, 7, network, tokenA);
    ignore m.lock(a, network, tokenA); // in flight: kept
    assert not m.gcStepAt(Time.now() + 400 * SEC, 10_000);
    assert not m.gcStepAt(Time.now() + 400 * SEC, 10_000);
    assert m.isLocked(a);
    let g = gateway();
    let held = Blob.fromArray([4]);
    g.loadStable({
      g.toStable() with evmRecipient = ?canisterEvm;
      nonces = { nonces = [(held, (Time.now() + 300 * SEC, 5000, network, tokenA))]; counter = 1; lockedNonces = ?[held] };
    });
    assert not g.runMaintenance().more; // an unexpired lock, kept: nothing more to do
    assert not g.runMaintenance().more;
  });

  await test("at the cap, issuing evicts the oldest unlocked nonce and never a locked one", func() : async () {
    // Mutations: evict a locked nonce (its settlement's replay protection is gone); or evict
    // anything but the oldest unlocked one. Ten locks sit at the front, more than the front
    // collection moves aside per issue (4), so the eviction itself meets six of them.
    let m = Nonce.NonceManagerWith(principal, 100, 0);
    let now = Time.now();
    let lockAt = func(i : Nat) : Blob { Blob.fromArray([1, Nat8.fromNat(i)]) };
    let freeAt = func(i : Nat) : Blob { Blob.fromArray([2, Nat8.fromNat(i / 256), Nat8.fromNat(i % 256)]) };
    let locks = Array.tabulate<(Blob, (Int, Nat, Text, Text))>(10, func(i : Nat) : (Blob, (Int, Nat, Text, Text)) { (lockAt(i), (now + 600 * SEC, 7, network, tokenA)) });
    let free = Array.tabulate<(Blob, (Int, Nat, Text, Text))>(90, func(i : Nat) : (Blob, (Int, Nat, Text, Text)) { (freeAt(i), (now + 900 * SEC + i, 7, network, tokenA)) });
    m.loadStable({
      nonces = Array.append(free, locks); // saved in any order; rebuilt by expiry, locks first
      counter = 100;
      lockedNonces = ?Array.map<(Blob, (Int, Nat, Text, Text)), Blob>(locks, func((n, _)) { n });
    });
    ignore m.generate(now + 1_200 * SEC, 7, network, tokenA); // at the cap: one eviction
    assert m.toStable().nonces.size() == 100;
    for ((n, _) in locks.vals()) { assert m.peek(n, network, tokenA) == #locked(7) };
    assert m.peek(freeAt(0), network, tokenA) == #invalid; // the oldest unlocked: evicted
    assert m.peek(freeAt(1), network, tokenA) == #free(7);
    ignore m.generate(now + 1_200 * SEC, 7, network, tokenA);
    assert m.peek(freeAt(1), network, tokenA) == #invalid; // then the next oldest unlocked
    for ((n, _) in locks.vals()) { assert m.peek(n, network, tokenA) == #locked(7) };
  });

  await test("runMaintenance collects expired server nonces", func() : async () {
    // Mutation: runMaintenance leaves nonces alone (2.25.0).
    let g = gateway();
    let now = Time.now();
    g.loadStable({
      g.toStable() with evmRecipient = ?canisterEvm;
      nonces = { nonces = [(Blob.fromArray([1]), (now - SEC, 5000, network, tokenA))]; counter = 1; lockedNonces = null };
    });
    ignore g.runMaintenance();
    assert g.toStable().nonces.nonces.size() == 0;
  });
});

await suite("settle resolves the EIP-712 domain of the token that was paid", func() : async () {

  await test("a payment in a chain's second token settles under that token's own domain", func() : async () {
    // The authorization of `payment`, signed (viem, same key) over token B's domain: Token B / 2,
    // verifyingContract 0xbbbb…; v = 28. Mutation: settle takes name and version from tokens[0];
    // the signature then recovers someone else. test/gateway.test.mo has the same for verifyPayment.
    let tokenB = "0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    let g = Gateway.Gateway({
      config with evmChains = [{
        chainA with tokens = [chainA.tokens[0], { address = tokenB; symbol = "BBB"; decimals = 6 : Nat8; name = ?"Token B"; version = ?"2" }];
      }];
    }, canisterP);
    g.loadStable({ g.toStable() with evmRecipient = ?canisterEvm });
    let forB = withAuthz({ payment(none, realR) with asset = ?tokenB }, func(a) {
      {
        a with v = 28 : Nat8;
        r = Blob.fromArray(EvmUtils.hexToBytes("62ac779ce31dc4ab2bf4f1a4466ece041d816357bc1f22b10dbb817929a659cb"));
        s = Blob.fromArray(EvmUtils.hexToBytes("6cbfaf16c36e7491505658e8d77a7f4dc1559fc2f5b5c1565feb377fda2e8c78"));
      }
    });
    assert noSender(await g.settle(forB, ?5000)); // past the signature check
  });
});
