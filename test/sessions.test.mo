/// Motoko unit tests for Sessions pure functions.
import Sessions "../src/ic402/Sessions";
import Array "mo:base/Array";
import Nat8 "mo:base/Nat8";
import Text "mo:base/Text";
import { test; suite } "mo:test";

suite("Sessions", func() {

  // ── encodeVoucherPayload ──

  suite("encodeVoucherPayload", func() {

    test("basic encoding returns Some", func() {
      switch (Sessions.encodeVoucherPayload("cid-1", "sess-1", 100, 1)) {
        case (?bytes) {
          // CBOR array(4): should start with 0x84 (major type 4, length 3)
          assert(bytes.size() > 0);
          assert(bytes[0] == 0x84);
        };
        case (null) { assert(false) };
      };
    });

    test("zero values encode successfully", func() {
      switch (Sessions.encodeVoucherPayload("cid-1", "sess-1", 0, 0)) {
        case (?bytes) {
          assert(bytes.size() > 0);
          assert(bytes[0] == 0x84);
        };
        case (null) { assert(false) };
      };
    });

    test("H-2: overflow returns null for cumulativeAmount > Nat64 max", func() {
      let maxNat64 : Nat = 18_446_744_073_709_551_615;
      switch (Sessions.encodeVoucherPayload("cid-1", "sess-1", maxNat64 + 1, 1)) {
        case (null) {};
        case (?_) { assert(false) };
      };
    });

    test("H-2: overflow returns null for sequence > Nat64 max", func() {
      let maxNat64 : Nat = 18_446_744_073_709_551_615;
      switch (Sessions.encodeVoucherPayload("cid-1", "sess-1", 1, maxNat64 + 1)) {
        case (null) {};
        case (?_) { assert(false) };
      };
    });

    test("max Nat64 edge case succeeds", func() {
      let maxNat64 : Nat = 18_446_744_073_709_551_615;
      switch (Sessions.encodeVoucherPayload("cid-1", "s", maxNat64, maxNat64)) {
        case (?bytes) { assert(bytes.size() > 0) };
        case (null) { assert(false) };
      };
    });

    test("different inputs produce different outputs", func() {
      let a = Sessions.encodeVoucherPayload("cid-1", "sess-1", 100, 1);
      let b = Sessions.encodeVoucherPayload("cid-1", "sess-1", 200, 1);
      let c = Sessions.encodeVoucherPayload("cid-1", "sess-2", 100, 1);

      switch (a, b) {
        case (?ba, ?bb) { assert(ba != bb) };
        case (_, _) { assert(false) };
      };
      switch (a, c) {
        case (?ba, ?bc) { assert(ba != bc) };
        case (_, _) { assert(false) };
      };
    });

    // CROSS-BOUNDARY GOLDEN VECTOR: packages/client/test/voucher.test.ts asserts the client's cborg
    // encoder produces this SAME byte string. mo:cbor (here) and cborg (client) must agree exactly or
    // a signed voucher will not verify — the check that was missing when a voucher-payload divergence
    // (e.g. the M-7 canisterId binding) could only surface on a live session.
    test("matches the cross-boundary golden vector (aaaaa-aa / sess-1 / 1000 / 2)", func() {
      let expected : [Nat8] = [132, 104, 97, 97, 97, 97, 97, 45, 97, 97, 102, 115, 101, 115, 115, 45, 49, 25, 3, 232, 2];
      switch (Sessions.encodeVoucherPayload("aaaaa-aa", "sess-1", 1000, 2)) {
        case (?bytes) { assert Array.equal<Nat8>(bytes, expected, Nat8.equal) };
        case (null) { assert(false) };
      };
    });

    test("matches the cross-boundary golden vectors for 4- and 8-byte integers", func() {
      // Mirrors packages/client/test/voucher.test.ts: real USDC cumulative amounts pass 2^32.
      let prefix : [Nat8] = [132, 104, 97, 97, 97, 97, 97, 45, 97, 97, 102, 115, 101, 115, 115, 45, 49];
      let u32 : [Nat8] = Array.append<Nat8>(prefix, [27, 0, 0, 0, 1, 42, 5, 242, 0, 26, 0, 1, 17, 112]);
      let u64 : [Nat8] = Array.append<Nat8>(prefix, [27, 255, 255, 255, 255, 255, 255, 255, 255, 27, 0, 0, 0, 1, 0, 0, 0, 0]);
      switch (Sessions.encodeVoucherPayload("aaaaa-aa", "sess-1", 5_000_000_000, 70_000)) {
        case (?bytes) { assert Array.equal<Nat8>(bytes, u32, Nat8.equal) };
        case (null) { assert(false) };
      };
      switch (Sessions.encodeVoucherPayload("aaaaa-aa", "sess-1", 18_446_744_073_709_551_615, 4_294_967_296)) {
        case (?bytes) { assert Array.equal<Nat8>(bytes, u64, Nat8.equal) };
        case (null) { assert(false) };
      };
    });

    test("matches the cross-boundary golden vectors for a 27-character canister id and 1-byte integers", func() {
      // Mirrors packages/client/test/voucher.test.ts. The two CBOR forms the vectors above skip
      // and real vouchers use: a text of 24 bytes or more (header 0x78, then the length)
      // and the one-byte integer (0x18, then the value). Bytes written out from RFC 8949 by hand.
      let prefix : [Nat8] = [132, 120, 27, 114, 121, 106, 108, 51, 45, 116, 121, 97, 97, 97, 45, 97, 97, 97, 97, 97, 45, 97, 97, 97, 98, 97, 45, 99, 97, 105, 102, 115, 101, 115, 115, 45, 49];
      let oneByte : [Nat8] = Array.append<Nat8>(prefix, [24, 255, 24, 24]);
      let pastEachEnd : [Nat8] = Array.append<Nat8>(prefix, [25, 1, 0, 23]);
      switch (Sessions.encodeVoucherPayload("ryjl3-tyaaa-aaaaa-aaaba-cai", "sess-1", 255, 24)) {
        case (?bytes) { assert Array.equal<Nat8>(bytes, oneByte, Nat8.equal) };
        case (null) { assert(false) };
      };
      switch (Sessions.encodeVoucherPayload("ryjl3-tyaaa-aaaaa-aaaba-cai", "sess-1", 256, 23)) {
        case (?bytes) { assert Array.equal<Nat8>(bytes, pastEachEnd, Nat8.equal) };
        case (null) { assert(false) };
      };
    });
  });

  // ── sessionReconcileDecision (v2.1.1 recovery — two-phase close) ──

  suite("sessionReconcileDecision (confirm-only close matrix)", func() {
    // GOLDEN RULE: finalize ONLY on #confirmed; never on #pending/#reverted/#err.
    test("#pending / #reverted / #err always stay parked", func() {
      switch (Sessions.sessionReconcileDecision(#pending, #Settle, 100)) { case (#stay(_)) {}; case (_) { assert false } };
      switch (Sessions.sessionReconcileDecision(#pending, #Refund, 0)) { case (#stay(_)) {}; case (_) { assert false } };
      switch (Sessions.sessionReconcileDecision(#reverted, #Settle, 0)) { case (#stay(_)) {}; case (_) { assert false } };
      switch (Sessions.sessionReconcileDecision(#reverted, #Refund, 100)) { case (#stay(_)) {}; case (_) { assert false } };
      switch (Sessions.sessionReconcileDecision(#err("rpc"), #Refund, 0)) { case (#stay(_)) {}; case (_) { assert false } };
    });
    test("a reverted leg says what is still owed: after a reverted refund the recipient was paid", func() {
      // Mutation: one text for both legs (the operator sends the consumed part a second time).
      func says(leg : { #Settle; #Refund }, part : Text) : Bool {
        switch (Sessions.sessionReconcileDecision(#reverted, leg, 100)) { case (#stay(e)) { Text.contains(e, #text part) }; case (_) { false } };
      };
      assert says(#Settle, "no funds moved") and not says(#Settle, "do not pay that again");
      assert says(#Refund, "do not pay that again") and not says(#Refund, "no funds moved");
    });
    // A confirmed REFUND always completes the close (settle already confirmed before refund ran).
    test("#confirmed #Refund -> finalizeClose for any refundOwed", func() {
      switch (Sessions.sessionReconcileDecision(#confirmed, #Refund, 0)) { case (#finalizeClose(_)) {}; case (_) { assert false } };
      switch (Sessions.sessionReconcileDecision(#confirmed, #Refund, 100)) { case (#finalizeClose(_)) {}; case (_) { assert false } };
    });
    // A confirmed SETTLE completes the close ONLY when no remainder is owed.
    test("#confirmed #Settle with no remainder -> finalizeClose", func() {
      switch (Sessions.sessionReconcileDecision(#confirmed, #Settle, 0)) { case (#finalizeClose(_)) {}; case (_) { assert false } };
    });
    test("#confirmed #Settle WITH remainder owed -> settleDoneRefundOwed (no auto-broadcast)", func() {
      switch (Sessions.sessionReconcileDecision(#confirmed, #Settle, 100)) { case (#settleDoneRefundOwed(_)) {}; case (_) { assert false } };
    });
  });
});
