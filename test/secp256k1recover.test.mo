// @testmode wasi
/// 2.28.0: Secp256k1Recover.mo gives exactly what the ecdsa library's generic path gives.
///
/// test/secp256k1evm.test.mo and test/secp256k1.test.mo pin the recovered key for every
/// Wycheproof vector. This file adds old-against-new checks for the cases those vectors don't
/// aim at:
///   - the precomputed table (Secp256k1GTable.mo) against points the library computes;
///   - the square root against the library's, including x ≥ p;
///   - recovery against the library's two separate multiplications (the 2.27 code), for random
///     inputs and for chosen u1, u2: zero, ±1, either side of n/2, n − 1, 2^128, and the
///     points where the shared chain adds a point to itself or to its negative, in both the
///     Jacobian addition (R's table) and, since 2.29.0, the affine one (G's table).
/// Compiled to wasi: limb recovery is ~3.5 s a call in the interpreter. The library reference
/// below is big-integer, so watch the peak memory (see test/secp256k1.test.mo).
import Recover "../src/ic402/Secp256k1Recover";
import GTable "../src/ic402/Secp256k1GTable";
import Field "../src/ic402/Secp256k1Field";
import Keccak "../src/ic402/Keccak";
import EcdsaCurve "mo:ecdsa/Curve";
import Array "mo:base/Array";
import Nat8 "mo:base/Nat8";
import { test; suite } "mo:test";

let curve = EcdsaCurve.Curve(#secp256k1);
let N : Nat = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
let P : Nat = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F;
let N_HALF : Nat = N / 2;
let LAMBDA : Nat = 0x5363ad4cc05c30e0a5261c028812645a122e22ea20816678df02967c1b23bd72;
let TWO_128 : Nat = 0x100000000000000000000000000000000;

func bytesToNat(bytes : [Nat8]) : Nat {
  var n : Nat = 0;
  for (b in bytes.values()) { n := n * 256 + Nat8.toNat(b) };
  n;
};
// A deterministic 256-bit value per seed.
func rand(seed : Nat) : Nat = bytesToNat(Keccak.keccak256([Nat8.fromNat(seed % 256), Nat8.fromNat(seed / 256), 0x2a]));

func affine(j : EcdsaCurve.Jacobi) : ?(Nat, Nat) = switch (curve.fromJacobi(j)) {
  case (#zero) { null };
  case (#affine(#fp(x), #fp(y))) { ?(x, y) };
};
func onCurveTimes(k : Nat) : (Nat, Nat) {
  let ?pt = affine(curve.mul_base(#fr(k % N))) else { assert false; loop {} };
  pt;
};

// The 2.27 recovery: u1·G and u2·R as two separate library multiplications.
func libraryRecover(z : Nat, r : Nat, s : Nat, rx : Nat, ry : Nat) : ?(Nat, Nat) {
  let rInv = curve.Fr.inv(curve.Fr.fromNat(r));
  let u1 = curve.Fr.mul(curve.Fr.neg(curve.Fr.fromNat(z)), rInv);
  let u2 = curve.Fr.mul(curve.Fr.fromNat(s), rInv);
  affine(curve.add(curve.mul_base(u1), curve.mul((#fp(rx), #fp(ry), #fp(1)), u2)));
};

// z and s that give the chosen u1 = −z/r and u2 = s/r (mod n).
func zFor(u1 : Nat, r : Nat) : Nat = (N - (u1 * r) % N) % N;
func sFor(u2 : Nat, r : Nat) : Nat = (u2 * r) % N;

func same(z : Nat, r : Nat, s : Nat, rx : Nat, ry : Nat) : Bool {
  Recover.recover(z, r, s, rx, ry) == libraryRecover(z, r, s, rx, ry);
};

suite("Secp256k1GTable", func() {
  test("G_ODD[i] is (2i + 1)·G, computed by the library", func() {
    let twoG = curve.dbl(curve.G_);
    var pt = curve.G_;
    for (i in GTable.G_ODD.keys()) {
      assert affine(pt) == ?GTable.G_ODD[i];
      pt := curve.add(pt, twoG);
    };
    assert GTable.G_ODD.size() == 64;
  });
  test("the limb tables (2.29.0) hold the same points, and BETA_FE is β", func() {
    assert GTable.G_ODD_FE.size() == 64 and GTable.LAMBDA_G_ODD_FE.size() == 64;
    for (i in GTable.G_ODD.keys()) {
      let (x, y) = GTable.G_ODD[i];
      assert GTable.G_ODD_FE[i] == (Field.fromNat(x), Field.fromNat(y));
      let (lx, ly) = GTable.LAMBDA_G_ODD[i];
      assert GTable.LAMBDA_G_ODD_FE[i] == (Field.fromNat(lx), Field.fromNat(ly));
    };
    assert Field.toNat(GTable.BETA_FE) == 0x7ae96a2b657c07106e64479eac3434e99cf0497512f58995c1396c28719501ee;
  });
  test("LAMBDA_G_ODD[i] is λ·(2i + 1)·G, computed by the library", func() {
    assert GTable.LAMBDA_G_ODD.size() == GTable.G_ODD.size();
    for (i in GTable.G_ODD.keys()) {
      let (x, y) = GTable.G_ODD[i];
      assert affine(curve.mul((#fp(x), #fp(y), #fp(1)), #fr(LAMBDA))) == ?GTable.LAMBDA_G_ODD[i];
    };
  });
});

suite("yFromX", func() {
  let xs : [Nat] = Array.flatten<Nat>([
    Array.tabulate<Nat>(31, func(i) = i),
    [N - 1, N, P - 2, P - 1, P, P + 1, 2 ** 256 - 1],
    Array.tabulate<Nat>(12, func(i) = rand(1000 + i)),
  ]);
  test("matches the library's getYfromX, both parities, including x ≥ p", func() {
    var roots = 0;
    for (x in xs.values()) {
      for (even in [true, false].values()) {
        let want : ?Nat = switch (curve.getYfromX(#fp(x), even)) {
          case (?#fp(y)) { ?y };
          case (null) { null };
        };
        assert Recover.yFromX(x, even) == want;
        if (want != null) roots += 1;
      };
    };
    // Not vacuous: some x have a root and some don't.
    assert roots > 10 and roots < 2 * xs.size();
  });
});

suite("recover against the library", func() {
  test("random inputs", func() {
    var i = 0;
    while (i < 40) {
      let (rx, ry) = onCurveTimes(rand(i));
      let r = rx % N;
      let z = rand(100 + i); // a full 256-bit hash (≥ n only with probability ~2^-128; see below)
      let s = rand(200 + i) % N;
      if (r != 0 and s != 0) assert same(z, r, s, rx, ry);
      i += 1;
    };
  });

  test("chosen u1 and u2", func() {
    let us : [Nat] = [0, 1, 2, N_HALF - 1, N_HALF, N_HALF + 1, N - 2, N - 1, TWO_128 - 1, TWO_128, LAMBDA];
    let (rx, ry) = onCurveTimes(rand(77));
    let r = rx % N;
    for (u1 in us.values()) {
      for (u2 in us.values()) {
        if (u2 != 0) assert same(zFor(u1, r), r, sFor(u2, r), rx, ry);
      };
    };
  });

  test("a hash at or above n is reduced mod n, as before", func() {
    // ecRecover and ecRecoverEvm are public and take any 32-byte hash. No Wycheproof hash and no
    // random one reaches n (n is within 2^128 of 2^256), so these are chosen.
    let (rx, ry) = onCurveTimes(rand(88));
    let r = rx % N;
    let s = 1 + rand(89) % (N - 1);
    for (z in [N, N + 1, N + 7, 2 ** 256 - 1].values()) {
      let got = Recover.recover(z, r, s, rx, ry);
      assert got == libraryRecover(z, r, s, rx, ry);
      assert got == Recover.recover(z % N, r, s, rx, ry);
    };
  });

  test("R = G with u1 = u2: the chain adds a point to itself", func() {
    let (gx, gy) = GTable.G_ODD[0];
    let r = gx % N;
    for (u in [1, 5, N_HALF, N - 3, rand(300) % N].values()) {
      let got = Recover.recover(zFor(u, r), r, sFor(u, r), gx, gy);
      assert got == libraryRecover(zFor(u, r), r, sFor(u, r), gx, gy);
      assert got == affine(curve.mul_base(#fr((2 * u) % N)));
    };
  });

  test("R = G with u1 = −u2, and R = −G with u1 = u2: Q is infinity, so null", func() {
    let (gx, gy) = GTable.G_ODD[0];
    let r = gx % N;
    for (u in [1, 7, N_HALF + 1, rand(301) % N].values()) {
      assert Recover.recover(zFor(N - u, r), r, sFor(u, r), gx, gy) == null;
      assert libraryRecover(zFor(N - u, r), r, sFor(u, r), gx, gy) == null;
      assert Recover.recover(zFor(u, r), r, sFor(u, r), gx, P - gy) == null;
    };
  });

  test("the chain's last step adds a G-table point equal to the rest, or to its negative", func() {
    // 2.29.0 adds G-table points with a mixed (affine) addition, which has its own P + P and
    // P + (−P) branches. u1 = 1 and u2 = 2 make the chain: R; then 2R; then + 1·G from the table.
    // With R = −½·G that last step is −G + G (infinity, so null); with R = +½·G it is G + G
    // (doubles, so 2G). Random inputs essentially never land on either branch.
    let half = (N + 1) / 2; // ½ mod n
    for ((c, want) in [(N - half, null), (half, affine(curve.mul_base(#fr(2))))].values()) {
      let (rx, ry) = onCurveTimes(c);
      let r = rx % N;
      let got = Recover.recover(zFor(1, r), r, sFor(2, r), rx, ry);
      assert got == want;
      assert got == libraryRecover(zFor(1, r), r, sFor(2, r), rx, ry);
    };
  });

  test("special additions mid-chain, in each of the four tables", func() {
    // An attacker chooses r and s, so for any digest it can steer one addition in the chain onto
    // P + P (must double) or P + (−P) (must give infinity). Each vector is (u1, u2, c), with
    // R = c·G, r = R.x, s = u2·r and z = −u1·r, built so that the named addition is exceptional;
    // the expected key (u1 + u2·c)·G comes from @noble/curves. Generated by the 2026-11-30 maths
    // review (genvec2.mjs); a broken P + P or P + (−P) branch in add or addAffine fails here.
    let vectors : [(Nat, Nat, Nat, ?(Nat, Nat))] = [
      // G table, P + P at step 62 (digit 17)
      (0x5363ad4cc05c30e0a5261c028812645a122e22ea20816678df02967c1b23bd72, 0xb926cfbb1b66685f0bf82f6d3cbf8df03019876be88279c33ab335bbd929d296, 0x1460efe4f8b21f7ec7ee36538c5431aad9cdead6b416df9bd6cb46cea5a6efd9, ?(0x503460ad1ddae89d5fdadcfd5c60698c973dfca371a640d42f022a0ce1aeef90, 0x14e39f91cf2f906dc2a662d6f0d8139dcb6d023431d42b5d47bb33e8b01df6d2)),
      // G table, P + (−P) at step 62 (digit 17)
      (0x5363ad4cc05c30e0a5261c028812645a122e22ea20816678df02967c1b23bd72, 0xb926cfbb1b66685f0bf82f6d3cbf8df03019876be88279c33ab335bbd929d296, 0x2e850604f02d33b780617099d1810d6b1d0000fdee76507cb41680d30dbc563, ?(0x2c26257ce112a7d12207de7d0d18919a7056fcfbb09a838259d26b973494f3b, 0x9415da742469f307787d4c751ab63d6ef1fe071611c6a6c2a28ef12b23b7c716)),
      // λ·G table, P + P at step 61 (digit 99)
      (0x6c1b81632c03a87e61c96c96c6c6548faaf8998e8cdfcf514726ab718dd4c2bd, 0xb9f849bcbdd98d8c251bf4086001f6feaf3892d63117d6038b562d1b7eb930aa, 0xa2d622e2913f1fc17182766f5d2d7e37235e840726b0ec64a487fbceb7473dfe, ?(0xf1954e3edf0bc76f8d2e6e522d4524c3dc703b555651fc460c55b9c6ba4d0767, 0x4378cdb3949015fc5c4b12dd93e285af318dea3da2624d7562e5b000b26f332d)),
      // λ·G table, P + (−P) at step 61 (digit 99)
      (0x6c1b81632c03a87e61c96c96c6c6548faaf8998e8cdfcf514726ab718dd4c2bd, 0xb9f849bcbdd98d8c251bf4086001f6feaf3892d63117d6038b562d1b7eb930aa, 0xcc080326979708980def2590938a3e9efeb0af724cec28aeb41670d18a2b8f23, ?(0xb8890da53d1cb6dc322b5e5db72f82218ff030c2c5e6014d57c81b7753c682be, 0xae7dd97bc7f63ad3024ed5fb4ed234b9fbf5141d9322e45a5b81b025a403cc4e)),
      // R table, P + P at step 69 (digit -11)
      (0x412af515839c56e806de757de8a5d40660eff5b05b569423b767778d29794ebb, 0xcc96e58649a05c1f6910fd3f7031fee9692d1360d156f81c4ced658fce2d6c04, 0xa9bc05960a3429fa37f5023511659a0f9ac6a90c434e9f865b535b2f88711dc2, ?(0xf1976ca3db4fef4d6bd4b7db470064ff82e1eefed990905d8b4fb0cbed6f12a1, 0x58e42a578b8d249fcc08dc17801490f50757adbb3adf64f2546de87a35e627e1)),
      // R table, P + (−P) at step 69 (digit -11)
      (0x412af515839c56e806de757de8a5d40660eff5b05b569423b767778d29794ebb, 0xcc96e58649a05c1f6910fd3f7031fee9692d1360d156f81c4ced658fce2d6c04, 0xdaeb8e4c38009661529c4aeb4f88bc9441439913969df9529e407105a6506268, ?(0x9d6f49e826f7f71343d660b46cfeafdf33ced1f1359bb504f15b85a30e5c8e12, 0x26f8a8461920c6fb3f19ea6e9043604648423752c16f371ee0710d5751b470fc)),
      // λ·R table, P + P at step 66 (digit 5)
      (0xb9c653515660c16f134d0cd92e48512993c9b63f1d42add8d7e311477b6cec1a, 0x4b57727366e8360d364a592fc3c3267771c12e7a8a271505904e2c18b5346006, 0xc681a6cb0b16c407cc3642d6fec2a0f44592b2d2f6c4d907e63c82bbcc964d90, ?(0x2593aee72d1feaf1aded77e7d967ff14b9952f62e0f1043db9d1eb5d8f17afa1, 0xd66a0908a17542565a485d66cf2bf3af6caf1a1996c3cb1cfae7977e7811271d)),
      // λ·R table, P + (−P) at step 66 (digit 5)
      (0xb9c653515660c16f134d0cd92e48512993c9b63f1d42add8d7e311477b6cec1a, 0x4b57727366e8360d364a592fc3c3267771c12e7a8a271505904e2c18b5346006, 0x75d78bbf1c41d63bec103d5f36ce89b3dcbf36d0b8bebb7570715addc650182e, ?(0x747886ca8f68e16f0de4189721a133ca7a0dc30e40560b6228cda8b2a34a4c29, 0x85706887078e77e0a748d61b70768ab7f86f819889d2b618458e02903be2e47f)),
    ];
    for ((u1, u2, c, want) in vectors.values()) {
      let (rx, ry) = onCurveTimes(c);
      let r = rx % N;
      let got = Recover.recover(zFor(u1, r), r, sFor(u2, r), rx, ry);
      assert got == want;
      assert got == libraryRecover(zFor(u1, r), r, sFor(u2, r), rx, ry);
    };
  });

  test("R.x different from r (ecRecover's x = r + n case uses both)", func() {
    var i = 0;
    while (i < 6) {
      let (rx, ry) = onCurveTimes(rand(400 + i));
      let r = rand(500 + i) % N;
      if (r != 0) assert same(rand(600 + i), r, 1 + rand(700 + i) % (N - 1), rx, ry);
      i += 1;
    };
  });
});
