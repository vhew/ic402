/// ============================================================================
/// evm-rpc-mock — a hermetic TEST DOUBLE for the DFINITY EVM RPC canister.
///
/// ⚠️  TEST FIXTURE ONLY. Never deploy this to mainnet. The scriptable hooks are
///     intentionally unauthenticated so CI can drive them without controller
///     juggling; on a real network that would let anyone forge receipts.
///
/// WHY IT EXISTS (production-readiness item B3):
///   The EVM-outbound path — sign (tECDSA) → RLP → eth_sendRawTransaction →
///   poll eth_getTransactionReceipt → confirm / park / reconcile — could only be
///   exercised against a funded public testnet, so CI never gated it. This canister
///   implements the exact `EvmRpc.EvmRpcCanister` interface the library calls, with
///   canned, *scriptable* responses, so the whole state machine runs on a local
///   replica with NO funded account and NO HTTPS outcalls.
///
///   What stays REAL in the test: the canister-under-test still does genuine tECDSA
///   signing + RLP encoding; only the broadcast/confirm round-trip hits this mock.
///   We record every raw tx we were asked to broadcast so a test can assert the
///   bytes actually went out (and that we did not double-broadcast).
///
/// SCRIPTING (call before driving the canister-under-test):
///   setReceiptMode(#confirmed)               receipts report status=1 (mined OK)
///   setReceiptMode(#reverted)                receipts report status=0 (mined, reverted)
///   setReceiptMode(#pendingThenConfirmed n)  first n receipt polls => null (not yet
///                                            mined → caller parks); poll n+1 => status=1
///   setReceiptMode(#inconsistent)            providers disagree (one null, one mined) — no
///                                            answer (2.22.0 round 2)
///   setReceiptMode(#error)                   every provider errors — no answer
///   setFeeMode(#consistent)                  one agreed base fee
///   setFeeMode(#inconsistentOutlier)         three providers disagree, one a wild outlier,
///                                            so the caller's robust-median fee logic runs
///   setFeeMode(#unavailable)                 every provider errors → the send refuses
///                                            BEFORE broadcasting (2.22.0)
///   setSendMode(#ok | #nonceTooHigh | #nonceTooLow | #insufficientFunds
///               | #insufficientFundsInconsistent)
///                                            how eth_sendRawTransaction answers
///   setPendingNonce(?n)                      pin eth_getTransactionCount(#Pending) at n;
///                                            null (default) = advance by one per call
///   setNonceRereadMode(#ok | #error | #inconsistent | #hold)
///                                            2.27.0: how eth_getTransactionCount(#Pending)
///                                            answers once a raw tx has been sent since reset (the
///                                            library's re-read after a gas refusal): #ok (default)
///                                            as setPendingNonce says; #error: every provider
///                                            errors; #inconsistent: the providers disagree;
///                                            #hold: no answer (a minute at most) until the mode
///                                            changes, then as setPendingNonce says
///   setHoldReceipts(true | false)            2.27.0: while true, a receipt read is counted but
///                                            does not answer (a minute at most), so a caller with
///                                            a read wait set (Gateway.setReadWaits) times out
///   setLatestNonce(n)                        eth_getTransactionCount(#Latest) — the mined
///                                            count (default 0: nothing ever mined)
///   setAuthStateMode(#unused | #used | #error)
///                                            the authorizationState eth_call's answer
///   setSimulationMode(#ok | #reverted | #revertedInconsistent | #revertedUsed | #revertedSilent |
///                      #inconsistent | #error)
///                                            2.23.1: the answer to the eth_call that simulates
///                                            a transferWithAuthorization before signing
///                                            (told apart by its selector, 0xe3ee160e)
///   setHoldSimulations(true | false)         2.23.1: while true, a simulation is counted but
///                                            does not answer, so its caller stays in flight
///                                            (holding its payer slot) until set false (or
///                                            a minute passes)
///   setNonceReadFails(true | false)          while true, the providers disagree on the pending count
///   setLogsMode(#none | #cancelled | #cancelledOther | #executed v | #error | #inconsistent)
///                                            the eth_getLogs answer (the token's EIP-3009 events,
///                                            read after a reverted transfer whose authorization
///                                            reads used). #none (default): no log matches.
///                                            #cancelled: one AuthorizationCanceled for the filter's
///                                            (authorizer, nonce). #cancelledOther: the same for
///                                            another nonce, which says nothing about this one.
///                                            #executed v: AuthorizationUsed,
///                                            then a Transfer of v from the authorizer to the
///                                            filter's payee at the next log index of the same tx.
///                                            #error: every provider errors. #inconsistent: one
///                                            provider finds nothing, one the cancellation
///   setReceiptMode(#undecodable), setSendMode(#undecodable), setAuthStateMode(#undecodable)
///                                            answer with a value outside the EVM-RPC interface
///                                            (#MockUndecodable). The canister cannot decode it,
///                                            so it traps after its await, where no `catch` runs,
///                                            and the call that made the outcall is rejected. A
///                                            send in this mode is recorded first: it may have
///                                            reached a mempool
///
/// 2.23.1: eth_call rejects a `to` or `from` without the 0x prefix, as the real canister's Hex20
/// decoding does.
/// 2.23.1: like the real EVM-RPC canister, every method refuses a Threshold consensus without
/// `total` for default-provider services (#EthMainnet(null), #BaseMainnet(null), …) with
/// InvalidRpcConfig. ic402 sent exactly that from 2.1.0 to 2.23.0; this mock ignored the config,
/// so the hermetic suite never saw every call on those chains fail.
/// ============================================================================

import EvmRpc "../../src/ic402/EvmRpc";
import EvmAddress "../../src/ic402/EvmAddress";
import EvmUtils "../../src/ic402/EvmUtils";
import Nat "mo:base/Nat";
import Array "mo:base/Array";
import Text "mo:base/Text";
import Time "mo:base/Time";
import Debug "mo:base/Debug";

persistent actor EvmRpcMock {

  public type ReceiptMode = {
    #confirmed;
    #reverted;
    #pendingThenConfirmed : Nat;
    // 2.22.0 round 2: receipt reads that give NO answer — a mined tx read during provider lag or
    // an outage looks like this, and must never be reported as "not landed".
    #inconsistent;
    #error;
    // A reply the canister cannot decode (see the header).
    #undecodable;
  };

  // The replies of the methods with an #undecodable mode: the EVM-RPC result types plus one case the
  // library's mirrors (src/ic402/EvmRpc.mo) do not have. Candid decodes a variant by its case, so
  // every other answer still decodes at the mirror type.
  public type MockReceiptResult = {
    #Consistent : EvmRpc.GetTransactionReceiptResult;
    #Inconsistent : [(EvmRpc.RpcService, EvmRpc.GetTransactionReceiptResult)];
    #MockUndecodable;
  };
  public type MockSendResult = {
    #Consistent : EvmRpc.SendRawTransactionResult;
    #Inconsistent : [(EvmRpc.RpcService, EvmRpc.SendRawTransactionResult)];
    #MockUndecodable;
  };
  public type MockCallResult = {
    #Consistent : EvmRpc.CallResult;
    #Inconsistent : [(EvmRpc.RpcService, EvmRpc.CallResult)];
    #MockUndecodable;
  };

  public type FeeMode = {
    #consistent;
    #inconsistentOutlier;
    #inconsistentApart;
    // 2.22.0: no provider has fee data — the library refuses to broadcast (a pre-broadcast #err).
    #unavailable;
  };

  // 2.22.0: what eth_call (authorizationState) answers.
  public type AuthStateMode = {
    #unused;
    #used;
    #error;
    #undecodable; // a reply the canister cannot decode (see the header)
  };

  // What eth_getLogs answers (see the header).
  public type LogsMode = {
    #none;
    #cancelled;
    #cancelledOther; // the cancellation of another authorization (its nonce is not the filter's)
    #executed : Nat;
    #error;
    #inconsistent;
  };

  // 2.23.1: what the simulation (eth_call of transferWithAuthorization) answers. #reverted: every
  // provider reports the same revert. #revertedInconsistent: every provider reverts, in different
  // words. #revertedUsed: every provider reverts because the authorization was used. #revertedSilent:
  // every provider reverts and gives no reason. #inconsistent: one says it succeeds, one that it reverts. #error: no provider answers.
  public type SimulationMode = {
    #ok;
    #reverted;
    #revertedInconsistent;
    #revertedUsed;
    #revertedSilent;
    #inconsistent;
    #error;
  };

  // G5/G6: how eth_sendRawTransaction resolves. #ok = clean broadcast; #nonceTooHigh makes the
  // send AMBIGUOUS (#Consistent(#Ok(#NonceTooHigh))), which the library maps to #maybeSent — the
  // tx may have reached a mempool, so its hash must be preserved/tracked, not discarded as #err.
  public type NonceRereadMode = { #ok; #error; #inconsistent; #hold }; // 2.27.0

  public type SendMode = {
    #ok;
    #nonceTooHigh;
    // 2.21.1: NonceTooLow can follow the inclusion of this very tx (a send is not idempotent),
    // so the library maps it to #maybeSent too, never to a safe-to-retry failure.
    #nonceTooLow;
    // 2.22.0: the agreeing providers say the gas account is unfunded. The library re-reads the
    // pending nonce: moved past the tx → #maybeSent; not moved → #err (nothing broadcast).
    #insufficientFunds;
    // 2.23.2: the providers disagree — one says the gas account is unfunded, one fails — and none
    // accepted. The library reports #maybeSent, and stops the chain (gasShortageReported).
    #insufficientFundsInconsistent;
    // The raw tx is recorded, then the reply cannot be decoded (see the header).
    #undecodable;
  };

  // ── scriptable state ──
  var receiptMode : ReceiptMode = #confirmed;
  var feeMode : FeeMode = #consistent;
  var sendMode : SendMode = #ok;
  var receiptPolls : Nat = 0; // receipt polls since the last setReceiptMode/reset
  var nonce : Nat = 0; // monotonic, advances once per eth_getTransactionCount(#Pending) unless pinned
  var pendingNoncePin : ?Nat = null; // 2.22.0: pinned #Pending answer
  var latestNonce : Nat = 0; // 2.22.0: the #Latest (mined) count
  var authStateMode : AuthStateMode = #unused; // 2.22.0
  var ethCalls : Nat = 0; // 2.22.0: authorizationState eth_call count since reset
  var simulationMode : SimulationMode = #ok; // 2.23.1
  var simulations : Nat = 0; // 2.23.1: simulation eth_calls since reset
  var lastSimulation : ?{ to : ?Text; from : ?Text; gas : ?Nat; input : Text } = null; // 2.23.1
  var holdSimulations : Bool = false; // 2.23.1
  var sentTxs : [Text] = []; // every raw tx we were asked to broadcast, in order
  var logsMode : LogsMode = #none;
  var logsCalls : Nat = 0; // eth_getLogs calls since reset
  var lastLogsFilter : ?EvmRpc.GetLogsArgs = null;
  var lastReceiptHash : ?Text = null; // the tx hash of the last receipt read
  var nonceRereadMode : NonceRereadMode = #ok; // 2.27.0
  var holdReceipts : Bool = false; // 2.27.0
  var nonceReadFails : Bool = false;

  // ── test hooks (open by design — see header warning) ──

  public func setReceiptMode(m : ReceiptMode) : async () {
    receiptMode := m;
    receiptPolls := 0;
  };

  public func setFeeMode(m : FeeMode) : async () { feeMode := m };

  public func setSendMode(m : SendMode) : async () { sendMode := m };

  public func setPendingNonce(n : ?Nat) : async () { pendingNoncePin := n };

  public func setLatestNonce(n : Nat) : async () { latestNonce := n };

  public func setAuthStateMode(m : AuthStateMode) : async () { authStateMode := m };

  public func setSimulationMode(m : SimulationMode) : async () { simulationMode := m };

  public func setHoldSimulations(b : Bool) : async () { holdSimulations := b };

  public func setLogsMode(m : LogsMode) : async () { logsMode := m };

  public func setNonceRereadMode(m : NonceRereadMode) : async () { nonceRereadMode := m };

  public func setHoldReceipts(b : Bool) : async () { holdReceipts := b };

  /// While true, the providers disagree on every #Pending count, also before the first send.
  public func setNonceReadFails(b : Bool) : async () { nonceReadFails := b };

  // A held simulation waits one consensus round per check (raw_rand answers in the next round). A
  // self-call loop would also wait, but a replica can run many self-calls in one round, starving
  // the other canisters of execution.
  transient let management : actor { raw_rand : () -> async Blob } = actor "aaaaa-aa";

  /// Reset to a pristine confirmed/consistent fixture and forget sent txs.
  public func reset() : async () {
    receiptMode := #confirmed;
    feeMode := #consistent;
    sendMode := #ok;
    receiptPolls := 0;
    nonce := 0;
    pendingNoncePin := null;
    latestNonce := 0;
    authStateMode := #unused;
    ethCalls := 0;
    simulationMode := #ok;
    simulations := 0;
    lastSimulation := null;
    holdSimulations := false;
    sentTxs := [];
    logsMode := #none;
    logsCalls := 0;
    lastLogsFilter := null;
    lastReceiptHash := null;
    nonceRereadMode := #ok;
    holdReceipts := false;
    nonceReadFails := false;
  };

  public query func getSentTxs() : async [Text] { sentTxs };
  public query func sentTxCount() : async Nat { sentTxs.size() };
  public query func getReceiptPolls() : async Nat { receiptPolls };
  public query func getEthCalls() : async Nat { ethCalls };
  public query func getSimulations() : async Nat { simulations };
  public query func getLastSimulation() : async ?{ to : ?Text; from : ?Text; gas : ?Nat; input : Text } { lastSimulation };
  public query func getLogsCalls() : async Nat { logsCalls };
  public query func getLastLogsFilter() : async ?EvmRpc.GetLogsArgs { lastLogsFilter };
  public query func getLastReceiptHash() : async ?Text { lastReceiptHash };

  // 2.23.1: what the real EVM-RPC canister answers to a Threshold without `total` on its default
  // providers (it needs to know how many to query).
  func configError(services : EvmRpc.RpcServices, config : ?EvmRpc.RpcConfig) : ?EvmRpc.RpcError {
    let defaults = switch (services) {
      case (#EthMainnet(null)) { true };
      case (#EthSepolia(null)) { true };
      case (#ArbitrumOne(null)) { true };
      case (#BaseMainnet(null)) { true };
      case (#OptimismMainnet(null)) { true };
      case (_) { false };
    };
    switch (config) {
      case (?{ responseConsensus = ?#Threshold({ total = null }) }) {
        if (defaults) { ?#ProviderError(#InvalidRpcConfig("total must be specified when using default providers")) } else { null };
      };
      case (_) { null };
    };
  };

  // ── EvmRpc.EvmRpcCanister interface (the 6 methods the library calls) ──

  public func eth_sendRawTransaction(
    services : EvmRpc.RpcServices,
    config : ?EvmRpc.RpcConfig,
    rawTx : Text,
  ) : async MockSendResult {
    switch (configError(services, config)) { case (?e) { return #Consistent(#Err(e)) }; case (null) {} };
    sentTxs := Array.append(sentTxs, [rawTx]);
    switch (sendMode) {
      case (#undecodable) { #MockUndecodable };
      // G5/G6: ambiguous broadcast — the raw tx was recorded (it may have reached a mempool), but
      // the RPC reports NonceTooHigh, which the library maps to #maybeSent(txHash). The caller must
      // preserve the hash (poll/track) rather than treat it as a clean, safe-to-retry failure.
      case (#nonceTooHigh) { #Consistent(#Ok(#NonceTooHigh)) };
      case (#nonceTooLow) { #Consistent(#Ok(#NonceTooLow)) };
      case (#insufficientFunds) { #Consistent(#Ok(#InsufficientFunds)) };
      case (#insufficientFundsInconsistent) {
        #Inconsistent([(#Provider(1 : Nat64), #Ok(#InsufficientFunds)), (#Provider(2 : Nat64), #Err(#JsonRpcError({ code = -32000; message = "upstream request timed out" })))]);
      };
      case (#ok) { #Consistent(#Ok(#Ok(?EvmUtils.bytesToHex(EvmAddress.keccak256(EvmUtils.hexToBytes(rawTx)))))) };
    };
  };

  public func eth_getTransactionCount(
    services : EvmRpc.RpcServices,
    config : ?EvmRpc.RpcConfig,
    args : EvmRpc.GetTransactionCountArgs,
  ) : async EvmRpc.MultiGetTransactionCountResult {
    switch (configError(services, config)) { case (?e) { return #Consistent(#Err(e)) }; case (null) {} };
    if (args.block != #Latest and nonceReadFails) { return #Inconsistent([(#EthSepolia(#Sepolia), #Ok(7)), (#EthSepolia(#Ankr), #Ok(8))]) };
    // 2.27.0: once a tx has been sent, the pending nonce can be scripted unreadable.
    if (args.block != #Latest and sentTxs.size() > 0) {
      switch (nonceRereadMode) {
        case (#ok) {};
        case (#hold) {
          let deadline = Time.now() + 60_000_000_000; // never hold past a minute
          while (nonceRereadMode == #hold and Time.now() < deadline) { ignore await management.raw_rand() };
        };
        case (#error) { return #Consistent(#Err(#JsonRpcError({ code = -32000 : Int64; message = "upstream request timed out" }))) };
        case (#inconsistent) {
          return #Inconsistent([
            (#EthSepolia(#Sepolia), #Ok(7)),
            (#EthSepolia(#Ankr), #Err(#JsonRpcError({ code = -32000 : Int64; message = "upstream request timed out" }))),
          ]);
        };
      };
    };
    switch (args.block, pendingNoncePin) {
      case (#Latest, _) { #Consistent(#Ok(latestNonce)) };
      case (_, ?p) { #Consistent(#Ok(p)) };
      case (_, null) {
        let n = nonce;
        nonce += 1;
        #Consistent(#Ok(n));
      };
    };
  };

  public func eth_getTransactionReceipt(
    services : EvmRpc.RpcServices,
    config : ?EvmRpc.RpcConfig,
    txHash : Text,
  ) : async MockReceiptResult {
    switch (configError(services, config)) { case (?e) { return #Consistent(#Err(e)) }; case (null) {} };
    receiptPolls += 1;
    lastReceiptHash := ?txHash;
    let deadline = Time.now() + 60_000_000_000; // 2.27.0: never hold past a minute
    while (holdReceipts and Time.now() < deadline) { ignore await management.raw_rand() };
    switch (receiptMode) {
      case (#undecodable) { #MockUndecodable };
      case (#confirmed) { #Consistent(#Ok(?receipt(txHash, 1))) };
      case (#reverted) { #Consistent(#Ok(?receipt(txHash, 0))) };
      case (#pendingThenConfirmed(n)) {
        // First n polls: not yet mined (null) → caller should park. Then: mined OK.
        if (receiptPolls > n) { #Consistent(#Ok(?receipt(txHash, 1))) } else {
          #Consistent(#Ok(null));
        };
      };
      case (#inconsistent) {
        #Inconsistent([
          (#EthSepolia(#Sepolia), #Ok(null)),
          (#EthSepolia(#Ankr), #Ok(?receipt(txHash, 1))),
        ]);
      };
      case (#error) { #Consistent(#Err(#ProviderError(#NoPermission))) };
    };
  };

  public func eth_feeHistory(
    services : EvmRpc.RpcServices,
    config : ?EvmRpc.RpcConfig,
    _args : EvmRpc.FeeHistoryArgs,
  ) : async EvmRpc.MultiFeeHistoryResult {
    switch (configError(services, config)) { case (?e) { return #Consistent(#Err(e)) }; case (null) {} };
    let normal : EvmRpc.FeeHistory = feeHistory(1_000_000_000); // 1 gwei
    switch (feeMode) {
      case (#consistent) { #Consistent(#Ok(normal)) };
      case (#inconsistentOutlier) {
        // Three providers differ; one returns a 9000-gwei outlier. The caller must NOT pick the
        // outlier as the base fee, and may go by the two that are close.
        let outlier : EvmRpc.FeeHistory = feeHistory(9_000_000_000_000);
        #Inconsistent([
          (#EthSepolia(#Sepolia), #Ok(normal)),
          (#EthSepolia(#Ankr), #Ok(outlier)),
          (#EthSepolia(#BlockPi), #Ok(feeHistory(1_100_000_000))),
        ]);
      };
      case (#inconsistentApart) {
        // Two answers far apart: nothing says which one is right.
        #Inconsistent([
          (#EthSepolia(#Sepolia), #Ok(feeHistory(1))),
          (#EthSepolia(#Ankr), #Ok(normal)),
        ]);
      };
      case (#unavailable) { #Consistent(#Err(#ProviderError(#NoPermission))) };
    };
  };

  // The library makes two eth_calls. 2.23.1: a simulation of transferWithAuthorization (selector
  // 0xe3ee160e) before signing an inbound transfer — answered per simulationMode. 2.22.0: the
  // EIP-3009 view authorizationState(authorizer, nonce), read after an inbound transfer reverted —
  // one ABI bool word (or an error) per authStateMode.
  public func eth_call(
    services : EvmRpc.RpcServices,
    config : ?EvmRpc.RpcConfig,
    args : EvmRpc.CallArgs,
  ) : async MockCallResult {
    switch (configError(services, config)) { case (?e) { return #Consistent(#Err(e)) }; case (null) {} };
    // 2.23.1: the real canister decodes `to` and `from` as Hex20, which needs the 0x prefix; a
    // value without it fails the call itself (a reject here, as there).
    for (a in [args.transaction.to, args.transaction.from].values()) {
      switch (a) { case (?t) { if (not Text.startsWith(t, #text "0x")) { Debug.trap("Hex20: a 0x prefix is required") } }; case (null) {} };
    };
    let input = switch (args.transaction.input) { case (?i) { i }; case (null) { "" } };
    if (Text.startsWith(Text.toLowercase(input), #text "0xe3ee160e")) {
      simulations += 1;
      lastSimulation := ?{ to = args.transaction.to; from = args.transaction.from; gas = args.transaction.gas; input };
      let deadline = Time.now() + 60_000_000_000; // never hold past a minute (a test that died mid-hold)
      while (holdSimulations and Time.now() < deadline) { ignore await management.raw_rand() };
      let revert = #JsonRpcError({ code = 3 : Int64; message = "execution reverted: FiatTokenV2: transfer amount exceeds balance" });
      return switch (simulationMode) {
        case (#ok) { #Consistent(#Ok("0x")) };
        case (#reverted) { #Consistent(#Err(revert)) };
        case (#revertedUsed) { #Consistent(#Err(#JsonRpcError({ code = 3 : Int64; message = "execution reverted: FiatTokenV2: authorization is used or canceled" }))) };
        case (#revertedSilent) { #Consistent(#Err(#JsonRpcError({ code = 3 : Int64; message = "execution reverted" }))) };
        case (#revertedInconsistent) {
          #Inconsistent([
            (#EthSepolia(#Sepolia), #Err(revert)),
            (#EthSepolia(#Ankr), #Err(#JsonRpcError({ code = -32000 : Int64; message = "execution reverted" }))),
          ]);
        };
        case (#inconsistent) {
          #Inconsistent([
            (#EthSepolia(#Sepolia), #Ok("0x")),
            (#EthSepolia(#Ankr), #Err(revert)),
          ]);
        };
        case (#error) { #Consistent(#Err(#ProviderError(#NoPermission))) };
      };
    };
    ethCalls += 1;
    switch (authStateMode) {
      case (#unused) { #Consistent(#Ok("0x0000000000000000000000000000000000000000000000000000000000000000")) };
      case (#used) { #Consistent(#Ok("0x0000000000000000000000000000000000000000000000000000000000000001")) };
      case (#error) { #Consistent(#Err(#ProviderError(#NoPermission))) };
      case (#undecodable) { #MockUndecodable };
    };
  };

  // The token's EIP-3009 events, per logsMode, shaped by the filter the library sent: topic
  // position 1 holds the authorizer, position 2 the nonce and then the payee. The topics are
  // written out here rather than taken from the library, so the mock checks its constants.
  public func eth_getLogs(
    services : EvmRpc.RpcServices,
    config : ?EvmRpc.GetLogsRpcConfig,
    args : EvmRpc.GetLogsArgs,
  ) : async EvmRpc.MultiGetLogsResult {
    let asRpcConfig : ?EvmRpc.RpcConfig = switch (config) {
      case (?c) { ?{ responseSizeEstimate = c.responseSizeEstimate; responseConsensus = c.responseConsensus } };
      case (null) { null };
    };
    switch (configError(services, asRpcConfig)) { case (?e) { return #Consistent(#Err(e)) }; case (null) {} };
    logsCalls += 1;
    lastLogsFilter := ?args;
    let topics = switch (args.topics) { case (?t) { t }; case (null) { [] } };
    if (topics.size() < 3 or topics[1].size() < 1 or topics[2].size() < 2 or args.addresses.size() < 1) {
      return #Consistent(#Ok([]));
    };
    let (authorizer, nonceTopic, payee) = (topics[1][0], topics[2][0], topics[2][1]);
    let USED = "0x98de503528ee59b575ef0c0a2576a82497bfc029a5685b209e9ec333479b10a5";
    let CANCELED = "0x1cdd46ff242716cdaa72d159d339a485b3438398348d68f09d7c8c0a59353d81";
    let TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
    func log(t : [Text], index : Nat, data : Text) : EvmRpc.LogEntry {
      {
        transactionHash = ?LOG_TX; blockNumber = ?Nat.sub(RECEIPT_BLOCK, 3); data; blockHash = ?"0x0000000000000000000000000000000000000000000000000000000000000def";
        transactionIndex = ?2; topics = t; address = args.addresses[0]; logIndex = ?index; removed = false;
      };
    };
    let cancel = log([CANCELED, authorizer, nonceTopic], 7, "0x");
    switch (logsMode) {
      case (#none) { #Consistent(#Ok([])) };
      case (#cancelled) { #Consistent(#Ok([cancel])) };
      case (#cancelledOther) { #Consistent(#Ok([log([CANCELED, authorizer, LOG_TX], 7, "0x")])) };
      case (#executed(v)) { #Consistent(#Ok([log([USED, authorizer, nonceTopic], 7, "0x"), log([TRANSFER, authorizer, payee], 8, word(v))])) };
      case (#error) { #Consistent(#Err(#ProviderError(#NoPermission))) };
      case (#inconsistent) { #Inconsistent([(#EthSepolia(#Sepolia), #Ok([])), (#EthSepolia(#Ankr), #Ok([cancel]))]) };
    };
  };

  // ── helpers ──

  // The block every mined receipt reports, and the tx of the events eth_getLogs returns.
  let RECEIPT_BLOCK : Nat = 24_000_000;
  let LOG_TX : Text = "0x00000000000000000000000000000000000000000000000000000000000c0ffe";

  // A uint256 as one 32-byte ABI word (0x + 64 hex digits).
  func word(n : Nat) : Text {
    let digits = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"];
    var s = "";
    var x = n;
    while (x > 0) { s := digits[x % 16] # s; x /= 16 };
    while (s.size() < 64) { s := "0" # s };
    "0x" # s;
  };

  func feeHistory(baseFee : Nat) : EvmRpc.FeeHistory {
    {
      reward = [];
      gasUsedRatio = [0.5];
      oldestBlock = 100;
      baseFeePerGas = [baseFee, baseFee]; // [current, next-block forecast]
    };
  };

  func receipt(txHash : Text, status : Nat) : EvmRpc.TransactionReceipt {
    {
      to = ?"0x0000000000000000000000000000000000000001";
      status = ?status;
      root = null;
      transactionHash = txHash;
      blockNumber = RECEIPT_BLOCK;
      from = "0x0000000000000000000000000000000000000002";
      logs = [];
      blockHash = "0x0000000000000000000000000000000000000000000000000000000000000abc";
      transactionIndex = 0;
      effectiveGasPrice = 1_000_000_000;
      logsBloom = "0x00";
      contractAddress = null;
      gasUsed = 80_000;
      cumulativeGasUsed = 80_000;
    };
  };
};
