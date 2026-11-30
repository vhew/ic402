/// ic402: secp256k1 public-key recovery, faster than the ecdsa library's generic path.
///
/// EvmAddress's recovery functions (ecRecoverEvm, ecRecover, recoverYParity) and
/// fromCompressedPublicKey run on this module. The results are the same as the library's; only
/// the work changes:
///   - Q = u1·G + u2·R is ONE shared doubling chain over the four GLV half-scalars (Strauss),
///     not two separate multiplications. (2.28.0)
///   - The odd multiples of G are precomputed literals (Secp256k1GTable.mo, width 8), not
///     rebuilt on every call. (2.28.0)
///   - 2.29.0: all field arithmetic (mod p) runs on fixed-width limbs (Secp256k1Field.mo)
///     instead of arbitrary-precision Nat, and the wNAF digits are computed on 64-bit words.
///     Scalars (mod n) still use the ecdsa library's Fr: there are only a few of them.
/// Measured: the CHANGELOG has the instruction counts (2.28.0, 2.29.0).
///
/// Point addition handles P + P (doubles) and P + (−P) (infinity), which the shared chain can
/// reach. Pure and await-free: test/awaitfree.test.mo imports it.
///
/// The GLV constants and split are the ecdsa library's own (Curve.mo, Apache-2.0), which keeps
/// them private. The table's points are their image under the same endomorphism.
import Array "mo:base/Array";
import Buffer "mo:base/Buffer";
import Int "mo:base/Int";
import Nat64 "mo:base/Nat64";
import Prim "mo:⛔";
import EcdsaCurve "mo:ecdsa/Curve";
import Field "Secp256k1Field";
import GTable "Secp256k1GTable";

module {
  type Fe = Field.Fe;
  // Jacobian (X, Y, Z) for the affine point (X/Z², Y/Z³); Z = 0 is the point at infinity.
  type Point = (Fe, Fe, Fe);
  type Affine = (Fe, Fe);

  // The curve order n and ⌊n/2⌋. The library flips scalars above ⌊n/2⌋ + 1 (its rHalf); the one
  // value in between, (n + 1)/2, gives the same point either way.
  let N : Nat = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
  let N_HALF : Nat = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

  // GLV split constants, as in the ecdsa library. β is GTable.BETA_FE.
  let B00 : Int = 0x3086d221a7d46bcde86c90e49284eb15;
  let B01 : Int = -0xe4437ed6010e88286f547fa90abfe4c3;
  let B10 : Int = 0x114ca50f7a8e2f3f657c1108d9d44cfd8;
  let V0 : Int = 64502973549206556628585045361533709077;
  let V1 : Int = 303414439467246543595250775667605759172;
  let SHIFT256 : Int = 0x10000000000000000000000000000000000000000000000000000000000000000;
  let TWO64 : Nat = 0x10000000000000000;

  // wNAF widths: 8 for G (64-entry precomputed table), 5 for R (8 entries built per call).
  let G_WIDTH : Nat = 8;
  let R_WIDTH : Nat = 5;
  let R_ENTRIES : Nat = 8;

  let SEVEN : Fe = (7, 0, 0, 0, 0, 0, 0, 0);
  let INFINITY : Point = (Field.one, Field.one, Field.zero);

  /// The y with the given parity for which (x, y) is on the curve, or null when none is. x is
  /// reduced mod p. Same result as the library's getYfromX for every x < 2^256, p ≤ x included
  /// (EvmAddress only passes 32-byte values). Far above 2^256 they differ: the library returns
  /// null, and 2.28.0's version ran out of instructions.
  public func yFromX(x : Nat, even : Bool) : ?Nat {
    let fx = Field.fromNat(x);
    switch (Field.sqrt(Field.add(Field.mul(Field.sqr(fx), fx), SEVEN))) {
      case (null) { null };
      case (?y) { ?Field.toNat(if (even == not Field.isOdd(y)) y else Field.neg(y)) };
    };
  };

  // ── Point arithmetic (a = 0) ──

  /// 2P: X' = M² − 2S, Y' = M(S − X') − 8Y⁴, Z' = 2YZ, with S = 4XY², M = 3X².
  func dbl((x, y, z) : Point) : Point {
    if (Field.isZero(z)) return INFINITY;
    let xx = Field.sqr(x);
    let yy = Field.sqr(y);
    var s = Field.mul(x, yy);
    s := Field.add(s, s);
    s := Field.add(s, s);
    let m = Field.add(Field.add(xx, xx), xx);
    let rx = Field.sub(Field.sub(Field.sqr(m), s), s);
    var y4 = Field.sqr(yy);
    y4 := Field.add(y4, y4);
    y4 := Field.add(y4, y4);
    y4 := Field.add(y4, y4);
    let ry = Field.sub(Field.mul(m, Field.sub(s, rx)), y4);
    let yz = Field.mul(y, z);
    (rx, ry, Field.add(yz, yz));
  };

  /// P + Q, both Jacobian. P = Q doubles; P = −Q gives infinity.
  func add(p : Point, q : Point) : Point {
    let (x1, y1, z1) = p;
    let (x2, y2, z2) = q;
    if (Field.isZero(z1)) return q;
    if (Field.isZero(z2)) return p;
    let z1z1 = Field.sqr(z1);
    let z2z2 = Field.sqr(z2);
    let u1 = Field.mul(x1, z2z2);
    let s1 = Field.mul(y1, Field.mul(z2, z2z2));
    let h = Field.sub(Field.mul(x2, z1z1), u1);
    let r = Field.sub(Field.mul(y2, Field.mul(z1, z1z1)), s1);
    if (Field.isZero(h)) { return if (Field.isZero(r)) dbl(p) else INFINITY };
    let hh = Field.sqr(h);
    let hhh = Field.mul(h, hh);
    let v = Field.mul(u1, hh);
    let x3 = Field.sub(Field.sub(Field.sub(Field.sqr(r), hhh), v), v);
    let y3 = Field.sub(Field.mul(r, Field.sub(v, x3)), Field.mul(s1, hhh));
    (x3, y3, Field.mul(Field.mul(h, z1), z2));
  };

  /// P + Q with Q affine (Z = 1): the same as add(p, (qx, qy, 1)), with fewer multiplications.
  func addAffine(p : Point, (x2, y2) : Affine) : Point {
    let (x1, y1, z1) = p;
    if (Field.isZero(z1)) return (x2, y2, Field.one);
    let z1z1 = Field.sqr(z1);
    let h = Field.sub(Field.mul(x2, z1z1), x1);
    let r = Field.sub(Field.mul(y2, Field.mul(z1, z1z1)), y1);
    if (Field.isZero(h)) { return if (Field.isZero(r)) dbl(p) else INFINITY };
    let hh = Field.sqr(h);
    let hhh = Field.mul(h, hh);
    let v = Field.mul(x1, hh);
    let x3 = Field.sub(Field.sub(Field.sub(Field.sqr(r), hhh), v), v);
    let y3 = Field.sub(Field.mul(r, Field.sub(v, x3)), Field.mul(y1, hhh));
    (x3, y3, Field.mul(h, z1));
  };

  // ── Scalars ──

  /// k ≡ a + b·λ (mod n), with |a|, |b| about 2^128. The ecdsa library's split.
  func split(k : Nat) : (Int, Int) {
    let x = k : Int;
    let t = (x * V0) / SHIFT256;
    var b = (x * V1) / SHIFT256;
    let a = x - (t * B00 + b * B10);
    b := -(t * B01 + b * B00);
    (a, b);
  };

  /// Width-w NAF digits of x, least significant first: each is 0 or odd with |d| < 2^(w−1), and
  /// any two nonzero digits are at least w places apart. A number has exactly one such form, so
  /// this equals the textbook per-bit loop (2.28.0); it reads x's bits from 64-bit words instead
  /// (libsecp256k1's method). |x| < 2^192 (split's halves are about 2^128); w ≤ 8.
  func wnaf(x : Int, w : Nat) : [Int] {
    let negative = x < 0;
    let m = Int.abs(x);
    let w0 = Prim.natToNat64(m % TWO64);
    let m1 = m / TWO64;
    let w1 = Prim.natToNat64(m1 % TWO64);
    let w2 = Prim.natToNat64(m1 / TWO64);
    let bitLength : Nat = if (w2 > 0) {
      192 - Nat64.toNat(Nat64.bitcountLeadingZero(w2));
    } else if (w1 > 0) {
      128 - Nat64.toNat(Nat64.bitcountLeadingZero(w1));
    } else {
      64 - Nat64.toNat(Nat64.bitcountLeadingZero(w0));
    };
    func word(i : Nat) : Nat64 = if (i == 0) w0 else if (i == 1) w1 else if (i == 2) w2 else 0;
    // cnt bits of |x| from bit pos (cnt ≤ 8, so they span at most two words).
    func bits(pos : Nat, cnt : Nat64) : Nat64 {
      let i = pos / 64;
      let off = Nat64.fromNat(pos % 64);
      var v = word(i) >> off;
      if (off + cnt > 64) v |= word(i + 1) << (64 - off);
      v & ((1 << cnt) - 1);
    };
    let wide = Nat64.fromNat(w);
    // A carry past the top bit can add one digit up to w places above it.
    let digits = Array.init<Int>(bitLength + w + 1, 0);
    var carry : Nat64 = 0;
    var bit = 0;
    var size = 0;
    while (bit < bitLength or carry == 1) {
      if (bits(bit, 1) == carry) { bit += 1 } else {
        // bit + carry is odd, so the window is odd; above half it becomes negative plus a carry.
        let window = bits(bit, wide) + carry;
        carry := (window >> (wide - 1)) & 1;
        let d : Int = Nat64.toNat(window) - Nat64.toNat(carry << wide);
        digits[bit] := if (negative) -d else d;
        size := bit + 1;
        bit += w;
      };
    };
    Array.tabulate<Int>(size, func(i) = digits[i]);
  };

  /// The two width-w NAF halves of k (k·P = a·P + b·λP). A k above n/2 is used as −(n − k), as
  /// the library does.
  func halves(k : Nat, w : Nat) : ([Int], [Int]) {
    let negative = k > N_HALF;
    let (a, b) = split(if (negative) N - k else k);
    let sign : Int = if (negative) -1 else 1;
    (wnaf(sign * a, w), wnaf(sign * b, w));
  };

  // ── Recovery ──

  func addDigitAffine(acc : Point, table : [(Fe, Fe)], d : Int) : Point {
    if (d == 0) return acc;
    let (x, y) = table[Int.abs(d) / 2];
    addAffine(acc, if (d > 0) (x, y) else (x, Field.neg(y)));
  };

  func addDigit(acc : Point, table : [Point], d : Int) : Point {
    if (d == 0) return acc;
    let (x, y, z) = table[Int.abs(d) / 2];
    add(acc, if (d > 0) (x, y, z) else (x, Field.neg(y), z));
  };

  /// u1·G + u2·R as one doubling chain over the four half-scalars (Strauss–Shamir).
  func strauss(u1 : Nat, u2 : Nat, r : Point) : Point {
    let r2 = dbl(r);
    let rTable = Buffer.Buffer<Point>(R_ENTRIES);
    rTable.add(r);
    while (rTable.size() < R_ENTRIES) { rTable.add(add(rTable.get(rTable.size() - 1), r2)) };
    let rOdd = Buffer.toArray(rTable);
    let rLambda = Array.map<Point, Point>(rOdd, func((x, y, z)) = (Field.mul(x, GTable.BETA_FE), y, z));

    let (g1, g2) = halves(u1, G_WIDTH);
    let (r1, rl) = halves(u2, R_WIDTH);
    var top = g1.size();
    for (n in [g2.size(), r1.size(), rl.size()].values()) { if (n > top) top := n };

    var acc = INFINITY;
    var i = top;
    while (i > 0) {
      i -= 1;
      acc := dbl(acc);
      if (i < g1.size()) acc := addDigitAffine(acc, GTable.G_ODD_FE, g1[i]);
      if (i < g2.size()) acc := addDigitAffine(acc, GTable.LAMBDA_G_ODD_FE, g2[i]);
      if (i < r1.size()) acc := addDigit(acc, rOdd, r1[i]);
      if (i < rl.size()) acc := addDigit(acc, rLambda, rl[i]);
    };
    acc;
  };

  /// Q = r⁻¹·(s·R − z·G) for the nonce point R = (rx, ry), in affine (x, y); null when Q is
  /// the point at infinity. The caller has checked 0 < r, s < n and that R is on the curve: an r
  /// that is 0 mod n traps (no inverse). z may be any Nat; it is reduced mod n, as before.
  /// rx may differ from r: ecRecover's x = r + n case.
  public func recover(z : Nat, r : Nat, s : Nat, rx : Nat, ry : Nat) : ?(Nat, Nat) {
    let Fr = EcdsaCurve.Curve(#secp256k1).Fr;
    // u1 = −z·r⁻¹ mod n, u2 = s·r⁻¹ mod n
    let rInv = Fr.inv(Fr.fromNat(r));
    let #fr(u1) = Fr.mul(Fr.neg(Fr.fromNat(z)), rInv);
    let #fr(u2) = Fr.mul(Fr.fromNat(s), rInv);
    let (x, y, zq) = strauss(u1, u2, (Field.fromNat(rx), Field.fromNat(ry), Field.one));
    if (Field.isZero(zq)) return null;
    let zi = Field.inv(zq);
    let zi2 = Field.sqr(zi);
    ?(Field.toNat(Field.mul(x, zi2)), Field.toNat(Field.mul(y, Field.mul(zi2, zi))));
  };
};
