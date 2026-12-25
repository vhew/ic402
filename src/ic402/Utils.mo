/// ic402 — Shared internal utilities (not exported via lib.mo).
import Types "Types";
import Nat "mo:base/Nat";
import Int "mo:base/Int";
import Nat8 "mo:base/Nat8";
import Nat32 "mo:base/Nat32";
import Array "mo:base/Array";
import Buffer "mo:base/Buffer";
import Text "mo:base/Text";
import Char "mo:base/Char";
import Iter "mo:base/Iter";
import Error "mo:base/Error";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";

module {

  /// Saturating Nat subtraction: `a - b`, clamped to 0 — NEVER underflow-traps. Computed in Int so
  /// the subtraction itself can't trap; this replaces the `if (a > b) { a - b } else { 0 }` idiom
  /// and silences M0155 at the call site. Use ONLY where clamp-to-0 is the intended semantic (fees,
  /// refunds, remainders) — NOT for array bounds, where a trap on a broken precondition is correct.
  public func satSub(a : Nat, b : Nat) : Nat {
    let diff : Int = (a : Int) - (b : Int);
    if (diff > 0) { Int.abs(diff) } else { 0 };
  };

  /// Seconds to wait before attempt `n` of an install step whose management call failed: at once,
  /// then 5, 10, 20 ... and never more than an hour apart. It is tried until it works, because until
  /// then something the canister was set up for is off; it costs nothing once it has.
  public func retryDelaySeconds(attempt : Nat) : Nat {
    if (attempt == 0) { 0 } else if (attempt > 10) { 3_600 } else { Nat.min(5 * 2 ** (attempt - 1 : Nat), 3_600) };
  };

  /// Encode a Nat as a big-endian 8-byte array.
  /// WARNING: truncates to the low 64 bits. Use ONLY for genuine 64-bit counters
  /// (nonce counter, chunk index). Do NOT use for secret material — see M-1/M-8.
  public func natToBytes8(n : Nat) : [Nat8] {
    var value = n;
    let bytes = Array.init<Nat8>(8, 0);
    var i = 7 : Nat;
    while (i > 0) {
      bytes[i] := Nat8.fromNat(value % 256);
      value := value / 256;
      i -= 1;
    };
    bytes[0] := Nat8.fromNat(value % 256);
    Array.freeze(bytes);
  };

  /// M-1/M-8: Encode a Nat as its FULL minimal big-endian byte representation
  /// (no truncation). Used for secret/seed material that must preserve all
  /// entropy. Returns a single zero byte for n == 0.
  public func natToBytesBE(n : Nat) : [Nat8] {
    if (n == 0) return [0 : Nat8];
    var byteCount : Nat = 0;
    var v = n;
    while (v > 0) { byteCount += 1; v := v / 256 };
    let buf = Array.init<Nat8>(byteCount, 0 : Nat8);
    v := n;
    var i = byteCount;
    while (i > 0) {
      i -= 1;
      buf[i] := Nat8.fromNat(v % 256);
      v := v / 256;
    };
    Array.freeze(buf);
  };

  /// Convert ASCII upper-case letters to lower-case.
  public func toLower(t : Text) : Text {
    Text.map(t, func(c : Char) : Char {
      if (c >= 'A' and c <= 'Z') {
        Char.fromNat32(Char.toNat32(c) + 32);
      } else { c };
    });
  };

  /// Escape special characters for embedding in a JSON string value.
  /// Prevents JSON injection when user-controlled data is interpolated into JSON.
  /// `"` `\` and every control character U+0000–U+001F are escaped (RFC 8259 §7 forbids the
  /// controls raw): \n \r \t keep their short forms, the others become \u00XX (lowercase hex).
  public func escapeJsonString(s : Text) : Text {
    var result = "";
    for (c in s.chars()) {
      let n = Char.toNat32(c);
      if (n == 34) { // double quote
        result #= "\\\"";
      } else if (n == 92) { // backslash
        result #= "\\\\";
      } else if (n == 10) { // newline
        result #= "\\n";
      } else if (n == 13) { // carriage return
        result #= "\\r";
      } else if (n == 9) { // tab
        result #= "\\t";
      } else if (n < 32) { // any other control character
        result #= "\\u00" # hexNoPrefix([Nat8.fromNat(Nat32.toNat(n))]);
      } else {
        result #= Char.toText(c);
      };
    };
    result;
  };

  // JSON's insignificant whitespace (RFC 8259 §2): space, tab, line feed, carriage return.
  func isJsonWs(c : Char) : Bool { c == ' ' or c == '\t' or c == '\n' or c == '\r' };

  func skipJsonWs(chars : [Char], from : Nat) : Nat {
    var p = from;
    while (p < chars.size() and isJsonWs(chars[p])) { p += 1 };
    p;
  };

  // If `key` (the field name WITH its quotes) starts at chars[i] and is followed by `:` —
  // optionally with JSON whitespace before the colon — the index just past the colon; else null.
  // Only whitespace is tolerated: any other character between the key and the colon is no match.
  func keyColonEnd(chars : [Char], key : [Char], i : Nat) : ?Nat {
    if (i + key.size() > chars.size()) return null;
    var j = 0;
    while (j < key.size()) {
      if (chars[i + j] != key[j]) return null;
      j += 1;
    };
    let p = skipJsonWs(chars, i + key.size());
    if (p < chars.size() and chars[p] == ':') { ?(p + 1) } else { null };
  };

  /// Extract a JSON string field value by key.
  /// Handles escaped quotes inside values.
  ///
  /// A flat scan, not a JSON parser: the FIRST `"field"` followed by `:` and a string value wins,
  /// at any nesting depth. JSON whitespace may surround the colon (`"field" : "v"`; Python's
  /// json.dumps writes `"field": "v"`); any other character there is no match.
  public func extractJsonField(json : Text, field : Text) : Text {
    let chars = Iter.toArray(json.chars());
    let key = Iter.toArray(("\"" # field # "\"").chars());
    let len = chars.size();

    var i = 0;
    while (i < len) {
      // The value's opening quote, after the colon and any whitespace. As with the old
      // `"field":"` needle, it must not be the last character.
      let quote = switch (keyColonEnd(chars, key, i)) {
        case (?afterColon) { skipJsonWs(chars, afterColon) };
        case (null) { len };
      };
      if (quote + 1 < len and chars[quote] == '\"') {
        let start = quote + 1;
        var end = start;
        // Handle escaped quotes: skip \" sequences
        while (end < len and chars[end] != '\"') {
          if (chars[end] == '\\' and end + 1 < len) {
            end += 2; // skip escaped character
          } else {
            end += 1;
          };
        };
        // M-10: Unescape JSON escape sequences in output
        var result = "";
        var k = start;
        while (k < end) {
          if (Char.toNat32(chars[k]) == 92 and k + 1 < end) { // backslash
            let nextN = Char.toNat32(chars[k + 1]);
            if (nextN == 34) { result #= "\""; k += 2; }       // \"
            else if (nextN == 92) { result #= "\\"; k += 2; }  // \\
            else if (nextN == 110) { result #= "\n"; k += 2; } // \n
            else if (nextN == 116) { result #= "\t"; k += 2; } // \t
            else { result #= Char.toText(chars[k]); k += 1; };
          } else {
            result #= Char.toText(chars[k]);
            k += 1;
          };
        };
        return result;
      };
      i += 1;
    };
    "";
  };

  /// Extract a JSON numeric field value by key (unquoted number).
  /// Handles both "field":123 and "field":"123" (quoted number string).
  /// The FIRST `"field"` followed by `:` wins (0 if its value has no leading digits); JSON
  /// whitespace may surround the colon, as in extractJsonField.
  /// A value past uint256 reads as exactly 2^256, which no uint256 check accepts: reading more
  /// digits costs time and memory with the square of their number. So does a fraction or an
  /// exponent (JavaScript prints 10^21 as `1e+21`): it must not read as the digits before it.
  public func extractJsonNatField(json : Text, field : Text) : Nat {
    let chars = Iter.toArray(json.chars());
    let key = Iter.toArray(("\"" # field # "\"").chars());
    let len = chars.size();

    var i = 0;
    while (i < len) {
      switch (keyColonEnd(chars, key, i)) {
        // As with the old `"field":` needle, the colon must not be the last character.
        case (?start) {
          if (start < len) {
            // Skip whitespace and opening quote if present
            var pos = start;
            while (pos < len and (isJsonWs(chars[pos]) or chars[pos] == '\"')) { pos += 1 };
            // Parse digits
            let outOfRange : Nat = 2 ** 256;
            let first = pos;
            var result : Nat = 0;
            while (pos < len) {
              let c = chars[pos];
              let d = Nat32.toNat(Char.toNat32(c));
              if (d >= 48 and d <= 57) {
                result := result * 10 + (d - 48);
                if (result >= outOfRange) { return outOfRange };
                pos += 1;
              } else if (pos > first and (c == '.' or c == 'e' or c == 'E')) { return outOfRange } else { return result };
            };
            return result;
          };
        };
        case (null) {};
      };
      i += 1;
    };
    0;
  };

  /// The raw text of member `key` of the JSON object `json`, when that member is itself an object.
  /// For text in which one part is written by someone else: unlike extractJsonField, only a member
  /// of `json` itself counts, never a key nested inside another member's value. Null when `json` is
  /// not one complete object, when the member is missing, repeated or not an object, or when any
  /// key of `json` is written with an escape (`\u0070` for `p` could hide a repeated key).
  public func jsonObjectMember(json : Text, key : Text) : ?Text {
    let chars = Iter.toArray(json.chars());
    let len = chars.size();
    var i = skipJsonWs(chars, 0);
    if (i >= len or chars[i] != '{') return null;
    let quotedKey = Iter.toArray(("\"" # key # "\"").chars());
    var depth : Nat = 0;
    var start : ?Nat = null; // where the member's `{` is
    var end : Nat = 0; // just past its `}`
    while (i < len) {
      let c = chars[i];
      if (c == '\"') {
        // A string: skip it whole, so its content is never read as structure.
        let open = i;
        var escaped = false;
        i += 1;
        while (i < len and chars[i] != '\"') {
          if (chars[i] == '\\') { escaped := true; i += 1 };
          i += 1;
        };
        let afterString = skipJsonWs(chars, i + 1);
        if (depth == 1 and afterString < len and chars[afterString] == ':') {
          if (escaped) return null;
          switch (keyColonEnd(chars, quotedKey, open)) {
            case (?afterColon) {
              let v = skipJsonWs(chars, afterColon);
              if (start != null or v >= len or chars[v] != '{') return null;
              start := ?v;
            };
            case (null) {};
          };
        };
      } else if (c == '{' or c == '[') { depth += 1 } else if (c == '}' or c == ']') {
        depth -= 1; // never below 0: the scan starts at a `{` and stops at depth 0
        if (depth == 1 and start != null and end == 0) { end := i + 1 };
        if (depth == 0) {
          if (skipJsonWs(chars, i + 1) < len) return null;
          let ?from = start else return null;
          return ?Text.fromIter(Array.subArray(chars, from, end - from : Nat).values());
        };
      };
      i += 1;
    };
    null;
  };

  // ── Base64 ──

  let base64Chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

  func base64CharValue(c : Char) : Nat8 {
    let n = Char.toNat32(c);
    if (n >= 65 and n <= 90) { Nat8.fromNat(Nat32.toNat(n - 65)) }       // A-Z
    else if (n >= 97 and n <= 122) { Nat8.fromNat(Nat32.toNat(n - 71)) }  // a-z
    else if (n >= 48 and n <= 57) { Nat8.fromNat(Nat32.toNat(n + 4)) }    // 0-9
    else if (n == 43 or n == 45) { 62 : Nat8 }  // + (standard) or - (base64url)
    else if (n == 47 or n == 95) { 63 : Nat8 }  // / (standard) or _ (base64url)
    else { 255 : Nat8 };             // padding or invalid
  };

  /// Decode a base64-encoded string to bytes — STRICT: any character outside the
  /// standard/URL-safe alphabets (including whitespace), or a misplaced '=', rejects
  /// the WHOLE input (returns []). Unpadded input is accepted (the final 2-/3-char
  /// group decodes); a dangling single char (length % 4 == 1 after padding) is invalid.
  ///
  /// Strictness is deliberate: the previous decoder skipped/truncated around stray
  /// bytes on fixed 4-char windows, so the same header could decode to DIFFERENT bytes
  /// here than in lenient upstream decoders (Node/browsers strip-and-realign) — the
  /// classic parser-differential surface. Reject-all removes it; callers already treat
  /// [] as "invalid header" (fail-closed).
  public func base64Decode(encoded : Text) : [Nat8] {
    let chars = Iter.toArray(encoded.chars());
    // Strip at most two trailing '=' padding chars; any other '=' is rejected below.
    var dataLen = chars.size();
    if (dataLen > 0 and chars[dataLen - 1] == '=') { dataLen -= 1 };
    if (dataLen > 0 and chars[dataLen - 1] == '=') { dataLen -= 1 };
    if (dataLen % 4 == 1) { return [] }; // no byte count yields a lone trailing char
    let buf = Buffer.Buffer<Nat8>(dataLen * 3 / 4);
    var i = 0;
    var acc : Nat = 0; // bit accumulator
    var bits : Nat = 0; // bits currently held in acc
    while (i < dataLen) {
      let v = base64CharValue(chars[i]);
      if (v == 255) { return [] };
      acc := acc * 64 + Nat8.toNat(v);
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        buf.add(Nat8.fromNat((acc / (2 ** bits)) % 256));
        acc := acc % (2 ** bits);
      };
      i += 1;
    };
    Buffer.toArray(buf);
  };

  /// Encode bytes as base64.
  public func base64Encode(data : [Nat8]) : Text {
    let b64 = Iter.toArray(base64Chars.chars());
    var result = "";
    var i = 0;
    while (i + 2 < data.size()) {
      let a = Nat8.toNat(data[i]);
      let b = Nat8.toNat(data[i + 1]);
      let c = Nat8.toNat(data[i + 2]);
      result #= Text.fromChar(b64[a / 4]);
      result #= Text.fromChar(b64[(a % 4) * 16 + b / 16]);
      result #= Text.fromChar(b64[(b % 16) * 4 + c / 64]);
      result #= Text.fromChar(b64[c % 64]);
      i += 3;
    };
    if (i + 1 == data.size()) {
      let a = Nat8.toNat(data[i]);
      result #= Text.fromChar(b64[a / 4]);
      result #= Text.fromChar(b64[(a % 4) * 16]);
      result #= "==";
    } else if (i + 2 == data.size()) {
      let a = Nat8.toNat(data[i]);
      let b = Nat8.toNat(data[i + 1]);
      result #= Text.fromChar(b64[a / 4]);
      result #= Text.fromChar(b64[(a % 4) * 16 + b / 16]);
      result #= Text.fromChar(b64[(b % 16) * 4]);
      result #= "=";
    };
    result;
  };

  // ── Shared helpers (used by Gateway and Sessions) ──

  /// Check if a CAIP-2 network string is an EVM network (eip155:*).
  public func isEvmNetwork(network : Text) : Bool {
    Text.startsWith(network, #text "eip155:");
  };

  /// Extract the chain ID from a CAIP-2 EVM network string (e.g., "eip155:8453" -> ?8453).
  /// Null above 20 digits, the most a 64-bit id has: the caller writes this text, and a longer
  /// number costs time and memory with the square of its length.
  public func extractChainId(network : Text) : ?Nat {
    let parts = Text.split(network, #char ':');
    let arr = Iter.toArray(parts);
    if (arr.size() != 2 or arr[1].size() > 20) return null;
    // Simple decimal parse
    var result : Nat = 0;
    for (c in arr[1].chars()) {
      let d = Nat32.toNat(Char.toNat32(c));
      if (d < 48 or d > 57) return null;
      result := result * 10 + (d - 48);
    };
    ?result;
  };

  /// What a self-arming expiry sweep should do at the end of a tick. Pure (module-level →
  /// unit-testable without a live timer, which is why the decision lives here rather than inline
  /// in the callback: a timer callback never fires under `mops test`).
  ///
  /// A recurring timer is billed per TICK — the message-execution base fee — regardless of what
  /// its callback does, so a sweep with nothing to sweep should stop ticking rather than guard
  /// inside the body. `idlePollSeconds == 0` means "disarm outright" (safe only when every path
  /// that creates work can arm the timer back); otherwise the sweep drops to a slow poll that
  /// notices work created by a path that could not arm it.
  public type ExpiryCadence = {
    #stay; // already on the right cadence
    #switchToFast; // idle poll found work → resume the working cadence
    #switchToIdle; // working cadence found nothing left → drop to the slow poll
    #disarm; // nothing left and no idle poll configured → stop ticking entirely
  };

  public func expiryCadence(hasWork : Bool, fastMode : Bool, idlePollSeconds : Nat) : ExpiryCadence {
    if (hasWork) { if (fastMode) { #stay } else { #switchToFast } } else if (idlePollSeconds == 0) {
      #disarm;
    } else if (fastMode) { #switchToIdle } else { #stay };
  };

  // ── ICRC-1 account textual encoding ──

  /// CRC-32 (IEEE 802.3: reflected, polynomial 0xEDB88320, init/xorout 0xFFFFFFFF) — the
  /// checksum the ICRC-1 textual account encoding requires. Bitwise, no table: callers hash
  /// ~61 bytes once per 402 challenge, so the 8-step inner loop beats carrying a 1KiB table.
  /// Check value pinned in test/utils.test.mo: crc32("123456789") = 0xCBF43926.
  public func crc32(data : [Nat8]) : Nat32 {
    var crc : Nat32 = 0xFFFFFFFF;
    for (b in data.values()) {
      crc := crc ^ Nat32.fromNat(Nat8.toNat(b));
      var i = 0;
      while (i < 8) {
        crc := if (crc & 1 == 1) { (crc >> 1) ^ 0xEDB88320 } else { crc >> 1 };
        i += 1;
      };
    };
    crc ^ 0xFFFFFFFF;
  };

  /// ICRC-1 textual encoding of an account — the ledger-standard single-string form:
  ///   `<owner-principal>`                                        null or all-zero subaccount
  ///   `<owner>-<checksum>.<subaccount-hex, leading zeros stripped>`   otherwise
  /// where checksum = base32(lowercase, unpadded) of CRC-32 big-endian over
  /// (principal-bytes ‖ 32-byte subaccount). The null/default collapse is byte-identical to
  /// `Principal.toText(owner)` BY THE SPEC, which is what makes adopting this encoding in an
  /// advertised field backward-compatible for every default-subaccount config.
  ///
  /// Golden-vector-pinned (test/utils.test.mo) against an independent implementation
  /// (Python zlib.crc32 + base32) that was itself confirmed on ICP mainnet by a real transfer
  /// landing in the encoded subaccount, and against the ICRC-1 spec's own `-6cc627i.1` example.
  ///
  /// A subaccount blob shorter than 32 bytes is left-padded with zeros for encoding (such a
  /// config is already ledger-invalid for transfers — ICRC-1 fixes the subaccount at exactly
  /// 32 bytes — so this only affects what a broken config displays as, never where funds go).
  public func icrc1AccountText(owner : Principal, subaccount : ?Blob) : Text {
    let ownerText = Principal.toText(owner);
    let sub = switch (subaccount) {
      case (null) { return ownerText };
      case (?s) { Blob.toArray(s) };
    };
    let padded = if (sub.size() >= 32) { sub } else {
      let offset = 32 - sub.size() : Nat;
      Array.tabulate<Nat8>(32, func(i) { if (i < offset) { 0 } else { sub[i - offset] } });
    };
    var allZero = true;
    for (b in padded.values()) { if (b != 0) { allZero := false } };
    // ICRC-1: the default (all-zero) subaccount's textual form IS the bare owner principal.
    if (allZero) { return ownerText };

    let pb = Blob.toArray(Principal.toBlob(owner));
    let data = Buffer.Buffer<Nat8>(pb.size() + padded.size());
    for (b in pb.values()) { data.add(b) };
    for (b in padded.values()) { data.add(b) };
    let c = crc32(Buffer.toArray(data));

    // RFC 4648 base32 (lowercase, unpadded) of the 4 big-endian checksum bytes: 32 bits << 3
    // gives 35 = 7×5, so seven clean 5-bit groups MSB-first (the final quantum's three pad
    // bits land as the low zeros of the last group, exactly per the RFC).
    let alphabet = Text.toArray("abcdefghijklmnopqrstuvwxyz234567");
    let v = Nat32.toNat(c) * 8;
    var checksum = "";
    var i = 0;
    while (i < 7) {
      checksum #= Text.fromChar(alphabet[(v / (2 ** (5 * (6 - i : Nat)))) % 32]);
      i += 1;
    };

    // Subaccount hex, lowercase, with leading '0' CHARACTERS (nibbles, not bytes) stripped —
    // the spec's compressed form. Non-empty because the all-zero case returned above.
    let hexChars = Text.toArray("0123456789abcdef");
    var hex = "";
    var leading = true;
    for (b in padded.values()) {
      let hi = Nat8.toNat(b) / 16;
      let lo = Nat8.toNat(b) % 16;
      if (not (leading and hi == 0)) { leading := false; hex #= Text.fromChar(hexChars[hi]) };
      if (not (leading and lo == 0)) { leading := false; hex #= Text.fromChar(hexChars[lo]) };
    };

    ownerText # "-" # checksum # "." # hex;
  };

  /// 2.22.0: `Principal.fromText` without the trap — `null` for text that is not a principal.
  /// Principal.fromText traps on malformed input, and a trap is not something try/catch catches.
  /// The textual form is RFC 4648 base32 (lowercase, unpadded, a '-' after every 5 characters) of
  /// the CRC-32 (big-endian) of the principal's bytes followed by those bytes, at most 29 of them.
  /// This decodes the base32, refuses more than 29 bytes, and then requires that Principal.toText
  /// of the result gives back exactly `t` — the check the Motoko runtime itself makes, which covers
  /// the checksum, the case, the dashes and the unused low bits. Bounded: at most 63 characters
  /// (29 + 4 bytes are 53 base32 characters, plus 10 dashes) are ever decoded.
  public func principalFromText(t : Text) : ?Principal {
    if (t.size() > 63) return null;
    let bytes = Buffer.Buffer<Nat8>(33);
    var acc : Nat = 0;
    var bits : Nat = 0;
    for (c in t.chars()) {
      if (c != '-') {
        let n = Char.toNat32(c);
        let v : Nat32 = if (c >= 'a' and c <= 'z') { n - 97 } else if (c >= '2' and c <= '7') { n - 24 } else {
          return null;
        };
        acc := acc * 32 + Nat32.toNat(v);
        bits += 5;
        if (bits >= 8) {
          bits -= 8;
          bytes.add(Nat8.fromNat(acc / 2 ** bits));
          acc := acc % 2 ** bits;
        };
      };
    };
    // 4 checksum bytes, then 0 to 29 principal bytes (Principal.fromBlob traps above 29).
    if (bytes.size() < 4 or bytes.size() > 33) return null;
    let p = Principal.fromBlob(Blob.fromArray(Array.subArray(Buffer.toArray(bytes), 4, bytes.size() - 4 : Nat)));
    if (Principal.toText(p) == t) { ?p } else { null };
  };

  /// Find a token config by principal text or CAIP-2 network prefix.
  /// Accepts both "ryjl3-tyaaa-..." (principal) and "icp:1" (network).
  /// For ICP networks, returns the first configured token since ICP
  /// canister configs typically have a single ledger.
  public func findLedger(tokens : [Types.TokenConfig], identifier : Text) : ?Types.TokenConfig {
    for (t in tokens.values()) {
      if (Principal.toText(t.ledger) == identifier) return ?t;
    };
    // 2.22.0: an exact configured symbol resolves too. Session close and reconcile no longer fall
    // back to tokens[0] for an unknown token, so a session opened with a symbol ("ckUSDC") must
    // still find ITS ledger (before, the fallback could pick another one).
    for (t in tokens.values()) {
      if (t.symbol == identifier) return ?t;
    };
    // CAIP-2 network match: "icp:*" matches any configured ICP token
    if (Text.startsWith(identifier, #text "icp:")) {
      if (tokens.size() > 0) return ?tokens[0];
    };
    null;
  };

  /// 2.22.0: the ledger holding a STORED ICP session's escrow (close, reconcileSession,
  /// recoverEscrow), which may predate 2.22.0. Not findLedger: before 2.22.0 openSession pulled the
  /// deposit on tokens[0] for every token that was not a configured ledger's principal text (a
  /// symbol included), and since 2.22.0 it stores a symbol-matched token as its ledger's principal
  /// text. So: a configured ledger's principal text → that ledger; text that IS a principal but no
  /// configured ledger's → null (the token config changed under the session, so tokens[0] is not
  /// where its escrow is: fail closed); anything else ("icp:*", a symbol, other text) → tokens[0],
  /// where 2.21.0 put it (null if no token is configured).
  public func findSessionLedger(tokens : [Types.TokenConfig], stored : Text) : ?Types.TokenConfig {
    for (t in tokens.values()) {
      if (Principal.toText(t.ledger) == stored) return ?t;
    };
    if (principalFromText(stored) != null or tokens.size() == 0) return null;
    ?tokens[0];
  };
  // ── Derivation-path cache keys ──

  /// Lowercase hex, NO `0x` prefix. Deliberately not `EvmUtils.bytesToHex`, which prefixes:
  /// `derivationCacheKey`'s injectivity argument needs a fixed-width, hex-alphabet-only
  /// encoding, and borrowing a prefixing helper would make that an accident of an unrelated
  /// function's formatting.
  func hexNoPrefix(bytes : [Nat8]) : Text {
    let digits = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"];
    var out = "";
    for (b in bytes.values()) {
      let n = Nat8.toNat(b);
      out #= digits[n / 16] # digits[n % 16];
    };
    out;
  };

  /// Stable, injective cache key for `prefix` + a derivation path.
  ///
  /// One definition for every keyed derivation cache in the library (SchnorrSigner's public
  /// keys, Identity's) so they cannot drift apart.
  ///
  /// INJECTIVITY: each element is emitted as `/` followed by fixed-width hex (two chars per
  /// byte, from `0-9a-f`). `/` is outside that alphabet, so it is unambiguously an element
  /// boundary and no two distinct paths share an encoding — `["ab","cd"]` gives `/ab/cd`
  /// where `["abcd"]` gives `/abcd`. The separator is the load-bearing part; remove it and
  /// the two collide, which for a key cache means handing back the key derived for one path
  /// in answer to a request for another.
  /// The prefix is LENGTH-PREFIXED, not just concatenated. Without that,
  /// `("a", ["b"])` and `("a/62", [])` both encode to `a/62` — a prefix containing the
  /// separator could impersonate a path element. Today's prefixes are key names with no
  /// `/`, so this is a latent edge rather than a live bug, but a cache that returns KEYS
  /// should not rely on its callers' spelling.
  public func derivationCacheKey(prefix : Text, derivationPath : [Blob]) : Text {
    var key = Nat.toText(prefix.size()) # ":" # prefix;
    for (element in derivationPath.values()) {
      key #= "/" # hexNoPrefix(Blob.toArray(element));
    };
    key;
  };

  /// 2.20.0: whether a rejected inter-canister call provably never ran in the callee, so a ledger
  /// transfer it carried did NOT happen. True only for rejects the system raises before the callee
  /// executes: no such canister (#destination_invalid), a transient system condition such as an
  /// overloaded queue or low cycles (#system_transient), or a call that could not be issued at all
  /// (#call_error). Every other code means the outcome is UNKNOWN. The DFINITY ICP and ICRC-1 ledgers
  /// commit a transfer and then await archive_blocks inside the same call, so a trap after that
  /// await (#canister_error) rejects a transfer that landed, and a stopped ledger answers with the
  /// same #canister_error. #canister_reject, #system_fatal, #system_unknown and #future are unknown
  /// too. Callers must not treat an unknown reject as "not paid" (no rollback, no retry).
  public func rejectedBeforeExecution(code : Error.ErrorCode) : Bool {
    switch (code) {
      case (#destination_invalid or #system_transient or #call_error(_)) { true };
      case (_) { false };
    };
  };
};
