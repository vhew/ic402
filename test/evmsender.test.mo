/// Unit tests for the EvmSender pure fee helpers (module scope).
/// These lock in the fee-data math, including the S16 10_000 gwei ceiling that
/// bounds an absurd base fee from a single hostile/buggy RPC provider once fee
/// data no longer requires strict multi-provider agreement.
import EvmSender "../src/ic402/EvmSender";
import EvmRpc "../src/ic402/EvmRpc";
import { test; suite } "mo:test";

suite("EvmSender fee helpers", func() {

  let CEILING = 10_000_000_000_000; // 10_000 gwei

  // feeFromBase: priority = base clamped to [1e6, 1.5 gwei]; maxFee = 2*base + priority.

  test("feeFromBase: base above 1.5 gwei caps the priority fee", func() {
    let (maxFee, priority) = EvmSender.feeFromBase(2_000_000_000); // 2 gwei
    assert(priority == 1_500_000_000);
    assert(maxFee == 2 * 2_000_000_000 + 1_500_000_000);
  });

  test("feeFromBase: mid base fee makes priority == base", func() {
    let (maxFee, priority) = EvmSender.feeFromBase(1_000_000_000); // 1 gwei
    assert(priority == 1_000_000_000);
    assert(maxFee == 2 * 1_000_000_000 + 1_000_000_000);
  });

  test("feeFromBase: tiny base fee floors the priority at 1e6", func() {
    let (maxFee, priority) = EvmSender.feeFromBase(500_000); // below 1e6
    assert(priority == 1_000_000);
    assert(maxFee == 2 * 500_000 + 1_000_000);
  });

  test("feeFromBase: clamps an absurd base fee to the 10_000 gwei ceiling (S16)", func() {
    // A hostile/buggy provider returns 10^30 wei; the clamp caps base at the ceiling
    // so maxFeePerGas can't be inflated into an unpayable upfront gas reservation.
    let (maxFee, priority) = EvmSender.feeFromBase(1_000_000_000_000_000_000_000_000_000_000);
    assert(priority == 1_500_000_000);
    assert(maxFee == 2 * CEILING + 1_500_000_000);
  });

  test("feeFromBase: a base fee exactly at the ceiling is unchanged", func() {
    let (maxFee, priority) = EvmSender.feeFromBase(CEILING);
    assert(priority == 1_500_000_000);
    assert(maxFee == 2 * CEILING + 1_500_000_000);
  });

  // latestBaseFee: prefer index 1 (forecast next block), then index 0, else null.

  test("latestBaseFee: prefers the forecast next-block base (index 1)", func() {
    let h : EvmRpc.FeeHistory = { reward = []; gasUsedRatio = []; oldestBlock = 0; baseFeePerGas = [111, 222] };
    switch (EvmSender.latestBaseFee(h)) { case (?b) { assert(b == 222) }; case null { assert(false) } };
  });

  test("latestBaseFee: falls back to the current block (index 0)", func() {
    let h : EvmRpc.FeeHistory = { reward = []; gasUsedRatio = []; oldestBlock = 0; baseFeePerGas = [333] };
    switch (EvmSender.latestBaseFee(h)) { case (?b) { assert(b == 333) }; case null { assert(false) } };
  });

  test("latestBaseFee: null on an empty array", func() {
    let h : EvmRpc.FeeHistory = { reward = []; gasUsedRatio = []; oldestBlock = 0; baseFeePerGas = [] };
    switch (EvmSender.latestBaseFee(h)) { case (?_) { assert(false) }; case null {} };
  });

  // SEC-2: robustBaseFee = lower median, so one outlier provider can't pick an unpayable gas fee.
  test("robustBaseFee: null on no data", func() {
    switch (EvmSender.robustBaseFee([])) { case (?_) { assert(false) }; case null {} };
  });
  test("robustBaseFee: single provider returns its value", func() {
    switch (EvmSender.robustBaseFee([100])) { case (?b) { assert(b == 100) }; case null { assert(false) } };
  });
  test("robustBaseFee: 2 providers take the LOWER (neutralises a high outlier)", func() {
    switch (EvmSender.robustBaseFee([100, 999_999_999])) { case (?b) { assert(b == 100) }; case null { assert(false) } };
    switch (EvmSender.robustBaseFee([999_999_999, 100])) { case (?b) { assert(b == 100) }; case null { assert(false) } };
  });
  test("agreedBaseFee: the lower median, only when another answer is within a factor of two of it", func() {
    // Mutations: return it without a second answer; compare in one direction only; count it as its
    // own support.
    assert EvmSender.agreedBaseFee([]) == null;
    assert EvmSender.agreedBaseFee([100]) == null; // nobody confirms it
    assert EvmSender.agreedBaseFee([100, 199]) == ?100;
    assert EvmSender.agreedBaseFee([100, 200]) == ?100;
    assert EvmSender.agreedBaseFee([100, 201]) == null;
    assert EvmSender.agreedBaseFee([0, 100]) == null; // one provider reporting no fee
    assert EvmSender.agreedBaseFee([0, 0]) == ?0; // a chain without one
    assert EvmSender.agreedBaseFee([0, 100, 110]) == ?100; // an outlier on either side
    assert EvmSender.agreedBaseFee([90, 100, 1_000_000_000_000]) == ?100;
    assert EvmSender.agreedBaseFee([1, 100, 10_000]) == null; // three answers, no two alike
  });
  test("robustBaseFee: 3 providers take the MIDDLE (ignore one high AND one low outlier)", func() {
    switch (EvmSender.robustBaseFee([100, 200, 300])) { case (?b) { assert(b == 200) }; case null { assert(false) } };
    // a hostile huge fee + a near-zero fee are both ignored
    switch (EvmSender.robustBaseFee([200, 1_000_000_000_000_000, 1])) { case (?b) { assert(b == 200) }; case null { assert(false) } };
  });
});

// 2.21.1: an eth_sendRawTransaction result is #err ("not broadcast — safe to retry") ONLY for
// failures raised before anything was sent. Everything after dispatch is #maybeSent: a send is
// not idempotent, so "nonce too low" can follow this very tx's inclusion (and with a 2-of-N
// threshold over the Ok statuses a third provider may have accepted it); a consistent RPC error
// still comes after dispatch.
suite("EvmSender.classifySend", func() {
  let H = "0xabc";
  func isMaybe(o : EvmSender.SendOutcome) : Bool { switch (o) { case (#maybeSent(m)) { m.txHash == H }; case (_) { false } } };
  func isErr(o : EvmSender.SendOutcome) : Bool { switch (o) { case (#err(_)) { true }; case (_) { false } } };

  test("accepted: the echoed hash, or the local hash when none is echoed", func() {
    assert(EvmSender.classifySend(#Consistent(#Ok(#Ok(?"0xdef"))), H) == #ok("0xdef"));
    assert(EvmSender.classifySend(#Consistent(#Ok(#Ok(null))), H) == #ok(H));
  });

  test("NonceTooLow may follow this tx's own inclusion: maybe sent, never a retry", func() {
    // Mutation: map NonceTooLow back to #err — the caller re-sends, a second transfer.
    assert(isMaybe(EvmSender.classifySend(#Consistent(#Ok(#NonceTooLow)), H)));
  });

  test("node and outcall errors come after dispatch: maybe sent", func() {
    // Mutation: map every consistent #Err to #err again.
    assert(isMaybe(EvmSender.classifySend(#Consistent(#Err(#JsonRpcError({ code = -32000; message = "x" }))), H)));
    assert(isMaybe(EvmSender.classifySend(#Consistent(#Err(#HttpOutcallError(#IcError({ code = #SysTransient; message = "timeout" })))), H)));
  });

  test("errors raised before any provider was called: not sent", func() {
    // Mutation: map provider/validation errors to #maybeSent — a failure that sent nothing would
    // park the payment instead of letting it be retried.
    assert(isErr(EvmSender.classifySend(#Consistent(#Err(#ProviderError(#ProviderNotFound))), H)));
    assert(isErr(EvmSender.classifySend(#Consistent(#Err(#ValidationError(#InvalidHex("x")))), H)));
    assert(isErr(EvmSender.classifySend(#Consistent(#Ok(#InsufficientFunds)), H)));
  });

  test("unchanged: NonceTooHigh and inconsistent providers are maybe sent", func() {
    assert(isMaybe(EvmSender.classifySend(#Consistent(#Ok(#NonceTooHigh)), H)));
    assert(isMaybe(EvmSender.classifySend(#Inconsistent([]), H)));
  });
});
