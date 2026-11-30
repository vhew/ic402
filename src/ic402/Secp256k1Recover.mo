/// ic402: secp256k1 public-key recovery, faster than the ecdsa library's generic path.
///
/// EvmAddress's recovery functions (ecRecoverEvm, ecRecover, recoverYParity) and
/// fromCompressedPublicKey run on this module. The results are the same; only the work
/// changes. The ecdsa library (pinned at 8.0.1) already uses Jacobian coordinates, the GLV
/// endomorphism and wNAF, so the savings come from elsewhere:
///   - Q = u1·G + u2·R is ONE shared doubling chain over the four GLV half-scalars (Strauss),
///     not two separate multiplications.
///   - The odd multiples of G are precomputed literals (Secp256k1GTable.mo, width 8), not
///     rebuilt on every call.
///   - Doubling skips the Z² squaring, which the library computes even when a = 0 (secp256k1).
///   - The square root uses an addition chain on the library's fast multiply, instead of a
///     generic exponentiation.
/// Measured: 2.28.0's CHANGELOG has the instruction counts.
///
/// Only the library's public field and point operations are used. Its point addition handles
/// P + P (doubles) and P + (−P) (infinity), which the shared chain can reach. Pure and
/// await-free: test/awaitfree.test.mo imports it.
///
/// The GLV constants and split are the ecdsa library's own (Curve.mo, Apache-2.0), which keeps
/// them private. The table's points are their image under the same endomorphism.
import Array "mo:base/Array";
import Buffer "mo:base/Buffer";
import Int "mo:base/Int";
import EcdsaCurve "mo:ecdsa/Curve";
import GTable "Secp256k1GTable";

module {
  type Curve = EcdsaCurve.Curve;
  type Jacobi = EcdsaCurve.Jacobi;
  type FpElt = EcdsaCurve.FpElt;

  // The curve order n and ⌊n/2⌋. The library flips scalars above ⌊n/2⌋ + 1 (its rHalf); the one
  // value in between, (n + 1)/2, gives the same point either way.
  let N : Nat = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
  let N_HALF : Nat = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

  // GLV: λ·(x, y) = (β·x, y). Split constants as in the ecdsa library.
  let BETA : Nat = 0x7ae96a2b657c07106e64479eac3434e99cf0497512f58995c1396c28719501ee;
  let B00 : Int = 0x3086d221a7d46bcde86c90e49284eb15;
  let B01 : Int = -0xe4437ed6010e88286f547fa90abfe4c3;
  let B10 : Int = 0x114ca50f7a8e2f3f657c1108d9d44cfd8;
  let V0 : Int = 64502973549206556628585045361533709077;
  let V1 : Int = 303414439467246543595250775667605759172;
  let SHIFT256 : Int = 0x10000000000000000000000000000000000000000000000000000000000000000;

  // wNAF widths: 8 for G (64-entry precomputed table), 5 for R (8 entries built per call).
  let G_WIDTH : Nat = 8;
  let R_WIDTH : Nat = 5;
  let R_ENTRIES : Nat = 8;

  // ── Square root ──

  func sqrN(curve : Curve, x : FpElt, n : Nat) : FpElt {
    var t = x;
    var i = 0;
    while (i < n) { t := curve.Fp.sqr(t); i += 1 };
    t;
  };

  /// a^((p+1)/4) by libsecp256k1's addition chain (253 squarings, 13 multiplications); the
  /// same value the library's Fp.pow gives. A root exists only if it squares back to a.
  func sqrtFp(curve : Curve, a : FpElt) : ?FpElt {
    let Fp = curve.Fp;
    let x2 = Fp.mul(Fp.sqr(a), a);
    let x3 = Fp.mul(Fp.sqr(x2), a);
    let x6 = Fp.mul(sqrN(curve, x3, 3), x3);
    let x9 = Fp.mul(sqrN(curve, x6, 3), x3);
    let x11 = Fp.mul(sqrN(curve, x9, 2), x2);
    let x22 = Fp.mul(sqrN(curve, x11, 11), x11);
    let x44 = Fp.mul(sqrN(curve, x22, 22), x22);
    let x88 = Fp.mul(sqrN(curve, x44, 44), x44);
    let x176 = Fp.mul(sqrN(curve, x88, 88), x88);
    let x220 = Fp.mul(sqrN(curve, x176, 44), x44);
    let x223 = Fp.mul(sqrN(curve, x220, 3), x3);
    var t = Fp.mul(sqrN(curve, x223, 23), x22);
    t := Fp.mul(sqrN(curve, t, 6), x2);
    t := sqrN(curve, t, 2);
    if (Fp.sqr(t) == a) ?t else null;
  };

  /// The y with the given parity for which (x, y) is on the curve, or null when none is.
  /// Same result as the library's getYfromX, for every x (x ≥ p included, as there).
  public func yFromX(x : Nat, even : Bool) : ?Nat {
    let curve = EcdsaCurve.Curve(#secp256k1);
    switch (sqrtFp(curve, curve.getYsqrFromX(#fp(x)))) {
      case (null) { null };
      case (?#fp(y)) {
        if (even == (y % 2 == 0)) ?y else {
          let #fp(negY) = curve.Fp.neg(#fp(y));
          ?negY;
        };
      };
    };
  };

  // ── Point arithmetic ──

  /// Jacobian doubling for a = 0. The library's dbl skips the a·Z⁴ term too, but still squares Z.
  func dbl0(curve : Curve, (x, y, z) : Jacobi) : Jacobi {
    if (z == #fp(0)) return curve.zeroJ;
    let Fp = curve.Fp;
    let xx = Fp.sqr(x);
    let yy = Fp.sqr(y);
    var s = Fp.mul(x, yy);
    s := Fp.add(s, s);
    s := Fp.add(s, s); // S = 4·X·Y²
    let m = Fp.add(Fp.add(xx, xx), xx); // M = 3·X²
    let rx = Fp.sub(Fp.sub(Fp.sqr(m), s), s); // X' = M² − 2S
    var y4 = Fp.sqr(yy);
    y4 := Fp.add(y4, y4);
    y4 := Fp.add(y4, y4);
    y4 := Fp.add(y4, y4); // 8·Y⁴
    let ry = Fp.sub(Fp.mul(m, Fp.sub(s, rx)), y4); // Y' = M(S − X') − 8Y⁴
    let yz = Fp.mul(y, z);
    (rx, ry, Fp.add(yz, yz)); // Z' = 2·Y·Z
  };

  /// k ≡ a + b·λ (mod n), with |a|, |b| about 2^128. The ecdsa library's split.
  func split(k : Nat) : (Int, Int) {
    let x = k : Int;
    let t = (x * V0) / SHIFT256;
    var b = (x * V1) / SHIFT256;
    let a = x - (t * B00 + b * B10);
    b := -(t * B01 + b * B00);
    (a, b);
  };

  /// Width-w NAF digits of x, least significant first: each is 0 or odd with |d| < 2^(w−1).
  func wnaf(x : Int, w : Nat) : [Int] {
    let out = Buffer.Buffer<Int>(140);
    let full : Int = 2 ** w;
    let half : Int = 2 ** (w - 1 : Nat);
    let negative = x < 0;
    var v : Int = Int.abs(x);
    while (v > 0) {
      if (v % 2 == 1) {
        var d = v % full;
        if (d >= half) d -= full;
        v -= d;
        out.add(if (negative) -d else d);
      } else { out.add(0) };
      v /= 2;
    };
    Buffer.toArray(out);
  };

  type Term = { table : [Jacobi]; digits : [Int] };

  /// The two GLV terms of k·P, given P's odd multiples (table) and their λ-images (lambdaTable).
  /// A k above n/2 is used as −(n − k), as the library does.
  func terms(k : Nat, table : [Jacobi], lambdaTable : [Jacobi], w : Nat) : [Term] {
    let negative = k > N_HALF;
    let (a, b) = split(if (negative) N - k else k);
    let sign : Int = if (negative) -1 else 1;
    [{ table; digits = wnaf(sign * a, w) }, { table = lambdaTable; digits = wnaf(sign * b, w) }];
  };

  func fromAffine(points : [(Nat, Nat)]) : [Jacobi] = Array.map<(Nat, Nat), Jacobi>(points, func((x, y)) = (#fp(x), #fp(y), #fp(1)));

  /// u1·G + u2·R as one doubling chain over the four half-scalars (Strauss–Shamir).
  func strauss(curve : Curve, u1 : Nat, u2 : Nat, r : Jacobi) : Jacobi {
    let r2 = dbl0(curve, r);
    let rTable = Buffer.Buffer<Jacobi>(R_ENTRIES);
    rTable.add(r);
    while (rTable.size() < R_ENTRIES) { rTable.add(curve.add(rTable.get(rTable.size() - 1), r2)) };
    let rOdd = Buffer.toArray(rTable);
    let rLambda = Array.map<Jacobi, Jacobi>(rOdd, func((x, y, z)) = (curve.Fp.mul(x, #fp(BETA)), y, z));

    let all = Array.append(
      terms(u1, fromAffine(GTable.G_ODD), fromAffine(GTable.LAMBDA_G_ODD), G_WIDTH),
      terms(u2, rOdd, rLambda, R_WIDTH),
    );
    var top = 0;
    for (t in all.values()) { if (t.digits.size() > top) top := t.digits.size() };

    var acc = curve.zeroJ;
    var i = top;
    while (i > 0) {
      i -= 1;
      acc := dbl0(curve, acc);
      for (t in all.values()) {
        if (i < t.digits.size()) {
          let d = t.digits[i];
          if (d > 0) {
            acc := curve.add(acc, t.table[Int.abs(d) / 2]);
          } else if (d < 0) {
            acc := curve.add(acc, curve.neg(t.table[Int.abs(d) / 2]));
          };
        };
      };
    };
    acc;
  };

  /// Q = r⁻¹·(s·R − z·G) for the nonce point R = (rx, ry), in affine (x, y); null when Q is
  /// the point at infinity. The caller has checked 0 < r, s < n and that R is on the curve: an r
  /// that is 0 mod n traps (no inverse). z may be any Nat; it is reduced mod n, as before.
  /// rx may differ from r: ecRecover's x = r + n case.
  public func recover(z : Nat, r : Nat, s : Nat, rx : Nat, ry : Nat) : ?(Nat, Nat) {
    let curve = EcdsaCurve.Curve(#secp256k1);
    let Fr = curve.Fr;
    // u1 = −z·r⁻¹ mod n, u2 = s·r⁻¹ mod n
    let rInv = Fr.inv(Fr.fromNat(r));
    let #fr(u1) = Fr.mul(Fr.neg(Fr.fromNat(z)), rInv);
    let #fr(u2) = Fr.mul(Fr.fromNat(s), rInv);
    switch (curve.fromJacobi(strauss(curve, u1, u2, (#fp(rx), #fp(ry), #fp(1))))) {
      case (#zero) { null };
      case (#affine(#fp(qx), #fp(qy))) { ?(qx, qy) };
    };
  };
};
