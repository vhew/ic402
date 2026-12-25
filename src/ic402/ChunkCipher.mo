/// ic402 — The cipher of stored content (ContentStore): ChaCha20-Poly1305 in word arithmetic.
///
/// 2.34.0. Until then ContentStore used mo:chacha, whose Poly1305 costs about 16,800 instructions a
/// byte. A chunk may be 1.5 MB, so reading one in a query needed about five times the 5 billion
/// instructions a query gets: a buyer could pay for a file that no read could deliver. Here a byte
/// costs about 480 instructions to open and 570 to seal (measured on a replica, 1.5 MB). This module
/// reads what that package wrote and writes the same bytes; test/chunkcipher.test.mo compares the two
/// at every length around the block sizes.
///
/// **The format is frozen**: chunks stored by any earlier version are in it. The nonce is the
/// caller's. A sealed chunk is ciphertext ‖ tag (16 bytes).
/// - Ciphertext: ChaCha20 (RFC 8439), block counter from 1.
/// - Tag: Poly1305 (RFC 8439) under the one-time key of block 0, over 16 zero bytes ‖ ciphertext ‖
///   zero bytes up to a multiple of 16, or 16 more when it is one already ‖ LE64(0) ‖ LE64(size).
///   RFC 8439's AEAD has neither the first 16 zero bytes nor the 16 after an aligned ciphertext, so
///   its tags differ. Both lengths are still authenticated: this loses nothing but interchange.
import Array "mo:base/Array";
import Blob "mo:base/Blob";
import Nat "mo:base/Nat";
import Nat8 "mo:base/Nat8";
import Nat16 "mo:base/Nat16";
import Nat32 "mo:base/Nat32";
import Nat64 "mo:base/Nat64";

module {

  let TAG_SIZE : Nat = 16;

  /// Encrypt `plaintext` under a 32-byte key and a 12-byte nonce that are used for nothing else.
  public func seal(key : [Nat8], nonce : [Nat8], plaintext : Blob) : Blob {
    let state = initialState(key, nonce);
    let size = plaintext.size();
    let out = Array.init<Nat8>(size + TAG_SIZE, 0);
    xorKeystream(state, Blob.toArray(plaintext), size, out);
    let t = tag(state, Array.freeze(out), size);
    for (i in t.keys()) { out[size + i] := t[i] };
    Blob.fromArrayMut(out);
  };

  /// Decrypt what `seal` returned; null when it was altered, or for another key or nonce.
  public func open(key : [Nat8], nonce : [Nat8], sealed : Blob) : ?Blob {
    let bytes = Blob.toArray(sealed);
    if (bytes.size() < TAG_SIZE) { return null };
    let size : Nat = bytes.size() - TAG_SIZE;
    let state = initialState(key, nonce);
    let t = tag(state, bytes, size);
    var diff : Nat8 = 0;
    for (i in t.keys()) { diff |= t[i] ^ bytes[size + i] };
    if (diff != 0) { return null };
    let out = Array.init<Nat8>(size, 0);
    xorKeystream(state, bytes, size, out);
    ?Blob.fromArrayMut(out);
  };

  // Four bytes, least significant first.
  func word(b : [Nat8], i : Nat) : Nat32 {
    Nat32.fromNat16(Nat16.fromNat8(b[i])) | (Nat32.fromNat16(Nat16.fromNat8(b[i + 1])) << 8)
    | (Nat32.fromNat16(Nat16.fromNat8(b[i + 2])) << 16) | (Nat32.fromNat16(Nat16.fromNat8(b[i + 3])) << 24);
  };

  // The ChaCha20 state; word 12 is the block counter.
  func initialState(key : [Nat8], nonce : [Nat8]) : [var Nat32] {
    assert (key.size() == 32 and nonce.size() == 12);
    [
      var 0x61707865, 0x3320646e, 0x79622d32, 0x6b206574,
      word(key, 0), word(key, 4), word(key, 8), word(key, 12),
      word(key, 16), word(key, 20), word(key, 24), word(key, 28),
      0, word(nonce, 0), word(nonce, 4), word(nonce, 8),
    ];
  };

  // The keystream block of `s`, as 16 words.
  func block(s : [var Nat32], out : [var Nat32]) {
    var x0 = s[0]; var x1 = s[1]; var x2 = s[2]; var x3 = s[3];
    var x4 = s[4]; var x5 = s[5]; var x6 = s[6]; var x7 = s[7];
    var x8 = s[8]; var x9 = s[9]; var x10 = s[10]; var x11 = s[11];
    var x12 = s[12]; var x13 = s[13]; var x14 = s[14]; var x15 = s[15];
    var i : Nat32 = 0;
    while (i < 10) {
      x0 +%= x4; x12 := (x12 ^ x0) <<> 16; x8 +%= x12; x4 := (x4 ^ x8) <<> 12;
      x0 +%= x4; x12 := (x12 ^ x0) <<> 8; x8 +%= x12; x4 := (x4 ^ x8) <<> 7;
      x1 +%= x5; x13 := (x13 ^ x1) <<> 16; x9 +%= x13; x5 := (x5 ^ x9) <<> 12;
      x1 +%= x5; x13 := (x13 ^ x1) <<> 8; x9 +%= x13; x5 := (x5 ^ x9) <<> 7;
      x2 +%= x6; x14 := (x14 ^ x2) <<> 16; x10 +%= x14; x6 := (x6 ^ x10) <<> 12;
      x2 +%= x6; x14 := (x14 ^ x2) <<> 8; x10 +%= x14; x6 := (x6 ^ x10) <<> 7;
      x3 +%= x7; x15 := (x15 ^ x3) <<> 16; x11 +%= x15; x7 := (x7 ^ x11) <<> 12;
      x3 +%= x7; x15 := (x15 ^ x3) <<> 8; x11 +%= x15; x7 := (x7 ^ x11) <<> 7;
      x0 +%= x5; x15 := (x15 ^ x0) <<> 16; x10 +%= x15; x5 := (x5 ^ x10) <<> 12;
      x0 +%= x5; x15 := (x15 ^ x0) <<> 8; x10 +%= x15; x5 := (x5 ^ x10) <<> 7;
      x1 +%= x6; x12 := (x12 ^ x1) <<> 16; x11 +%= x12; x6 := (x6 ^ x11) <<> 12;
      x1 +%= x6; x12 := (x12 ^ x1) <<> 8; x11 +%= x12; x6 := (x6 ^ x11) <<> 7;
      x2 +%= x7; x13 := (x13 ^ x2) <<> 16; x8 +%= x13; x7 := (x7 ^ x8) <<> 12;
      x2 +%= x7; x13 := (x13 ^ x2) <<> 8; x8 +%= x13; x7 := (x7 ^ x8) <<> 7;
      x3 +%= x4; x14 := (x14 ^ x3) <<> 16; x9 +%= x14; x4 := (x4 ^ x9) <<> 12;
      x3 +%= x4; x14 := (x14 ^ x3) <<> 8; x9 +%= x14; x4 := (x4 ^ x9) <<> 7;
      i +%= 1;
    };
    out[0] := x0 +% s[0]; out[1] := x1 +% s[1]; out[2] := x2 +% s[2]; out[3] := x3 +% s[3];
    out[4] := x4 +% s[4]; out[5] := x5 +% s[5]; out[6] := x6 +% s[6]; out[7] := x7 +% s[7];
    out[8] := x8 +% s[8]; out[9] := x9 +% s[9]; out[10] := x10 +% s[10]; out[11] := x11 +% s[11];
    out[12] := x12 +% s[12]; out[13] := x13 +% s[13]; out[14] := x14 +% s[14]; out[15] := x15 +% s[15];
  };

  // out[0 .. size) := data[0 .. size) XOR the keystream from block 1.
  func xorKeystream(s : [var Nat32], data : [Nat8], size : Nat, out : [var Nat8]) {
    let ks = Array.init<Nat32>(16, 0);
    var at = 0;
    s[12] := 1;
    while (at < size) {
      block(s, ks);
      s[12] +%= 1;
      if (at + 64 <= size) {
        var w = 0;
        while (w < 16) {
          let (b3, b2, b1, b0) = Nat32.explode(ks[w]);
          out[at] := data[at] ^ b0;
          out[at + 1] := data[at + 1] ^ b1;
          out[at + 2] := data[at + 2] ^ b2;
          out[at + 3] := data[at + 3] ^ b3;
          at += 4;
          w += 1;
        };
      } else {
        var j = 0;
        while (at < size) {
          let (b3, b2, b1, b0) = Nat32.explode(ks[j / 4]);
          out[at] := data[at] ^ (switch (j % 4) { case 0 b0; case 1 b1; case 2 b2; case _ b3 });
          at += 1;
          j += 1;
        };
      };
    };
  };

  // The tag over ct[0 .. size). The accumulator h and the key r are in five 26-bit limbs, so each
  // product fits 2^56 and each sum of five 2^59.
  func tag(s : [var Nat32], ct : [Nat8], size : Nat) : [Nat8] {
    let oneTime = Array.init<Nat32>(16, 0);
    s[12] := 0;
    block(s, oneTime);
    let M : Nat64 = 0x3ffffff;
    let rLo : Nat64 = (Nat64.fromNat32(oneTime[0]) | (Nat64.fromNat32(oneTime[1]) << 32)) & 0x0ffffffc0fffffff;
    let rHi : Nat64 = (Nat64.fromNat32(oneTime[2]) | (Nat64.fromNat32(oneTime[3]) << 32)) & 0x0ffffffc0ffffffc;
    let r0 : Nat64 = rLo & M;
    let r1 : Nat64 = (rLo >> 26) & M;
    let r2 : Nat64 = ((rLo >> 52) | (rHi << 12)) & M;
    let r3 : Nat64 = (rHi >> 14) & M;
    let r4 : Nat64 = rHi >> 40;
    let s1 : Nat64 = r1 *% 5;
    let s2 : Nat64 = r2 *% 5;
    let s3 : Nat64 = r3 *% 5;
    let s4 : Nat64 = r4 *% 5;
    var h0 : Nat64 = 0;
    var h1 : Nat64 = 0;
    var h2 : Nat64 = 0;
    var h3 : Nat64 = 0;
    var h4 : Nat64 = 0;

    // The blocks: one of zeros, the ciphertext's, its last with the zero padding (all padding when
    // the ciphertext ends on a block), the lengths.
    let whole : Nat = size / 16;
    let last = Array.init<Nat8>(16, 0);
    var i = whole * 16;
    while (i < size) { last[i % 16] := ct[i]; i += 1 };
    let padded = Array.freeze(last);
    let blocks = whole + 3;
    var n = 0;
    while (n < blocks) {
      var lo : Nat64 = 0;
      var hi : Nat64 = 0;
      if (n > 0 and n <= whole) {
        let p : Nat = (n - 1) * 16;
        lo := Nat64.fromNat32(word(ct, p)) | (Nat64.fromNat32(word(ct, p + 4)) << 32);
        hi := Nat64.fromNat32(word(ct, p + 8)) | (Nat64.fromNat32(word(ct, p + 12)) << 32);
      } else if (n == whole + 1) {
        lo := Nat64.fromNat32(word(padded, 0)) | (Nat64.fromNat32(word(padded, 4)) << 32);
        hi := Nat64.fromNat32(word(padded, 8)) | (Nat64.fromNat32(word(padded, 12)) << 32);
      } else if (n == whole + 2) {
        hi := Nat64.fromNat(size);
      };
      // h := (h + block + 2^128) * r mod 2^130 - 5, partly reduced.
      h0 +%= lo & M;
      h1 +%= (lo >> 26) & M;
      h2 +%= ((lo >> 52) | (hi << 12)) & M;
      h3 +%= (hi >> 14) & M;
      h4 +%= (hi >> 40) | 0x1000000;
      let d0 : Nat64 = h0 *% r0 +% h1 *% s4 +% h2 *% s3 +% h3 *% s2 +% h4 *% s1;
      let d1 : Nat64 = h0 *% r1 +% h1 *% r0 +% h2 *% s4 +% h3 *% s3 +% h4 *% s2 +% (d0 >> 26);
      let d2 : Nat64 = h0 *% r2 +% h1 *% r1 +% h2 *% r0 +% h3 *% s4 +% h4 *% s3 +% (d1 >> 26);
      let d3 : Nat64 = h0 *% r3 +% h1 *% r2 +% h2 *% r1 +% h3 *% r0 +% h4 *% s4 +% (d2 >> 26);
      let d4 : Nat64 = h0 *% r4 +% h1 *% r3 +% h2 *% r2 +% h3 *% r1 +% h4 *% r0 +% (d3 >> 26);
      h0 := (d0 & M) +% (d4 >> 26) *% 5;
      h1 := (d1 & M) +% (h0 >> 26);
      h0 &= M;
      h2 := d2 & M;
      h3 := d3 & M;
      h4 := d4 & M;
      n += 1;
    };

    // Once, at the end: the full reduction and the addition of the key's second half.
    func nat(l0 : Nat64, l1 : Nat64, l2 : Nat64, l3 : Nat64, l4 : Nat64) : Nat {
      Nat64.toNat(l0) + 0x4000000 * (Nat64.toNat(l1) + 0x4000000 * (Nat64.toNat(l2) + 0x4000000 * (Nat64.toNat(l3) + 0x4000000 * Nat64.toNat(l4))));
    };
    func at32(w : Nat) : Nat { Nat32.toNat(oneTime[w]) };
    let pad = at32(4) + 0x1_0000_0000 * (at32(5) + 0x1_0000_0000 * (at32(6) + 0x1_0000_0000 * at32(7)));
    var t : Nat = nat(h0, h1, h2, h3, h4) % 0x3fffffffffffffffffffffffffffffffb + pad;
    let out = Array.init<Nat8>(TAG_SIZE, 0);
    for (k in out.keys()) { out[k] := Nat8.fromNat(t % 256); t /= 256 };
    Array.freeze(out);
  };
};
