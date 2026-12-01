/// ic402 — EVM address derivation and ECDSA recovery for secp256k1.
///
/// Recovery and square roots run on Secp256k1Recover.mo, on ic402's own field arithmetic
/// (Secp256k1Field.mo) since 2.29.0; only scalars mod n use the ecdsa library. Hashing runs on
/// Keccak.mo. This module provides:
///   - Address derivation: compressed pubkey → keccak256 → EVM address
///   - ecRecover / ecRecoverEvm / ecRecoverEvmAddress: recover the signer of an ECDSA signature
///   - keccak256

import Array "mo:base/Array";
import Blob "mo:base/Blob";
import Nat8 "mo:base/Nat8";
import Text "mo:base/Text";
import Result "mo:base/Result";
import Keccak "Keccak";
import Recover "Secp256k1Recover";
import Field "Secp256k1Field";

module {

  // secp256k1 curve order
  let SECP256K1_N : Nat = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
  let SECP256K1_P : Nat = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F;

  // ── Byte conversion ──

  func bytesToNat(bytes : [Nat8]) : Nat {
    var n : Nat = 0;
    for (b in bytes.values()) { n := n * 256 + Nat8.toNat(b) };
    n;
  };

  func natToBytes(n : Nat, len : Nat) : [Nat8] {
    let buf = Array.init<Nat8>(len, 0);
    var v = n;
    var i = len;
    while (i > 0) { i -= 1; buf[i] := Nat8.fromNat(v % 256); v := v / 256 };
    Array.freeze(buf);
  };

  /// EIP-2 low-S normalization: if `s` falls in the upper half of the curve order,
  /// replace it with n - s (the recovery point's y-parity flips accordingly — callers
  /// that normalize BEFORE `recoverYParity` need no manual flip). Returns the
  /// (possibly unchanged) 32-byte s and whether it was flipped.
  ///
  /// The IC's tECDSA normalizes s at the combine step and consensus rejects high-s
  /// combined signatures — but only in the dfinity/ic implementation, not the
  /// interface spec. Every post-Homestead EVM chain (EIP-2) and USDC's on-chain
  /// ECRecover reject high-s, and nothing downstream here would catch one
  /// (recoverYParity resolves a parity for high-s too), so every sign site
  /// normalizes the raw s from sign_with_ecdsa before use.
  /// An out-of-range s (0 or >= n) is returned unchanged — it is invalid either
  /// way and fails recovery downstream.
  public func normalizeS(sBytes : [Nat8]) : ([Nat8], Bool) {
    let s = bytesToNat(sBytes);
    if (s < SECP256K1_N and s > SECP256K1_N / 2) {
      (natToBytes(SECP256K1_N - s, 32), true);
    } else {
      (sBytes, false);
    };
  };

  // ── EC Recovery (Secp256k1Recover.mo) ──

  /// True when s is in the lower half of the curve order (s <= n/2), the form USDC's
  /// ECRecover and OpenZeppelin's ECDSA require (EIP-2). Says nothing about s == 0.
  public func isLowS(sBytes : [Nat8]) : Bool = bytesToNat(sBytes) <= SECP256K1_N / 2;

  // Q = r^(-1) * (s*R - z*G) for the decompressed nonce point R = (rx, ry), as a compressed
  // SEC1 key. null when Q is the point at infinity.
  func recoverFromR(z : Nat, r : Nat, s : Nat, rx : Nat, ry : Nat) : ?[Nat8] {
    switch (Recover.recover(z, r, s, rx, ry)) {
      case (null) { null };
      case (?(qx, qy)) {
        let prefix : Nat8 = if (qy % 2 == 0) 0x02 else 0x03;
        ?Array.append([prefix], natToBytes(qx, 32));
      };
    };
  };

  // The point ecrecover recovers, or null: v is 0 or 1, R.x = r only, R takes v's parity.
  func recoverEvmPoint(msgHash : [Nat8], rBytes : [Nat8], sBytes : [Nat8], v : Nat8) : ?(Nat, Nat) {
    if (v > 1) return null;
    let r = bytesToNat(rBytes);
    let s = bytesToNat(sBytes);
    if (r == 0 or r >= SECP256K1_N or s == 0 or s >= SECP256K1_N) return null;
    switch (Recover.yFromX(r, v == 0)) {
      case (null) { null };
      case (?ry) { Recover.recover(bytesToNat(msgHash), r, s, r, ry) };
    };
  };

  // keccak256(x || y), last 20 bytes.
  func addressBytes(x : [Nat8], y : Nat) : [Nat8] {
    Array.subArray(keccak256(Array.append(x, natToBytes(y, 32))), 12, 20);
  };

  /// Recover the public key from an ECDSA signature, exactly as Ethereum's `ecrecover`
  /// precompile does. Use this for any signature the chain will check, so ic402 accepts what
  /// the chain accepts. It differs from ecRecover in the three places the chain does:
  ///   - v is the recovery id 0 or 1 (27/28 on chain); any other value returns null.
  ///   - R.x = r only: no r + n fallback.
  ///   - R takes the parity v gives and no other; the point at infinity returns null.
  /// s is used as given, and high s is accepted, as the precompile does. USDC's low-s rule
  /// belongs to the caller (Eip712.recoverAuthorizationSigner).
  /// Returns the compressed SEC1 public key (33 bytes) or null.
  public func ecRecoverEvm(msgHash : [Nat8], rBytes : [Nat8], sBytes : [Nat8], v : Nat8) : ?[Nat8] {
    switch (recoverEvmPoint(msgHash, rBytes, sBytes, v)) {
      case (null) { null };
      case (?(qx, qy)) {
        let prefix : Nat8 = if (qy % 2 == 0) 0x02 else 0x03;
        ?Array.append([prefix], natToBytes(qx, 32));
      };
    };
  };

  /// The 20-byte EVM address ecrecover returns for this signature, or null: ecRecoverEvm's
  /// rules, then keccak256(x || y). The same address as
  /// fromCompressedPublicKey(ecRecoverEvm(…)), without decompressing the key a second time
  /// (2.28.0). The EIP-3009 check (Eip712.recoverAuthorizationSigner) uses it.
  public func ecRecoverEvmAddress(msgHash : [Nat8], rBytes : [Nat8], sBytes : [Nat8], v : Nat8) : ?[Nat8] {
    switch (recoverEvmPoint(msgHash, rBytes, sBytes, v)) {
      case (null) { null };
      case (?(qx, qy)) { ?addressBytes(natToBytes(qx, 32), qy) };
    };
  };

  /// Recover the public key from an ECDSA signature, more leniently than Ethereum's
  /// `ecrecover` (see ecRecoverEvm for the strict form). Returns the compressed SEC1 public
  /// key (33 bytes) or null.
  ///
  /// Algorithm: Q = r^(-1) * (s*R - z*G). Normalizes high s (flipping the parity), then
  /// tries R with v's parity and then the other one, each with x = r and, if that is not on
  /// the curve, x = r + n. test/secp256k1.test.mo pins where this differs from Ethereum.
  /// For signatures checked off chain only (ServiceRegistry buyer actions) and for finding
  /// the parity of the canister's own signatures (recoverYParity).
  public func ecRecover(msgHash : [Nat8], rBytes : [Nat8], sBytes : [Nat8], v : Nat8) : ?[Nat8] {
    let z = bytesToNat(msgHash);
    let r = bytesToNat(rBytes);
    var s = bytesToNat(sBytes);
    if (r == 0 or r >= SECP256K1_N or s == 0 or s >= SECP256K1_N) return null;

    // Normalize to low-S form (some libraries produce high-S signatures)
    var vAdj = v;
    if (s > SECP256K1_N / 2) {
      s := SECP256K1_N - s;
      vAdj := if (v == 0) 1 else 0;
    };

    let isEven = vAdj == 0 or vAdj == 2;

    // Try preferred parity first, then the other
    for (even in [isEven, not isEven].values()) {
      // Decompress R: try x=r, then x=r+n (rare overflow case)
      let rPoint = switch (Recover.yFromX(r, even)) {
        case (?y) { ?(r, y) };
        case (null) {
          let rPlusN = r + SECP256K1_N;
          if (rPlusN < SECP256K1_P) {
            switch (Recover.yFromX(rPlusN, even)) {
              case (?y) { ?(rPlusN, y) };
              case (null) { null };
            };
          } else { null };
        };
      };

      switch (rPoint) {
        case (null) {};
        case (?(rx, ry)) {
          // The point at infinity falls through to the other parity.
          switch (recoverFromR(z, r, s, rx, ry)) {
            case (?q) { return ?q };
            case (null) {};
          };
        };
      };
    };
    null;
  };

  /// Determine yParity: 0 when recovery with v = 0 gives the known public key, otherwise 1.
  /// For a valid signature by that key one of the two does, so 1 is not re-checked; for any other
  /// signature the answer means nothing.
  public func recoverYParity(msgHash : [Nat8], rBytes : [Nat8], sBytes : [Nat8], knownPubKey : [Nat8]) : Nat8 {
    switch (ecRecover(msgHash, rBytes, sBytes, 0)) {
      case (?recovered) { if (recovered == knownPubKey) return 0 };
      case (null) {};
    };
    1;
  };

  // ── Hashing ──

  /// Compute the keccak256 hash of a byte array.
  public func keccak256(data : [Nat8]) : [Nat8] = Keccak.keccak256(data);

  /// Compute the keccak256 hash of a text string (UTF-8 encoded).
  public func keccak256Text(text : Text) : [Nat8] {
    keccak256(Blob.toArray(Text.encodeUtf8(text)));
  };

  // ── Encoding ──

  /// Encode a byte array as lowercase hex with 0x prefix.
  public func toHex(bytes : [Nat8]) : Text {
    let chars = ["0","1","2","3","4","5","6","7","8","9","a","b","c","d","e","f"];
    var hex = "0x";
    for (b in bytes.values()) {
      hex #= chars[Nat8.toNat(b / 16)] # chars[Nat8.toNat(b % 16)];
    };
    hex;
  };

  /// Derive an EVM address from a 33-byte compressed secp256k1 public key.
  /// Returns a checksumless 0x-prefixed lowercase hex address (42 chars).
  /// Pipeline: decompress → keccak256(x || y) → last 20 bytes
  /// 2.29.1: x must be below p, as SEC1 requires. Before, x ≥ p was decompressed as x − p but the
  /// address hashed the unreduced bytes, giving an address no key has. Keys from the management
  /// canister or from recovery always have x < p, so ic402's own callers are unaffected.
  public func fromCompressedPublicKey(compressedKey : [Nat8]) : Result.Result<Text, Text> {
    if (compressedKey.size() != 33) return #err("Invalid key length");
    let prefix = compressedKey[0];
    if (prefix != 0x02 and prefix != 0x03) return #err("Invalid prefix");

    let xBytes = Array.subArray(compressedKey, 1, 32);
    let x = bytesToNat(xBytes);
    if (x >= Field.P) return #err("Point not on curve");
    let y = switch (Recover.yFromX(x, prefix == 0x02)) {
      case (?yVal) { yVal };
      case (null) { return #err("Point not on curve") };
    };

    #ok(toHex(addressBytes(xBytes, y)));
  };
};
