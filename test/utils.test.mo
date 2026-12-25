/// Motoko unit tests for Utils module.
///
/// Base64 GOLDEN VECTORS: every base64 literal below was produced by Node v26.5.0
/// Buffer.from(...).toString('base64') / Buffer.from(..., 'base64') (built-in, no npm deps)
/// and re-verified with `node -e` against the fixture set in the codec-characterization run
/// (goldens/base64/gen.mjs + fixtures.json). They pin the cross-boundary contract with
/// lenient upstream decoders (Node, browsers, x402 facilitators) after the 2026-07 strict
/// rewrite of Utils.base64Decode: the encoder emits padded standard-alphabet RFC 4648
/// output byte-identical to Node; the decoder whole-input-rejects ([]) anything a lenient
/// decoder would strip-and-realign, closing the parser-differential (smuggling) surface.
import Utils "../src/ic402/Utils";
import Array "mo:base/Array";
import Blob "mo:base/Blob";
import Nat8 "mo:base/Nat8";
import Nat32 "mo:base/Nat32";
import Text "mo:base/Text";
import Char "mo:base/Char";
import Iter "mo:base/Iter";
import Principal "mo:base/Principal";
import { test; suite } "mo:test";

func eqBytes(a : [Nat8], b : [Nat8]) : Bool = Array.equal<Nat8>(a, b, Nat8.equal);
func utf8(t : Text) : [Nat8] = Blob.toArray(Text.encodeUtf8(t));

suite("Utils", func() {

  // ── natToBytes8 ──

  suite("natToBytes8", func() {

    test("zero produces 8 zero bytes", func() {
      let bytes = Utils.natToBytes8(0);
      assert(bytes.size() == 8);
      for (b in bytes.values()) { assert(b == 0) };
    });

    test("1 encodes correctly", func() {
      let bytes = Utils.natToBytes8(1);
      assert(bytes[7] == 1);
      assert(bytes[6] == 0);
    });

    test("255 encodes correctly", func() {
      let bytes = Utils.natToBytes8(255);
      assert(bytes[7] == 255);
      assert(bytes[6] == 0);
    });

    test("256 encodes correctly", func() {
      let bytes = Utils.natToBytes8(256);
      assert(bytes[7] == 0);
      assert(bytes[6] == 1);
    });

    test("known big-endian output for 0x0102030405060708", func() {
      // 0x0102030405060708 = 72623859790382856
      let bytes = Utils.natToBytes8(72623859790382856);
      assert(bytes[0] == 1);
      assert(bytes[1] == 2);
      assert(bytes[2] == 3);
      assert(bytes[3] == 4);
      assert(bytes[4] == 5);
      assert(bytes[5] == 6);
      assert(bytes[6] == 7);
      assert(bytes[7] == 8);
    });

    test("max Nat64 (2^64 - 1)", func() {
      let bytes = Utils.natToBytes8(18_446_744_073_709_551_615);
      for (b in bytes.values()) { assert(b == 255) };
    });
  });

  // ── toLower ──

  suite("toLower", func() {

    test("converts uppercase to lowercase", func() {
      assert(Utils.toLower("HELLO") == "hello");
    });

    test("mixed case", func() {
      assert(Utils.toLower("Hello World") == "hello world");
    });

    test("already lowercase passthrough", func() {
      assert(Utils.toLower("hello") == "hello");
    });

    test("non-ASCII passthrough", func() {
      assert(Utils.toLower("café") == "café");
    });
  });

  // ── extractJsonField ──

  suite("extractJsonField", func() {

    test("basic field extraction", func() {
      let json = "{\"name\":\"alice\",\"age\":\"30\"}";
      assert(Utils.extractJsonField(json, "name") == "alice");
      assert(Utils.extractJsonField(json, "age") == "30");
    });

    test("handles escaped quotes in value", func() {
      let json = "{\"msg\":\"hello \\\"world\\\"\"}";
      assert(Utils.extractJsonField(json, "msg") == "hello \"world\"");
    });

    test("missing field returns empty string", func() {
      let json = "{\"name\":\"alice\"}";
      assert(Utils.extractJsonField(json, "missing") == "");
    });

    test("nested objects don't confuse parser", func() {
      let json = "{\"outer\":\"value\",\"nested\":\"{inner}\"}";
      assert(Utils.extractJsonField(json, "outer") == "value");
    });

    test("M-10: unescapes \\\" \\\\ \\n \\t", func() {
      let json = "{\"data\":\"a\\\"b\\\\c\\nd\\te\"}";
      let result = Utils.extractJsonField(json, "data");
      assert(result == "a\"b\\c\nd\te");
    });

    // I10 (2.22.0). Red if keyColonEnd stops skipping whitespace between the key and the colon
    // (both readers share it).
    test("I10: whitespace before the colon is insignificant", func() {
      let json = "{\"name\" :\"alice\",\"age\"\t\r\n: 30}";
      assert(Utils.extractJsonField(json, "name") == "alice");
      assert(Utils.extractJsonNatField(json, "age") == 30);
      // A spaced key is an occurrence like any other: the first one still wins.
      assert(Utils.extractJsonField("{\"nonce\" :\"first\",\"nonce\":\"second\"}", "nonce") == "first");
    });

    // I10 (2.22.0). Python's json.dumps writes `"key": "value"`. Red if extractJsonField stops
    // skipping whitespace after the colon, or extractJsonNatField skips only spaces there again.
    test("I10: whitespace after the colon is insignificant", func() {
      let json = "{\"scheme\": \"exact\", \"network\":\n\t \"icp:1\", \"value\":\n\t\"1000\", \"validBefore\": 17}";
      assert(Utils.extractJsonField(json, "scheme") == "exact");
      assert(Utils.extractJsonField(json, "network") == "icp:1");
      assert(Utils.extractJsonNatField(json, "value") == 1000);
      assert(Utils.extractJsonNatField(json, "validBefore") == 17);
    });

    // I10 (2.22.0): tolerating whitespace loosens nothing else. Red if isJsonWs accepts more
    // than JSON's four whitespace characters (e.g. Char.isWhitespace, which takes form feed), or
    // keyColonEnd stops requiring the colon (the field name as a VALUE then matches).
    test("I10: only JSON whitespace is tolerated between key, colon and value", func() {
      assert(Utils.extractJsonField("{\"name\" x: \"a\"}", "name") == "");
      assert(Utils.extractJsonField("{\"name\"\u{0c}: \"a\"}", "name") == "");
      assert(Utils.extractJsonField("{\"name\":\u{0c}\"a\"}", "name") == "");
      assert(Utils.extractJsonNatField("{\"age\"\u{0c}: 30}", "age") == 0);
      assert(Utils.extractJsonField("{\"a\": \"nonce\" , \"b\": \"x\"}", "nonce") == "");
    });

    // 2.31.0. Red if '.', 'e' or 'E' ends the number before any digit was read: a word is no number.
    test("a value that does not start with a digit reads as 0, also when it starts with e or .", func() {
      for (v in ["\"exact\"", "\"eip155:8453\"", "\".5\"", "\"E\"", "\"abc\"", "true"].values()) {
        assert(Utils.extractJsonNatField("{\"x\":" # v # "}", "x") == 0);
      };
      assert(Utils.extractJsonNatField("{\"x\":1e3}", "x") == 2 ** 256);
    });

    // I10 (2.22.0): the rewrite keeps the old scan semantics on compact JSON. Red if the string
    // reader takes a key whose value is not a string (it skipped those before).
    test("I10: first occurrence wins, nested keys count, non-string values are skipped, as before", func() {
      assert(Utils.extractJsonField("{\"nonce\":\"first\",\"nonce\":\"second\"}", "nonce") == "first");
      assert(Utils.extractJsonNatField("{\"value\":\"abc\",\"value\":\"7\"}", "value") == 0);
      assert(Utils.extractJsonField("{\"outer\":{\"nonce\":\"inner\"},\"nonce\":\"top\"}", "nonce") == "inner");
      assert(Utils.extractJsonField("{\"nonce\":5,\"nonce\":\"s\"}", "nonce") == "s");
      assert(Utils.extractJsonField("{\"name\":\"", "name") == "");
    });
  });

  // ── Bounded numbers ──
  //
  // The payer writes these digits, and reading n of them cost time and memory with n squared:
  // about 1 GB for 50,000.

  suite("bounded numbers", func() {
    func nines(n : Nat) : Text { Text.fromIter(Array.tabulate<Char>(n, func(_) = '9').values()) };
    let UINT256_MAX = "115792089237316195423570985008687907853269984665640564039457584007913129639935";

    // Red if the digits are read without a bound (the value is then larger), or if reading stops
    // early and returns what it has (smaller, and it could pass for a price).
    test("extractJsonNatField: a number past uint256 reads as exactly 2^256, never as a smaller one", func() {
      func v(digits : Text) : Nat { Utils.extractJsonNatField("{\"value\":\"" # digits # "\"}", "value") };
      assert v(UINT256_MAX) == 2 ** 256 - 1; // the largest real value still reads exactly
      assert v(nines(78)) == 2 ** 256;
      assert v(nines(79)) == 2 ** 256;
      assert v(nines(10_000)) == 2 ** 256;
      assert v(UINT256_MAX # "0") == 2 ** 256;
      assert v("000" # UINT256_MAX) == 2 ** 256 - 1; // leading zeros are not size
      assert Utils.extractJsonNatField("{\"value\":" # nines(10_000) # "}", "value") == 2 ** 256;
    });

    // Red if a fraction or exponent ends the number: these read as 1.
    test("extractJsonNatField: 1e+21 and 1.5 do not read as 1", func() {
      for (n in ["1e+21", "1E21", "1.5", "\"1e21\""].values()) {
        assert Utils.extractJsonNatField("{\"amount\":" # n # "}", "amount") == 2 ** 256;
      };
    });

    // Red if the length check goes (a number, not null) or cuts the digits instead.
    test("extractChainId: at most 20 digits", func() {
      assert Utils.extractChainId("eip155:8453") == ?8453;
      assert Utils.extractChainId("eip155:" # nines(20)) == ?99_999_999_999_999_999_999;
      assert Utils.extractChainId("eip155:" # nines(21)) == null;
      assert Utils.extractChainId("eip155:" # nines(10_000)) == null;
    });
  });

  // ── jsonObjectMember ──

  suite("jsonObjectMember", func() {
    func get(json : Text) : ?Text { Utils.jsonObjectMember(json, "k") };

    test("returns the member's own text, with strings and nesting inside it intact", func() {
      assert get("{\"k\":{}}") == ?"{}";
      assert get(" { \"a\" : [1, {\"b\":2}], \"k\" :\n{ \"x\":\"}\\\"{\", \"y\":[{}] } , \"z\":null } ")
        == ?"{ \"x\":\"}\\\"{\", \"y\":[{}] }";
    });

    test("only a member of the object itself counts", func() {
      assert get("{\"a\":{\"k\":{\"x\":1}}}") == null; // nested
      assert get("{\"a\":{\"k\":{\"x\":1}},\"k\":{\"x\":2}}") == ?"{\"x\":2}";
      assert get("{\"a\":[{\"k\":{\"x\":1}}]}") == null; // in an array
      assert get("{\"a\":\"k\",\"b\":{}}") == null; // as a value
      assert get("{\"a\":\"\\\"k\\\":{}\"}") == null; // inside a string
      assert get("[{\"k\":{}}]") == null; // not an object at all
    });

    test("null when repeated, when a key is escaped, when not an object, and for incomplete text", func() {
      assert get("{\"k\":{},\"k\":{}}") == null;
      assert get("{\"k\":{},\"\\u006b\":{}}") == null;
      assert get("{\"k\":\"{}\"}") == null;
      assert get("{\"k\":[{}]}") == null;
      assert get("{\"k\":{}") == null;
      assert get("{\"k\":{\"x\":\"") == null;
      assert get("{\"k\":{}} {}") == null;
      assert get("{\"k\":") == null;
      assert get("") == null;
    });
  });

  // ── escapeJsonString ──

  suite("escapeJsonString", func() {

    test("escapes double quote", func() {
      assert(Utils.escapeJsonString("say \"hi\"") == "say \\\"hi\\\"");
    });

    test("escapes backslash", func() {
      assert(Utils.escapeJsonString("a\\b") == "a\\\\b");
    });

    test("escapes newline", func() {
      assert(Utils.escapeJsonString("line1\nline2") == "line1\\nline2");
    });

    test("escapes tab", func() {
      assert(Utils.escapeJsonString("col1\tcol2") == "col1\\tcol2");
    });

    test("escapes carriage return", func() {
      assert(Utils.escapeJsonString("a\rb") == "a\\rb");
    });

    test("clean string passthrough", func() {
      assert(Utils.escapeJsonString("hello world") == "hello world");
    });

    // I10 (2.22.0). JSON forbids raw U+0000-U+001F in a string. Red if the `n < 32` branch is
    // dropped (the controls pass through raw) or narrowed.
    test("I10: escapes every other control character as u00XX", func() {
      assert(Utils.escapeJsonString("\u{0}") == "\\u0000");
      assert(Utils.escapeJsonString("\u{1}") == "\\u0001");
      assert(Utils.escapeJsonString("\u{8}") == "\\u0008");
      assert(Utils.escapeJsonString("\u{c}") == "\\u000c");
      assert(Utils.escapeJsonString("\u{1b}") == "\\u001b");
      assert(Utils.escapeJsonString("\u{1f}") == "\\u001f");
      assert(Utils.escapeJsonString("a\u{0}b\nc") == "a\\u0000b\\nc");
      // Space and DEL are not control characters JSON forbids.
      assert(Utils.escapeJsonString(" \u{7f}") == " \u{7f}");
    });
  });

  // ── base64 ──

  /// RFC 4648 section-10 test vectors, both directions.
  /// Encoder golden = Node v26.5.0 Buffer.from(s,'utf8').toString('base64') — padded,
  /// standard alphabet. Decoder must accept BOTH the padded and the unpadded form of
  /// each vector (unpadded acceptance is part of the strict-decoder contract: the final
  /// 2-/3-char group decodes without synthesized '=').
  suite("base64 RFC 4648 vectors", func() {

    test("encode: section-10 vectors, padded standard-alphabet output", func() {
      assert(Utils.base64Encode(utf8("")) == "");
      assert(Utils.base64Encode(utf8("f")) == "Zg==");
      assert(Utils.base64Encode(utf8("fo")) == "Zm8=");
      assert(Utils.base64Encode(utf8("foo")) == "Zm9v");
      assert(Utils.base64Encode(utf8("foob")) == "Zm9vYg==");
      assert(Utils.base64Encode(utf8("fooba")) == "Zm9vYmE=");
      assert(Utils.base64Encode(utf8("foobar")) == "Zm9vYmFy");
    });

    test("decode: padded forms recover the exact UTF-8 bytes", func() {
      assert(eqBytes(Utils.base64Decode(""), utf8("")));
      assert(eqBytes(Utils.base64Decode("Zg=="), utf8("f")));
      assert(eqBytes(Utils.base64Decode("Zm8="), utf8("fo")));
      assert(eqBytes(Utils.base64Decode("Zm9v"), utf8("foo")));
      assert(eqBytes(Utils.base64Decode("Zm9vYg=="), utf8("foob")));
      assert(eqBytes(Utils.base64Decode("Zm9vYmE="), utf8("fooba")));
      assert(eqBytes(Utils.base64Decode("Zm9vYmFy"), utf8("foobar")));
    });

    test("decode: unpadded forms are accepted and decode identically", func() {
      assert(eqBytes(Utils.base64Decode("Zg"), utf8("f")));
      assert(eqBytes(Utils.base64Decode("Zm8"), utf8("fo")));
      assert(eqBytes(Utils.base64Decode("Zm9v"), utf8("foo")));
      assert(eqBytes(Utils.base64Decode("Zm9vYg"), utf8("foob")));
      assert(eqBytes(Utils.base64Decode("Zm9vYmE"), utf8("fooba")));
      assert(eqBytes(Utils.base64Decode("Zm9vYmFy"), utf8("foobar")));
    });
  });

  /// Binary edge payloads. Goldens = Node v26.5.0 Buffer.from(bytes).toString('base64'):
  /// 3x0x00 -> "AAAA", 5x0xFF -> "//////8=" (exercises '/' = 63 and single '='), and the
  /// full 0x00..0xFF 256-byte sweep (every alphabet char + '==' padding). All three
  /// re-verified with `node -e` on 2026-07-10 before pinning.
  suite("base64 binary edges (Node-derived)", func() {

    // 256-byte 0x00..0xFF sweep, base64 per Node Buffer (344 chars incl. '==').
    let SEQ_00_FF_B64 =
      "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ1Njc4OTo7PD0+P0BBQkNERUZHSElKS0xNTk9QUVJTVFVWV1hZWltcXV5fYGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn+AgYKDhIWGh4iJiouMjY6PkJGSk5SVlpeYmZqbnJ2en6ChoqOkpaanqKmqq6ytrq+wsbKztLW2t7i5uru8vb6/" #
      "wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t/g4eLj5OXm5+jp6uvs7e7v8PHy8/T19vf4+fr7/P3+/w==";

    test("3x0x00 encodes to AAAA and round-trips", func() {
      let bytes : [Nat8] = [0, 0, 0];
      assert(Utils.base64Encode(bytes) == "AAAA");
      assert(eqBytes(Utils.base64Decode("AAAA"), bytes));
    });

    test("5x0xFF encodes to //////8= and round-trips", func() {
      let bytes : [Nat8] = [255, 255, 255, 255, 255];
      assert(Utils.base64Encode(bytes) == "//////8=");
      assert(eqBytes(Utils.base64Decode("//////8="), bytes));
    });

    test("0x00..0xFF sweep matches Node byte-for-byte and round-trips", func() {
      let bytes = Array.tabulate<Nat8>(256, func(i : Nat) : Nat8 { Nat8.fromNat(i) });
      assert(Utils.base64Encode(bytes) == SEQ_00_FF_B64);
      assert(eqBytes(Utils.base64Decode(SEQ_00_FF_B64), bytes));
    });
  });

  /// Real use case: a representative x402 v2 payment header. The JSON mirrors the compact
  /// layout the canister itself builds (EvmSigner) and the client's btoa(JSON.stringify(...)).
  /// Golden = Node v26.5.0 Buffer.from(json,'utf8').toString('base64'), re-verified with
  /// `node -e` on 2026-07-10 (671-byte JSON -> 896-char base64). Pins that the canister's
  /// header encoding is byte-identical to what lenient upstream tooling produces/expects.
  suite("base64 x402 header payload", func() {

    let X402_JSON =
      "{\"x402Version\":2,\"accepted\":{\"scheme\":\"exact\",\"network\":\"eip155:84532\",\"amount\":\"1000\"," #
      "\"asset\":\"0x036CbD53842c5426634e7929541eC2318f3dCF7e\"," #
      "\"payTo\":\"0x1111111111111111111111111111111111111111\",\"maxTimeoutSeconds\":300," #
      "\"extra\":{\"name\":\"USDC\",\"version\":\"2\"}},\"payload\":{" #
      "\"signature\":\"0xdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef1b\"," #
      "\"authorization\":{\"from\":\"0x2222222222222222222222222222222222222222\"," #
      "\"to\":\"0x1111111111111111111111111111111111111111\",\"value\":\"1000\",\"validAfter\":\"0\"," #
      "\"validBefore\":\"1893456000\"," #
      "\"nonce\":\"0x00000000000000000000000000000000000000000000000000000017a3c1f000\"}}}";

    let X402_B64 =
      "eyJ4NDAyVmVyc2lvbiI6MiwiYWNjZXB0ZWQiOnsic2NoZW1lIjoiZXhhY3QiLCJuZXR3b3JrIjoiZWlwMTU1Ojg0NTMyIiwiYW1vdW50IjoiMTAwMCIsImFzc2V0IjoiMHgwMzZDYkQ1Mzg0MmM1NDI2NjM0ZTc5Mjk1NDFlQzIzMThmM2RDRjdlIiwicGF5VG8iOiIweDExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTEiLCJtYXhUaW1lb3V0U2Vjb25kcyI6MzAwLCJleHRyYSI6eyJuYW1lIjoiVVNEQyIsInZlcnNpb24iOiIyIn19LCJwYXlsb2FkIjp7InNpZ25hdHVyZSI6IjB4ZGVhZGJlZWZkZWFkYmVlZmRlYWRiZWVmZGVhZGJlZWZkZWFkYmVlZmRlYWRiZWVmZGVhZGJlZWZkZWFkYmVlZmRlYWRiZWVmZGVhZGJlZWZkZWFkYmVlZmRlYWRiZWVmZGVhZGJlZWZkZWFkYmVlZmRlYWRiZWVmZGVhZGJlZWYxYiIs" #
      "ImF1dGhvcml6YXRpb24iOnsiZnJvbSI6IjB4MjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMiIsInRvIjoiMHgxMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExIiwidmFsdWUiOiIxMDAwIiwidmFsaWRBZnRlciI6IjAiLCJ2YWxpZEJlZm9yZSI6IjE4OTM0NTYwMDAiLCJub25jZSI6IjB4MDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMTdhM2MxZjAwMCJ9fX0=";

    test("encode of the UTF-8 JSON equals Node's base64", func() {
      assert(Utils.base64Encode(utf8(X402_JSON)) == X402_B64);
    });

    test("decode round-trips to the exact JSON bytes", func() {
      assert(eqBytes(Utils.base64Decode(X402_B64), utf8(X402_JSON)));
    });
  });

  /// Strict-reject semantics of the 2026-07 rewritten decoder. Each case pins the
  /// parser-differential fix: where a lenient decoder (Node v26.5.0 Buffer 'base64',
  /// browsers, x402 facilitators) strips stray bytes and RE-ALIGNS the bit stream —
  /// so the same header could decode to different bytes upstream vs here — the strict
  /// decoder whole-input-rejects with []. Callers treat [] as invalid-header (fail-closed).
  suite("base64 strict-reject semantics", func() {

    test("invalid char anywhere rejects the whole input", func() {
      // "ab!cd": '!' is outside both alphabets. Node STRIPS it and decodes "abcd"
      // -> [0x69,0xb7,0x1d]; the old ic402 decoder truncated to [0x69]. Strict: [].
      assert(eqBytes(Utils.base64Decode("ab!cd"), []));
    });

    test("unpadded 2-char group is accepted", func() {
      // "QQ": unpadded final group. Node implies padding -> [0x41]; old ic402 dropped
      // the trailing chars entirely (-> []). Strict decoder now matches Node: [0x41].
      assert(eqBytes(Utils.base64Decode("QQ"), [0x41]));
    });

    test("padded 2-char group decodes identically", func() {
      // "QQ==": canonical padded form of the same byte. Both Node and ic402 -> [0x41].
      assert(eqBytes(Utils.base64Decode("QQ=="), [0x41]));
    });

    test("length % 4 == 1 after padding-strip rejects", func() {
      // "QQQQQ": a lone trailing char can never carry a whole byte (6 bits). Node
      // silently DROPS the orphan and returns 3 bytes [0x41,0x04,0x10]; strict: [].
      assert(eqBytes(Utils.base64Decode("QQQQQ"), []));
    });

    test("embedded space rejects", func() {
      // "Zm9v YmFy": Node strips whitespace and decodes "foobar"; the old ic402
      // decoder early-returned "foo". Whitespace is NOT part of the alphabet: [].
      assert(eqBytes(Utils.base64Decode("Zm9v YmFy"), []));
    });

    test("embedded newline rejects", func() {
      // "Zm9v\nYmFy": same as space — Node (and MIME-style decoders) strip \n and
      // decode "foobar"; strict decoder rejects the whole input: [].
      assert(eqBytes(Utils.base64Decode("Zm9v\nYmFy"), []));
    });

    test("base64url '-'/'_' accepted as 62/63, identical to '+'/'/'", func() {
      // "-_-_" vs "+/+/": Node's 'base64' decoder accepts BOTH alphabets and maps
      // '-'->62 / '_'->63; the old ic402 decoder rejected base64url (-> [] / truncation).
      // Strict decoder accepts both, byte-identically: [0xfb,0xff,0xbf].
      let urlSafe = Utils.base64Decode("-_-_");
      let standard = Utils.base64Decode("+/+/");
      assert(eqBytes(urlSafe, standard));
      assert(eqBytes(urlSafe, [0xfb, 0xff, 0xbf]));
    });

    test("three padding chars reject", func() {
      // "Q===": at most two trailing '=' are padding; the third lands mid-input and
      // '=' is not an alphabet char. Node returns [] here too (0 usable bytes). Strict: [].
      assert(eqBytes(Utils.base64Decode("Q==="), []));
    });

    test("lone '=' rejects", func() {
      // "=": padding with no data. After stripping, dataLen == 0 -> no bytes: [].
      assert(eqBytes(Utils.base64Decode("="), []));
    });

    test("empty input decodes to empty", func() {
      // "": vacuous input -> []. (Same as Node: zero bytes.)
      assert(eqBytes(Utils.base64Decode(""), []));
    });

    test("interior padding rejects", func() {
      // "QQ=Q": '=' is only valid as 1-2 TRAILING chars. Node tolerates it (decodes
      // [0x41], treating '=' as a terminator); interior '=' here is a malformed header
      // and the classic realignment vector, so strict decoder rejects: [].
      assert(eqBytes(Utils.base64Decode("QQ=Q"), []));
    });

    test("own padded encoder output always round-trips (len % 3 = 0, 1, 2)", func() {
      // The canister only ever emits padded standard-alphabet base64, so
      // base64Decode(base64Encode(bytes)) == bytes must hold for every tail shape.
      for (len in [24, 25, 26].values()) {
        let bytes = Array.tabulate<Nat8>(len, func(i : Nat) : Nat8 { Nat8.fromNat((i * 37 + 11) % 256) });
        assert(eqBytes(Utils.base64Decode(Utils.base64Encode(bytes)), bytes));
      };
    });
  });

  // ── ICRC-1 account textual encoding ──
  //
  // GOLDEN VECTORS: every expected string below was produced by an INDEPENDENT implementation
  // (Python zlib.crc32 + base64.b32encode — see the 2.12.0 review notes), which was itself
  // validated two ways before being trusted as the oracle: (1) the ygnfq-… vector was confirmed
  // on ICP MAINNET by a real transfer — a wallet parsed the string and icrc1_balance_of on
  // (owner, subaccount) returned the exact amount, with the equivalent legacy 64-hex account-id
  // resolving to the same account; (2) the k2t6j-…-6cc627i.1 vector is the ICRC-1 spec's own
  // published example. These pin the payTo/recipient wire value: a payer/tooling on the other
  // side of the 402 resolves this string with the STANDARD decoder, so our encoder drifting
  // from the standard misdirects reconciliation even though no ic402 fund movement uses it.

  suite("crc32", func() {
    test("canonical check value: crc32(\"123456789\") = 0xCBF43926", func() {
      assert(Utils.crc32(utf8("123456789")) == 0xCBF43926);
    });
    test("empty input = 0", func() {
      assert(Utils.crc32([]) == 0);
    });
  });

  suite("icrc1AccountText", func() {
    func p(t : Text) : Principal = Principal.fromText(t);
    func sub(hex : Text) : ?Blob {
      // minimal test-local hex decoder (even-length lowercase hex only)
      let chars = Iter.toArray(hex.chars());
      let out = Array.tabulate<Nat8>(chars.size() / 2, func(i : Nat) : Nat8 {
        func nib(c : Char) : Nat8 {
          let n = Char.toNat32(c);
          if (n >= 48 and n <= 57) { Nat8.fromNat(Nat32.toNat(n - 48)) }
          else { Nat8.fromNat(Nat32.toNat(n - 87)) }; // a-f
        };
        nib(chars[i * 2]) * 16 + nib(chars[i * 2 + 1]);
      });
      ?Blob.fromArray(out);
    };

    test("null subaccount is BYTE-IDENTICAL to Principal.toText (the compat guarantee)", func() {
      let owner = p("xevnm-gaaaa-aaaar-qafnq-cai");
      assert(Utils.icrc1AccountText(owner, null) == Principal.toText(owner));
      assert(Utils.icrc1AccountText(p("aaaaa-aa"), null) == "aaaaa-aa");
    });

    test("all-zero subaccount collapses to the bare principal (ICRC-1 default account)", func() {
      assert(
        Utils.icrc1AccountText(p("aaaaa-aa"), sub("0000000000000000000000000000000000000000000000000000000000000000"))
        == "aaaaa-aa"
      );
    });

    test("MAINNET-CONFIRMED vector: subaccount with a leading zero nibble", func() {
      assert(
        Utils.icrc1AccountText(p("ygnfq-3aaaa-aaaaj-qsdha-cai"), sub("01de7d91c348c22b3f2b202bdda82ce1b91cabe83f7e981d052d158df5020000"))
        == "ygnfq-3aaaa-aaaaj-qsdha-cai-cxlntxq.1de7d91c348c22b3f2b202bdda82ce1b91cabe83f7e981d052d158df5020000"
      );
    });

    test("ICRC-1 spec's own example: subaccount …01 compresses to \".1\"", func() {
      assert(
        Utils.icrc1AccountText(p("k2t6j-2nvnp-4zjm3-25dtz-6xhaa-c7boj-5gayf-oj3xs-i43lp-teztq-6ae"), sub("0000000000000000000000000000000000000000000000000000000000000001"))
        == "k2t6j-2nvnp-4zjm3-25dtz-6xhaa-c7boj-5gayf-oj3xs-i43lp-teztq-6ae-6cc627i.1"
      );
    });

    test("no-leading-zero and all-0xff subaccounts render in full", func() {
      assert(
        Utils.icrc1AccountText(p("k2t6j-2nvnp-4zjm3-25dtz-6xhaa-c7boj-5gayf-oj3xs-i43lp-teztq-6ae"), sub("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"))
        == "k2t6j-2nvnp-4zjm3-25dtz-6xhaa-c7boj-5gayf-oj3xs-i43lp-teztq-6ae-dfxgiyy.102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
      );
      assert(
        Utils.icrc1AccountText(p("2vxsx-fae"), sub("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"))
        == "2vxsx-fae-i7iipzy.ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
      );
    });

    test("ledger-config realism: ckUSDC principal + treasury-style subaccount", func() {
      assert(
        Utils.icrc1AccountText(p("xevnm-gaaaa-aaaar-qafnq-cai"), sub("7700000000000000000000000000000000000000000000000000000000000000"))
        == "xevnm-gaaaa-aaaar-qafnq-cai-awsphwi.7700000000000000000000000000000000000000000000000000000000000000"
      );
    });

    test("short subaccount blob is left-padded to 32 bytes for encoding", func() {
      // A 1-byte blob 0x01 reads as the 32-byte subaccount …01 — same account text as the spec
      // example above modulo owner. Such configs are already ledger-invalid for transfers
      // (ICRC-1 fixes subaccounts at exactly 32 bytes); this only pins the display behaviour.
      assert(Utils.icrc1AccountText(p("2vxsx-fae"), sub("01")) == "2vxsx-fae-22yutvy.1");
    });
  });
});

// 2.22.0: session close and reconcile no longer fall back to tokens[0] for an unknown token, so a
// session opened with a configured SYMBOL must still resolve to its own ledger.
suite("Utils.findLedger", func() {
  let usdc = { ledger = Principal.fromText("xevnm-gaaaa-aaaar-qafnq-cai"); symbol = "ckUSDC"; decimals = 6 : Nat8 };
  let icp = { ledger = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai"); symbol = "ICP"; decimals = 8 : Nat8 };
  let tokens = [usdc, icp];
  func ledgerOf(id : Text) : ?Text {
    switch (Utils.findLedger(tokens, id)) { case (?t) { ?Principal.toText(t.ledger) }; case (null) { null } };
  };

  test("the ledger principal text resolves to that ledger", func() {
    assert(ledgerOf("ryjl3-tyaaa-aaaaa-aaaba-cai") == ?"ryjl3-tyaaa-aaaaa-aaaba-cai");
  });

  test("an exact configured symbol resolves to ITS ledger, not tokens[0]", func() {
    // Mutation: drop the symbol match — "ICP" no longer resolves, and a session opened with it
    // could never close.
    assert(ledgerOf("ICP") == ?"ryjl3-tyaaa-aaaaa-aaaba-cai");
  });

  test("an icp:* network still resolves to tokens[0]; anything else resolves to nothing", func() {
    assert(ledgerOf("icp:1") == ?"xevnm-gaaaa-aaaar-qafnq-cai");
    assert(ledgerOf("ckusdc") == null); // symbols match exactly
    assert(ledgerOf("unknown") == null);
  });
});

suite("retryDelaySeconds (2.34.0)", func() {
  test("at once, then 5 seconds, doubling, never more than an hour", func() {
    // Mutation: no cap (after a few days the next try is months away), or no wait at all.
    let waits = Array.map<Nat, Nat>([0, 1, 2, 3, 10, 11, 1_000], Utils.retryDelaySeconds);
    assert waits == [0, 5, 10, 20, 2_560, 3_600, 3_600];
  });
});
