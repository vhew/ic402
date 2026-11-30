/// ic402: Keccak-256 (Ethereum's keccak256, the original Keccak padding 0x01 … 0x80, not SHA3-256).
///
/// EvmAddress.keccak256 runs on this. It replaces mo:sha3, which keeps the state as boxed Nat64
/// values in an array and absorbs one byte at a time. Here the 25 lanes are local Nat64
/// variables and the round function is unrolled: θ, ρ and π fused into one step, then χ and ι.
/// The output is byte-identical. test/keccak.test.mo checks published vectors, inputs at
/// and around the 136-byte block boundary, and agreement with mo:sha3 over many lengths.
/// Pure and await-free (test/awaitfree.test.mo).
import Array "mo:base/Array";
import Nat8 "mo:base/Nat8";
import Nat64 "mo:base/Nat64";

module {
  // ι round constants.
  let RC : [Nat64] = [0x1, 0x8082, 0x800000000000808a, 0x8000000080008000, 0x808b, 0x80000001, 0x8000000080008081, 0x8000000000008009, 0x8a, 0x88, 0x80008009, 0x8000000a, 0x8000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003, 0x8000000000008002, 0x8000000000000080, 0x800a, 0x800000008000000a, 0x8000000080008081, 0x8000000000008080, 0x80000001, 0x8000000080008008];
  func byte(x : Nat64) : Nat8 = Nat8.fromNat(Nat64.toNat(x & 0xff));
  /// keccak256 of the input, any length (rate 136 bytes).
  public func keccak256(data : [Nat8]) : [Nat8] {
    var a0 : Nat64 = 0;
    var a1 : Nat64 = 0;
    var a2 : Nat64 = 0;
    var a3 : Nat64 = 0;
    var a4 : Nat64 = 0;
    var a5 : Nat64 = 0;
    var a6 : Nat64 = 0;
    var a7 : Nat64 = 0;
    var a8 : Nat64 = 0;
    var a9 : Nat64 = 0;
    var a10 : Nat64 = 0;
    var a11 : Nat64 = 0;
    var a12 : Nat64 = 0;
    var a13 : Nat64 = 0;
    var a14 : Nat64 = 0;
    var a15 : Nat64 = 0;
    var a16 : Nat64 = 0;
    var a17 : Nat64 = 0;
    var a18 : Nat64 = 0;
    var a19 : Nat64 = 0;
    var a20 : Nat64 = 0;
    var a21 : Nat64 = 0;
    var a22 : Nat64 = 0;
    var a23 : Nat64 = 0;
    var a24 : Nat64 = 0;
    let n = data.size();
    let padded = (n / 136 + 1) * 136;
    // pad10*1 with Keccak's 0x01 domain byte; a single padding byte is 0x81.
    let buf = Array.tabulate<Nat8>(padded, func(i) { if (i < n) data[i] else if (i == n and i + 1 == padded) 0x81 else if (i == n) 0x01 else if (i + 1 == padded) 0x80 else 0 });
    // Little-endian 64-bit lane at byte offset off.
    func lane(off : Nat) : Nat64 { var v : Nat64 = 0; var k = 8; while (k > 0) { k -= 1; v := (v << 8) | Nat64.fromNat(Nat8.toNat(buf[off + k])) }; v };
    var off = 0;
    while (off < padded) {
      a0 ^= lane(off + 0);
      a1 ^= lane(off + 8);
      a2 ^= lane(off + 16);
      a3 ^= lane(off + 24);
      a4 ^= lane(off + 32);
      a5 ^= lane(off + 40);
      a6 ^= lane(off + 48);
      a7 ^= lane(off + 56);
      a8 ^= lane(off + 64);
      a9 ^= lane(off + 72);
      a10 ^= lane(off + 80);
      a11 ^= lane(off + 88);
      a12 ^= lane(off + 96);
      a13 ^= lane(off + 104);
      a14 ^= lane(off + 112);
      a15 ^= lane(off + 120);
      a16 ^= lane(off + 128);
      // 24 rounds of Keccak-f[1600].
      var r = 0;
      while (r < 24) {
        let c0 = a0 ^ a5 ^ a10 ^ a15 ^ a20;
        let c1 = a1 ^ a6 ^ a11 ^ a16 ^ a21;
        let c2 = a2 ^ a7 ^ a12 ^ a17 ^ a22;
        let c3 = a3 ^ a8 ^ a13 ^ a18 ^ a23;
        let c4 = a4 ^ a9 ^ a14 ^ a19 ^ a24;
        let d0 = c4 ^ (c1 <<> 1);
        let d1 = c0 ^ (c2 <<> 1);
        let d2 = c1 ^ (c3 <<> 1);
        let d3 = c2 ^ (c4 <<> 1);
        let d4 = c3 ^ (c0 <<> 1);
        let b0 = (a0 ^ d0);
        let b16 = ((a5 ^ d0) <<> 36);
        let b7 = ((a10 ^ d0) <<> 3);
        let b23 = ((a15 ^ d0) <<> 41);
        let b14 = ((a20 ^ d0) <<> 18);
        let b10 = ((a1 ^ d1) <<> 1);
        let b1 = ((a6 ^ d1) <<> 44);
        let b17 = ((a11 ^ d1) <<> 10);
        let b8 = ((a16 ^ d1) <<> 45);
        let b24 = ((a21 ^ d1) <<> 2);
        let b20 = ((a2 ^ d2) <<> 62);
        let b11 = ((a7 ^ d2) <<> 6);
        let b2 = ((a12 ^ d2) <<> 43);
        let b18 = ((a17 ^ d2) <<> 15);
        let b9 = ((a22 ^ d2) <<> 61);
        let b5 = ((a3 ^ d3) <<> 28);
        let b21 = ((a8 ^ d3) <<> 55);
        let b12 = ((a13 ^ d3) <<> 25);
        let b3 = ((a18 ^ d3) <<> 21);
        let b19 = ((a23 ^ d3) <<> 56);
        let b15 = ((a4 ^ d4) <<> 27);
        let b6 = ((a9 ^ d4) <<> 20);
        let b22 = ((a14 ^ d4) <<> 39);
        let b13 = ((a19 ^ d4) <<> 8);
        let b4 = ((a24 ^ d4) <<> 14);
        a0 := b0 ^ ((^ b1) & b2);
        a1 := b1 ^ ((^ b2) & b3);
        a2 := b2 ^ ((^ b3) & b4);
        a3 := b3 ^ ((^ b4) & b0);
        a4 := b4 ^ ((^ b0) & b1);
        a5 := b5 ^ ((^ b6) & b7);
        a6 := b6 ^ ((^ b7) & b8);
        a7 := b7 ^ ((^ b8) & b9);
        a8 := b8 ^ ((^ b9) & b5);
        a9 := b9 ^ ((^ b5) & b6);
        a10 := b10 ^ ((^ b11) & b12);
        a11 := b11 ^ ((^ b12) & b13);
        a12 := b12 ^ ((^ b13) & b14);
        a13 := b13 ^ ((^ b14) & b10);
        a14 := b14 ^ ((^ b10) & b11);
        a15 := b15 ^ ((^ b16) & b17);
        a16 := b16 ^ ((^ b17) & b18);
        a17 := b17 ^ ((^ b18) & b19);
        a18 := b18 ^ ((^ b19) & b15);
        a19 := b19 ^ ((^ b15) & b16);
        a20 := b20 ^ ((^ b21) & b22);
        a21 := b21 ^ ((^ b22) & b23);
        a22 := b22 ^ ((^ b23) & b24);
        a23 := b23 ^ ((^ b24) & b20);
        a24 := b24 ^ ((^ b20) & b21);
        a0 ^= RC[r];
        r += 1;
      };
      off += 136;
    };
    // The first 32 bytes of the state, little-endian lanes.
    [byte(a0 >> 0), byte(a0 >> 8), byte(a0 >> 16), byte(a0 >> 24), byte(a0 >> 32), byte(a0 >> 40), byte(a0 >> 48), byte(a0 >> 56), byte(a1 >> 0), byte(a1 >> 8), byte(a1 >> 16), byte(a1 >> 24), byte(a1 >> 32), byte(a1 >> 40), byte(a1 >> 48), byte(a1 >> 56), byte(a2 >> 0), byte(a2 >> 8), byte(a2 >> 16), byte(a2 >> 24), byte(a2 >> 32), byte(a2 >> 40), byte(a2 >> 48), byte(a2 >> 56), byte(a3 >> 0), byte(a3 >> 8), byte(a3 >> 16), byte(a3 >> 24), byte(a3 >> 32), byte(a3 >> 40), byte(a3 >> 48), byte(a3 >> 56)];
  };
}
