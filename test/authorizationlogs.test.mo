/// After a reverted EIP-3009 transfer whose authorization reads used: was it cancelled by the payer,
/// or executed by another transaction? (EvmSender.authorizationOutcome and its pure parts.) And the
/// verdict of one confirmTransaction receipt poll (EvmSender.receiptPollVerdict).
///
/// The wiring into Gateway.settle, the session-open deposit and reconcileEvmDeposit needs a
/// broadcast, so it is in test/evm-outbound.test.ts against the scriptable mock. Here: the event
/// topics, the filter and its window, the classification of every log shape, the reverted tx's
/// block, the poll verdict, and authorizationOutcome against an in-file fake EVM-RPC canister.
/// Each test names the mutation that turns it red.
import EvmSender "../src/ic402/EvmSender";
import EvmRpc "../src/ic402/EvmRpc";
import EvmUtils "../src/ic402/EvmUtils";
import EvmAddress "../src/ic402/EvmAddress";
import Principal "mo:base/Principal";
import Array "mo:base/Array";
import Nat8 "mo:base/Nat8";
import Text "mo:base/Text";
import { test; suite } "mo:test/async";

let token = "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"; // Base USDC
let authorizer = EvmUtils.hexToBytes("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266");
let payee = EvmUtils.hexToBytes("0x1111111111111111111111111111111111111111");
let other = EvmUtils.hexToBytes("0x2222222222222222222222222222222222222222");
let authNonce = Array.tabulate<Nat8>(32, func(i : Nat) : Nat8 { Nat8.fromNat(i + 1) });
let otherNonce = Array.tabulate<Nat8>(32, func(_ : Nat) : Nat8 { 9 });
let value = 1_000;

let AUTH_T = "0x000000000000000000000000f39fd6e51aad88f6f4ce6ab8827279cfffb92266";
let PAYEE_T = "0x0000000000000000000000001111111111111111111111111111111111111111";
let OTHER_T = "0x0000000000000000000000002222222222222222222222222222222222222222";
let NONCE_T = EvmUtils.bytesToHex(authNonce);
let OTHER_NONCE_T = EvmUtils.bytesToHex(otherNonce);
let USED = EvmSender.AUTHORIZATION_USED_TOPIC;
let CANCELED = EvmSender.AUTHORIZATION_CANCELED_TOPIC;
let TRANSFER = EvmSender.TRANSFER_TOPIC;
let TX = "0x00000000000000000000000000000000000000000000000000000000000c0ffe";
let TX2 = "0x00000000000000000000000000000000000000000000000000000000000beef0";

func word(n : Nat) : Text { EvmUtils.bytesToHex(EvmUtils.abiEncodeUint256(n)) };

func log(topics : [Text], index : Nat, data : Text) : EvmRpc.LogEntry {
  {
    transactionHash = ?TX; blockNumber = ?1_000; data; blockHash = ?"0x01"; transactionIndex = ?0;
    topics; address = token; logIndex = ?index; removed = false;
  };
};
let usedLog = log([USED, AUTH_T, NONCE_T], 7, "0x");
let canceledLog = log([CANCELED, AUTH_T, NONCE_T], 7, "0x");
let transferLog = log([TRANSFER, AUTH_T, PAYEE_T], 8, word(value));

func classify(logs : [EvmRpc.LogEntry]) : EvmSender.AuthorizationOutcome {
  EvmSender.classifyAuthorizationLogs(#Consistent(#Ok(logs)), token, authorizer, payee, value, authNonce);
};
func isUnknown(o : EvmSender.AuthorizationOutcome) : Bool {
  switch (o) { case (#unknown(_)) { true }; case (_) { false } };
};

let mined : EvmRpc.TransactionReceipt = {
  to = null; status = ?0; root = null; transactionHash = TX; blockNumber = 1_000_000; from = "0x01"; logs = [];
  blockHash = "0x02"; transactionIndex = 0; effectiveGasPrice = 1; logsBloom = "0x"; contractAddress = null;
  gasUsed = 1; cumulativeGasUsed = 1;
};

await suite("the token's EIP-3009 events: topics and filter", func() : async () {

  await test("the topics are the keccak256 of the EIP-3009 and ERC-20 event signatures", func() : async () {
    // Mutation: any digit of a topic constant, or "AuthorizationCancelled" (two l's).
    assert USED == EvmUtils.bytesToHex(EvmAddress.keccak256Text("AuthorizationUsed(address,bytes32)"));
    assert CANCELED == EvmUtils.bytesToHex(EvmAddress.keccak256Text("AuthorizationCanceled(address,bytes32)"));
    assert TRANSFER == EvmUtils.bytesToHex(EvmAddress.keccak256Text("Transfer(address,address,uint256)"));
  });

  await test("an address topic is the address left-padded to 32 bytes", func() : async () {
    // Mutation: right-pad, or no padding.
    assert EvmSender.addressTopic(authorizer) == AUTH_T;
  });

  await test("the filter: the token, [Used|Canceled|Transfer], [authorizer], [nonce|payee], 500 blocks up to the reverted tx's", func() : async () {
    // Mutation: drop or reorder a topic, filter another contract, widen or shift the window.
    let f = EvmSender.authorizationLogsFilter("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913", authorizer, payee, authNonce, 1_000_000);
    assert f.addresses == [token]; // canonical lower-case 0x form, whatever the spelling
    assert f.toBlock == ?#Number(1_000_000);
    assert f.fromBlock == ?#Number(999_501); // 500 blocks, both ends included
    assert f.topics == ?[[USED, CANCELED, TRANSFER], [AUTH_T], [NONCE_T, PAYEE_T]];
    assert EvmSender.AUTHORIZATION_LOG_WINDOW_BLOCKS == 500;
    // The address may come without its 0x prefix.
    assert EvmSender.authorizationLogsFilter("833589fcd6edb6e08f4c7c32d4f71b54bda02913", authorizer, payee, authNonce, 1).addresses == [token];
  });

  await test("near genesis the window starts at block 0", func() : async () {
    // Mutation: an off-by-one at the boundary (from = 1 at block 499, or 0 at block 500), or a
    // subtraction that traps below 500.
    assert EvmSender.authorizationLogsFilter(token, authorizer, payee, authNonce, 0).fromBlock == ?#Number(0);
    assert EvmSender.authorizationLogsFilter(token, authorizer, payee, authNonce, 100).fromBlock == ?#Number(0);
    assert EvmSender.authorizationLogsFilter(token, authorizer, payee, authNonce, 499).fromBlock == ?#Number(0);
    assert EvmSender.authorizationLogsFilter(token, authorizer, payee, authNonce, 500).fromBlock == ?#Number(1);
  });
});

await suite("the token's EIP-3009 events: classification", func() : async () {

  await test("one AuthorizationCanceled is #cancelled", func() : async () {
    // Mutation: read a cancellation as executed, or as unknown.
    assert classify([canceledLog]) == #cancelled;
    // Unrelated logs the filter can return (a transfer to the payee) do not change it.
    assert classify([transferLog, canceledLog]) == #cancelled;
  });

  await test("AuthorizationUsed followed in its tx by the signed transfer to the payee is #executed", func() : async () {
    // Mutation: #executed without the transfer, or swap #executed/#cancelled.
    assert classify([usedLog, transferLog]) == #executed;
    assert classify([transferLog, usedLog]) == #executed; // the order of the answer does not matter
  });

  await test("AuthorizationUsed without the signed transfer to the payee is #unknown: the payer may have used the nonce another way", func() : async () {
    // Mutation: drop any one of the transfer checks (topic, from, to, same tx, next index, value,
    // 32-byte data).
    assert isUnknown(classify([usedLog]));
    assert isUnknown(classify([usedLog, log([TRANSFER, AUTH_T, OTHER_T], 8, word(value))])); // paid someone else
    assert isUnknown(classify([usedLog, log([TRANSFER, OTHER_T, PAYEE_T], 8, word(value))])); // from someone else
    assert isUnknown(classify([usedLog, log([TRANSFER, AUTH_T, PAYEE_T], 8, word(value - 1))])); // another amount
    assert isUnknown(classify([usedLog, log([TRANSFER, AUTH_T, PAYEE_T], 9, word(value))])); // not the next log
    assert isUnknown(classify([usedLog, log([TRANSFER, AUTH_T, PAYEE_T], 6, word(value))])); // before it
    assert isUnknown(classify([usedLog, { transferLog with transactionHash = ?TX2 }])); // another tx
    assert isUnknown(classify([usedLog, log([CANCELED, AUTH_T, PAYEE_T], 8, word(value))])); // not a Transfer
    assert isUnknown(classify([usedLog, log([TRANSFER, AUTH_T, PAYEE_T], 8, "0x03e8")])); // not one word
  });

  await test("both events, or two of either, is #unknown", func() : async () {
    // Mutation: take the first or last event instead of refusing more than one.
    assert isUnknown(classify([usedLog, transferLog, canceledLog]));
    assert isUnknown(classify([canceledLog, usedLog, transferLog]));
    assert isUnknown(classify([canceledLog, { canceledLog with logIndex = ?9 }]));
    assert isUnknown(classify([usedLog, transferLog, { usedLog with transactionHash = ?TX2 }]));
  });

  await test("no event for this authorization is #unknown, whatever else matched", func() : async () {
    // Mutation: an empty answer read as cancelled (or executed); an event of another nonce or
    // authorizer counted.
    assert isUnknown(classify([]));
    assert isUnknown(classify([transferLog]));
    assert isUnknown(classify([log([CANCELED, AUTH_T, OTHER_NONCE_T], 7, "0x")]));
    assert isUnknown(classify([log([CANCELED, OTHER_T, NONCE_T], 7, "0x")]));
    // The filter's nonce position also admits the payee topic: an event "for nonce = payee" is not this one.
    assert isUnknown(classify([log([CANCELED, AUTH_T, PAYEE_T], 7, "0x")]));
  });

  await test("a malformed log is #unknown", func() : async () {
    // Mutation: skip a malformed log instead of refusing the answer (each line drops one check).
    assert isUnknown(classify([{ canceledLog with address = "0x2222222222222222222222222222222222222222" }])); // another contract
    assert isUnknown(classify([{ canceledLog with address = "0xzz" }]));
    assert isUnknown(classify([{ canceledLog with removed = true }])); // removed by a reorg
    assert isUnknown(classify([log([CANCELED, AUTH_T], 7, "0x")])); // two topics
    assert isUnknown(classify([log([CANCELED, AUTH_T, NONCE_T, NONCE_T], 7, "0x")])); // four
    assert isUnknown(classify([log([CANCELED, "0x01", NONCE_T], 7, "0x")])); // a short topic
    assert isUnknown(classify([{ canceledLog with transactionHash = null }]));
    assert isUnknown(classify([{ canceledLog with transactionHash = ?"0x01" }]));
    assert isUnknown(classify([{ canceledLog with logIndex = null }]));
    assert isUnknown(classify([{ canceledLog with blockNumber = null }])); // a pending log
    // A malformed log beside a good answer still refuses the whole answer.
    assert isUnknown(classify([usedLog, transferLog, { canceledLog with removed = true; topics = [CANCELED, AUTH_T, OTHER_NONCE_T] }]));
  });

  await test("an RPC error, or providers that disagree, is #unknown", func() : async () {
    // Mutation: fold an #Inconsistent answer by any provider's logs.
    let r1 = EvmSender.classifyAuthorizationLogs(#Consistent(#Err(#ProviderError(#NoPermission))), token, authorizer, payee, value, authNonce);
    switch (r1) { case (#unknown(m)) { assert Text.contains(m, #text "could not be read") }; case (_) { assert false } };
    let r2 = EvmSender.classifyAuthorizationLogs(#Inconsistent([(#EthSepolia(#Ankr), #Ok([canceledLog])), (#EthSepolia(#Sepolia), #Ok([canceledLog]))]), token, authorizer, payee, value, authNonce);
    switch (r2) { case (#unknown(m)) { assert Text.contains(m, #text "disagree") }; case (_) { assert false } };
  });
});

await suite("the reverted tx's block", func() : async () {

  await test("only an agreed, mined receipt with status 0 gives the block", func() : async () {
    // Mutation: accept a receipt with status 1 or none, or an #Inconsistent one.
    assert EvmSender.revertedBlock(#Consistent(#Ok(?mined))) == #ok(1_000_000);
    switch (EvmSender.revertedBlock(#Consistent(#Ok(?{ mined with status = ?1 })))) { case (#err(_)) {}; case (_) { assert false } };
    switch (EvmSender.revertedBlock(#Consistent(#Ok(?{ mined with status = null })))) { case (#err(_)) {}; case (_) { assert false } };
    switch (EvmSender.revertedBlock(#Consistent(#Ok(null)))) { case (#err(_)) {}; case (_) { assert false } };
    switch (EvmSender.revertedBlock(#Consistent(#Err(#ProviderError(#NoPermission))))) { case (#err(_)) {}; case (_) { assert false } };
    switch (EvmSender.revertedBlock(#Inconsistent([(#EthSepolia(#Ankr), #Ok(?mined)), (#EthSepolia(#Sepolia), #Ok(null))]))) { case (#err(_)) {}; case (_) { assert false } };
  });
});

await suite("confirmTransaction: one receipt poll's verdict", func() : async () {

  await test("mined: status 1 confirmed, status 0 reverted", func() : async () {
    // Mutation: swap them, or confirm a receipt without a status.
    assert EvmSender.receiptPollVerdict(#Consistent(#Ok(?{ mined with status = ?1 }))) == #confirmed;
    assert EvmSender.receiptPollVerdict(#Consistent(#Ok(?mined))) == #reverted;
  });

  await test("not mined yet, or a receipt without a status, is #pending", func() : async () {
    // Mutation: #err (or #confirmed) for an agreed "not mined", or a status-less receipt.
    assert EvmSender.receiptPollVerdict(#Consistent(#Ok(null))) == #pending;
    assert EvmSender.receiptPollVerdict(#Consistent(#Ok(?{ mined with status = null }))) == #pending;
    assert EvmSender.receiptPollVerdict(#Consistent(#Ok(?{ mined with status = ?2 }))) == #pending;
  });

  await test("an agreed provider error, or providers that disagree, is #err naming it — never #pending", func() : async () {
    // Mutation: fold either into #pending (the old behaviour), or drop the error's text.
    switch (EvmSender.receiptPollVerdict(#Consistent(#Err(#ProviderError(#NoPermission))))) {
      case (#err(m)) { assert Text.contains(m, #text "Provider: no permission") and Text.contains(m, #text "never re-broadcast") };
      case (_) { assert false };
    };
    switch (EvmSender.receiptPollVerdict(#Inconsistent([(#EthSepolia(#Ankr), #Ok(null)), (#EthSepolia(#Sepolia), #Ok(?mined))]))) {
      case (#err(m)) { assert Text.contains(m, #text "providers disagree") };
      case (_) { assert false };
    };
  });
});

// ── authorizationOutcome against a fake EVM-RPC canister: the receipt read for the block, then the
// log read with the filter. ──
let rpc = persistent actor {
  var receipt : EvmRpc.MultiGetTransactionReceiptResult = #Consistent(#Ok(null));
  var logs : EvmRpc.MultiGetLogsResult = #Consistent(#Ok([]));
  var receiptHash : ?Text = null;
  var filter : ?EvmRpc.GetLogsArgs = null;
  var logReads : Nat = 0;
  public func script(r : EvmRpc.MultiGetTransactionReceiptResult, l : EvmRpc.MultiGetLogsResult) : async () {
    receipt := r;
    logs := l;
    receiptHash := null;
    filter := null;
    logReads := 0;
  };
  public func seen() : async (?Text, ?EvmRpc.GetLogsArgs, Nat) { (receiptHash, filter, logReads) };
  public func eth_getTransactionReceipt(_s : EvmRpc.RpcServices, _c : ?EvmRpc.RpcConfig, h : Text) : async EvmRpc.MultiGetTransactionReceiptResult {
    receiptHash := ?h;
    receipt;
  };
  public func eth_getLogs(_s : EvmRpc.RpcServices, _c : ?EvmRpc.GetLogsRpcConfig, args : EvmRpc.GetLogsArgs) : async EvmRpc.MultiGetLogsResult {
    filter := ?args;
    logReads += 1;
    logs;
  };
};
let rpcText = Principal.toText(Principal.fromActor(rpc));

await suite("authorizationOutcome", func() : async () {
  let snd = EvmSender.EvmSender("k", ?rpcText);

  await test("reads the reverted tx's block, then the token's events over the 500 blocks up to it", func() : async () {
    // Mutation: read the logs without the block (or with another window), or another tx's receipt.
    await rpc.script(#Consistent(#Ok(?mined)), #Consistent(#Ok([canceledLog])));
    assert (await snd.authorizationOutcome(8453, token, authorizer, payee, value, authNonce, TX)) == #cancelled;
    let (h, f, n) = await rpc.seen();
    assert h == ?TX;
    assert n == 1;
    assert f == ?EvmSender.authorizationLogsFilter(token, authorizer, payee, authNonce, 1_000_000);
    await rpc.script(#Consistent(#Ok(?mined)), #Consistent(#Ok([usedLog, transferLog])));
    assert (await snd.authorizationOutcome(8453, token, authorizer, payee, value, authNonce, TX)) == #executed;
  });

  await test("no block, no log read: #unknown", func() : async () {
    // Mutation: fall back to some block when the receipt cannot be read again.
    await rpc.script(#Consistent(#Err(#ProviderError(#NoPermission))), #Consistent(#Ok([canceledLog])));
    assert isUnknown(await snd.authorizationOutcome(8453, token, authorizer, payee, value, authNonce, TX));
    let (_, f, n) = await rpc.seen();
    assert f == null and n == 0;
  });

  await test("malformed inputs or an unsupported chain are #unknown before any read", func() : async () {
    // Mutation: drop a size check (the filter would then name a truncated address or nonce).
    await rpc.script(#Consistent(#Ok(?mined)), #Consistent(#Ok([canceledLog])));
    assert isUnknown(await snd.authorizationOutcome(8453, token, [1, 2], payee, value, authNonce, TX));
    assert isUnknown(await snd.authorizationOutcome(8453, token, authorizer, [1, 2], value, authNonce, TX));
    assert isUnknown(await snd.authorizationOutcome(8453, token, authorizer, payee, value, [1, 2], TX));
    assert isUnknown(await snd.authorizationOutcome(8453, "0x1234", authorizer, payee, value, authNonce, TX));
    assert isUnknown(await snd.authorizationOutcome(999_999_999, token, authorizer, payee, value, authNonce, TX));
    let (h, _, n) = await rpc.seen();
    assert h == null and n == 0;
  });
});
