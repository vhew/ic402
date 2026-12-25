// The cipher of stored content. The format is frozen: a change that fails here makes every chunk
// already stored in a canister unreadable.
import { test; suite } "mo:test";
import Array "mo:base/Array";
import Blob "mo:base/Blob";
import Debug "mo:base/Debug";
import Nat8 "mo:base/Nat8";
import Principal "mo:base/Principal";
import ChaCha "mo:chacha";
import Cipher "../src/ic402/ChunkCipher";
import ContentStore "../src/ic402/ContentStore";
import EvmUtils "../src/ic402/EvmUtils";

// Not all equal, and with bytes over 127 at every position mod 16.
func bytes(size : Nat, seed : Nat) : [Nat8] {
  Array.tabulate<Nat8>(size, func(i) { Nat8.fromNat((i * i * 7 + i * 31 + seed * 97 + (i / 251) * 13) % 256) });
};

suite("ChunkCipher", func() {
  test("the same bytes as mo:chacha, which wrote every chunk stored before 2.34.0, and back", func() {
    var checked = 0;
    for (size in [0, 1, 3, 4, 5, 15, 16, 17, 31, 32, 33, 47, 48, 63, 64, 65, 79, 80, 127, 128, 129, 191, 192, 255, 256, 257, 1000].values()) {
      for (seed in [1, 2, 3].values()) {
        let key = bytes(32, seed);
        let nonce = bytes(12, seed + 50);
        let plain = bytes(size, seed + 100);
        let (ciphertext, tag) = ChaCha.aeadEncryptWithNonce(plain, [], key, nonce);
        let theirs = Blob.fromArray(Array.append(ciphertext, tag));
        assert (Cipher.seal(key, nonce, Blob.fromArray(plain)) == theirs);
        assert (Cipher.open(key, nonce, theirs) == ?Blob.fromArray(plain));
        checked += 1;
      };
    };
    assert (checked == 81);
  });

  test("keys and data of all ones: every limb and carry at its largest", func() {
    let key = Array.tabulate<Nat8>(32, func(_) { 255 });
    let nonce = Array.tabulate<Nat8>(12, func(_) { 255 });
    for (size in [16, 64, 240, 512].values()) {
      // The plaintext that encrypts to all ones, so the MAC reads blocks of ones.
      let zeros = Array.tabulate<Nat8>(size, func(_) { 0 });
      let (stream, _) = ChaCha.aeadEncryptWithNonce(zeros, [], key, nonce);
      let plain = Array.map<Nat8, Nat8>(stream, func(b) { b ^ 255 });
      let (ciphertext, tag) = ChaCha.aeadEncryptWithNonce(plain, [], key, nonce);
      assert (ciphertext[0] == 255 and ciphertext[size - 1] == 255);
      assert (Cipher.seal(key, nonce, Blob.fromArray(plain)) == Blob.fromArray(Array.append(ciphertext, tag)));
    };
  });

  test("ChaCha20 as RFC 8439 2.4.2", func() {
    let key = Array.tabulate<Nat8>(32, func(i) { Nat8.fromNat(i) });
    let nonce : [Nat8] = [0, 0, 0, 0, 0, 0, 0, 0x4a, 0, 0, 0, 0];
    let plain : Blob = "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.";
    let sealed = Blob.toArray(Cipher.seal(key, nonce, plain));
    assert (sealed.size() == 114 + 16);
    assert (
      EvmUtils.bytesToHex(Array.subArray<Nat8>(sealed, 0, 114)) == "0x6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0bf91b65c5524733ab8f593dabcd62b3571639d624e65152ab8f530c359f0861d807ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab77937365af90bbf74a35be6b40b8eedf2785e42874d"
    );
  });

  test("an altered byte anywhere, a wrong key, a wrong nonce or a short input opens to nothing", func() {
    let key = bytes(32, 1);
    let nonce = bytes(12, 2);
    let sealed = Blob.toArray(Cipher.seal(key, nonce, Blob.fromArray(bytes(70, 3))));
    for (at in sealed.keys()) {
      let altered = Array.tabulate<Nat8>(sealed.size(), func(i) { if (i == at) { sealed[i] ^ 1 } else { sealed[i] } });
      assert (Cipher.open(key, nonce, Blob.fromArray(altered)) == null);
    };
    assert (Cipher.open(bytes(32, 9), nonce, Blob.fromArray(sealed)) == null);
    assert (Cipher.open(key, bytes(12, 9), Blob.fromArray(sealed)) == null);
    assert (Cipher.open(key, nonce, Blob.fromArray(Array.subArray<Nat8>(sealed, 0, 85))) == null);
    assert (Cipher.open(key, nonce, Blob.fromArray(Array.subArray<Nat8>(sealed, 0, 15))) == null);
    assert (Cipher.open(key, nonce, "") == null);
  });
});

suite("ContentStore format", func() {
  test("a chunk stored by v2.33.1 still reads: its key, salt and nonce derivation and its bytes", func() {
    let store = ContentStore.ContentStore(Principal.fromText("aaaaa-aa"));
    assert (store.initExternalSeed("\01\02\03\04\05\06\07\08\09\0a\0b\0c\0d\0e\0f\10\11\12\13\14\15\16\17\18\19\1a\1b\1c\1d\1e\1f\20"));
    assert (store.put("doc", "text/plain", "stored by an earlier version") == #ok);
    assert (store.put("aligned", "text/plain", "0123456789abcdef0123456789abcdef") == #ok);
    // What v2.33.1 stored for the same seed, ids and order.
    let stored = [
      ("doc", "0x0a7f83ca02796707f0c34c760fab4c13e5dadaafb3fe63eaf20bb3d77b684c2f78750b4914e633229d4ba085"),
      ("aligned", "0x76de726f74a75ed49ffbf594c72302d02896f545641cc5fc04db20fb29ad01ee9168e30301f027fdb52e4a0add716f7b"),
    ];
    let entries = store.toStable().entries;
    assert (entries.size() == 2);
    for ((id, hex) in stored.values()) {
      let ?entry = Array.find<{ id : Text; chunks : [Blob] }>(entries, func(e) { e.id == id }) else Debug.trap(id # " is not stored");
      assert (EvmUtils.bytesToHex(Blob.toArray(entry.chunks[0])) == hex);
    };
    assert (store.get("doc") == ?("stored by an earlier version" : Blob));
    assert (store.get("aligned") == ?("0123456789abcdef0123456789abcdef" : Blob));
  });
});
