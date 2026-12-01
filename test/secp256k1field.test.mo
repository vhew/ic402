// @testmode wasi
/// 2.29.0: Secp256k1Field.mo (limb arithmetic mod p) against plain Nat arithmetic.
///
/// Random inputs exercise the common paths only. Three paths are reached by fewer than one random
/// input in 2^180, so they get constructed inputs (found with a BigInt model of the generated
/// code that reports the branches each input takes):
///   - mul/sqr's third fold: when a·b mod p is between 2^32 + 977 and about 2^65 while a·b is
///     large, e.g. (p − 1)·(p − m) ≡ m;
///   - the final subtraction (a result in [p, 2^256)): 2·(p + 1)/2, (p − 1)², (p − 1)·(p − c + 1);
///   - sub's borrow running through limb k: 5 − 2^(32k).
import Field "../src/ic402/Secp256k1Field";
import Keccak "../src/ic402/Keccak";
import Array "mo:base/Array";
import Nat8 "mo:base/Nat8";
import { test; suite } "mo:test";

let P = Field.P;
let C : Nat = 0x1000003D1; // 2^32 + 977 = 2^256 − p

func bytesToNat(bytes : [Nat8]) : Nat {
  var n : Nat = 0;
  for (b in bytes.values()) { n := n * 256 + Nat8.toNat(b) };
  n;
};
// A deterministic 256-bit value per seed (seed < 65,536).
func rand(seed : Nat) : Nat = bytesToNat(Keccak.keccak256([Nat8.fromNat(seed % 256), Nat8.fromNat(seed / 256), 0x46]));
func powMod(b : Nat, e : Nat) : Nat {
  var r = 1;
  var x = b % P;
  var k = e;
  while (k > 0) {
    if (k % 2 == 1) r := r * x % P;
    x := x * x % P;
    k /= 2;
  };
  r;
};
func fe(n : Nat) : Field.Fe = Field.fromNat(n);
func nat(f : Field.Fe) : Nat = Field.toNat(f);

// Canonical form: every limb below 2^32 and the value below p. fromNat builds exactly that form,
// so a result equals fromNat(toNat(result)) only if it is canonical. Comparing through toNat
// alone would not see an un-normalised limb, and Recover's == / isZero depend on it.
func canon(f : Field.Fe) : Bool = Field.fromNat(Field.toNat(f)) == f;

// Every operation on (a, b) against Nat; a and b may be ≥ p (fromNat reduces them).
func agrees(a : Nat, b : Nat) : Bool {
  let am = a % P;
  let bm = b % P;
  canon(Field.mul(fe(a), fe(b))) and canon(Field.sqr(fe(a))) and canon(Field.add(fe(a), fe(b))) and canon(Field.sub(fe(a), fe(b))) and canon(Field.neg(fe(a))) and nat(fe(a)) == am and nat(Field.mul(fe(a), fe(b))) == am * bm % P and nat(Field.sqr(fe(a))) == am * am % P and nat(Field.add(fe(a), fe(b))) == (am + bm) % P and nat(Field.sub(fe(a), fe(b))) == (am + P - bm) % P and nat(Field.neg(fe(a))) == (P - am) % P;
};

let edges : [Nat] = [
  0,
  1,
  2,
  3,
  977,
  0xFFFFFFFF,
  0x100000000,
  C - 1,
  C,
  C + 1,
  2 ** 64 - 1,
  2 ** 64,
  2 ** 128,
  2 ** 224 - 1,
  2 ** 255,
  (P - 1) / 2,
  (P + 1) / 2,
  P - 977,
  P - 0x100000000,
  P - C,
  P - 2,
  P - 1,
  0xFFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000,
];

suite("Secp256k1Field against Nat", func() {
  test("fromNat reduces any Nat mod p; toNat inverts it", func() {
    for (n in [0, 1, P - 1, P, P + 1, P + C, 2 ** 256 - 1, 2 ** 256, 2 ** 300 + 5].values()) {
      assert nat(fe(n)) == n % P;
    };
  });

  test("mul, sqr, add, sub, neg: every pair of edge values", func() {
    for (a in edges.values()) { for (b in edges.values()) { assert agrees(a, b) } };
  });

  test("mul, sqr, add, sub, neg: 2,000 random pairs, and edge × random", func() {
    var i = 0;
    while (i < 2000) {
      assert agrees(rand(i), rand(30_000 + i));
      i += 1;
    };
    var j = 0;
    for (a in edges.values()) {
      assert agrees(a, rand(60_000 + j));
      assert agrees(rand(61_000 + j), a);
      j += 1;
    };
  });

  test("mul and sqr: the third fold (a·b mod p in [2^32 + 977, ~2^65))", func() {
    for (m in [C, C + 1, 2 ** 40, 2 ** 60, 2 ** 64, 3 * 2 ** 63].values()) {
      assert nat(Field.mul(fe(P - 1), fe(P - m))) == m;
      assert nat(Field.mul(fe(P - m), fe(P - 1))) == m;
      assert canon(Field.mul(fe(P - 1), fe(P - m))) and canon(Field.sqr(fe(P - m)));
    };
    assert nat(Field.mul(fe(P - 3), fe(P - 2 ** 50))) == 3 * 2 ** 50;
    assert nat(Field.sqr(fe(P - 2 ** 17))) == 2 ** 34;
    assert nat(Field.sqr(fe(P - 2 ** 30))) == 2 ** 60;
    assert canon(Field.sqr(fe(P - 2 ** 17))) and canon(Field.sqr(fe(P - 2 ** 30))) and canon(Field.sqr(fe(P - 2 ** 32)));
  });

  test("mul and sqr: the final subtraction (a result in [p, 2^256))", func() {
    assert Field.mul(fe(2), fe((P + 1) / 2)) == Field.one;
    assert Field.mul(fe((P + 1) / 2), fe(2)) == Field.one;
    assert Field.mul(fe(P - 1), fe(P - 1)) == Field.one;
    assert Field.sqr(fe(P - 1)) == Field.one;
    assert nat(Field.mul(fe(P - 1), fe(P - (C - 1)))) == C - 1;
  });

  test("neg's borrow stopping at each limb; add near 2^256 with one limb not all ones", func() {
    // neg(2^(32k) − 1): the borrow runs through limbs 0 … k−1 and stops at limb k.
    var k = 1;
    while (k <= 7) {
      assert nat(Field.neg(fe(2 ** (32 * k) - 1))) == P + 1 - 2 ** (32 * k);
      k += 1;
    };
    // (p − 1) + (2^(32k) + C) = 2^256 + 2^(32k) − 1: the carry folds back in as + C, which then
    // ripples through limbs 0 … k−1.
    k := 1;
    while (k <= 7) {
      let r = Field.add(fe(P - 1), fe(2 ** (32 * k) + C));
      assert canon(r) and nat(r) == 2 ** (32 * k) + C - 1;
      k += 1;
    };
    // A sum just below 2^256 whose limb k is not all ones is already canonical: the final
    // subtraction must check every limb before it fires.
    k := 2;
    while (k <= 6) {
      assert nat(Field.add(fe(2 ** 256 - 6 - 2 ** (32 * k)), fe(5))) == 2 ** 256 - 1 - 2 ** (32 * k);
      k += 1;
    };
  });

  test("sqr: a result just below 2^256 with one limb not all ones is not reduced", func() {
    // a² mod p = 2^256 − 1 − 2^(32k) (− 4 for k = 5): limbs all ones except limb k (and limb 0 for
    // k = 5). It is below p, so the final subtraction must check limb k before it fires.
    for ((a, want) in [
      (0x2ed3d027231e3c0611921d7cb39f44532b98b518832547c2dfb1b145862c20ca, 2 ** 256 - 1 - 2 ** 64),
      (0x71c23df9c2530e8c75903011ebdacc9ad6ac04a92dbcfa339a8eeef75cdaf40, 2 ** 256 - 1 - 2 ** 96),
      (0x994d138a3d8079d9ed28cecf958c5ea119eeefe3781ae730610d693a0ef80264, 2 ** 256 - 1 - 2 ** 128),
      (0x64e7841f8dc4974e7bad7e53c549fe233a0179b8043e3f5796161a8527044a16, 2 ** 256 - 5 - 2 ** 160),
    ].values()) {
      assert nat(Field.sqr(fe(a))) == want;
      assert nat(Field.mul(fe(a), fe(a))) == want;
    };
  });

  test("add: carry past 2^256 and results in [p, 2^256)", func() {
    assert Field.add(fe(P - 1), Field.one) == Field.zero;
    assert nat(Field.add(fe(P - 1), fe(P - 1))) == P - 2;
    assert nat(Field.add(fe(P - 1), fe(C))) == C - 1;
    assert nat(Field.add(fe(2 ** 255), fe(2 ** 255))) == C;
  });

  test("sub: a borrow that runs through each limb in turn", func() {
    var k = 1;
    while (k <= 7) {
      assert nat(Field.sub(fe(5), fe(2 ** (32 * k)))) == 5 + P - 2 ** (32 * k);
      k += 1;
    };
    assert nat(Field.sub(fe(976), fe(2 ** 32))) == 976 + P - 2 ** 32;
    assert nat(Field.sub(Field.zero, Field.one)) == P - 1;
    assert Field.neg(Field.zero) == Field.zero;
  });

  test("inv is a^(p − 2): edges and random; inv(0) = 0", func() {
    for (a in edges.values()) {
      assert nat(Field.inv(fe(a))) == powMod(a, P - 2);
      if (a % P != 0) assert Field.mul(Field.inv(fe(a)), fe(a)) == Field.one;
    };
    var i = 0;
    while (i < 40) {
      assert nat(Field.inv(fe(rand(5000 + i)))) == powMod(rand(5000 + i), P - 2);
      i += 1;
    };
  });

  test("sqrt is a^((p + 1)/4) when a has a root, null when not", func() {
    var roots = 0;
    var none = 0;
    let xs = Array.append<Nat>(edges, Array.tabulate<Nat>(60, func(i) = rand(7000 + i)));
    for (a in xs.values()) {
      let want = powMod(a, (P + 1) / 4);
      switch (Field.sqrt(fe(a))) {
        case (?r) {
          assert nat(r) == want and want * want % P == a % P;
          roots += 1;
        };
        case (null) {
          assert want * want % P != a % P;
          none += 1;
        };
      };
    };
    assert roots > 10 and none > 10; // not vacuous
  });

  test("isZero, isOdd", func() {
    assert Field.isZero(fe(P)) and not Field.isZero(Field.one);
    assert Field.isOdd(fe(P - 2)) and not Field.isOdd(fe(P - 1)) and Field.isOdd(fe(2 ** 255 + 1));
  });

  test("a long chain of mixed operations stays equal to Nat", func() {
    var x = fe(rand(9000));
    var n = rand(9000) % P;
    var i = 0;
    while (i < 3000) {
      let y = rand(9001 + i % 4000);
      x := Field.sub(Field.mul(Field.add(x, fe(y)), x), Field.sqr(fe(y)));
      n := ((n + y % P) % P * n % P + P - y % P * (y % P) % P) % P;
      i += 1;
    };
    assert nat(x) == n;
  });
});
