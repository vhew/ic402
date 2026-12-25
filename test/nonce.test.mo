/// Motoko unit tests for NonceManager.
import Nonce "../src/ic402/Nonce";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";
import Time "mo:base/Time";
import { test; suite } "mo:test";

suite("NonceManager", func() {

  let testPrincipal = Principal.fromText("aaaaa-aa");
  let testAmount : Nat = 1_000;
  let testNetwork = "icp:1";
  let testToken = "rrkah-fqaaa-aaaaa-aaaaq-cai";

  test("hasSecret is false until the secret is set", func() {
    // Mutation: always true (a receipt would be kept under a nonce that anyone can compute).
    let mgr = Nonce.NonceManager(testPrincipal);
    assert not mgr.hasSecret();
    mgr.setSecret("a secret from raw_rand" : Blob);
    assert mgr.hasSecret();
  });

  test("generates unique nonces", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;

    let n1 = mgr.generate(expiry, testAmount, testNetwork, testToken);
    let n2 = mgr.generate(expiry, testAmount, testNetwork, testToken);
    let n3 = mgr.generate(expiry, testAmount, testNetwork, testToken);

    assert(n1 != n2);
    assert(n2 != n3);
    assert(n1 != n3);
  });

  test("lock returns bound amount, consumeLocked removes nonce", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;

    let nonce = mgr.generate(expiry, testAmount, testNetwork, testToken);
    assert(mgr.exists(nonce));

    // Lock returns the bound amount
    switch (mgr.lock(nonce, testNetwork, testToken)) {
      case (?amount) { assert(amount == testAmount) };
      case (null) { assert(false) };
    };

    // Double-lock fails (already locked)
    assert(mgr.lock(nonce, testNetwork, testToken) == null);

    // Consume permanently removes the nonce
    mgr.consumeLocked(nonce);
    assert(not mgr.exists(nonce));

    // Lock after consume fails (nonce gone)
    assert(mgr.lock(nonce, testNetwork, testToken) == null);
  });

  test("unlock allows retry", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;

    let nonce = mgr.generate(expiry, testAmount, testNetwork, testToken);

    // Lock it
    switch (mgr.lock(nonce, testNetwork, testToken)) {
      case (?amount) { assert(amount == testAmount) };
      case (null) { assert(false) };
    };

    // Unlock allows re-locking
    mgr.unlock(nonce);
    switch (mgr.lock(nonce, testNetwork, testToken)) {
      case (?amount) { assert(amount == testAmount) };
      case (null) { assert(false) };
    };
  });

  test("rejects unknown nonce", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    assert(mgr.lock("\00\01\02\03", testNetwork, testToken) == null);
  });

  test("binds amount correctly", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;

    let n1 = mgr.generate(expiry, 500, testNetwork, testToken);
    let n2 = mgr.generate(expiry, 5_000, testNetwork, testToken);

    switch (mgr.lock(n1, testNetwork, testToken)) {
      case (?a) { assert(a == 500) };
      case (null) { assert(false) };
    };
    mgr.unlock(n1);

    switch (mgr.lock(n2, testNetwork, testToken)) {
      case (?a) { assert(a == 5_000) };
      case (null) { assert(false) };
    };
    mgr.unlock(n2);
  });

  // H-2: Nonce bound to network+token — reject cross-network replay
  test("H-2: rejects lock with wrong network", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;

    let nonce = mgr.generate(expiry, testAmount, "icp:1", testToken);
    // Try locking with different network
    assert(mgr.lock(nonce, "eip155:8453", testToken) == null);
    // Correct network works
    switch (mgr.lock(nonce, "icp:1", testToken)) {
      case (?a) { assert(a == testAmount) };
      case (null) { assert(false) };
    };
  });

  test("H-2: rejects lock with wrong token", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;

    let nonce = mgr.generate(expiry, testAmount, testNetwork, "token-a");
    // Try locking with different token
    assert(mgr.lock(nonce, testNetwork, "token-b") == null);
    // Correct token works
    switch (mgr.lock(nonce, testNetwork, "token-a")) {
      case (?a) { assert(a == testAmount) };
      case (null) { assert(false) };
    };
  });

  // C-1: Locked nonces persist across stable roundtrip
  test("C-1: locked nonces survive stable roundtrip", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;

    let nonce = mgr.generate(expiry, testAmount, testNetwork, testToken);
    // Lock it
    switch (mgr.lock(nonce, testNetwork, testToken)) {
      case (?_) {};
      case (null) { assert(false) };
    };

    // Roundtrip through stable state
    let snapshot = mgr.toStable();
    let mgr2 = Nonce.NonceManager(testPrincipal);
    mgr2.loadStable(snapshot);

    // Nonce should still be locked — double-lock should fail
    assert(mgr2.lock(nonce, testNetwork, testToken) == null);
  });

  test("toStable and loadStable roundtrip", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;

    let n1 = mgr.generate(expiry, testAmount, testNetwork, testToken);
    let n2 = mgr.generate(expiry, 2_000, testNetwork, testToken);
    let snapshot = mgr.toStable();

    let mgr2 = Nonce.NonceManager(testPrincipal);
    mgr2.loadStable(snapshot);

    assert(mgr2.exists(n1));
    assert(mgr2.exists(n2));

    // Verify amounts survive roundtrip
    switch (mgr2.lock(n1, testNetwork, testToken)) {
      case (?a) { assert(a == testAmount) };
      case (null) { assert(false) };
    };
    switch (mgr2.lock(n2, testNetwork, testToken)) {
      case (?a) { assert(a == 2_000) };
      case (null) { assert(false) };
    };
  });

  test("nonce is 32 bytes (SHA-256)", func() {
    let mgr = Nonce.NonceManager(testPrincipal);
    let nonce = mgr.generate(Time.now() + 300_000_000_000, testAmount, testNetwork, testToken);
    assert(nonce.size() == 32);
  });

  // 2.21.0: the stored transfer of a pending ICP charge (Gateway.setLedgerDedup).
  let charge : Nonce.PendingCharge = {
    ledger = testPrincipal;
    network = testNetwork;
    args = {
      spender_subaccount = null; from = { owner = testPrincipal; subaccount = null };
      to = { owner = testPrincipal; subaccount = null }; amount = testAmount; fee = ?10_000;
      memo = null; created_at_time = ?1;
    };
  };

  test("2.21.0: a pending charge is stored only under a lock, and checked out once until put back", func() {
    // Mutations: let takePending hand the record out again while it is checked out (two
    // concurrent re-submits would both re-send the transfer); or store it without a lock (a record
    // could outlive its nonce).
    let mgr = Nonce.NonceManager(testPrincipal);
    let nonce = mgr.generate(Time.now() + 300_000_000_000, testAmount, testNetwork, testToken);
    mgr.setPending(nonce, charge); // not locked yet: ignored
    assert(mgr.takePending(nonce) == null);
    ignore mgr.lock(nonce, testNetwork, testToken);
    mgr.setPending(nonce, charge);
    assert(mgr.takePending(nonce) == ?charge);
    assert(mgr.takePending(nonce) == null); // checked out: a re-send is in flight
    mgr.setPending(nonce, charge); // put back after the re-send
    assert(mgr.takePending(nonce) == ?charge);
  });

  test("2.21.0: a first attempt's transfer is stored in flight: nobody else can check it out until it is made available", func() {
    // Mutation: make setInFlight's record available at once — a re-submit arriving while the
    // first attempt is in flight would send the transfer a second time.
    let mgr = Nonce.NonceManager(testPrincipal);
    let nonce = mgr.generate(Time.now() + 300_000_000_000, testAmount, testNetwork, testToken);
    ignore mgr.lock(nonce, testNetwork, testToken);
    mgr.setInFlight(nonce, charge);
    assert(mgr.takePending(nonce) == null);
    mgr.setPending(nonce, charge); // the first attempt's outcome was unknown
    assert(mgr.takePending(nonce) == ?charge);
  });

  test("2.21.0: dropPending removes the transfer and leaves the nonce locked", func() {
    // Mutation: dropPending also unlocks — the payer's next re-submit would start a NEW charge.
    let mgr = Nonce.NonceManager(testPrincipal);
    let nonce = mgr.generate(Time.now() + 300_000_000_000, testAmount, testNetwork, testToken);
    ignore mgr.lock(nonce, testNetwork, testToken);
    mgr.setPending(nonce, charge);
    ignore mgr.takePending(nonce);
    mgr.dropPending(nonce);
    assert(mgr.takePending(nonce) == null);
    assert(mgr.isLocked(nonce));
  });

  test("2.21.0: the clean-up keeps a locked nonce with a stored transfer until 24 h past its expiry", func() {
    // Mutations: no retention (the payer's re-submit after the clean-up is told to pay with a
    // fresh nonce); or retention for every locked nonce, whatever its outcome (locks that ended
    // unknown with no stored transfer, which anyone can create over HTTP, would pile up for a
    // day). The locks here are restored by loadStable, so their outcome is unknown (2.22.0).
    let now = Time.now();
    let SEC : Int = 1_000_000_000;
    let a = Blob.fromArray([1]); // expired 1 s ago, stored transfer: kept
    let b = Blob.fromArray([2]); // expired 25 h ago, stored transfer: removed
    let c = Blob.fromArray([3]); // expired 1 s ago, no stored transfer: removed
    let mgr = Nonce.NonceManager(testPrincipal);
    mgr.loadStable({
      nonces = [
        (a, (now - SEC, testAmount, testNetwork, testToken)),
        (b, (now - 25 * 3600 * SEC, testAmount, testNetwork, testToken)),
        (c, (now - SEC, testAmount, testNetwork, testToken)),
      ];
      counter = 0;
      lockedNonces = ?[a, b, c];
    });
    mgr.setPending(a, charge);
    mgr.setPending(b, charge);
    mgr.gcExpired();
    assert(mgr.isLocked(a));
    assert(mgr.takePending(a) == ?charge);
    // Checked out for a re-send (in flight), it is still kept: the clean-up running during the
    // re-send's await must not drop the lock.
    mgr.gcExpired();
    assert(mgr.isLocked(a));
    mgr.setPending(a, charge);
    assert(mgr.takePending(a) == ?charge);
    assert(not mgr.isLocked(b));
    assert(mgr.takePending(b) == null);
    assert(not mgr.isLocked(c));
  });

  test("2.22.0: a lock reads as in flight until marked unknown; the mark needs the lock and leaves with it", func() {
    // Mutations: let unlock keep the mark (a later attempt with the nonce reads as unknown while
    // in flight — the 'do NOT pay again' answer a stranger could trigger); or mark an unlocked
    // nonce.
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;
    let n = mgr.generate(expiry, testAmount, testNetwork, testToken);
    mgr.markOutcomeUnknown(n); // not locked: ignored
    assert not mgr.outcomeIsUnknown(n);
    ignore mgr.lock(n, testNetwork, testToken);
    assert not mgr.outcomeIsUnknown(n); // in flight
    mgr.markOutcomeUnknown(n);
    assert mgr.outcomeIsUnknown(n);
    mgr.unlock(n);
    ignore mgr.lock(n, testNetwork, testToken);
    assert not mgr.outcomeIsUnknown(n); // a new attempt: in flight again
  });

  test("2.22.0: a lock's holder needs the lock and leaves with it", func() {
    // Mutations: record a holder without a lock; or let unlock / consumeLocked keep it (a stale
    // holder would outlive its lock in the map).
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;
    let a = mgr.generate(expiry, testAmount, testNetwork, testToken);
    let b = mgr.generate(expiry, testAmount, testNetwork, testToken);
    mgr.setHolder(a, "icp:p"); // not locked: ignored
    assert not mgr.heldBy(a, "icp:p");
    ignore mgr.lock(a, testNetwork, testToken);
    ignore mgr.lock(b, testNetwork, testToken);
    mgr.setHolder(a, "icp:p");
    mgr.setHolder(b, "icp:p");
    assert mgr.heldBy(a, "icp:p") and not mgr.heldBy(a, "icp:q");
    mgr.unlock(a);
    mgr.consumeLocked(b);
    assert not mgr.heldBy(a, "icp:p");
    assert not mgr.heldBy(b, "icp:p");
  });

  test("2.22.0: the clean-up keeps a nonce whose settlement is in flight until 24 h past its expiry", func() {
    // Mutations: retain only nonces with a stored transfer, as in 2.21.0 — the clean-up running
    // during a setLedgerDedup charge's fee query drops the lock, the transfer stored after the
    // query is silently not stored, and the payer told to re-submit gets #expired; or retain an
    // in-flight lock for ever (one left by a trap would never be removed).
    let SEC : Int = 1_000_000_000;
    let now = Time.now();
    let mgr = Nonce.NonceManager(testPrincipal);
    let a = mgr.generate(now + 300 * SEC, testAmount, testNetwork, testToken); // in flight
    let b = mgr.generate(now + 300 * SEC, testAmount, testNetwork, testToken); // ended unknown
    let c = mgr.generate(now + 300 * SEC, testAmount, testNetwork, testToken); // never locked
    ignore mgr.lock(a, testNetwork, testToken);
    ignore mgr.lock(b, testNetwork, testToken);
    mgr.markOutcomeUnknown(b);
    mgr.gcExpiredAt(now + 301 * SEC);
    assert mgr.isLocked(a);
    assert not mgr.isLocked(b);
    assert mgr.lock(c, testNetwork, testToken) == null; // removed
    // The attempt's later bookkeeping still lands.
    mgr.setInFlight(a, charge);
    mgr.setPending(a, charge);
    assert mgr.takePending(a) == ?charge;
    mgr.unlock(a);
    ignore mgr.lock(a, testNetwork, testToken); // in flight again, nothing stored
    mgr.gcExpiredAt(now + 300 * SEC + Nonce.PENDING_RETENTION_NS + SEC);
    assert not mgr.isLocked(a);
  });

  test("2.21.0: unlock and consumeLocked drop the pending charge with the lock", func() {
    // Mutation: drop the `pending.delete` from unlock or consumeLocked.
    let mgr = Nonce.NonceManager(testPrincipal);
    let expiry = Time.now() + 300_000_000_000;
    let a = mgr.generate(expiry, testAmount, testNetwork, testToken);
    let b = mgr.generate(expiry, testAmount, testNetwork, testToken);
    ignore mgr.lock(a, testNetwork, testToken);
    ignore mgr.lock(b, testNetwork, testToken);
    mgr.setPending(a, charge);
    mgr.setPending(b, charge);
    mgr.unlock(a);
    mgr.consumeLocked(b);
    assert(mgr.takePending(a) == null);
    assert(mgr.takePending(b) == null);
  });

  test("locks whose outcome is unknown do not take up the room for quotes, up to a bound of their own", func() {
    // Mutations: count them with the quotes (the first quote below is evicted at once); or give
    // them room without a bound (the third lock then adds a place, and `second` is not evicted).
    let m = Nonce.NonceManagerWith(testPrincipal, 3, 2);
    let at = func(i : Nat) : Blob { m.generate(Time.now() + 600_000_000_000 + i, testAmount, testNetwork, testToken) };
    let kept = func(i : Nat) : Blob {
      let n = at(i);
      ignore m.lock(n, testNetwork, testToken);
      m.markOutcomeUnknown(n);
      n;
    };
    let a = kept(0);
    let b = kept(1);
    let first = at(2);
    let second = at(3);
    ignore at(4); // three quotes and two kept locks: full, nobody evicted
    assert m.peek(first, testNetwork, testToken) == #free(testAmount);
    ignore at(5);
    assert m.peek(first, testNetwork, testToken) == #invalid; // a fourth quote evicts the oldest one
    assert m.peek(second, testNetwork, testToken) == #free(testAmount);
    // The room for kept locks is used up, so this one counts with the quotes from now on.
    let c = kept(6); // evicts `second`
    assert m.peek(second, testNetwork, testToken) == #invalid;
    ignore at(7);
    ignore at(8);
    for (n in [a, b, c].vals()) { assert m.isLocked(n) };
    assert m.toStable().nonces.size() == 5; // never above maxQuotes + maxKeptLocks
  });
});
