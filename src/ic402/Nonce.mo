/// ic402 — Deterministic nonce generation and replay protection.
///
/// Each nonce is bound to a payment amount, network, and token at generation time.
/// Settlement uses a lock/consume/unlock pattern to prevent
/// nonce waste on failed payments while blocking double-spend.
import Types "Types";
import HashMap "mo:base/HashMap";
import Blob "mo:base/Blob";
import Nat "mo:base/Nat";
import Time "mo:base/Time";
import Iter "mo:base/Iter";
import Array "mo:base/Array";
import Buffer "mo:base/Buffer";
import Principal "mo:base/Principal";
import Int "mo:base/Int";
import SHA256 "mo:sha2/Sha256";
import Utils "Utils";

module {

  /// The most quotes held at once (10_000 before). Quotes are free to ask for, so whoever asks for
  /// more than this within one quote's lifetime (5 minutes by default) pushes out the oldest unpaid
  /// ones, whose payers then have to ask again.
  public let MAX_QUOTES : Nat = 100_000;

  /// The most locks of settlements that ended with an unknown outcome held on top of MAX_QUOTES.
  /// They are kept for a day, so counted with the quotes they would leave ever less room for them.
  /// Beyond this many they do count with the quotes; none is ever dropped to make room.
  public let MAX_KEPT_LOCKS : Nat = 10_000;

  // 2.26.0: ring entries generate() collects from the front per nonce issued (gcStepAt). More than
  // one, so the backlog of consumed and expired entries shrinks while nonces keep being issued.
  let GC_STEPS_PER_ISSUE : Nat = 4;

  /// 2.21.0: how long past its expiry the clean-up keeps a nonce that holds a stored pending
  /// transfer: the ledger's 24-hour deduplication window, its 60 s permitted drift, and a margin.
  /// Until then the payer's re-submit can still be decided by the ledger; after it the ledger
  /// answers #TooOld anyway.
  public let PENDING_RETENTION_NS : Int = 86_700_000_000_000; // (24 h + 5 min) in nanoseconds

  /// 2.21.0: the exact ICRC-2 transfer a pending ICP charge sent (Gateway.setLedgerDedup), kept so
  /// a re-submit of the same payment can send it again and let the ledger's deduplication decide.
  public type PendingCharge = {
    ledger : Principal;
    network : Text;
    args : Types.TransferFromArg;
  };

  /// Deterministic nonce generator with lock/consume/unlock replay protection.
  public type NonceManager = NonceManagerWith;
  public func NonceManager(canisterPrincipal : Principal) : NonceManager {
    NonceManagerWith(canisterPrincipal, MAX_QUOTES, MAX_KEPT_LOCKS);
  };

  /// NonceManager with caps of the caller's choosing.
  public class NonceManagerWith(canisterPrincipal : Principal, maxQuotes : Nat, maxKeptLocks : Nat) {

    var counter : Nat = 0;
    // nonce -> (expiry, bound amount, network, token)
    var nonces = HashMap.HashMap<Blob, (Int, Nat, Text, Text)>(64, Blob.equal, Blob.hash);
    // C-1: nonces currently locked for settlement (persisted across upgrades)
    var locked = HashMap.HashMap<Blob, Bool>(16, Blob.equal, Blob.hash);
    // M-5: insertion-order ring for bounded eviction (transient — rebuilt on load). 2.26.0: the
    // live part starts at `head`: entries leave from the front by advancing `head` (O(1)), not by
    // Buffer.remove (an O(n) shift that made every quote at the cap cost ~40x). Nonces are issued
    // with expiry = now + a fixed interval, so the front is the oldest and expires first.
    var insertionOrder = Buffer.Buffer<Blob>(64);
    var head : Nat = 0;

    // 2.26.0: secret input to every nonce (setSecret), so a nonce cannot be computed from the ones
    // around it. Empty until set: nonces are then sha256(principal ++ counter), as before.
    var secret : [Nat8] = [];

    /// 2.26.0: set the secret mixed into every nonce generated from now on. The Gateway derives it
    /// from its grant HMAC seed (raw_rand at install; restored by loadStable), so it is set shortly
    /// after install and on every upgrade. Nonces already issued keep working (they are looked up,
    /// never recomputed).
    public func setSecret(s : Blob) { secret := Blob.toArray(s) };

    /// 2.34.0: whether setSecret was called: until then anyone can compute the nonces issued.
    public func hasSecret() : Bool { secret.size() > 0 };

    /// Generate a nonce bound to a specific payment context.
    /// nonce = sha256(canisterPrincipal ++ counter ++ secret) (2.26.0: the secret; see setSecret).
    public func generate(expiry : Int, amount : Nat, network : Text, token : Text) : Blob {
      let counterBytes = Utils.natToBytes8(counter);
      let principalBytes = Blob.toArray(Principal.toBlob(canisterPrincipal));
      let input = Array.append(Array.append(principalBytes, counterBytes), secret);
      let nonce = SHA256.fromArray(#sha256, input);
      counter += 1;

      // 2.26.0: collect a few entries from the front on every issue (expired, consumed, unlocked),
      // so the store tracks the live set at a constant cost per quote. Before, nothing was
      // collected until the cap, where every quote then ran a full scan.
      ignore gcStepAt(Time.now(), GC_STEPS_PER_ISSUE);

      // M-5: Enforce a HARD cap. If at capacity, evict the OLDEST unlocked nonce. Locked
      // (in-flight settlement) nonces are never evicted, so replay protection on
      // active settlements is preserved. Under sustained 402-challenge spam this
      // bounds memory at ~maxQuotes instead of growing without limit. Locks whose outcome is
      // unknown have room of their own (maxKeptLocks), so they do not crowd out quotes.
      while (nonces.size() >= maxQuotes + Nat.min(outcomeUnknown.size(), maxKeptLocks) and evictOldestUnlocked()) {};
      // A ring that still grew past twice the cap (issue order not monotone in expiry, e.g. a
      // caller passing varying expiries) is compacted by a full collection, as before.
      if (liveRingSize() >= 2 * (maxQuotes + maxKeptLocks)) { gcExpired() };

      nonces.put(nonce, (expiry, amount, network, token));
      insertionOrder.add(nonce);
      nonce;
    };

    // 2.21.0: the transfer of each pending ICP charge, by nonce (Gateway.setLedgerDedup). Transient:
    // after an upgrade a pending charge answers #settlementPending, as in 2.20.0. An entry never
    // outlives its nonce's lock: storing requires the lock, and consumeLocked, unlock and gcExpired
    // delete the entry with it. While a send of the transfer is in flight the entry stays stored
    // (so the clean-up keeps the nonce) and is marked in `inFlight` (so nothing else sends it).
    var pending = HashMap.HashMap<Blob, PendingCharge>(4, Blob.equal, Blob.hash);
    var inFlight = HashMap.HashMap<Blob, Bool>(4, Blob.equal, Blob.hash);

    // 2.22.0: locked nonces whose settlement ended with an unknown outcome (#settlementPending).
    // A locked nonce NOT in this set has a settlement in flight. Transient: loadStable marks every
    // restored lock, since no settlement is in flight across an upgrade. A Motoko canister refuses
    // to upgrade while calls it made are outstanding ("canister_pre_upgrade attempted with
    // outstanding message callbacks"), and no continuation survives into the new code, so the
    // attempt that took a restored lock never finishes: its outcome is unknown. Entries leave
    // with the lock.
    var outcomeUnknown = HashMap.HashMap<Blob, Bool>(4, Blob.equal, Blob.hash);

    /// 2.22.0: mark a locked nonce's settlement as ended with an unknown outcome: the attempt
    /// returned #settlementPending and kept the lock. Until then a locked nonce reads as in flight
    /// (outcomeIsUnknown false). Ignored unless the nonce is locked.
    public func markOutcomeUnknown(nonce : Blob) {
      if (locked.get(nonce) != null) { outcomeUnknown.put(nonce, true) };
    };

    /// 2.22.0: whether a locked nonce's settlement ended with an unknown outcome, as opposed to
    /// still being in flight. False for a nonce that is not locked.
    public func outcomeIsUnknown(nonce : Blob) : Bool { outcomeUnknown.get(nonce) != null };

    // 2.22.0: the payer of the attempt holding each lock (Gateway's payer key). Lets a settle that
    // finds the nonce in flight tell the same payer's duplicate (its funds may be moving) from
    // anyone else's. Transient, like `outcomeUnknown`, and cleared with it.
    var holders = HashMap.HashMap<Blob, Text>(4, Blob.equal, Blob.hash);

    /// 2.22.0: record the payer of the attempt that just took the lock. Ignored unless locked.
    public func setHolder(nonce : Blob, payerKey : Text) {
      if (locked.get(nonce) != null) { holders.put(nonce, payerKey) };
    };

    /// 2.22.0: whether the attempt holding the lock recorded this payer. False when not locked.
    public func heldBy(nonce : Blob, payerKey : Text) : Bool { holders.get(nonce) == ?payerKey };

    /// 2.26.0: the network a nonce is bound to, or null when it is unknown (consumed or removed).
    public func boundNetwork(nonce : Blob) : ?Text {
      switch (nonces.get(nonce)) { case (?(_, _, n, _)) { ?n }; case (null) { null } };
    };

    /// 2.26.0: the holder recorded for a locked nonce (setHolder), or null: not locked, or locked
    /// but restored by loadStable (holders are transient).
    public func holderOf(nonce : Blob) : ?Text { holders.get(nonce) };

    /// 2.26.0: read a nonce without locking it: #free(bound amount) when it could be locked now,
    /// #locked(bound amount) when a settlement holds it, #invalid when it is unknown, expired, or
    /// bound to another network or token. Lets a settle check a payment completely (an EVM
    /// signature) before it locks the nonce, in the same message.
    public func peek(nonce : Blob, network : Text, token : Text) : { #free : Nat; #locked : Nat; #invalid } {
      switch (nonces.get(nonce)) {
        case (null) { #invalid };
        case (?(expiry, amount, boundNetwork, boundToken)) {
          if (boundNetwork != network or boundToken != token) { #invalid } else if (locked.get(nonce) != null) {
            // A lock the clean-up may already remove (one that ended unknown, past its expiry)
            // is dead even before the clean-up runs.
            if (removable(nonce, expiry, Time.now())) { #invalid } else { #locked(amount) };
          } else if (Time.now() > expiry) { #invalid } else { #free(amount) };
        };
      };
    };

    /// 2.21.0: store a charge's transfer as in flight, before the first attempt's await: the
    /// clean-up keeps the nonce, and takePending refuses it. Ignored unless the nonce is locked.
    public func setInFlight(nonce : Blob, charge : PendingCharge) {
      if (locked.get(nonce) != null) { pending.put(nonce, charge); inFlight.put(nonce, true) };
    };

    /// 2.21.0: store (or put back) the transfer of a charge whose outcome is unknown, available to
    /// takePending. Ignored unless the nonce is locked.
    public func setPending(nonce : Blob, charge : PendingCharge) {
      if (locked.get(nonce) != null) { pending.put(nonce, charge); inFlight.delete(nonce) };
    };

    /// 2.21.0: check out the stored transfer for a re-send: returns it and marks it in flight. A
    /// second re-submit arriving before it is put back (setPending) or dropped gets null and sends
    /// nothing. It stays stored meanwhile, so the clean-up keeps the nonce.
    public func takePending(nonce : Blob) : ?PendingCharge {
      if (inFlight.get(nonce) != null) return null;
      switch (pending.get(nonce)) {
        case (?p) { inFlight.put(nonce, true); ?p };
        case (null) { null };
      };
    };

    /// 2.21.0: drop the stored transfer (re-sending it can no longer decide anything). The nonce
    /// stays locked.
    public func dropPending(nonce : Blob) {
      pending.delete(nonce);
      inFlight.delete(nonce);
    };

    // 2.26.0: entries in the ring from `head` on.
    func liveRingSize() : Nat { insertionOrder.size() - head };

    // 2.26.0: drop the consumed prefix of the ring once it is most of the buffer (amortized O(1)).
    func compactRing() {
      if (head > 64 and head * 2 > insertionOrder.size()) {
        let kept = Buffer.Buffer<Blob>(liveRingSize() + 16);
        var i = head;
        while (i < insertionOrder.size()) { kept.add(insertionOrder.get(i)); i += 1 };
        insertionOrder := kept;
        head := 0;
      };
    };

    // Whether the clean-up may remove `nonce` (expiring at `expiry`) at `now`: a nonce holding a
    // stored pending transfer, or whose settlement is in flight, is kept until PENDING_RETENTION_NS
    // past its expiry (see gcExpired); any other at its expiry.
    // 2.26.0: so is a lock that ended unknown and records its payment (setHolder): the same
    // payment's re-send must keep hearing #settlementPending, not "expired, pay with a fresh nonce",
    // for as long as the payment may still be found on chain. Only a broadcast, or a
    // simulation that reverted on a used authorization (EVM, SimulationBudget: 14,400 a day at most),
    // or a ledger reject (ICP) ends a payment unknown, so there cannot be many of these. A lock with no holder
    // (one restored by loadStable, whose nonces before 2.26.0 were predictable) goes at expiry.
    func removable(nonce : Blob, expiry : Int, now : Int) : Bool {
      let isLocked = locked.get(nonce) != null;
      let settling = isLocked and outcomeUnknown.get(nonce) == null;
      let heldUnknown = isLocked and outcomeUnknown.get(nonce) != null and holders.get(nonce) != null;
      if (pending.get(nonce) != null or settling or heldUnknown) { now > expiry + PENDING_RETENTION_NS } else {
        now > expiry;
      };
    };

    func removeNonce(nonce : Blob) {
      nonces.delete(nonce);
      locked.delete(nonce);
      pending.delete(nonce);
      inFlight.delete(nonce);
      outcomeUnknown.delete(nonce);
      holders.delete(nonce);
    };

    /// 2.26.0: collect from the front of the ring, looking at no more than `maxSteps` entries:
    /// drops consumed entries and removes expired nonces (gcExpired's rule). A lock the rule keeps
    /// moves to the back, so it does not hold up the rest. Stops at the first live, unexpired,
    /// unlocked nonce: everything after it was issued later. Returns whether it stopped on its
    /// step limit (more may be collectable).
    public func gcStepAt(now : Int, maxSteps : Nat) : Bool {
      // Each entry present on entry at most once: a kept lock moved to the back is not met again
      // in this call, so a store holding only kept locks ends at once and reports no more work.
      let present = liveRingSize();
      var steps = 0;
      label collect while (steps < present and head < insertionOrder.size()) {
        if (steps >= maxSteps) { compactRing(); return true };
        steps += 1;
        let n = insertionOrder.get(head);
        switch (nonces.get(n)) {
          case (null) { head += 1 }; // consumed or already removed
          case (?(expiry, _, _, _)) {
            if (removable(n, expiry, now)) { removeNonce(n); head += 1 } else if (locked.get(n) != null) {
              head += 1;
              insertionOrder.add(n); // kept lock: to the back
            } else { break collect };
          };
        };
      };
      compactRing();
      false;
    };

    // M-5: Evict the oldest unlocked nonce. Returns false if none can be evicted
    // (all remaining are locked — bounded by concurrent in-flight settlements). 2.26.0: from the
    // front of the ring in O(1) amortized; a locked nonce met on the way moves to the back.
    func evictOldestUnlocked() : Bool {
      var budget = liveRingSize(); // each entry at most once, so an all-locked ring ends
      while (budget > 0 and head < insertionOrder.size()) {
        budget -= 1;
        let n = insertionOrder.get(head);
        head += 1;
        switch (nonces.get(n)) {
          case (null) {}; // stale entry (consumed or expired): dropped
          case (?(expiry, _, _, _)) {
            // A lock the clean-up may already remove is dead: remove it rather than a live quote.
            if (locked.get(n) != null and removable(n, expiry, Time.now())) {
              removeNonce(n);
              compactRing();
              return true;
            };
            if (locked.get(n) != null) { insertionOrder.add(n) } else {
              nonces.delete(n);
              compactRing();
              return true;
            };
          };
        };
      };
      compactRing();
      false;
    };

    /// Lock a nonce for settlement. Returns the bound amount if valid,
    /// not expired, not already locked, and the network+token match.
    /// The nonce stays in the map but cannot be locked again until unlocked or consumed.
    public func lock(nonce : Blob, network : Text, token : Text) : ?Nat {
      switch (locked.get(nonce)) {
        case (?_) { return null }; // already in use
        case (null) {};
      };
      switch (nonces.get(nonce)) {
        case (null) { null };
        case (?(expiry, amount, boundNetwork, boundToken)) {
          if (Time.now() > expiry) {
            nonces.delete(nonce);
            null;
          } else if (boundNetwork != network or boundToken != token) {
            null; // H-2: network/token mismatch — reject cross-network replay
          } else {
            locked.put(nonce, true);
            ?amount;
          };
        };
      };
    };

    /// Permanently consume a locked nonce (call after successful settlement).
    public func consumeLocked(nonce : Blob) {
      nonces.delete(nonce);
      locked.delete(nonce);
      pending.delete(nonce);
      inFlight.delete(nonce);
      outcomeUnknown.delete(nonce);
      holders.delete(nonce);
    };

    /// Unlock a nonce (call after failed settlement, allowing client retry).
    public func unlock(nonce : Blob) {
      locked.delete(nonce);
      pending.delete(nonce);
      inFlight.delete(nonce);
      outcomeUnknown.delete(nonce);
      holders.delete(nonce);
    };

    /// 2.20.0: whether a nonce is locked, i.e. a settlement with it is in flight or ended with an
    /// unknown outcome (#settlementPending). Lets settle tell "do not pay again" apart from
    /// "expired, pay with a fresh nonce". 2.22.0: outcomeIsUnknown tells the two apart.
    public func isLocked(nonce : Blob) : Bool { locked.get(nonce) != null };

    /// Check if a nonce exists and is valid (without consuming or locking).
    public func exists(nonce : Blob) : Bool {
      switch (nonces.get(nonce)) {
        case (null) { false };
        case (?(expiry, _, _, _)) { Time.now() <= expiry };
      };
    };

    /// Remove expired nonces and their locks. 2.21.0: a nonce holding a stored pending transfer is
    /// kept until PENDING_RETENTION_NS past its expiry. Only an authenticated payer's charge whose
    /// transfer, sent after a successful fee query, was rejected with an unknown outcome can store
    /// one (Gateway.settleFrom), so a caller cannot create them at will to fill the table.
    /// 2.22.0: so is a nonce whose settlement is in flight (locked, outcome not marked unknown):
    /// removing its lock during the attempt's awaits (the fee query, the transfer) would make the
    /// attempt's later setInFlight / setPending silent no-ops while the payer is told to re-submit.
    /// Such locks are bounded by the calls outstanding at once; each attempt ends by releasing its
    /// lock or marking it unknown, so they do not pile up.
    public func gcExpired() { gcExpiredAt(Time.now()) };

    /// gcExpired as of `now` (2.22.0; lets a test move the clock).
    public func gcExpiredAt(now : Int) {
      let toRemove = Iter.toArray(
        Iter.filter<(Blob, (Int, Nat, Text, Text))>(
          nonces.entries(),
          func((nonce, (expiry, _, _, _))) { removable(nonce, expiry, now) },
        )
      );
      for ((nonce, _) in toRemove.values()) { removeNonce(nonce) };
      // M-5: Compact the insertion-order ring so it tracks only live nonces.
      let compacted = Buffer.Buffer<Blob>(nonces.size());
      var i = head;
      while (i < insertionOrder.size()) {
        let n = insertionOrder.get(i);
        switch (nonces.get(n)) { case (?_) { compacted.add(n) }; case (null) {} };
        i += 1;
      };
      insertionOrder := compacted;
      head := 0;
    };

    /// Serialize nonce state for stable storage.
    public func toStable() : Types.StableNonceState {
      {
        nonces = Iter.toArray(nonces.entries());
        counter;
        // C-1: Persist locked nonces across upgrades
        lockedNonces = ?Iter.toArray(
          Iter.map<(Blob, Bool), Blob>(
            locked.entries(),
            func((nonce, _)) { nonce },
          )
        );
      };
    };

    /// Restore nonce state from stable storage.
    public func loadStable(data : Types.StableNonceState) {
      nonces := HashMap.fromIter<Blob, (Int, Nat, Text, Text)>(
        data.nonces.values(), data.nonces.size(), Blob.equal, Blob.hash,
      );
      counter := data.counter;
      // M-5: Rebuild the (transient) insertion-order ring from restored nonces. 2.26.0: in expiry
      // order, the order they were issued in, so the clean-up from the front (gcStepAt) works.
      let byExpiry = Array.sort<(Blob, (Int, Nat, Text, Text))>(
        data.nonces,
        func(a, b) { Int.compare(a.1.0, b.1.0) },
      );
      insertionOrder := Buffer.Buffer<Blob>(byExpiry.size());
      head := 0;
      for ((nonce, _) in byExpiry.values()) { insertionOrder.add(nonce) };
      pending := HashMap.HashMap<Blob, PendingCharge>(4, Blob.equal, Blob.hash); // transient
      inFlight := HashMap.HashMap<Blob, Bool>(4, Blob.equal, Blob.hash);
      outcomeUnknown := HashMap.HashMap<Blob, Bool>(4, Blob.equal, Blob.hash);
      holders := HashMap.HashMap<Blob, Text>(4, Blob.equal, Blob.hash);
      // C-1: Restore locked nonces if present. 2.22.0: each with an unknown outcome — nothing that
      // took the lock before the upgrade is still in flight (see `outcomeUnknown`).
      switch (data.lockedNonces) {
        case (?locks) {
          locked := HashMap.HashMap<Blob, Bool>(locks.size(), Blob.equal, Blob.hash);
          for (nonce in locks.values()) {
            locked.put(nonce, true);
            outcomeUnknown.put(nonce, true);
          };
        };
        case (null) {};
      };
    };
  };
};
