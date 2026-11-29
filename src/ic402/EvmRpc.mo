/// ic402 — Shared EVM RPC canister types and chain configuration.
///
/// Provides the Candid-compatible types for the DFINITY EVM RPC Canister
/// (7hfb6-caaaa-aaaar-qadga-cai) and chain-to-RPC-service mappings.
/// Used by both EvmVerify (payment verification) and Identity (tx signing).

import Nat "mo:base/Nat";

module {

  // ═══════════════════════════════════════════════════════════════════════
  // Core types (from evm_rpc.did)
  // ═══════════════════════════════════════════════════════════════════════

  /// EVM log entry from transaction receipt.
  public type LogEntry = {
    transactionHash : ?Text;
    blockNumber : ?Nat;
    data : Text;
    blockHash : ?Text;
    transactionIndex : ?Nat;
    topics : [Text];
    address : Text;
    logIndex : ?Nat;
    removed : Bool;
  };

  /// EVM transaction receipt.
  public type TransactionReceipt = {
    to : ?Text;
    status : ?Nat;
    root : ?Text;
    transactionHash : Text;
    blockNumber : Nat;
    from : Text;
    logs : [LogEntry];
    blockHash : Text;
    transactionIndex : Nat;
    effectiveGasPrice : Nat;
    logsBloom : Text;
    contractAddress : ?Text;
    gasUsed : Nat;
    cumulativeGasUsed : Nat;
  };

  /// EVM RPC error — a FAITHFUL mirror of evm_rpc.did's RpcError. These types MUST match the
  /// canister's wire types exactly: a multi-provider response is Candid-decoded WHOLE before our
  /// consensus logic ever runs, so if ANY single provider returns ProviderError / HttpOutcallError
  /// / ValidationError (all of which are VARIANTS on the wire, not flat {code;message} records) the
  /// entire decode TRAPS when the arm is mis-typed. That is exactly what made openSession fail with
  /// "unexpected IDL type when parsing {code : Int32; message : Text}" whenever a provider hit a
  /// transient JSON-RPC / HTTP-outcall error — even though 2-of-3 consensus would otherwise tolerate it.
  public type RejectionCode = {
    #NoError;
    #SysFatal;
    #SysTransient;
    #DestinationInvalid;
    #CanisterReject;
    #CanisterError;
    #Unknown;
  };

  /// Provider-level error from the EVM-RPC canister (cycles, missing/unknown provider, permission, bad config).
  public type ProviderError = {
    #TooFewCycles : { expected : Nat; received : Nat };
    #MissingRequiredProvider;
    #ProviderNotFound;
    #NoPermission;
    #InvalidRpcConfig : Text;
  };

  /// Request-validation error from the EVM-RPC canister (bad custom config, malformed hex).
  public type ValidationError = {
    #Custom : Text;
    #InvalidHex : Text;
  };

  /// HTTPS-outcall transport error: an IC reject, or a malformed JSON-RPC HTTP response.
  public type HttpOutcallError = {
    #IcError : { code : RejectionCode; message : Text };
    #InvalidHttpJsonRpcResponse : { status : Nat16; body : Text; parsingError : ?Text };
  };

  /// A JSON-RPC error object returned by an EVM node (code + message).
  public type JsonRpcError = { code : Int64; message : Text };

  /// Union of every EVM-RPC failure mode — a faithful mirror of evm_rpc.did so a
  /// multi-provider response Candid-decodes without trapping (see the note above).
  public type RpcError = {
    #JsonRpcError : JsonRpcError;
    #ProviderError : ProviderError;
    #ValidationError : ValidationError;
    #HttpOutcallError : HttpOutcallError;
  };

  // ── Service variants ──

  /// Ethereum mainnet RPC service endpoints.
  public type EthMainnetService = {
    #Alchemy; #Ankr; #BlockPi; #Cloudflare; #PublicNode; #Llama;
  };

  /// Ethereum Sepolia testnet RPC service endpoints.
  public type EthSepoliaService = {
    #Alchemy; #Ankr; #BlockPi; #PublicNode; #Sepolia;
  };

  /// Layer-2 mainnet RPC service endpoints (Base, Optimism, Arbitrum).
  public type L2MainnetService = {
    #Alchemy; #Ankr; #BlockPi; #PublicNode; #Llama;
  };

  /// Custom RPC endpoint with URL and optional headers.
  public type RpcApi = {
    url : Text;
    headers : ?[{ name : Text; value : Text }];
  };

  /// Multi-provider RPC service selection for a chain.
  public type RpcServices = {
    #Custom : { chainId : Nat64; services : [RpcApi] };
    #EthSepolia : ?[EthSepoliaService];
    #EthMainnet : ?[EthMainnetService];
    #ArbitrumOne : ?[L2MainnetService];
    #BaseMainnet : ?[L2MainnetService];
    #OptimismMainnet : ?[L2MainnetService];
  };

  /// Single RPC service endpoint selector.
  public type RpcService = {
    #Provider : Nat64;
    #Custom : RpcApi;
    #EthSepolia : EthSepoliaService;
    #EthMainnet : EthMainnetService;
    #ArbitrumOne : L2MainnetService;
    #BaseMainnet : L2MainnetService;
    #OptimismMainnet : L2MainnetService;
  };

  /// Multi-provider consensus strategy for RPC responses.
  public type ConsensusStrategy = {
    #Equality;
    #Threshold : { total : ?Nat8; min : Nat8 };
  };

  /// Configuration for EVM RPC requests (response size, consensus).
  public type RpcConfig = {
    responseSizeEstimate : ?Nat64;
    responseConsensus : ?ConsensusStrategy;
  };

  // ── Transaction receipt ──

  /// Result of a single-provider transaction receipt query.
  public type GetTransactionReceiptResult = {
    #Ok : ?TransactionReceipt;
    #Err : RpcError;
  };

  /// Multi-provider consensus result for transaction receipt queries.
  public type MultiGetTransactionReceiptResult = {
    #Consistent : GetTransactionReceiptResult;
    #Inconsistent : [(RpcService, GetTransactionReceiptResult)];
  };

  // ── Transaction count (nonce) ──

  /// Ethereum block reference tag.
  public type BlockTag = {
    #Earliest; #Safe; #Finalized; #Latest; #Number : Nat; #Pending;
  };

  /// Arguments for eth_getTransactionCount (nonce query).
  public type GetTransactionCountArgs = {
    address : Text;
    block : BlockTag;
  };

  /// Result of a single-provider transaction count query.
  public type GetTransactionCountResult = {
    #Ok : Nat;
    #Err : RpcError;
  };

  /// Multi-provider consensus result for transaction count queries.
  public type MultiGetTransactionCountResult = {
    #Consistent : GetTransactionCountResult;
    #Inconsistent : [(RpcService, GetTransactionCountResult)];
  };

  // ── Send raw transaction ──

  /// Status of a raw transaction submission.
  public type SendRawTransactionStatus = {
    #Ok : ?Text;
    #NonceTooLow;
    #NonceTooHigh;
    #InsufficientFunds;
  };

  /// Result of a single-provider raw transaction submission.
  public type SendRawTransactionResult = {
    #Ok : SendRawTransactionStatus;
    #Err : RpcError;
  };

  /// Multi-provider consensus result for raw transaction submissions.
  public type MultiSendRawTransactionResult = {
    #Consistent : SendRawTransactionResult;
    #Inconsistent : [(RpcService, SendRawTransactionResult)];
  };

  // ── Fee history ──

  /// Arguments for eth_feeHistory query.
  public type FeeHistoryArgs = {
    blockCount : Nat;
    newestBlock : BlockTag;
    rewardPercentiles : ?[Nat8];
  };

  /// EVM fee history data (base fees, gas ratios, rewards).
  public type FeeHistory = {
    reward : [[Nat]];
    gasUsedRatio : [Float];
    oldestBlock : Nat;
    baseFeePerGas : [Nat];
  };

  /// Result of a single-provider fee history query.
  public type FeeHistoryResult = {
    #Ok : FeeHistory;
    #Err : RpcError;
  };

  /// Multi-provider consensus result for fee history queries.
  public type MultiFeeHistoryResult = {
    #Consistent : FeeHistoryResult;
    #Inconsistent : [(RpcService, FeeHistoryResult)];
  };

  // ── eth_call (2.22.0: reads an EIP-3009 authorizationState after a reverted transfer; 2.23.1: simulates a transferWithAuthorization before signing) ──

  /// EIP-2930 access-list entry — mirror of evm_rpc.did.
  public type AccessListEntry = { address : Text; storageKeys : [Text] };

  /// eth_call transaction request — a faithful mirror of evm_rpc.did's TransactionRequest (every
  /// field optional). `type_` is Candid `type`. ic402 sets only `to` and `input`.
  public type TransactionRequest = {
    type_ : ?Text;
    nonce : ?Nat;
    to : ?Text;
    from : ?Text;
    gas : ?Nat;
    value : ?Nat;
    input : ?Text;
    gasPrice : ?Nat;
    maxPriorityFeePerGas : ?Nat;
    maxFeePerGas : ?Nat;
    maxFeePerBlobGas : ?Nat;
    accessList : ?[AccessListEntry];
    blobVersionedHashes : ?[Text];
    blobs : ?[Text];
    chainId : ?Nat;
  };

  /// Arguments for eth_call.
  public type CallArgs = { transaction : TransactionRequest; block : ?BlockTag };

  /// Result of a single-provider eth_call: the hex-encoded return data.
  public type CallResult = { #Ok : Text; #Err : RpcError };

  /// Multi-provider consensus result for eth_call.
  public type MultiCallResult = {
    #Consistent : CallResult;
    #Inconsistent : [(RpcService, CallResult)];
  };

  // ── eth_getLogs (reads a token's EIP-3009 events after a reverted transfer: was the authorization cancelled, or executed by another transaction?) ──

  /// One topic position of an eth_getLogs filter: a log matches when its topic there is any of
  /// these 32-byte hex values. Mirror of evm_rpc.did's `Topic = vec text`.
  public type Topic = [Text];

  /// Arguments for eth_getLogs — mirror of evm_rpc.did's GetLogsArgs.
  public type GetLogsArgs = {
    fromBlock : ?BlockTag;
    toBlock : ?BlockTag;
    addresses : [Text];
    topics : ?[Topic];
  };

  /// eth_getLogs config — mirror of evm_rpc.did's GetLogsRpcConfig: RpcConfig plus
  /// `maxBlockRange`, the widest range of blocks the canister lets one call ask for (default 500).
  public type GetLogsRpcConfig = {
    responseSizeEstimate : ?Nat64;
    responseConsensus : ?ConsensusStrategy;
    maxBlockRange : ?Nat32;
  };

  /// Result of a single-provider eth_getLogs.
  public type GetLogsResult = { #Ok : [LogEntry]; #Err : RpcError };

  /// Multi-provider consensus result for eth_getLogs.
  public type MultiGetLogsResult = {
    #Consistent : GetLogsResult;
    #Inconsistent : [(RpcService, GetLogsResult)];
  };

  // ═══════════════════════════════════════════════════════════════════════
  // Actor interface
  // ═══════════════════════════════════════════════════════════════════════

  /// Actor interface for the DFINITY EVM RPC Canister.
  public type EvmRpcCanister = actor {
    eth_getTransactionReceipt : (RpcServices, ?RpcConfig, Text) -> async MultiGetTransactionReceiptResult;
    eth_getTransactionCount : (RpcServices, ?RpcConfig, GetTransactionCountArgs) -> async MultiGetTransactionCountResult;
    eth_sendRawTransaction : (RpcServices, ?RpcConfig, Text) -> async MultiSendRawTransactionResult;
    eth_feeHistory : (RpcServices, ?RpcConfig, FeeHistoryArgs) -> async MultiFeeHistoryResult;
    eth_call : (RpcServices, ?RpcConfig, CallArgs) -> async MultiCallResult;
    eth_getLogs : (RpcServices, ?GetLogsRpcConfig, GetLogsArgs) -> async MultiGetLogsResult;
  };

  // ═══════════════════════════════════════════════════════════════════════
  // Constants
  // ═══════════════════════════════════════════════════════════════════════

  /// Default EVM RPC Canister principal (mainnet).
  public let DEFAULT_CANISTER : Text = "7hfb6-caaaa-aaaar-qadga-cai";

  /// Cycles to attach for EVM RPC calls (10 billion).
  public let RPC_CYCLES : Nat = 10_000_000_000;

  // ═══════════════════════════════════════════════════════════════════════
  // Reads with an optional wait bound (2.27.0, Gateway.setReadWaits)
  // ═══════════════════════════════════════════════════════════════════════
  //
  // `wait = null` waits for the answer (an unbounded-wait call, the default). `?secs` makes a
  // bounded-wait call: when no answer arrives within `secs`, the await throws (#system_unknown),
  // and every caller in the library handles that exactly as a rejected read. Reads only: a send
  // (eth_sendRawTransaction) is never bounded. The cycles attached to a read that times out may be
  // lost instead of partly refunded.

  public func readTransactionCount(rpc : EvmRpcCanister, wait : ?Nat32, services : RpcServices, config : ?RpcConfig, args : GetTransactionCountArgs) : async* MultiGetTransactionCountResult {
    switch (wait) {
      case (null) { await (with cycles = RPC_CYCLES) rpc.eth_getTransactionCount(services, config, args) };
      case (?t) { await (with cycles = RPC_CYCLES; timeout = t) rpc.eth_getTransactionCount(services, config, args) };
    };
  };

  public func readTransactionReceipt(rpc : EvmRpcCanister, wait : ?Nat32, services : RpcServices, config : ?RpcConfig, txHash : Text) : async* MultiGetTransactionReceiptResult {
    switch (wait) {
      case (null) { await (with cycles = RPC_CYCLES) rpc.eth_getTransactionReceipt(services, config, txHash) };
      case (?t) { await (with cycles = RPC_CYCLES; timeout = t) rpc.eth_getTransactionReceipt(services, config, txHash) };
    };
  };

  public func readFeeHistory(rpc : EvmRpcCanister, wait : ?Nat32, services : RpcServices, config : ?RpcConfig, args : FeeHistoryArgs) : async* MultiFeeHistoryResult {
    switch (wait) {
      case (null) { await (with cycles = RPC_CYCLES) rpc.eth_feeHistory(services, config, args) };
      case (?t) { await (with cycles = RPC_CYCLES; timeout = t) rpc.eth_feeHistory(services, config, args) };
    };
  };

  public func readCall(rpc : EvmRpcCanister, wait : ?Nat32, services : RpcServices, config : ?RpcConfig, args : CallArgs) : async* MultiCallResult {
    switch (wait) {
      case (null) { await (with cycles = RPC_CYCLES) rpc.eth_call(services, config, args) };
      case (?t) { await (with cycles = RPC_CYCLES; timeout = t) rpc.eth_call(services, config, args) };
    };
  };

  public func readLogs(rpc : EvmRpcCanister, wait : ?Nat32, services : RpcServices, config : ?GetLogsRpcConfig, args : GetLogsArgs) : async* MultiGetLogsResult {
    switch (wait) {
      case (null) { await (with cycles = RPC_CYCLES) rpc.eth_getLogs(services, config, args) };
      case (?t) { await (with cycles = RPC_CYCLES; timeout = t) rpc.eth_getLogs(services, config, args) };
    };
  };

  // ═══════════════════════════════════════════════════════════════════════
  // Chain mapping
  // ═══════════════════════════════════════════════════════════════════════

  /// Map a chain ID to the appropriate RpcServices variant.
  public func rpcServices(chainId : Nat) : ?RpcServices {
    // Ethereum Mainnet
    if (chainId == 1) { return ?#EthMainnet(null) };
    // Base Mainnet
    if (chainId == 8453) { return ?#BaseMainnet(null) };
    // Optimism Mainnet
    if (chainId == 10) { return ?#OptimismMainnet(null) };
    // Arbitrum One
    if (chainId == 42161) { return ?#ArbitrumOne(null) };
    // Ethereum Sepolia
    if (chainId == 11155111) { return ?#EthSepolia(null) };

    // Avalanche C-Chain (mainnet + testnet)
    if (chainId == 43114) {
      return ?#Custom({
        chainId = 43114 : Nat64;
        services = [{
          url = "https://api.avax.network/ext/bc/C/rpc";
          headers = null;
        }, {
          url = "https://avalanche-c-chain-rpc.publicnode.com";
          headers = null;
        }, {
          url = "https://avax.meowrpc.com";
          headers = null;
        }];
      });
    };
    if (chainId == 43113) {
      return ?#Custom({
        chainId = 43113 : Nat64;
        services = [{
          url = "https://api.avax-test.network/ext/bc/C/rpc";
          headers = null;
        }, {
          url = "https://avalanche-fuji-c-chain-rpc.publicnode.com";
          headers = null;
        }, {
          // NEW-4: a 3rd provider so 2-of-3 responseConsensus tolerates ONE flaky/down RPC.
          // With 2-of-2 a single failing provider parked every settle/close on this chain.
          // (Security is unchanged: receipts still need 2 providers to AGREE, just not these 2.)
          url = "https://avalanche-fuji.drpc.org";
          headers = null;
        }];
      });
    };

    // Testnet L2s
    if (chainId == 84532) {
      return ?#Custom({
        chainId = 84532 : Nat64;
        services = [{
          url = "https://sepolia.base.org";
          headers = null;
        }, {
          url = "https://base-sepolia-rpc.publicnode.com";
          headers = null;
        }, {
          url = "https://base-sepolia.drpc.org"; // NEW-4: 3rd provider → 2-of-3 resilience
          headers = null;
        }];
      });
    };
    if (chainId == 11155420) {
      return ?#Custom({
        chainId = 11155420 : Nat64;
        services = [{
          url = "https://sepolia.optimism.io";
          headers = null;
        }, {
          url = "https://optimism-sepolia-rpc.publicnode.com";
          headers = null;
        }, {
          url = "https://optimism-sepolia.drpc.org"; // NEW-4: 3rd provider → 2-of-3 resilience
          headers = null;
        }];
      });
    };
    if (chainId == 421614) {
      return ?#Custom({
        chainId = 421614 : Nat64;
        services = [{
          url = "https://sepolia-rollup.arbitrum.io/rpc";
          headers = null;
        }, {
          url = "https://arbitrum-sepolia-rpc.publicnode.com";
          headers = null;
        }, {
          url = "https://arbitrum-sepolia.drpc.org"; // NEW-4: 3rd provider → 2-of-3 resilience
          headers = null;
        }];
      });
    };

    null;
  };

  /// Resolve the EVM-RPC canister actor + the provider set for a chain in one step. Returns null on
  /// an unsupported chain so each caller can surface its own error idiom. `evmRpcCanister` overrides
  /// the default (local-dev / the scriptable mock); null → DEFAULT_CANISTER.
  public func resolveRpc(evmRpcCanister : ?Text, chainId : Nat) : ?(EvmRpcCanister, RpcServices) {
    switch (rpcServices(chainId)) {
      case (null) { null };
      case (?services) {
        let principal = switch (evmRpcCanister) { case (?p) { p }; case (null) { DEFAULT_CANISTER } };
        let rpc : EvmRpcCanister = actor (principal);
        ?(rpc, services);
      };
    };
  };

  /// 2.23.1: the 2-of-N consensus config for `services`, used on every EvmSender call. The EVM-RPC
  /// canister refuses a Threshold without `total` for its default providers ("total must be
  /// specified when using default providers"). From 2.1.0 to 2.23.0 ic402 sent exactly that, so
  /// every sender call on Ethereum, Base, Optimism, Arbitrum and Ethereum Sepolia failed before it
  /// reached a provider. Default providers: 3 queried, 2 must agree. Custom services or an
  /// explicit provider list: all of them queried (`total = null`), 2 must agree.
  public func consensusConfig(services : RpcServices) : ?RpcConfig {
    let total : ?Nat8 = switch (services) {
      case (#EthMainnet(null)) { ?3 };
      case (#EthSepolia(null)) { ?3 };
      case (#ArbitrumOne(null)) { ?3 };
      case (#BaseMainnet(null)) { ?3 };
      case (#OptimismMainnet(null)) { ?3 };
      case (_) { null };
    };
    ?{ responseSizeEstimate = null; responseConsensus = ?#Threshold({ total; min = 2 }) };
  };

  /// consensusConfig for eth_getLogs, whose config type also carries `maxBlockRange`. Left at the
  /// canister's default (500 blocks), which callers stay within.
  public func logsConsensusConfig(services : RpcServices) : ?GetLogsRpcConfig {
    switch (consensusConfig(services)) {
      case (?c) { ?{ responseSizeEstimate = c.responseSizeEstimate; responseConsensus = c.responseConsensus; maxBlockRange = null } };
      case (null) { null };
    };
  };

  /// Format an RpcError as human-readable text.
  public func rpcErrorToText(err : RpcError) : Text {
    switch (err) {
      case (#JsonRpcError({ message })) { "JSON-RPC: " # message };
      case (#ProviderError(pe)) {
        switch (pe) {
          case (#TooFewCycles(_)) { "Provider: too few cycles" };
          case (#MissingRequiredProvider) { "Provider: missing required provider" };
          case (#ProviderNotFound) { "Provider: provider not found" };
          case (#NoPermission) { "Provider: no permission" };
          case (#InvalidRpcConfig(m)) { "Provider: invalid RPC config: " # m };
        };
      };
      case (#ValidationError(ve)) {
        switch (ve) {
          case (#Custom(m)) { "Validation: " # m };
          case (#InvalidHex(m)) { "Validation: invalid hex: " # m };
        };
      };
      case (#HttpOutcallError(he)) {
        switch (he) {
          case (#IcError({ message })) { "HTTP outcall: " # message };
          case (#InvalidHttpJsonRpcResponse({ body })) { "HTTP outcall: invalid JSON-RPC response: " # body };
        };
      };
    };
  };
};
