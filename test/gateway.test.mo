/// Unit tests for Gateway.verifyPayment EVM asset/domain resolution.
/// Regression guard for the bug where verifyPayment read the EIP-712 domain
/// (name/version) from chain.tokens[0] instead of the token matching the paid
/// `asset` — which on a multi-token chain made a valid signature fail to verify.
import Gateway "../src/ic402/Gateway";
import EvmUtils "../src/ic402/EvmUtils";
import HttpHandler "../src/ic402/HttpHandler";
import Types "../src/ic402/Types";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";
import Array "mo:base/Array";
import Text "mo:base/Text";
import Nat8 "mo:base/Nat8";
import Nat32 "mo:base/Nat32";
import Char "mo:base/Char";
import Iter "mo:base/Iter";
import { test; suite } "mo:test";

suite("Gateway.verifyPayment", func() {

  let owner = Principal.fromText("aaaaa-aa");

  // A chain (Base Sepolia id) with TWO tokens carrying DIFFERENT EIP-712 domains.
  let token1 : Types.EvmTokenConfig = {
    address = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    symbol = "AAA"; decimals = 6; name = ?"Token A"; version = ?"1";
  };
  let token2 : Types.EvmTokenConfig = {
    address = "0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    symbol = "BBB"; decimals = 6; name = ?"Token B"; version = ?"2";
  };
  let config : Types.Config = {
    recipient = { owner = owner; subaccount = null };
    tokens = [];
    evmChains = [{
      chainId = 84532;
      recipient = "0x1111111111111111111111111111111111111111";
      tokens = [token1, token2];
    }];
    evmRpcCanister = null;
    ecdsaKeyName = null;
    nonceExpirySeconds = null;
  };

  let payTo = "0x1111111111111111111111111111111111111111";
  // A gateway whose derived EVM address is payTo, the only recipient verifyPayment accepts.
  func gateway() : Gateway.Gateway {
    let g = Gateway.Gateway(config, owner);
    g.loadStable({ g.toStable() with evmRecipient = ?payTo });
    g;
  };
  let b32 = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 1 }));

  // A well-formed (but cryptographically bogus) EVM payment authorization that
  // passes every pre-crypto check in verifyPayment so the token lookup is reached.
  func sig() : Types.PaymentSignature = {
    scheme = "exact";
    network = "eip155:84532";
    signature = Blob.fromArray([]);
    publicKey = null;
    asset = null;
    sender = "0x2222222222222222222222222222222222222222";
    nonce = Blob.fromArray([]);
    authorization = ?{
      from = "0x2222222222222222222222222222222222222222";
      to = payTo;
      value = 5000;
      validAfter = 0;
      validBefore = 9_999_999_999;
      nonce = b32;
      v = 27;
      r = b32;
      s = b32;
    };
  };

  test("rejects an asset the canister does not configure (unsupported_asset)", func() {
    let gate = gateway();
    let v = gate.verifyPayment(sig(), 5000, payTo, "0xcccccccccccccccccccccccccccccccccccccccc");
    assert(not v.isValid);
    assert(v.invalidReason == ?"unsupported_asset");
  });

  test("rejects an unconfigured chain (invalid_network)", func() {
    let gate = gateway();
    let other : Types.PaymentSignature = { sig() with network = "eip155:99999" };
    let v = gate.verifyPayment(other, 5000, payTo, token1.address);
    assert(not v.isValid);
    assert(v.invalidReason == ?"invalid_network");
  });

  test("rejects a value that does not equal the expected amount (before the token lookup)", func() {
    let gate = gateway();
    let v = gate.verifyPayment(sig(), 9999, payTo, token1.address);
    assert(not v.isValid);
    assert(v.invalidReason == ?"invalid_exact_evm_payload_authorization_value_mismatch");
  });

  // ── /verify accepts exactly what USDC's transferWithAuthorization accepts on chain (2.18.2) ──
  // A real signature: Hardhat's public test key #0 signed this authorization (viem
  // signTypedData) over token1's domain (Token A / 1, chain 84532, verifyingContract 0xaaaa…).
  let signer = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
  let realR = Blob.fromArray(EvmUtils.hexToBytes("a5c642f694f8c9a6401f3f5a343eb3e108096cdc509a745a0e5afd8a90bc17da"));
  let realS = Blob.fromArray(EvmUtils.hexToBytes("3d4668f36cee6112718e6d84883a841dd1bc4601d1007b00c35a05addcb65ef0"));
  // Its malleation n - s: the same signer under the other parity, which USDC rejects (high s).
  let highS = Blob.fromArray(EvmUtils.hexToBytes("c2b9970c93119eed8e71927b77c57be0e8f296e4de48253afc7858def37fe251"));
  // The same authorization with nonce 0x0303…03: this one signed with v = 28.
  let nonce3 = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 3 }));
  let r28 = Blob.fromArray(EvmUtils.hexToBytes("ecf8ff54cf45b88d74f0fa97092ab4363a456e32830f49893146637bff1f5ce4"));
  let s28 = Blob.fromArray(EvmUtils.hexToBytes("4199739ae161e880103cbe0daad7bc0d3846fa94fa47b84060be658c19fe218a"));
  func signedWith(nonce : Blob, v : Nat8, r : Blob, s : Blob) : Types.PaymentSignature {
    let base = sig();
    let ?a = base.authorization else { assert false; return base };
    { base with sender = signer; authorization = ?{ a with from = signer; nonce; v; r; s } };
  };
  func verifyWith(nonce : Blob, v : Nat8, r : Blob, s : Blob) : { isValid : Bool; invalidReason : ?Text } {
    let res = gateway().verifyPayment(signedWith(nonce, v, r, s), 5000, payTo, token1.address);
    { isValid = res.isValid; invalidReason = res.invalidReason };
  };
  func verify(v : Nat8, s : Blob) : { isValid : Bool; invalidReason : ?Text } = verifyWith(b32, v, realR, s);

  test("a real low-s signature is valid, with v as signed (27) or as the recovery id (0)", func() {
    assert verify(27, realS).isValid;
    assert verify(0, realS).isValid; // the form HttpHandler passes after recoveryIdFromV
  });

  test("a real low-s signature signed with v = 28 is valid, as 28 or as the recovery id 1", func() {
    assert verifyWith(nonce3, 28, r28, s28).isValid;
    assert verifyWith(nonce3, 1, r28, s28).isValid;
    assert not verifyWith(nonce3, 27, r28, s28).isValid; // the other parity is someone else
  });

  test("a payment in a configured NON-FIRST token verifies under that token's own domain, and only there", func() {
    // The same authorization signed (viem, same key) over token2's domain: Token B / 2,
    // verifyingContract 0xbbbb…; v = 28. The old code read name/version from tokens[0], under which
    // this signature recovers someone else. Mutation: evmPaymentChecks takes tokens[0]'s.
    let forB = signedWith(
      b32, 28,
      Blob.fromArray(EvmUtils.hexToBytes("62ac779ce31dc4ab2bf4f1a4466ece041d816357bc1f22b10dbb817929a659cb")),
      Blob.fromArray(EvmUtils.hexToBytes("6cbfaf16c36e7491505658e8d77a7f4dc1559fc2f5b5c1565feb377fda2e8c78")),
    );
    assert gateway().verifyPayment(forB, 5000, payTo, token2.address).isValid;
    let asA = gateway().verifyPayment(forB, 5000, payTo, token1.address);
    assert not asA.isValid;
    assert asA.invalidReason == ?"invalid_exact_evm_payload_authorization_signature";
  });

  test("its high-s twin (n - s, other v) is refused: it recovers the signer, but USDC reverts", func() {
    for (v in ([28, 1] : [Nat8]).values()) {
      let res = verify(v, highS);
      assert not res.isValid;
      assert res.invalidReason == ?"invalid_exact_evm_payload_authorization_signature";
    };
  });

  // The facilitator path as a host would wire it, over the same real signature: the posted body,
  // parsed, checked, and answered in x402 v2's words. (The example served it as POST /verify.)
  func facilitatorBody(amount : Text) : Text {
    "{\"x402Version\":2,\"paymentPayload\":{\"x402Version\":2,\"payload\":{\"signature\":\"0xa5c642f694f8c9a6401f3f5a343eb3e108096cdc509a745a0e5afd8a90bc17da3d4668f36cee6112718e6d84883a841dd1bc4601d1007b00c35a05addcb65ef01b\",\"authorization\":{\"from\":\"" # signer # "\",\"to\":\"" # payTo # "\",\"value\":\"5000\",\"validAfter\":\"0\",\"validBefore\":\"9999999999\",\"nonce\":\"0x0101010101010101010101010101010101010101010101010101010101010101\"}}},"
    # "\"paymentRequirements\":{\"scheme\":\"exact\",\"network\":\"eip155:84532\",\"amount\":\"" # amount # "\",\"asset\":\"" # token1.address # "\",\"payTo\":\"" # payTo # "\"}}";
  };
  func verdict(body : Text) : Text {
    let ?p = HttpHandler.parseFacilitatorRequest(body) else return "unreadable";
    let v = gateway().verifyPayment(p.sig, p.amount, p.payTo, p.asset);
    HttpHandler.verifyResponseJson(v.isValid, v.invalidReason, v.payer);
  };

  test("a facilitator request, from its body to its answer: a correctly signed payment is valid", func() {
    assert verdict(facilitatorBody("5000")) == "{\"isValid\":true,\"payer\":\"" # signer # "\"}";
  });

  test("a facilitator request for another amount than was signed is refused with the v2 reason", func() {
    assert verdict(facilitatorBody("4999")) == "{\"isValid\":false,\"invalidReason\":\"invalid_exact_evm_payload_authorization_value_mismatch\",\"payer\":\"" # signer # "\"}";
  });

  // settle pays only this canister's address, so a verdict of valid for another recipient would be
  // a payment that can never settle. The signature is genuine and pays 0x1111….
  test("a payTo that is not this canister's derived EVM address is refused, valid signature or not", func() {
    // Red if verifyPayment compares `to` with the caller's payTo only: both answer isValid.
    let other = Gateway.Gateway(config, owner);
    other.loadStable({ other.toStable() with evmRecipient = ?"0x9999999999999999999999999999999999999999" });
    let foreign = other.verifyPayment(signedWith(b32, 27, realR, realS), 5000, payTo, token1.address);
    assert not foreign.isValid;
    assert foreign.invalidReason == ?"invalid_exact_evm_payload_recipient_mismatch";
    assert foreign.payer == ?signer;
    let underived = Gateway.Gateway(config, owner).verifyPayment(signedWith(b32, 27, realR, realS), 5000, payTo, token1.address);
    assert not underived.isValid;
    assert underived.invalidReason == ?"evm_address_not_derived";
  });

  test("v other than 0, 1, 27, 28 is refused: it would reach the chain as neither 27 nor 28", func() {
    // Before 2.18.2 all three were folded onto a parity: 29 became 2 via the old v - 27 fold in
    // recoverAuthorizationSigner, and 2 reached ecRecover as the even parity, recovering the signer.
    for (v in ([2, 29, 255] : [Nat8]).values()) {
      assert not verify(v, realS).isValid;
    };
  });
});

// ── SEC-1: global facilitator rate gate (pure token bucket) ──
suite("Gateway.tokenBucketStep", func() {
  let SEC : Int = 1_000_000_000;

  test("full bucket admits and decrements one token", func() {
    let r = Gateway.tokenBucketStep(10, 0, 0, 10, 2);
    assert(r.admit);
    assert(r.tokens == 9);
  });

  test("empty bucket with no elapsed time throttles", func() {
    let r = Gateway.tokenBucketStep(0, 0, 0, 10, 2);
    assert(not r.admit);
    assert(r.tokens == 0);
  });

  test("refills by whole-seconds * rate, capped at capacity", func() {
    let r = Gateway.tokenBucketStep(0, 0, 5 * SEC, 10, 2); // 5s * 2 = 10 refilled
    assert(r.admit);
    assert(r.tokens == 9);
    let big = Gateway.tokenBucketStep(0, 0, 100 * SEC, 10, 2); // would be 200; capped at 10
    assert(big.tokens == 9); // 10 refilled, 1 consumed — never unbounded
  });

  test("fractional second carries over (lastRefill advances by whole seconds only)", func() {
    let r = Gateway.tokenBucketStep(0, 0, 1_500_000_000, 10, 2); // 1.5s -> credit 1s (2 tokens)
    assert(r.admit);
    assert(r.tokens == 1);
    assert(r.lastRefill == SEC); // advanced by 1s, not 1.5s — the 0.5s is not lost
  });

  test("a burst depletes the bucket then throttles (no refill within the instant)", func() {
    let c1 = Gateway.tokenBucketStep(2, 0, 0, 2, 1);
    let c2 = Gateway.tokenBucketStep(c1.tokens, c1.lastRefill, 0, 2, 1);
    let c3 = Gateway.tokenBucketStep(c2.tokens, c2.lastRefill, 0, 2, 1);
    assert(c1.admit and c2.admit and not c3.admit);
  });
});

// ── Multi-token EIP-712 domain resolution (the pure core of the tokens[0] fix) ──
suite("Gateway.resolveEvmAsset / resolveEvmDomain", func() {
  let t1 : Types.EvmTokenConfig = {
    address = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    symbol = "AAA"; decimals = 6; name = ?"Token A"; version = ?"1";
  };
  let t2 : Types.EvmTokenConfig = {
    address = "0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    symbol = "BBB"; decimals = 6; name = ?"Token B"; version = ?"2";
  };
  let chain : Types.EvmChainConfig = {
    chainId = 84532; recipient = "0x1111111111111111111111111111111111111111"; tokens = [t1, t2];
  };

  test("resolveEvmAsset: the payer-signed asset wins", func() {
    assert (Gateway.resolveEvmAsset(chain, ?t2.address) == t2.address);
  });
  test("resolveEvmAsset: null (legacy) falls back to the first configured token", func() {
    assert (Gateway.resolveEvmAsset(chain, null) == t1.address);
  });
  test("resolveEvmDomain: a NON-FIRST token uses its OWN domain, not tokens[0]", func() {
    switch (Gateway.resolveEvmDomain(chain, t2.address)) {
      case (?d) { assert (d.name == ?"Token B" and d.version == ?"2") };
      case (null) { assert false };
    };
  });
  test("resolveEvmDomain: the first token", func() {
    switch (Gateway.resolveEvmDomain(chain, t1.address)) {
      case (?d) { assert (d.name == ?"Token A" and d.version == ?"1") };
      case (null) { assert false };
    };
  });
  test("resolveEvmDomain: an unconfigured asset -> null", func() {
    switch (Gateway.resolveEvmDomain(chain, "0xcccccccccccccccccccccccccccccccccccccccc")) {
      case (null) {};
      case (?_) { assert false };
    };
  });
  test("resolveEvmDomain: address match is case-insensitive", func() {
    switch (Gateway.resolveEvmDomain(chain, "0xBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB")) {
      case (?d) { assert (d.name == ?"Token B") };
      case (null) { assert false };
    };
  });
});

// ── 2.6.2 additive wrappers: per-caller policy removal + EVM pool observability ──

suite("Gateway policy + EVM pool wrappers", func() {
  let owner = Principal.fromText("aaaaa-aa");
  let caller = Principal.fromText("2vxsx-fae");
  let cfg : Types.Config = {
    recipient = { owner; subaccount = null };
    tokens = [];
    evmChains = [];
    evmRpcCanister = null;
    ecdsaKeyName = null;
    nonceExpirySeconds = null;
  };

  test("removeCallerPolicy reverts the caller to the global policy", func() {
    let gate = Gateway.Gateway(cfg, owner);
    let global = gate.getGlobalPolicy();
    gate.setPolicy(?caller, { global with maxPerTransaction = ?123 });
    assert (gate.getPolicy(caller).maxPerTransaction == ?123);
    gate.removeCallerPolicy(caller);
    assert (gate.getPolicy(caller).maxPerTransaction == global.maxPerTransaction);
    // Removed ≠ overwritten-with-a-copy: the caller now TRACKS later global changes.
    gate.setPolicy(null, { global with maxPerTransaction = ?456 });
    assert (gate.getPolicy(caller).maxPerTransaction == ?456);
  });

  test("getEvmPoolCap reads back setEvmPoolCap; totalAllocated starts at 0", func() {
    let gate = Gateway.Gateway(cfg, owner);
    assert (gate.getEvmPoolCap() == null); // default: unbounded
    gate.setEvmPoolCap(?5_000);
    assert (gate.getEvmPoolCap() == ?5_000);
    gate.setEvmPoolCap(null);
    assert (gate.getEvmPoolCap() == null);
    assert (gate.totalAllocated(8453, "0xusdc") == 0); // nothing reserved yet
  });
});

// ── setEvmChains: runtime EVM chain reconfiguration (Gateway-side reads) ──
// The GATEWAY half of the live-chain-set feature: advertising, verify/settle chain
// resolution, validation, and the getter all read the live cell. The SESSIONS half —
// the capture regression a Gateway-only swap would miss — is test/evmchains.test.mo.
suite("Gateway.setEvmChains", func() {

  let owner = Principal.fromText("aaaaa-aa");
  let recip = "0x1111111111111111111111111111111111111111";
  let tokA : Types.EvmTokenConfig = {
    address = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    symbol = "USDC"; decimals = 6; name = ?"USDC"; version = ?"2";
  };
  let tokB : Types.EvmTokenConfig = {
    address = "0xdddddddddddddddddddddddddddddddddddddddd";
    symbol = "USDC"; decimals = 6; name = ?"USD Coin"; version = ?"2";
  };
  let chainA : Types.EvmChainConfig = { chainId = 84532; recipient = recip; tokens = [tokA] };
  let chainB : Types.EvmChainConfig = { chainId = 8453; recipient = recip; tokens = [tokB] };
  let cfg : Types.Config = {
    recipient = { owner = owner; subaccount = null };
    tokens = [];
    evmChains = [chainA];
    evmRpcCanister = null;
    ecdsaKeyName = null;
    nonceExpirySeconds = null;
  };

  let b32 = Blob.fromArray(Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 1 }));
  // Well-formed but cryptographically bogus payment on `network`/`asset`: passes every
  // pre-crypto check so the failure stage tells us how far chain resolution got.
  func sigFor(network : Text, asset : Text) : Types.PaymentSignature = {
    scheme = "exact";
    network;
    signature = Blob.fromArray([]);
    publicKey = null;
    asset = null;
    sender = "0x2222222222222222222222222222222222222222";
    nonce = Blob.fromArray([]);
    authorization = ?{
      from = "0x2222222222222222222222222222222222222222";
      to = recip;
      value = 5000;
      validAfter = 0;
      validBefore = 9_999_999_999;
      nonce = b32;
      v = 27;
      r = b32;
      s = b32;
    };
  };
  test("validation: duplicate/zero/RPC-less chainIds, malformed addresses, duplicate tokens rejected; valid and empty sets accepted", func() {
    let gate = Gateway.Gateway(cfg, owner);
    switch (gate.setEvmChains([chainA, { chainB with chainId = 84532 }])) {
      case (#err(_)) {}; case (#ok) { assert false }; // duplicate chainId
    };
    switch (gate.setEvmChains([{ chainA with chainId = 0 }])) {
      case (#err(_)) {}; case (#ok) { assert false }; // zero chainId
    };
    switch (gate.setEvmChains([{ chainA with chainId = 137 }])) {
      case (#err(_)) {}; case (#ok) { assert false }; // no EvmRpc.rpcServices mapping (Polygon)
    };
    switch (gate.setEvmChains([{ chainA with recipient = "0x1234" }])) {
      case (#err(_)) {}; case (#ok) { assert false }; // wrong length
    };
    switch (gate.setEvmChains([{ chainA with recipient = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }])) {
      case (#err(_)) {}; case (#ok) { assert false }; // bare hex: advertised verbatim, strict clients reject
    };
    switch (gate.setEvmChains([{ chainA with recipient = "0XAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }])) {
      case (#err(_)) {}; case (#ok) { assert false }; // 0X prefix: non-canonical
    };
    switch (gate.setEvmChains([{ chainA with tokens = [{ tokA with address = "not-hex" }] }])) {
      case (#err(_)) {}; case (#ok) { assert false }; // malformed token address
    };
    switch (gate.setEvmChains([{ chainA with tokens = [tokA, { tokA with name = ?"Shadowed" }] }])) {
      case (#err(_)) {}; case (#ok) { assert false }; // duplicate token address (first-match shadowing)
    };
    // A failed set leaves the live set untouched.
    assert (gate.getEvmChains() == [chainA]);
    switch (gate.setEvmChains([chainA, chainB])) { case (#ok) {}; case (#err(_)) { assert false } };
    switch (gate.setEvmChains([])) { case (#ok) {}; case (#err(_)) { assert false } };
    assert (gate.getEvmChains() == ([] : [Types.EvmChainConfig]));
  });

  test("advertising flips immediately: describeAll, requireEvm, supportedJson, getEvmChains", func() {
    let gate = Gateway.Gateway(cfg, owner);
    assert (Text.contains(gate.supportedJson(), #text "eip155:84532"));
    switch (gate.setEvmChains([chainB])) { case (#ok) {}; case (#err(_)) { assert false } };

    assert (gate.getEvmChains() == [chainB]);
    let sj = gate.supportedJson();
    assert (Text.contains(sj, #text "eip155:8453"));
    assert (not Text.contains(sj, #text "eip155:84532"));

    let described = gate.describeAll(5000);
    assert (described.size() == 1); // no ICP token configured; exactly the one EVM entry
    assert (described[0].network == "eip155:8453");
    assert (described[0].token == tokB.address);

    let challenges = gate.requireEvm(5000);
    assert (challenges.size() == 1);
    assert (challenges[0].network == "eip155:8453");
    assert (challenges[0].token == tokB.address);
  });

  test("verifyPayment resolves chains from the live set (new chain past invalid_network; old chain rejected)", func() {
    let gate = Gateway.Gateway(cfg, owner);
    gate.loadStable({ gate.toStable() with evmRecipient = ?recip }); // verifyPayment needs it derived
    // Pre-swap: chain B is unknown.
    let pre = gate.verifyPayment(sigFor("eip155:8453", tokB.address), 5000, recip, tokB.address);
    assert (not pre.isValid);
    assert (pre.invalidReason == ?"invalid_network");

    switch (gate.setEvmChains([chainB])) { case (#ok) {}; case (#err(_)) { assert false } };

    // Post-swap: chain B resolves (asset + EIP-712 domain found) and dies at the bogus crypto…
    let vB = gate.verifyPayment(sigFor("eip155:8453", tokB.address), 5000, recip, tokB.address);
    assert (not vB.isValid);
    assert (vB.invalidReason == ?"invalid_exact_evm_payload_authorization_signature");
    // …while the swapped-out chain A is now the unknown one.
    let vA = gate.verifyPayment(sigFor("eip155:84532", tokA.address), 5000, recip, tokA.address);
    assert (not vA.isValid);
    assert (vA.invalidReason == ?"invalid_network");
  });
});

// ── recipient/payTo wiring: Gateway must render via the ICRC-1 account encoding ──
//
// WIRING PIN for the 2.12.0 fix. The encoder itself is golden-vector-pinned in
// test/utils.test.mo, but every other Gateway test config uses subaccount = null — under
// which the encoding is byte-identical to the old owner-only rendering — so before this
// suite existed, reverting recipientText() to `Principal.toText(config.recipient.owner)`
// (the exact consumer-reported bug) passed the ENTIRE test suite. These configs carry a
// non-null subaccount precisely so that revert fails here.
suite("Gateway.require recipient encoding", func() {

  func subBlob(hex : Text) : Blob {
    let chars = Iter.toArray(hex.chars());
    Blob.fromArray(Array.tabulate<Nat8>(chars.size() / 2, func(i : Nat) : Nat8 {
      func nib(c : Char) : Nat8 {
        let n = Char.toNat32(c);
        if (n >= 48 and n <= 57) { Nat8.fromNat(Nat32.toNat(n - 48)) }
        else { Nat8.fromNat(Nat32.toNat(n - 87)) };
      };
      nib(chars[i * 2]) * 16 + nib(chars[i * 2 + 1]);
    }));
  };

  let subOwner = Principal.fromText("ygnfq-3aaaa-aaaaj-qsdha-cai");
  let ledgerP = Principal.fromText("xevnm-gaaaa-aaaar-qafnq-cai");

  func cfgWith(sub : ?Blob) : Types.Config = {
    recipient = { owner = subOwner; subaccount = sub };
    tokens = [{ ledger = ledgerP; symbol = "ckUSDC"; decimals = 6 : Nat8 }];
    evmChains = [];
    evmRpcCanister = null;
    ecdsaKeyName = null;
    nonceExpirySeconds = null;
  };

  test("a configured subaccount reaches the advertised recipient (mainnet-confirmed vector)", func() {
    let gate = Gateway.Gateway(cfgWith(?subBlob("01de7d91c348c22b3f2b202bdda82ce1b91cabe83f7e981d052d158df5020000")), subOwner);
    let req = gate.require({ token = ledgerP; amount = 5000; network = "icp:1" });
    assert (req.recipient == "ygnfq-3aaaa-aaaaj-qsdha-cai-cxlntxq.1de7d91c348c22b3f2b202bdda82ce1b91cabe83f7e981d052d158df5020000");
  });

  test("null subaccount stays byte-identical to the bare owner principal (compat guarantee)", func() {
    let gate = Gateway.Gateway(cfgWith(null), subOwner);
    let req = gate.require({ token = ledgerP; amount = 5000; network = "icp:1" });
    assert (req.recipient == Principal.toText(subOwner));
  });
});

suite("2.34.0: Gateway.SettledCharges", func() {
  func receipt(id : Text, timestamp : Int) : Types.PaymentReceipt = {
    id; amount = 5; token = "t"; sender = "s"; recipient = "r"; network = "eip155:8453"; timestamp; txHash = ?"0x01"; sessionId = null; refunded = null;
  };
  func nonce(n : Nat) : Blob = Blob.fromArray([Nat8.fromNat(n)]);
  let HOUR : Int = 3_600_000_000_000;

  test("gives a receipt back to the same payment only, for an hour", func() {
    // Mutations: ignore the payment's key (the nonce alone names it: somebody else's payment that was
    // refused with that nonce collects); keep a payment that carried no nonce, which is public on
    // chain; or never let one expire.
    let c = Gateway.SettledCharges(10);
    c.put(nonce(1), "mine", receipt("a", 0));
    assert c.get(nonce(1), "mine") == ?receipt("a", 0);
    assert c.get(nonce(1), "theirs") == null;
    assert c.get(nonce(2), "mine") == null;
    c.put(Blob.fromArray([]), "mine", receipt("b", 0));
    assert c.size() == 1 and c.get(Blob.fromArray([]), "mine") == null;
    c.put(nonce(3), "mine", receipt("old", -HOUR));
    assert c.get(nonce(3), "mine") == null;
  });

  test("holds at most its capacity, dropping the oldest, and drops expired ones as new ones come", func() {
    // Mutations: drop the newest; or keep expired ones until it is full.
    let c = Gateway.SettledCharges(3);
    for (n in Iter.range(1, 5)) { c.put(nonce(n), "k", receipt("r", 0)) };
    assert c.size() == 3;
    assert c.get(nonce(2), "k") == null and c.get(nonce(3), "k") != null and c.get(nonce(5), "k") != null;
    let d = Gateway.SettledCharges(100);
    for (n in Iter.range(1, 5)) { d.put(nonce(n), "k", receipt("r", -HOUR)) };
    assert d.size() == 1;
    d.put(nonce(6), "k", receipt("r", 0));
    assert d.size() == 1 and d.get(nonce(6), "k") != null;
  });
});

suite("2.34.0: EVM payments before the canister knows its address", func() {
  let owner = Principal.fromText("aaaaa-aa");
  let evm : Types.Config = {
    recipient = { owner; subaccount = null }; tokens = [];
    evmChains = [{ chainId = 8453; recipient = "0x0000000000000000000000000000000000000000"; tokens = [{ address = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"; symbol = "USDC"; decimals = 6; name = null; version = null }] }];
    evmRpcCanister = null; ecdsaKeyName = null; nonceExpirySeconds = null;
  };

  test("are offered by a canister with a key only once its address is derived", func() {
    // Mutation: offer them anyway: the 402 then names the configured placeholder, and a payer signs a
    // transfer to an address nobody controls (settle refuses it, but only after the signature).
    let keyed = Gateway.Gateway({ evm with ecdsaKeyName = ?"key_1" }, owner);
    assert keyed.requireEvm(1_000).size() == 0;
    assert keyed.describeAll(1_000).size() == 0;
    keyed.loadStable({ keyed.toStable() with evmRecipient = ?"0x1111111111111111111111111111111111111111" });
    assert keyed.requireEvm(1_000)[0].recipient == "0x1111111111111111111111111111111111111111";
    assert keyed.describeAll(1_000).size() == 1;
    // Without a key the configured address is the operator's own.
    assert Gateway.Gateway(evm, owner).requireEvm(1_000).size() == 1;
  });
});
