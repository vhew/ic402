/// ic402 — Policy engine for spending limits, rate limiting, and access control.
import Types "Types";
import EvmUtils "EvmUtils";
import Time "mo:base/Time";
import HashMap "mo:base/HashMap";
import OrderedMap "mo:base/OrderedMap";
import Principal "mo:base/Principal";
import Text "mo:base/Text";
import Nat "mo:base/Nat";
import Nat32 "mo:base/Nat32";
import Int "mo:base/Int";
import Iter "mo:base/Iter";
import Array "mo:base/Array";
import Char "mo:base/Char";
import Debug "mo:base/Debug";
import Blob "mo:base/Blob";
import SHA256 "mo:sha2/Sha256";

module {

  /// Spending and access control policy configuration.
  public type SpendingPolicy = Types.SpendingPolicy;

  /// 2.22.0 (E9): the policy principal of an EVM payer: the first 29 bytes of
  /// SHA-256("evm:" # address), where the address is the canonical lower-case 0x form of the
  /// 20 decoded bytes. Before 2.22.0 the raw `authorization.from` text was hashed, so each
  /// hex-case spelling of one address got its own daily/rate buckets and escaped a blocklist
  /// entry made from another spelling. For a lower-case 0x address the result is unchanged, so
  /// existing buckets and blocklist entries made from lower-case addresses keep working.
  /// A `from` that is not 20 bytes of hex is hashed as given (its signature cannot verify).
  public func evmPolicyPrincipal(from : Text) : Principal {
    let bytes = EvmUtils.hexToBytes(from);
    let canonical = if (bytes.size() == 20) { EvmUtils.bytesToHex(bytes) } else { from };
    let hash = Blob.toArray(SHA256.fromArray(#sha256, Blob.toArray(Text.encodeUtf8("evm:" # canonical))));
    Principal.fromBlob(Blob.fromArray(Array.subArray(hash, 0, 29)));
  };

  // Day number from nanosecond timestamp (86400 seconds per day)
  func dayNumber(timestamp : Int) : Int {
    timestamp / 86_400_000_000_000;
  };

  // Key for daily spend tracking: "dayNumber:principalText"
  func dailyKey(caller : Principal, day : Int) : Text {
    Int.toText(day) # ":" # Principal.toText(caller);
  };

  /// Policy engine enforcing spending limits, rate limiting, and access control.
  public class Engine() {

    let textMap = OrderedMap.Make<Text>(Text.compare);

    var globalPolicy : SpendingPolicy = {
      maxPerTransaction = null;
      maxPerDay = null;
      rateLimitPerMinute = ?60;
      maxSessionDeposit = null;
      maxConcurrentSessions = ?1;
      maxSessionDuration = ?(24 * 60 * 60 * 1_000_000_000);
      sessionIdleTimeout = ?(60 * 60 * 1_000_000_000);
      allowedCallers = null;
      blockedCallers = null;
    };

    // Per-caller policy overrides
    var callerPolicies = HashMap.HashMap<Principal, SpendingPolicy>(8, Principal.equal, Principal.hash);

    // Daily spend tracking: key = "dayNumber:principalText", value = amount
    // Ordered, not hashed, as is rateLimitLog: callers choose the keys, and keys that share a hash
    // bucket make every delete copy the bucket (the clean-up could then run out of memory and trap).
    var dailySpend : OrderedMap.Map<Text, Nat> = textMap.empty();

    // Rate limit tracking: key = "principalText", value = array of timestamps in current window
    var rateLimitLog : OrderedMap.Map<Text, [Int]> = textMap.empty();

    // ── Policy getters/setters ──

    /// Replace the global spending policy (validates invariants first).
    /// No access control: the consuming canister MUST restrict access
    /// (e.g., assert(Principal.isController(msg.caller))) before exposing it.
    public func setGlobalPolicy(policy : SpendingPolicy) {
      validatePolicy(policy);
      globalPolicy := policy;
    };

    /// Return the current global spending policy.
    public func getGlobalPolicy() : SpendingPolicy {
      globalPolicy;
    };

    /// Set a per-caller policy override (validates invariants first).
    /// No access control: restrict access exactly as for setGlobalPolicy.
    public func setCallerPolicy(caller : Principal, policy : SpendingPolicy) {
      validatePolicy(policy);
      callerPolicies.put(caller, policy);
    };

    /// Remove a per-caller policy override, reverting to the global policy.
    public func removeCallerPolicy(caller : Principal) {
      callerPolicies.delete(caller);
    };

    /// Get effective policy: caller-specific if set, otherwise global.
    public func getEffectivePolicy(caller : Principal) : SpendingPolicy {
      switch (callerPolicies.get(caller)) {
        case (?p) { p };
        case (null) { globalPolicy };
      };
    };

    // ── Access control checks ──

    func onBlocklist(policy : SpendingPolicy, who : Principal) : Bool {
      switch (policy.blockedCallers) {
        case (?blocked) { Array.find<Principal>(blocked, func(b) { Principal.equal(b, who) }) != null };
        case (null) { false };
      };
    };

    /// Whether `who`'s effective policy blocks it. The blocklist alone, for the paying address of an
    /// EVM session open (evmPolicyPrincipal): the session's limits and any allowlist apply to the
    /// calling principal, and an allowlist of principals would refuse every address.
    public func isBlocked(who : Principal) : Bool { onBlocklist(getEffectivePolicy(who), who) };

    func checkAccess(policy : SpendingPolicy, caller : Principal) : { #ok; #denied : Text } {
      if (onBlocklist(policy, caller)) return #denied("Caller is blocked");

      // Check allowed
      switch (policy.allowedCallers) {
        case (?allowed) {
          var found = false;
          for (a in allowed.values()) {
            if (Principal.equal(a, caller)) found := true;
          };
          if (not found) return #denied("Caller not in allowlist");
        };
        case (null) {};
      };

      #ok;
    };

    // ── Rate limiting ──

    // I6: a READ-ONLY check plus a record. checkRateLimit runs both (authenticated callers); the
    // settles run them apart (precheckCharge / recordRateHit). `caller`'s hits inside the window:
    func rateWindow(caller : Principal) : [Int] {
      let windowStart = Time.now() - 60_000_000_000; // 60 seconds in nanoseconds
      switch (textMap.get(rateLimitLog, Principal.toText(caller))) {
        case (null) { [] };
        case (?timestamps) { Array.filter<Int>(timestamps, func(t) { t > windowStart }) };
      };
    };

    func rateLimitCheck(policy : SpendingPolicy, caller : Principal) : { #ok; #denied : Text } {
      switch (policy.rateLimitPerMinute) {
        case (null) { #ok };
        case (?limit) {
          if (rateWindow(caller).size() >= limit) {
            return #denied("Rate limit exceeded: " # Nat.toText(limit) # "/min for this caller — transient; retry after the 60s window, or raise rateLimitPerMinute via setPolicy for this principal.");
          };
          #ok;
        };
      };
    };

    func rateLimitRecord(policy : SpendingPolicy, caller : Principal) {
      if (policy.rateLimitPerMinute == null) return; // no limit configured: nothing is tracked
      // S-11: the previous inline `if existing.size()==0 { delete(key) }` here was
      // dead code — the unconditional `put` below re-inserts the same key in the same
      // call, so the map never shrank. Stale principals are now reclaimed by
      // gcRateLimit(), which the maintenance timer must call alongside gcDailySpend().
      // NOTE: Array.append is O(n) per call. Acceptable for typical rate limits
      // (≤120/min) but would need a ring buffer for very high throughput.
      rateLimitLog := textMap.put(rateLimitLog, Principal.toText(caller), Array.append(rateWindow(caller), [Time.now()]));
    };

    func checkRateLimit(policy : SpendingPolicy, caller : Principal) : { #ok; #denied : Text } {
      switch (rateLimitCheck(policy, caller)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };
      rateLimitRecord(policy, caller);
      #ok;
    };

    /// I6: record one rate-limit hit for `caller` (a no-op when no rateLimitPerMinute applies).
    /// The settle paths call this when a receipt is issued, after precheckCharge passed.
    public func recordRateHit(caller : Principal) {
      rateLimitRecord(getEffectivePolicy(caller), caller);
    };

    // ── Daily spend tracking ──

    func getDailySpend(caller : Principal) : Nat {
      let day = dayNumber(Time.now());
      let key = dailyKey(caller, day);
      switch (textMap.get(dailySpend, key)) {
        case (null) { 0 };
        case (?amount) { amount };
      };
    };

    /// Record a spend against the caller's daily total.
    public func recordSpend(caller : Principal, amount : Nat) {
      let day = dayNumber(Time.now());
      let key = dailyKey(caller, day);
      let current = switch (textMap.get(dailySpend, key)) {
        case (null) { 0 };
        case (?a) { a };
      };
      dailySpend := textMap.put(dailySpend, key, current + amount);
    };

    /// The current daily-bucket day number. Capture this at reserve time and pass
    /// it to releaseDaily so a rollback after the settlement await still targets
    /// the SAME bucket even if the await crossed the UTC day boundary.
    public func currentDay() : Int { dayNumber(Time.now()) };

    /// H-4 (v2): Roll back a previously reserved daily spend (e.g., when the
    /// settlement that the reservation guarded fails). `day` MUST be the day the
    /// reservation was recorded (from currentDay()); releasing against the current
    /// day instead would hit the wrong bucket for a settlement spanning midnight.
    /// Never underflows.
    public func releaseDaily(caller : Principal, day : Int, amount : Nat) {
      let key = dailyKey(caller, day);
      let current = switch (textMap.get(dailySpend, key)) { case (null) { 0 }; case (?a) { a } };
      let next : Nat = if (current >= amount) { current - amount } else { 0 };
      dailySpend := if (next == 0) { textMap.delete(dailySpend, key) } else { textMap.put(dailySpend, key, next) };
    };

    /// H-4 (v2): Atomically check all charge limits AND reserve the daily spend
    /// in a single synchronous step (no await between the check and the record).
    /// Callers MUST invoke this BEFORE the value-moving await and call
    /// releaseDaily(caller, amount) if that settlement subsequently fails.
    /// This closes the check-then-await-then-record race that let concurrent
    /// charges each pass a stale daily-limit check.
    public func reserveCharge(caller : Principal, amount : Nat) : { #ok; #denied : Text } {
      switch (checkCharge(caller, amount)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };
      recordSpend(caller, amount);
      #ok;
    };

    /// H-4 (v2): Atomic check-and-reserve for session opens (see reserveCharge).
    public func reserveSessionOpen(caller : Principal, deposit : Nat, activeCount : Nat) : { #ok; #denied : Text } {
      switch (checkSessionOpen(caller, deposit, activeCount)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };
      recordSpend(caller, deposit);
      #ok;
    };

    func checkDailyLimit(policy : SpendingPolicy, caller : Principal, amount : Nat) : { #ok; #denied : Text } {
      switch (policy.maxPerDay) {
        case (null) { #ok };
        case (?max) {
          let current = getDailySpend(caller);
          if (current + amount > max) {
            #denied("Daily limit exceeded: " # Nat.toText(current + amount) # " > " # Nat.toText(max) # " — the per-caller daily bucket resets at UTC midnight; wait for the reset or raise maxPerDay via setPolicy.");
          } else {
            #ok;
          };
        };
      };
    };

    /// Clean up old daily entries (keep only today's data).
    public func gcDailySpend() { ignore gcDailySpendUpTo(textMap.size(dailySpend)) };

    /// gcDailySpend, removing at most `limit` stale entries. `more` is true when stale entries
    /// remain because the limit stopped it (2.19.0, for Gateway.runMaintenance).
    public func gcDailySpendUpTo(limit : Nat) : { removed : Nat; more : Bool } {
      let today = dayNumber(Time.now());
      let r = removeUpTo<Nat>(
        dailySpend,
        func(key, _) {
          // key format: "dayNumber:principalText"
          switch (textToInt(extractDayPrefix(key))) {
            case (?d) { d < today };
            case (null) { true }; // malformed, remove
          };
        },
        limit,
      );
      dailySpend := r.kept;
      { removed = r.removed; more = r.more };
    };

    /// S-11: Reclaim rate-limit entries whose timestamps have all aged out of the
    /// 60s window. Without this, rateLimitLog grows by one permanent, upgrade-persisted
    /// entry per distinct (attacker-controllable) principal — an unbounded state DoS
    /// reachable through unauthenticated settle attempts. Call from the maintenance
    /// timer alongside gcDailySpend().
    public func gcRateLimit() { ignore gcRateLimitUpTo(textMap.size(rateLimitLog)) };

    /// gcRateLimit, removing at most `limit` stale entries; `more` as in gcDailySpendUpTo.
    public func gcRateLimitUpTo(limit : Nat) : { removed : Nat; more : Bool } {
      let windowStart = Time.now() - 60_000_000_000;
      let r = removeUpTo<[Int]>(
        rateLimitLog,
        func(_, timestamps) { Array.find<Int>(timestamps, func(t) { t > windowStart }) == null },
        limit,
      );
      rateLimitLog := r.kept;
      { removed = r.removed; more = r.more };
    };

    /// Number of distinct principals currently tracked by the rate limiter.
    /// Exposed for the maintenance timer and observability/tests (see gcRateLimit).
    public func rateLimitEntryCount() : Nat { textMap.size(rateLimitLog) };

    // `map` without up to `limit` of the entries matching `stale`; `more` when a further one matched.
    // The map is immutable, so deleting while walking the one passed in is safe.
    func removeUpTo<V>(map : OrderedMap.Map<Text, V>, stale : (Text, V) -> Bool, limit : Nat) : {
      kept : OrderedMap.Map<Text, V>;
      removed : Nat;
      more : Bool;
    } {
      var kept = map;
      var removed = 0;
      for ((k, v) in textMap.entries(map)) {
        if (stale(k, v)) {
          if (removed == limit) { return { kept; removed; more = true } };
          kept := textMap.delete(kept, k);
          removed += 1;
        };
      };
      { kept; removed; more = false };
    };

    // ── Charge checks ──

    /// Check whether a one-time charge is permitted (access, rate, tx limit, daily limit),
    /// and record the rate hit when it is.
    public func checkCharge(caller : Principal, amount : Nat) : { #ok; #denied : Text } {
      chargeChecks(caller, amount, true);
    };

    /// I6: checkCharge's decision WITHOUT recording the rate hit — for a settle whose sender is
    /// only claimed until the ledger/chain accepts the transfer; pair it with recordRateHit on
    /// success, so a failed settle naming someone else never spends their rate slot (the settle's
    /// daily reservation, recordSpend, is still held until the transfer fails). N settles for one
    /// sender in flight can each pass and all record, so the limit can overshoot by N − 1.
    public func precheckCharge(caller : Principal, amount : Nat) : { #ok; #denied : Text } {
      chargeChecks(caller, amount, false);
    };

    func chargeChecks(caller : Principal, amount : Nat, record : Bool) : { #ok; #denied : Text } {
      let policy = getEffectivePolicy(caller);

      switch (checkAccess(policy, caller)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };

      switch (if (record) { checkRateLimit(policy, caller) } else { rateLimitCheck(policy, caller) }) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };

      // Check max per transaction
      switch (policy.maxPerTransaction) {
        case (?max) {
          if (amount > max) return #denied("Exceeds maxPerTransaction");
        };
        case (null) {};
      };

      switch (checkDailyLimit(policy, caller, amount)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };

      #ok;
    };

    // ── Session checks ──

    /// Check whether opening a session is permitted (access, rate, concurrency, deposit, daily limit).
    public func checkSessionOpen(caller : Principal, deposit : Nat, activeCount : Nat) : { #ok; #denied : Text } {
      let policy = getEffectivePolicy(caller);

      switch (checkAccess(policy, caller)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };

      // M-3: Rate-limit session open attempts to prevent DoS
      switch (checkRateLimit(policy, caller)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };

      // Check concurrent sessions
      switch (policy.maxConcurrentSessions) {
        case (?max) {
          if (activeCount >= max) return #denied("Max concurrent sessions reached");
        };
        case (null) {};
      };

      // Check session deposit limit
      switch (policy.maxSessionDeposit) {
        case (?max) {
          if (deposit > max) return #denied("Exceeds maxSessionDeposit");
        };
        case (null) {};
      };

      switch (checkDailyLimit(policy, caller, deposit)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };

      #ok;
    };

    // ── Voucher checks ──

    /// Check whether a voucher spend is permitted (access, rate).
    /// `_delta` is intentionally unused — see C-9 below.
    public func checkVoucher(caller : Principal, _delta : Nat) : { #ok; #denied : Text } {
      let policy = getEffectivePolicy(caller);

      // S-21: voucher spends must respect the allow/block list, mirroring
      // checkCharge/checkSessionOpen. Without this, a caller blocked AFTER a session
      // was opened could keep draining it via vouchers.
      switch (checkAccess(policy, caller)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };

      switch (checkRateLimit(policy, caller)) {
        case (#denied(r)) { return #denied(r) };
        case (#ok) {};
      };

      // C-9: Do NOT re-apply the daily limit here. The session's full deposit was
      // already reserved against the daily bucket at open (recordSpend); charging each
      // voucher delta against the same bucket double-counts and makes a funded session
      // unusable once its deposit approaches maxPerDay. Per-voucher spend is already
      // bounded by the session's own deposit (consumeVoucher enforces cumulative <=
      // deposited); the daily limit is enforced once, at open.

      #ok;
    };

    /// Get current daily spend for a caller.
    public func getDailySpendAmount(caller : Principal) : Nat {
      getDailySpend(caller);
    };

    /// M-1: Validate policy invariants. Traps with a descriptive message on invalid configuration.
    func validatePolicy(p : SpendingPolicy) {
      switch (p.maxPerTransaction, p.maxPerDay) {
        case (?txMax, ?dayMax) {
          if (txMax > dayMax) {
            Debug.trap("ic402: invalid policy — maxPerTransaction (" # Nat.toText(txMax) # ") must not exceed maxPerDay (" # Nat.toText(dayMax) # ")");
          };
        };
        case (_, _) {};
      };
      switch (p.maxSessionDeposit, p.maxPerDay) {
        case (?sessMax, ?dayMax) {
          if (sessMax > dayMax) {
            Debug.trap("ic402: invalid policy — maxSessionDeposit (" # Nat.toText(sessMax) # ") must not exceed maxPerDay (" # Nat.toText(dayMax) # ")");
          };
        };
        case (_, _) {};
      };
    };

    // ── Stable state ──

    /// Serialize policy state for stable storage.
    public func toStable() : Types.StablePolicyState {
      {
        globalPolicy;
        callerPolicies = Iter.toArray(callerPolicies.entries());
        dailySpendEntries = Iter.toArray(textMap.entries(dailySpend));
        rateLimitEntries = Iter.toArray(textMap.entries(rateLimitLog));
      };
    };

    /// Restore policy state from stable storage.
    public func loadStable(data : Types.StablePolicyState) {
      globalPolicy := data.globalPolicy;
      callerPolicies := HashMap.fromIter<Principal, SpendingPolicy>(
        data.callerPolicies.values(), data.callerPolicies.size(),
        Principal.equal, Principal.hash,
      );
      dailySpend := textMap.fromIter<Nat>(data.dailySpendEntries.values());
      rateLimitLog := textMap.fromIter<[Int]>(data.rateLimitEntries.values());

      // Validate restored policies (warn but don't trap — bricking the canister is worse)
      warnIfInvalid(globalPolicy, "global");
      for ((caller, p) in callerPolicies.entries()) {
        warnIfInvalid(p, "caller " # Principal.toText(caller));
      };
    };

    /// Log a warning if a policy has invalid invariants.
    /// Unlike validatePolicy(), this never traps — used only on loadStable
    /// where trapping would brick the canister.
    func warnIfInvalid(p : SpendingPolicy, policyLabel : Text) {
      switch (p.maxPerTransaction, p.maxPerDay) {
        case (?txMax, ?dayMax) {
          if (txMax > dayMax) {
            Debug.print("ic402 WARNING: " # policyLabel # " policy has maxPerTransaction (" # Nat.toText(txMax) # ") > maxPerDay (" # Nat.toText(dayMax) # ") — policy will reject all transactions exceeding daily limit");
          };
        };
        case (_, _) {};
      };
      switch (p.maxSessionDeposit, p.maxPerDay) {
        case (?sessMax, ?dayMax) {
          if (sessMax > dayMax) {
            Debug.print("ic402 WARNING: " # policyLabel # " policy has maxSessionDeposit (" # Nat.toText(sessMax) # ") > maxPerDay (" # Nat.toText(dayMax) # ") — sessions near maxSessionDeposit will be rejected by daily limit");
          };
        };
        case (_, _) {};
      };
    };
  };

  // ── Helpers ──

  // Extract the day number prefix from a key like "12345:principalText".
  func extractDayPrefix(key : Text) : Text {
    var result = "";
    for (c in key.chars()) {
      if (c == ':') return result;
      result := result # Text.fromChar(c);
    };
    result;
  };

  func textToInt(t : Text) : ?Int {
    var result : Int = 0;
    var negative = false;
    var first = true;
    for (c in t.chars()) {
      if (first and c == '-') {
        negative := true;
      } else {
        let digit = Nat32.toNat(Char.toNat32(c));
        if (digit < 48 or digit > 57) return null;
        result := result * 10 + (digit - 48);
      };
      first := false;
    };
    if (negative) { ?(-result) } else { ?result };
  };
};
