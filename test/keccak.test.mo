// @testmode wasi
/// 2.28.0: Keccak.mo (EvmAddress.keccak256) gives exactly Ethereum's keccak256.
///
/// Three independent checks:
///   1. Well-known published digests (empty input, "abc", the quick brown fox).
///   2. Digests from @noble/hashes keccak_256 at the lengths where padding and block handling
///      change: one byte short of a 136-byte block, exactly one block (the padding then fills a
///      whole extra block), one byte over, and the same around two blocks. The message bytes
///      are (7i + 3) mod 256.
///   3. Agreement with mo:sha3, the implementation it replaces, for every length 0 … 300.
/// Compiled to wasm: no big-integer work here, so memory stays small.
import Keccak "../src/ic402/Keccak";
import EvmAddress "../src/ic402/EvmAddress";
import Sha3 "mo:sha3/lib";
import Array "mo:base/Array";
import Blob "mo:base/Blob";
import Nat8 "mo:base/Nat8";
import Text "mo:base/Text";
import { test; suite } "mo:test";

func hex(bytes : [Nat8]) : Text {
  let chars = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"];
  var out = "";
  for (b in bytes.values()) { out #= chars[Nat8.toNat(b / 16)] # chars[Nat8.toNat(b % 16)] };
  out;
};
func msg(n : Nat) : [Nat8] = Array.tabulate<Nat8>(n, func(i) = Nat8.fromNat((i * 7 + 3) % 256));
func utf8(t : Text) : [Nat8] = Blob.toArray(Text.encodeUtf8(t));
func reference(data : [Nat8]) : [Nat8] {
  let h = Sha3.Keccak(256);
  h.update(data);
  h.finalize();
};

suite("published digests", func() {
  test("empty input", func() {
    assert hex(Keccak.keccak256([])) == "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470";
  });
  test("abc", func() {
    assert hex(Keccak.keccak256(utf8("abc"))) == "4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45";
  });
  test("the quick brown fox", func() {
    assert hex(Keccak.keccak256(utf8("The quick brown fox jumps over the lazy dog"))) == "4d741b6f1eb29cb2a9b9911c82f56fa8d73b04959d3d9d222895df6c0b28aa15";
  });
});

suite("block boundaries (expected values from @noble/hashes keccak_256)", func() {
  let vectors : [(Nat, Text)] = [
    (1, "69c322e3248a5dfc29d73c5b0553b0185a35cd5bb6386747517ef7e53b15e287"),
    (55, "152cc5298108a3ec3a26e0c5aead9c2770c184a6bdf87eb087716b185c8e2238"),
    (56, "515efa1a7d43f655443dff20ec3f7e75e2af9ec2415ca813d21d0918a0e70fa2"),
    (135, "00ef96af9cf4b24c7f269d922294444a197d0a33638c2e56634c57e892103a8f"),
    (136, "742061bcad767ed4c4f5883b1dcb1aad11afdcc140dc469d953759b127b9f9ed"),
    (137, "e3371f61e770abf254c34239c3b0099ad90594507415bc81dd0a10b9692bbf2a"),
    (271, "4401c4afbe16ff911bdbf2d38e556e5b861f3fdf0f9d4306b1c46f6ae4f73584"),
    (272, "ac141fd7b0a0ffcd2e967254d508da3ec616596493c36fa304425647d90e6de5"),
    (273, "16192ea86793083e47731cb3c970600f04768414d92bc0540e54ce8607a0fce0"),
    (1000, "80cdc8dd52cbb3dbaea8f383209893fa2bb52efbd5aedbb4b26dcfe307fcdc9b"),
  ];
  for ((n, want) in vectors.values()) {
    test(debug_show (n) # " bytes", func() { assert hex(Keccak.keccak256(msg(n))) == want });
  };
});

test("agrees with mo:sha3 for every length 0 … 300", func() {
  var n = 0;
  while (n <= 300) {
    let m = msg(n);
    if (Keccak.keccak256(m) != reference(m)) {
      assert false;
    };
    n += 1;
  };
});

test("EvmAddress.keccak256 is Keccak.keccak256", func() {
  let m = msg(200);
  assert EvmAddress.keccak256(m) == Keccak.keccak256(m);
  assert EvmAddress.keccak256Text("abc") == Keccak.keccak256(utf8("abc"));
});
