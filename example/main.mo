/// ic402 Example Canister
///
/// Demonstrates a paid knowledge base API with multiple optional features.
/// The required core is small — everything marked OPTIONAL can be removed.
///
/// Structure:
///   1. REQUIRED: Gateway + paid endpoint + HTTP 402 serving
///   2. OPTIONAL: Streaming sessions (escrow + vouchers)
///   3. OPTIONAL: Encrypted content store (in-canister)
///   4. OPTIONAL: EVM remote signer (canister signs, client broadcasts)
///   5. OPTIONAL: ERC-8004 identity metadata

import Ic402 "../src/ic402/lib";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";
import Nat "mo:base/Nat";
import Int "mo:base/Int";
import Time "mo:base/Time";
import Text "mo:base/Text";
import Cycles "mo:base/ExperimentalCycles";
import Debug "mo:base/Debug";
import Prim "mo:⛔"; // rts_total_allocation, for the ed25519VerifyCost diagnostic only
import IC "mo:base/ExperimentalInternetComputer";
import Ed25519 "../src/ic402/Ed25519";
import HashMap "mo:base/HashMap";
import Utils "../src/ic402/Utils"; // escapeJsonString, for the JSON this file builds by hand

persistent actor KnowledgeBase {

  // ═══════════════════════════════════════════════════════════════════════
  // REQUIRED: Gateway Configuration
  //
  // The Gateway handles payment verification and settlement.
  // This is the only ic402 component you must configure.
  // ═══════════════════════════════════════════════════════════════════════

  // Stable state — survives canister upgrades
  var stableGateway : ?Ic402.StableGatewayState = null;
  var stableContent : ?Ic402.StableContentStoreState = null;  // OPTIONAL
  var stableIdentity : ?Ic402.StableIdentityState = null;     // OPTIONAL
  var stableServices : ?Ic402.StableServiceRegistryState = null; // OPTIONAL
  // 2.18.0: owed ICP refunds (a close whose refund leg failed). Their own variable on purpose:
  // StableGatewayState is unchanged. Without it the refundOwed count restarts at 0 on upgrade and
  // those session records become GC-eligible again, stranding the payer's remainder after 24h.
  var stableRefundOwed : ?[Ic402.RefundOwed] = null;
  // Persisted ic402 stable-schema version — checked before loadStable (see the `do` block below)
  // so an upgrade across a breaking ic402 stable-layout change fails with a clear, actionable error
  // (or a migration branch) instead of a cryptic Candid decode trap. See docs/upgrade-safety.md.
  var stableSchemaVersion : Nat = Ic402.STABLE_SCHEMA_VERSION;

  // The ckUSDC ledger principal (mainnet). Deploy scripts patch for testnet.
  let CKUSDC = "xevnm-gaaaa-aaaar-qafnq-cai";
  // A1: ckUSDC ICRC-1 transfer fee (atomic units). Buyers of marketplace services pay
  // `price + CKUSDC_FEE` so the canister can cover the outbound settle transfer to the operator
  // (the ledger deducts amount+fee). NOTE: at 10_000 the fee dwarfs sub-cent service prices —
  // the quote shows it so the (uneconomical) breakdown is visible.
  let CKUSDC_FEE : Nat = 10_000;

  transient let gate = Ic402.Gateway(
    {
      // ICP payment recipient — this canister
      recipient = { owner = Principal.fromActor(KnowledgeBase); subaccount = null };

      // ICP tokens accepted (ckUSDC via ICRC-2)
      tokens = [{
        ledger = Principal.fromText(CKUSDC);
        symbol = "ckUSDC";
        decimals = 6;
      }];

      // EVM chains accepted (USDC on 5 chains). Set to [] for ICP-only.
      // Deploy scripts patch recipient address and chain IDs for testnet.
      // Source has MAINNET values.
      evmChains = [
        { chainId = 8453;  recipient = "0x0000000000000000000000000000000000000000";
          tokens = [{ address = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"; symbol = "USDC"; decimals = 6 : Nat8; name = null; version = null }] },
        { chainId = 1;     recipient = "0x0000000000000000000000000000000000000000";
          tokens = [{ address = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"; symbol = "USDC"; decimals = 6 : Nat8; name = null; version = null }] },
        { chainId = 43114; recipient = "0x0000000000000000000000000000000000000000";
          tokens = [{ address = "0xB97EF9Ef8734C71904D8002F8b6Bc66Dd9c48a6E"; symbol = "USDC"; decimals = 6 : Nat8; name = null; version = null }] },
        { chainId = 10;    recipient = "0x0000000000000000000000000000000000000000";
          tokens = [{ address = "0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85"; symbol = "USDC"; decimals = 6 : Nat8; name = null; version = null }] },
        { chainId = 42161; recipient = "0x0000000000000000000000000000000000000000";
          tokens = [{ address = "0xaf88d065e77c8cC2239327C5EDb3A432268e5831"; symbol = "USDC"; decimals = 6 : Nat8; name = null; version = null }] },
      ];

      // EVM RPC canister. Null = mainnet default (7hfb6-...).
      // Deploy scripts patch for local dev.
      evmRpcCanister = null;

      // tECDSA key for auto-deriving the canister's EVM address.
      // "key_1" for mainnet. Deploy scripts patch to "dfx_test_key" for local.
      // Set to null to disable EVM address derivation (ICP-only mode).
      ecdsaKeyName = ?"key_1";

      // Nonce validity window. Null = 300 seconds (5 minutes).
      nonceExpirySeconds = null;
    },
    Principal.fromActor(KnowledgeBase),
  );

  // OPTIONAL components — declared early so stable state loading can reference them.
  // Remove any you don't use (and their stableX / loadStable / toStable lines).
  transient let store = Ic402.ContentStore(Principal.fromActor(KnowledgeBase));
  transient let identity = Ic402.Identity({
    chain = #base;
    card = {
      name = "KnowledgeBase";
      description = "Paid knowledge base with x402 payments";
      services = [{
        name = "search";
        endpoint = "https://" # Principal.toText(Principal.fromActor(KnowledgeBase)) # ".icp0.io";
        version = "1.0"; skills = ["search", "qa"]; domains = ["knowledge"];
      }];
      x402Support = true;
    };
    ecdsaKeyName = "key_1"; // patched to "dfx_test_key" for local
    evmRpcCanister = null;
    registryAddress = "0x140D228d099367c273fDCD3C4Bfd87342ad7a8D2";
    chainId = 84532; // Base Sepolia — actual registry deployment
    gasConfig = null;
  });

  // Spending limits of a fresh install. The policy is kept in stable state: on an upgrade the restored
  // one replaces this, so change a running canister's limits with setPolicy, not here.
  do {
    gate.setPolicy(null, {
      maxPerTransaction = ?50_000;      // $0.05 USDC
      maxPerDay = ?500_000;             // $0.50 USDC
      rateLimitPerMinute = ?120;
      maxSessionDeposit = ?100_000;     // $0.10 USDC
      maxConcurrentSessions = ?1;
      maxSessionDuration = ?(24 * 60 * 60 * 1_000_000_000);
      sessionIdleTimeout = ?(60 * 60 * 1_000_000_000);
      allowedCallers = null;
      blockedCallers = null;
    });
    // 2.17.0: every shipped client (@ic402/client >= 2.17.0, the MCP, the demo) submits session
    // calls AS the session key, which the IC authenticates before this canister runs — so no
    // session call needs the ~415M-cycle Ed25519 check. Older SDKs get #invalidSignature from
    // sessionQuery. Library default is ON (compatibility); transient — re-applied here on upgrade.
    gate.setSignedVoucherFallback(false);
    // 2.21.0: the one ledger this example takes is ckUSDC (locally, DFINITY's ICRC-1 ledger build),
    // which deduplicates on created_at_time + memo, so a pending ICP charge made through the Candid
    // routes (settleFrom) is resolved by the payer's settleFrom with the same payment. The HTTP
    // routes (settle) keep 2.20.0's behaviour: a pending charge there is checked on the ledger.
    // Turn this on ONLY for ledgers that deduplicate — on any other, the re-send charges twice.
    // Transient — re-applied here on upgrade.
    gate.setLedgerDedup(true);
    // ICP payments over HTTP stay OFF (the library default): settle has no caller, so with them on
    // anyone could spend any approval given to this canister by naming the approver. ICP payers use
    // the Candid methods (settleFrom). setIcpOverHttp below turns them on for tests only; being
    // transient, an upgrade turns them off again.
  };

  // Start background timers (session expiry, EVM address derivation)
  gate.startTimers<system>();
  // SEC-0: bound the shared EVM session pool per chain+token — concurrent EVM sessions cannot
  // reserve more than this. Set it to the USDC you actually fund the canister's EVM address with
  // (here a generous demo ceiling). Without it, over-allocation is unbounded (see security-model.md).
  gate.setEvmPoolCap(?1_000_000_000); // 1,000 USDC (6 decimals)
  // H-6: Seed the content store's encryption key from canister randomness on
  // first deploy (idempotent; no-op once seeded / restored from stable state).
  store.startTimers<system>();

  // ── Stable state lifecycle ──

  // OPTIONAL: Service marketplace (coordinator pattern)
  transient let registry = Ic402.ServiceRegistry(
    Principal.fromActor(KnowledgeBase),
    {
      recipient = { owner = Principal.fromActor(KnowledgeBase); subaccount = null };
      tokens = [{ ledger = Principal.fromText(CKUSDC); symbol = "ckUSDC"; decimals = 6 : Nat8 }];
      ledgerFee = CKUSDC_FEE;
    },
  );
  registry.startTimers<system>();

  // 1a: wire the marketplace's on-chain settlement/refund to the Gateway's tECDSA EVM sender,
  // so EVM-paid jobs are refunded/settled on their native rail instead of the ICP pool (C3).
  // confirmJobEvm, disputeJobEvm and getJobResultEvm are below, so EVM payers can buy these services too.
  registry.setEvmBuyerConfirm(true);

  registry.setEvmTransfer(
    func(chainId : Nat, token : Text, to : Text, amount : Nat) : async {
      #confirmed : Text;
      #reverted : Text;
      #pending : Text;
      #err : Text;
    } {
      // B2: confirmed transfer — the registry finalizes #Settled/#Refunded only after the
      // on-chain transfer is confirmed mined, not on a mempool ack.
      await gate.sendErc20TransferConfirmed(chainId, token, to, amount);
    }
  );

  // Recovery: wire the READ-ONLY confirm hook so reconcileJob can re-poll a parked tx without
  // re-broadcasting it (the confirm path can never send a transaction).
  registry.setEvmConfirm(
    func(chainId : Nat, txHash : Text) : async { #confirmed; #reverted; #pending; #err : Text } {
      await gate.confirmEvmTransaction(chainId, txHash);
    }
  );

  do {
    // Upgrade-safety guard: detect an ic402 stable-layout change BEFORE loadStable, so a mismatch
    // is a clear, actionable error (or a migration branch) — not a cryptic Candid decode trap deep
    // inside loadStable on a live, fund-holding canister. (No-op on a first install / matching
    // version.) See Ic402.STABLE_SCHEMA_VERSION + docs/upgrade-safety.md.
    switch (Ic402.checkSchemaVersion(stableSchemaVersion)) {
      case (#ok) {};
      case (#migrate({ from; to })) {
        // A real deployment MIGRATES here: read the old snapshots, transform to the new layout,
        // then loadStable. Add a `case (N) { ... }` per source version as you bump across breaking
        // ic402 releases (docs/upgrade-safety.md). Until a migration is written, fail closed:
        Debug.trap(
          "ic402 stable schema mismatch: persisted v" # Nat.toText(from) # ", this build expects v"
          # Nat.toText(to) # ". A breaking ic402 stable-layout change shipped between these versions"
          # " — supply a migration before loadStable. Refusing to decode stale state."
        );
      };
      case (#ahead({ persisted; current })) {
        Debug.trap(
          "ic402 stable schema v" # Nat.toText(persisted) # " is NEWER than this build (v"
          # Nat.toText(current) # ") — downgrade is not supported."
        );
      };
    };
    switch (stableGateway) { case (?d) { gate.loadStable(d) }; case (null) {} };
    switch (stableRefundOwed) { case (?d) { gate.loadRefundOwed(d) }; case (null) {} };
    switch (stableContent) { case (?d) { store.loadStable(d) }; case (null) {} };
    switch (stableIdentity) { case (?d) { identity.loadStable(d) }; case (null) {} };
    switch (stableServices) { case (?d) { registry.loadStable(d) }; case (null) {} };
    stableSchemaVersion := Ic402.STABLE_SCHEMA_VERSION; // re-stamp (first install + post-migration)
  };

  system func preupgrade() {
    stableGateway := ?gate.toStable();
    stableRefundOwed := ?gate.refundOwedToStable();
    stableContent := ?store.toStable();
    stableIdentity := ?identity.toStable();
    stableServices := ?registry.toStable();
  };

  system func postupgrade() {
    stableGateway := null;
    stableRefundOwed := null;
    stableContent := null;
    stableIdentity := null;
    stableServices := null;
  };

  // ═══════════════════════════════════════════════════════════════════════
  // REQUIRED: Paid Endpoint (Candid RPC)
  //
  // The simplest payment pattern: charge per call via gate.requireAll()
  // and gate.settleFrom(). Works with both ICP and EVM payments.
  // ═══════════════════════════════════════════════════════════════════════

  public shared(msg) func search(
    searchQuery : Text,
    paymentSig : ?Ic402.PaymentSignature,
  ) : async {
    #paymentRequired : [Ic402.PaymentRequirement];
    #ok : [Text];
    #error : Text;
  } {
    let amount = 1_000;  // $0.001 USDC

    switch (paymentSig) {
      case (null) { #paymentRequired(gate.requireAll(amount)) };
      case (?sig) {
        if (paymentBelowFloor(sig.network, #settle)) { return #error(LOW_CYCLES) }; // 2.26.0; EVM floor: see paymentBelowFloor
        // 2.17.0: settleFrom — on the ICP rail the caller must BE sig.sender, so a stranger cannot
        // spend another principal's allowance on THIS route. The HTTP routes below refuse ICP
        // payments unless setIcpOverHttp is on (see http_request_update). No Candid change.
        switch (await gate.settleFrom(msg.caller, sig, ?amount)) {
          // settle(sig, ?amount) enforces the cross-resource amount internally (it rejects a nonce
          // whose bound amount != this resource's price), so #ok guarantees receipt.amount == amount.
          case (#ok(_)) {
            #ok(doSearch(searchQuery));
          };
          case (#policyDenied(r)) { #error("Policy: " # r) };
          // M13: an EVM transfer was BROADCAST but not yet confirmed. Do NOT re-challenge with a
          // fresh #paymentRequired — that discards the pending tx and invites a double-payment for
          // a transfer that may still mine. Surface the pending state (with the tx hash) instead.
          case (#settlementPending(r)) { #error("Settlement pending — do NOT retry payment with a new nonce: " # r) };
          case (_) { #paymentRequired(gate.requireAll(amount)) };
        };
      };
    };
  };

  // ═══════════════════════════════════════════════════════════════════════
  // REQUIRED: HTTP x402 Serving
  //
  // Serves content via ICP's HTTP gateway with standard x402 responses.
  // GET → 402 with payment options → client pays → retries with
  // X-PAYMENT header → canister settles → 200 with content.
  // ═══════════════════════════════════════════════════════════════════════

  transient let Http = Ic402.HttpHandler;

  // The largest request body taken over HTTP (a job's parameters, on /service/<id>).
  transient let MAX_HTTP_BODY_BYTES : Nat = 262_144; // 256 KiB

  public query func http_request(request : Ic402.HttpRequest) : async Ic402.HttpResponse {
    // Too large to be real: refused here, before it costs an update call.
    switch (Http.oversizedRequest(request, MAX_HTTP_BODY_BYTES)) { case (?refusal) { return refusal }; case (null) {} };
    let path = Http.getPath(request.url);

    // CORS preflight for the v2 custom `PAYMENT-SIGNATURE` request header.
    if (request.method == "OPTIONS") { return Http.httpOptions() };

    // Free: canister info
    if (path == "/" or path == "") {
      return Http.http200Json("{\"name\":\"KnowledgeBase\",\"x402Support\":true}");
    };

    // H-9: Paid resources ALWAYS upgrade to an update call. The 402 challenge
    // (which mints + persists a server nonce via gate.requireAll) must be issued
    // from an update context — issuing it here in a query would discard the nonce,
    // so settlement could never match it and the GET→402→pay→200 loop never closed.
    if (Text.startsWith(path, #text "/content/")) { return Http.httpUpgrade() };
    if (Text.startsWith(path, #text "/search")) { return Http.httpUpgrade() };

    // Paid: service request — cheap existence/enabled check, then defer to update.
    if (Text.startsWith(path, #text "/service/")) {
      let serviceId = switch (Text.stripStart(path, #text "/service/")) {
        case (?id) { id };
        case (null) { return Http.httpError(400, "Missing service ID") };
      };
      switch (registry.getService(serviceId)) {
        case (null) { return Http.httpError(404, "Service not found") };
        case (?svc) {
          if (not svc.enabled) return Http.httpError(404, "Service not available");
          return Http.httpUpgrade();
        };
      };
    };

    // Free: job status polling
    if (Text.startsWith(path, #text "/job/")) {
      let jobId = switch (Text.stripStart(path, #text "/job/")) {
        case (?id) { id };
        case (null) { return Http.httpError(400, "Missing job ID") };
      };
      switch (registry.getJob(jobId)) {
        case (null) { return Http.httpError(404, "Job not found") };
        case (?job) {
          let statusText = switch (job.status) {
            case (#Pending) { "pending" }; case (#Assigned) { "assigned" };
            case (#Computing) { "computing" }; case (#Submitted) { "submitted" };
            case (#Verified) { "verified" }; case (#Settling) { "settling" };
            case (#Settled) { "settled" };
            case (#Disputed) { "disputed" }; case (#Expired) { "expired" };
            case (#Refunded) { "refunded" };
          };
          var json = "{\"id\":\"" # job.id # "\",\"status\":\"" # statusText # "\"";
          switch (job.completedAt) {
            case (?t) { json #= ",\"completedAt\":" # Int.toText(t) };
            case (null) {};
          };
          json #= "}";
          return Http.http200Json(json);
        };
      };
    };

    // x402 discovery (Bazaar): list the paid resources with their v2 accepts[] (non-minting —
    // describeForHttp advertises price/asset without burning a server nonce; clients hit the
    // resource for a live challenge).
    if (path == "/discovery/resources") {
      var items = Http.discoveryItemJson(
        Http.buildResourceUrl(request.headers, "/search"),
        "http",
        Http.acceptsArrayJson(gate.describeForHttp(1_000)),
      );
      for (entry in store.list().values()) {
        items #= "," # Http.discoveryItemJson(
          Http.buildResourceUrl(request.headers, "/content/" # entry.id),
          "http",
          Http.acceptsArrayJson(gate.describeForHttp(5_000)),
        );
      };
      for (svc in registry.listServices(true).values()) {
        let amt = switch (svc.pricing) {
          case (#Exact(p)) { p + CKUSDC_FEE };
          case (#Upto(p)) { p + CKUSDC_FEE };
          case (#Session) { 0 };
        };
        if (amt > 0) {
          items #= "," # Http.discoveryItemJson(
            Http.buildResourceUrl(request.headers, "/service/" # svc.id),
            "http",
            Http.acceptsArrayJson(gate.describeForHttp(amt)),
          );
        };
      };
      return Http.http200Json("{\"resources\":[" # items # "]}");
    };

    Http.httpError(404, "Not found");
  };

  // 2.26.0: the paid routes' answer below the cycle floor (Gateway.cyclesBelowFloor; for EVM
  // payments, the EVM floor in paymentBelowFloor). Nothing is checked or charged, so a flood of
  // payments cannot run the canister toward its freezing threshold.
  let LOW_CYCLES = "The canister is low on cycles, so it is not taking payments right now. This request charged nothing. If you sent this payment before, do not pay again: send it again later.";

  // The floor for a payment this message is about to settle or open a session with. An EVM
  // (eip155:*) payment must also clear the sender's inbound reserve, plus the cycles each local
  // `async` call between here and the send holds (Gateway.evmPaymentFloor, added in 2.30.0: 670B
  // to settle, 840B to open a session). Below it the sender refuses after the buyer has signed. An ICP payment needs
  // only the base floor. The levels count from the message that calls gate.settle* or
  // gate.openSession, so call this in that function, not in a helper it awaits.
  func paymentBelowFloor(network : Text, path : { #settle; #sessionOpen }) : Bool {
    if (Text.startsWith(network, #text "eip155:")) { gate.evmPaymentBelowFloor(path) } else { gate.cyclesBelowFloor() };
  };

  func retrySamePayment(reason : Text) : Bool { Text.contains(reason, #text "retry this same payment") };

  // Map a settle PaymentResult to a v2 SettlementResponse JSON, mapping ic402's result variants
  // to the x402 v2 error-reason vocabulary. Used by HTTP resource settlement failures.
  func settleResultJson(result : Ic402.PaymentResult, sig : Ic402.PaymentSignature, amount : Nat) : Text {
    let network = sig.network;
    let payer = sig.sender;
    switch (result) {
      case (#ok(receipt)) { Http.settlementResponseJson(true, receipt.txHash, receipt.network, receipt.sender, receipt.amount, null) };
      case (#invalidSignature(_)) { Http.settlementResponseJson(false, null, network, payer, amount, ?"invalid_exact_evm_payload_authorization_signature") };
      case (#insufficientFunds(_)) { Http.settlementResponseJson(false, null, network, payer, amount, ?"insufficient_funds") };
      case (#expired(_)) { Http.settlementResponseJson(false, null, network, payer, amount, ?"invalid_exact_evm_payload_authorization_valid_before") };
      case (#networkNotSupported(_)) { Http.settlementResponseJson(false, null, network, payer, amount, ?"invalid_network") };
      case (#tokenNotAccepted(_)) { Http.settlementResponseJson(false, null, network, payer, amount, ?"unsupported_scheme") };
      // 2.23.1: a refusal that sent nothing and invites the same payment again (its text says
      // "retry this same payment": busy, could not check with the chain, too many checks at once)
      // gets its own reason, so a client that can send the same payment again knows it may.
      // @ic402/client does that, but does not take the server's word that nothing was sent: a new
      // payment is not "retryable" there.
      case (#policyDenied(r)) { Http.settlementResponseJson(false, null, network, payer, amount, ?(if (retrySamePayment(r)) "settlement_retry" else "unexpected_settle_error")) };
      case (#settlementFailed(r)) { Http.settlementResponseJson(false, null, network, payer, amount, ?(if (retrySamePayment(r)) "settlement_retry" else "invalid_transaction_state")) };
      // 2.20.0: the outcome is unknown (an EVM broadcast not yet confirmed, or an ICP ledger call
      // rejected after it may have run). A distinct reason so a client does not pay again:
      // @ic402/client and the MCP server map it to an error with fundsMoved = true.
      // 2.34.0: with the tx whenever one was broadcast, so the payer can look it up.
      case (#settlementPending(_)) { Http.settlementResponseJson(false, gate.paymentTx(sig), network, payer, amount, ?"settlement_pending") };
      // settlementFailed (on-chain revert / RPC) and any other variant.
      case (_) { Http.settlementResponseJson(false, null, network, payer, amount, ?"invalid_transaction_state") };
    };
  };

  // M14/I7: why GET /content/<id> cannot deliver this content, as the response to send instead —
  // or null when it can. Checked before the 402 is minted and again before settling, so no
  // payment is taken for content this route would not hand over: an unknown id; an upload still
  // in progress (it would settle, then fail "Read failed"); or multi-chunk content, whose chunks
  // getChunk serves only against a grant bound to a principal, which an HTTP payer cannot hold.
  func httpContentRefusal(contentId : Text) : ?Ic402.HttpResponse {
    switch (store.getMetadata(contentId)) {
      case (null) { ?Http.httpError(404, "Content not found") };
      case (?metadata) {
        if (store.isComplete(contentId) != ?true) {
          ?Http.httpError(503, "Content upload incomplete — try again once the upload finishes");
        } else if (metadata.chunkCount > 1) {
          ?Http.httpError(501, "Multi-chunk content is not served over HTTP — buy it with the Candid getContent method");
        } else { null };
      };
    };
  };

  // 2.34.0: what each HTTP payment bought, by receipt id. An EVM settle can take longer than the 60
  // seconds the HTTP gateway waits, and the payer then has no answer to a payment that went through. It
  // sends the same request again with the same payment: gate.settledReceipt knows the payment, and this
  // knows what it was for, so the same thing is handed over again and nothing is charged. In memory,
  // for at least the last 10,000 payments: a full map becomes the older one, and that one is dropped.
  type HttpPaid = HashMap.HashMap<Text, { url : Text; jobId : ?Text }>;
  func noHttpPaid() : HttpPaid { HashMap.HashMap<Text, { url : Text; jobId : ?Text }>(16, Text.equal, Text.hash) };
  transient var httpPaid = noHttpPaid();
  transient var httpPaidOlder = noHttpPaid();

  func notePaid(receipt : Ic402.PaymentReceipt, url : Text, jobId : ?Text) {
    if (httpPaid.size() >= 10_000) {
      httpPaidOlder := httpPaid;
      httpPaid := noHttpPaid();
    };
    httpPaid.put(receipt.id, { url; jobId });
  };

  // The receipt, and the job if it bought one, when this payment already bought this URL.
  func paidBefore(sig : Ic402.PaymentSignature, url : Text) : ?{ receipt : Ic402.PaymentReceipt; jobId : ?Text } {
    let ?receipt = gate.settledReceipt(sig) else return null;
    let ?bought = (switch (httpPaid.get(receipt.id)) { case (null) { httpPaidOlder.get(receipt.id) }; case (found) { found } }) else return null;
    if (bought.url == url) { ?{ receipt; jobId = bought.jobId } } else { null };
  };

  func settledJson(receipt : Ic402.PaymentReceipt) : Text {
    Http.settlementResponseJson(true, receipt.txHash, receipt.network, receipt.sender, receipt.amount, null);
  };

  // The HTTP settle paths below use gate.settle — http_request_update has no caller (its
  // msg.caller is anonymous). settle refuses ICP payments unless setIcpOverHttp is on (it is off
  // here): with it on, an ICP payment is authenticated only by the payer's allowance, which anyone
  // naming the payer could spend. EVM payments are payer-signed. Candid endpoints use settleFrom.
  //
  // This canister serves no facilitator API (/verify, /settle, /supported): on a public route the
  // caller names the price, so anyone could have it sign, send and pay the gas for a payment of one
  // unit. The library functions are there for a canister that authenticates its resource servers
  // (see HttpHandler.parseFacilitatorRequest).
  public shared func http_request_update(request : Ic402.HttpRequest) : async Ic402.HttpResponse {
    // Again here: anyone can call this method directly, past http_request.
    switch (Http.oversizedRequest(request, MAX_HTTP_BODY_BYTES)) { case (?refusal) { return refusal }; case (null) {} };
    let path = Http.getPath(request.url);
    if (request.method == "OPTIONS") { return Http.httpOptions() };

    // x402 v2 ResourceInfo.url — absolute URL built from the Host header (ICP request.url is path-only).
    let resourceUrl = Http.buildResourceUrl(request.headers, request.url);

    // v2: a stock client sends the payment in PAYMENT-SIGNATURE; accept the legacy x-payment as a
    // fallback. H-9: with no payment yet, issue the 402 challenge HERE (update context) so
    // gate.requireForHttp persists the server nonce that the legacy rail binds to.
    let paymentHeader = switch (Http.getHeader(request.headers, "payment-signature")) {
      case (?p) { p };
      case (null) {
        switch (Http.getHeader(request.headers, "x-payment")) {
          case (?p) { p };
          case (null) {
            if (Text.startsWith(path, #text "/content/")) {
              // M14/I7: don't advertise a 402 for content this route cannot deliver — the client
              // would pay for an undeliverable resource. Check before minting the challenge.
              let cid = switch (Text.stripStart(path, #text "/content/")) { case (?id) { id }; case (null) { "" } };
              switch (httpContentRefusal(cid)) {
                case (?refusal) { return refusal };
                case (null) {};
              };
              return Http.http402(gate.requireForHttp(5_000), resourceUrl);
            };
            if (Text.startsWith(path, #text "/search")) { return Http.http402(gate.requireForHttp(1_000), resourceUrl) };
            if (Text.startsWith(path, #text "/service/")) {
              let serviceId = switch (Text.stripStart(path, #text "/service/")) {
                case (?id) { id };
                case (null) { return Http.httpError(400, "Missing service ID") };
              };
              switch (registry.getService(serviceId)) {
                case (null) { return Http.httpError(404, "Service not found") };
                case (?svc) {
                  if (not svc.enabled) return Http.httpError(404, "Service not available");
                  switch (serviceCharge(svc)) {
                    // #Session is billed against an existing session deposit, not a
                    // per-request 402 charge — requireAll(0) would trap.
                    case (null) { return Http.httpError(400, "Service uses session billing — open a session instead") };
                    // A1: charge price + ledger fee so the canister can cover the outbound settle.
                    case (?charge) { return Http.http402(gate.requireForHttp(charge), resourceUrl) };
                  };
                };
              };
            };
            return Http.httpError(400, "Missing PAYMENT-SIGNATURE header");
          };
        };
      };
    };
    // 2.26.0: the cycle floor before any payment is checked, on every paid route, so a flood of
    // payments cannot run the canister down toward freezing. The base floor comes first because
    // parsing the header is itself work anyone can ask for, before any rate limit.
    if (gate.cyclesBelowFloor()) { return Http.httpError(503, LOW_CYCLES) };
    let sig = switch (Http.parseX402PaymentHeader(paymentHeader)) {
      case (?s) { s };
      case (null) {
        switch (Http.parsePaymentHeader(paymentHeader)) {
          case (?s) { s };
          case (null) { return Http.httpError(400, "Invalid PAYMENT-SIGNATURE header") };
        };
      };
    };
    // A payment that already bought this URL is served below without a settle, so nothing that can
    // refuse a new payment may answer it.
    let already = paidBefore(sig, request.url);
    // Every paid route below goes on to settle, so an EVM payment is held to the EVM floor too.
    if (already == null and paymentBelowFloor(sig.network, #settle)) { return Http.httpError(503, LOW_CYCLES) };

    // Settle payment and serve content
    if (Text.startsWith(path, #text "/content/")) {
      let contentId = switch (Text.stripStart(path, #text "/content/")) {
        case (?id) { id };
        case (null) { return Http.httpError(400, "Missing content ID") };
      };
      // M14/I7: verify the content is deliverable BEFORE settling — don't take payment for an
      // undeliverable resource (typo'd/nonexistent id, content deleted or replaced since the 402,
      // an unfinished upload, multi-chunk content) then return an error while keeping the funds.
      let contentResult = switch (already) {
        case (?paid) { #ok(paid.receipt) };
        case (null) {
          switch (httpContentRefusal(contentId)) {
            case (?refusal) { return refusal };
            case (null) {};
          };
          await gate.settle(sig, ?5_000);
        };
      };
      switch (contentResult) {
        case (#ok(receipt)) {
          // settle(sig, ?5_000) enforces the cross-resource amount internally, so receipt.amount == 5_000 here.
          let settlement = settledJson(receipt);
          notePaid(receipt, request.url, null);
          // Deleted during the settle, or since: the header still tells the payer that it paid, and where.
          let metadata = switch (store.getMetadata(contentId)) {
            case (null) { return Http.httpErrorWithSettlement(404, "Content not found", settlement) };
            case (?m) { m };
          };
          if (metadata.chunkCount <= 1) {
            switch (store.get(contentId)) {
              case (?blob) { return Http.http200WithSettlement(blob, metadata.mimeType, settlement) };
              case (null) { return Http.httpErrorWithSettlement(500, "Read failed", settlement) };
            };
          } else {
            // Reached only when the entry was replaced by multi-chunk content during the settle or since:
            // httpContentRefusal turns chunked content away before any payment.
            return Http.http200JsonWithSettlement("{\"delivery\":\"chunked\",\"chunkCount\":" # Nat.toText(metadata.chunkCount) # ",\"receiptId\":\"" # receipt.id # "\"}", settlement);
          };
        };
        // v2: emit a SettlementResponse (success:false + error reason) on any settle failure.
        case (_) { return Http.http402WithSettlement(settleResultJson(contentResult, sig, 5_000)) };
      };
    };

    if (Text.startsWith(path, #text "/search")) {
      let q = switch (Http.getQueryParam(request.url, "q")) { case (?q) { q }; case (null) { "ic402" } };
      let searchResult = switch (already) {
        case (?paid) { #ok(paid.receipt) };
        case (null) { await gate.settle(sig, ?1_000) };
      };
      switch (searchResult) {
        case (#ok(receipt)) {
          // settle(sig, ?1_000) enforces the cross-resource amount internally, so receipt.amount == 1_000 here.
          let settlement = settledJson(receipt);
          notePaid(receipt, request.url, null);
          let results = doSearch(q);
          var json = "[";
          for (i in results.keys()) {
            if (i > 0) { json #= "," };
            // I10: results echo the caller's `q` — escape it, or a quote or backslash breaks the JSON.
            json #= "\"" # Utils.escapeJsonString(results[i]) # "\"";
          };
          return Http.http200JsonWithSettlement("{\"results\":" # json # "]}", settlement);
        };
        case (_) { return Http.http402WithSettlement(settleResultJson(searchResult, sig, 1_000)) };
      };
    };

    // Service request: settle payment and create job
    if (Text.startsWith(path, #text "/service/")) {
      let serviceId = switch (Text.stripStart(path, #text "/service/")) {
        case (?id) { id };
        case (null) { return Http.httpError(400, "Missing service ID") };
      };
      func jobJson(jobId : Text) : Text { "{\"jobId\":\"" # jobId # "\",\"status\":\"pending\",\"pollUrl\":\"/job/" # jobId # "\"}" };
      switch (already) {
        case (?{ receipt; jobId = ?jobId }) { return Http.http200JsonWithSettlement(jobJson(jobId), settledJson(receipt)) };
        case (_) {};
      };
      // M14: re-check the service exists and is enabled BEFORE settling — the 402 was minted
      // earlier and the service may have been disabled since, in which case submitRequest would
      // reject after the funds have already moved, with no refund.
      let svc = switch (registry.getService(serviceId)) {
        case (null) { return Http.httpError(404, "Service not found") };
        case (?s) { if (not s.enabled) { return Http.httpError(404, "Service not available") }; s };
      };
      // Option A: validate BEFORE settling (money-moved ⇒ job-exists). The 402 was minted for
      // serviceCharge(svc) (the 402 branch above), so validate that same amount; a rejection here
      // moves no funds. See docs/decisions/settled-then-job-failed.md.
      let charge = switch (serviceCharge(svc)) {
        case (?c) { c };
        case (null) { return Http.httpError(400, "Service uses session billing — open a session instead") };
      };
      switch (registry.validateSubmittable(sig.sender, serviceId, charge)) {
        case (#err(e)) { return Http.httpError(400, e) };
        case (#ok) {};
      };
      switch (registry.validatePayload(request.body)) {
        case (#err(e)) { return Http.httpError(413, e) };
        case (#ok) {};
      };
      // Cycles: the registry's expiry sweep idles at one tick/hour when no job is unfinished, and
      // createJobFromReceipt is synchronous so it cannot arm it (a sync Motoko function has no
      // `system` capability). Arm it HERE — before the settle, not after the job is created —
      // so this adds no new trap surface between the funds moving and the job existing (Option A's
      // money-moved ⇒ job-exists invariant, docs/decisions/settled-then-job-failed.md). Arming for
      // a settle that then fails is harmless: the sweep finds no work and drops back to the idle
      // poll within two ticks (2.17.5: the arm itself counts as work for the next tick, so a tick
      // landing during this settle does not drop to the idle poll just before the job exists).
      registry.armExpiryTimer<system>();
      // 2.22.0: settle for the service's charge. With null, settle took the nonce's own amount, so
      // a nonce minted elsewhere (a 1,000-unit /search challenge) bought any service.
      let serviceResult = await gate.settle(sig, ?charge);
      switch (serviceResult) {
        case (#ok(receipt)) {
          // C-5: receipt.sender is a principal (ICP) or a 0x EVM address (EVM). Pass it through as
          // Text — do NOT coerce to Principal (that trapped for EVM senders AFTER the transfer). With
          // validate-before-settle, createJobFromReceipt is infallible → a #ok settle always yields a job.
          let jobId = registry.createJobFromReceipt(receipt.sender, serviceId, request.body, receipt, null);
          notePaid(receipt, request.url, ?jobId);
          return Http.http200JsonWithSettlement(jobJson(jobId), settledJson(receipt));
        };
        case (_) { return Http.http402WithSettlement(settleResultJson(serviceResult, sig, charge)) };
      };
    };

    Http.httpError(404, "Not found");
  };

  // ═══════════════════════════════════════════════════════════════════════
  // OPTIONAL: Streaming Sessions
  //
  // For high-frequency access (e.g., AI agents querying thousands of
  // times per day). Reduces on-chain transactions from N to a fixed few (deposit, settle, refund).
  //
  // Flow:
  //   1. Deposit: client signs EIP-3009 (EVM) or ICRC-2 approve (ICP)
  //   2. Stream: the client calls as its per-session Ed25519 key; the IC authenticates the caller
  //      (no in-canister signature check, ~8M cycles per call; ~420M on the legacy signed path)
  //   3. Close: canister settles consumed amount + refunds remainder (ICRC-1 transfers on ICP,
  //      tECDSA-signed ERC-20 transfers on EVM)
  //
  // Remove this section if you only need per-request charges.
  // ═══════════════════════════════════════════════════════════════════════

  // The price of one sessionQuery. The intents advertise it as costPerCall, and sessionQuery
  // enforces it through gate.consumeVoucherFromAtLeast (consumeVoucherFrom alone only requires each
  // voucher's cumulative amount to rise). Transient: a constant, re-set on every install and upgrade.
  transient let SESSION_COST_PER_CALL : Nat = 500;

  public shared func requestSession() : async Ic402.SessionIntent {
    gate.offerSession({
      network = "icp:1";
      token = CKUSDC;
      // ICRC-1 textual account encoding — for this config (null subaccount) it is byte-identical
      // to Principal.toText, but use the encoder anyway: intent.recipient is CONSUMER-built and
      // advertised to the payer verbatim, so a config with a recipient subaccount would otherwise
      // advertise an account the settlement never touches (the 2.12.0 defect class).
      recipient = Ic402.icrc1AccountText(Principal.fromActor(KnowledgeBase), null);
      suggestedDeposit = 50_000;
      minDeposit = ?5_000;
      expiry = Time.now() + 300_000_000_000;
      costPerCall = ?SESSION_COST_PER_CALL;
      description = ?"Knowledge base session";
    });
  };

  public shared(msg) func openSession(
    config : Ic402.SessionConfig,
    sig : Ic402.PaymentSignature,
  ) : async { #ok : Ic402.SessionState; #err : Text } {
    if (paymentBelowFloor(sig.network, #sessionOpen)) { return #err(LOW_CYCLES) }; // 2.26.0; EVM floor: see paymentBelowFloor
    // Honour the rail the client signed for: an EVM (eip155:*) signature opens an EVM session
    // (deposit via EIP-3009, settle/refund on that chain via tECDSA); anything else is the default
    // ICP ckUSDC session. Previously this always built the ICP intent, so an "EVM session" silently
    // became an ICP one and the EIP-3009 authorization was ignored.
    let intent = if (Text.startsWith(sig.network, #text "eip155:")) {
      switch (gate.evmSessionParams(sig.network)) {
        case (?p) {
          gate.offerSession({
            network = sig.network;
            token = p.token;
            recipient = p.recipient;
            suggestedDeposit = 50_000;
            minDeposit = ?5_000;
            expiry = Time.now() + 300_000_000_000;
            costPerCall = ?SESSION_COST_PER_CALL;
            description = ?"Knowledge base session (EVM)";
          });
        };
        case (null) {
          return #err("EVM session unavailable for " # sig.network # " (chain not configured or canister EVM address not derived yet)");
        };
      };
    } else {
      await requestSession();
    };
    switch (await gate.openSession(msg.caller, intent, config, sig)) {
      case (#ok(state)) { #ok(state) };
      case (#err(#policyDenied(r))) { #err("Policy: " # r) };
      case (#err(#depositBelowMinimum(min))) { #err("Min deposit: " # Nat.toText(min)) };
      case (#err(#settlementFailed(r))) { #err("Settlement failed: " # r) };
      case (#err(#settlementPending(r))) { #err("Settlement pending — do NOT retry payment with a new nonce: " # r) };
      case (#err(#networkNotSupported(r))) { #err("Network not supported: " # r) };
      case (#err(#expired(r))) { #err("Expired: " # r) };
      case (#err(#tokenNotAccepted(r))) { #err("Token not accepted: " # r) };
      case (#err(#insufficientFunds(r))) { #err("Insufficient funds: " # r) };
      case (#err(#invalidSignature(r))) { #err("Invalid signature: " # r) };
      case (#err(_)) { #err("Failed to open session") };
    };
  };

  public shared(msg) func sessionQuery(voucher : Ic402.Voucher, question : Text) : async { #ok : Text; #error : Text } {
    // Surface the SPECIFIC voucher-rejection reason (the old catch-all "Invalid voucher" hid which
    // of signature / sequence / session-state / overflow failed, making the demo undiagnosable).
    // S2: consumeVoucherFrom accepts any increase, so a hand-rolled client could pay 1 per query.
    // consumeVoucherFromAtLeast refuses a voucher below the advertised per-call price (#policyDenied)
    // and leaves it unconsumed. It checks the amount only after the caller check, so a stranger
    // still learns nothing about the session's consumed total.
    switch (gate.consumeVoucherFromAtLeast(msg.caller, voucher, SESSION_COST_PER_CALL)) {
      case (#ok(_)) { #ok(doQuery(question)) };
      case (#insufficientDeposit) { #error("Budget exhausted: cumulative amount exceeds the deposit") };
      case (#policyDenied(r)) { #error("Policy: " # r) };
      case (#invalidSequence) { #error("Invalid voucher: sequence/cumulativeAmount not strictly increasing (each must exceed the previous voucher's)") };
      case (#invalidSignature) { #error("Invalid voucher: not submitted by the session key — this canister accepts session calls only from the Ed25519 key registered at openSession (the IC verifies that caller; no voucher signature is checked). @ic402/client >= 2.17.0 does this automatically.") };
      case (#sessionNotOpen) { #error("Invalid voucher: session not open (unknown id, closed, expired, or idle-timed-out)") };
      case (#payloadOverflow) { #error("Invalid voucher: cumulativeAmount or sequence exceeds the Nat64 maximum") };
    };
  };

  public shared(msg) func endSession(sessionId : Text) : async Ic402.PaymentResult {
    await gate.closeSession(msg.caller, sessionId);
  };

  // Payer recovery: a closed ICP session that left the payer's remainder in its escrow (a refund
  // leg that failed, a reconcileSession that found the settle landed, or a forceResolveSession) is
  // owed it — health().sessions.refundOwed counts them, and those close/reconcile messages tell the
  // payer to call this. Only the session's payer can (the library checks the caller), and the total
  // is capped at what is owed less the ledger's fee per recovery. ckUSDC is this example's only ICP
  // ledger; the library refuses it unless it is the session's own.
  public shared(msg) func recoverEscrow(sessionId : Text, amount : Nat) : async { #ok : Nat; #err : Text } {
    await gate.recoverEscrow(msg.caller, actor (CKUSDC), sessionId, amount);
  };

  // ═══════════════════════════════════════════════════════════════════════
  // OPTIONAL: Encrypted Content Store
  //
  // In-canister content storage with encryption at rest. Content is
  // encrypted with a per-content key derived from the canister's secret.
  // Supports inline delivery (small files) and chunked delivery (large).
  //
  // Remove this section if you serve content from external sources.
  // ═══════════════════════════════════════════════════════════════════════

  // (store is declared at top for stable state loading)

  // Admin: upload/delete (controller-only)
  public shared(msg) func uploadContent(id : Text, mimeType : Text, data : Blob) : async Ic402.ContentStoreResult {
    requireController(msg.caller); store.put(id, mimeType, data);
  };
  public shared(msg) func uploadContentInit(id : Text, mimeType : Text, totalSize : Nat, chunkCount : Nat) : async Ic402.ContentStoreResult {
    requireController(msg.caller); store.putChunkedInit(id, mimeType, totalSize, chunkCount);
  };
  public shared(msg) func uploadContentChunk(id : Text, index : Nat, data : Blob) : async Ic402.ContentStoreResult {
    requireController(msg.caller); store.putChunk(id, index, data);
  };
  public shared(msg) func deleteContent(id : Text) : async Ic402.ContentStoreResult {
    requireController(msg.caller); store.delete(id);
  };
  public query func listContent() : async [Ic402.ContentEntry] { store.list() };

  // Paid delivery
  public shared(msg) func getContent(
    contentId : Text,
    paymentSig : ?Ic402.PaymentSignature,
  ) : async {
    #paymentRequired : [Ic402.PaymentRequirement];
    #ok : Ic402.ContentDelivery;
    #error : Text;
  } {
    let amount = 5_000;  // $0.005 USDC
    // The purchase is delivered with a grant bound to the caller's principal. Anyone can call as the
    // anonymous principal, so a grant to it is a bearer token: refuse before quoting or settling.
    if (Principal.isAnonymous(msg.caller)) {
      return #error("Content is sold with a grant bound to your principal, and anyone can call as the anonymous one. Call with an identity of your own (a key pair is enough). Nothing was charged.");
    };
    // I7: an upload still in progress cannot be delivered (this would settle, then answer "Read
    // failed" or grant chunks that are not there), so refuse it before quoting or settling.
    // An unknown id (null) falls through to the M14 check below, as before.
    if (store.isComplete(contentId) == ?false) {
      return #error("Content upload incomplete — try again once the upload finishes");
    };
    switch (paymentSig) {
      case (null) { #paymentRequired(gate.requireAll(amount)) };
      case (?sig) {
        if (paymentBelowFloor(sig.network, #settle)) { return #error(LOW_CYCLES) }; // 2.26.0; EVM floor: see paymentBelowFloor
        // M14: verify the content exists BEFORE settling. Otherwise a payment for a nonexistent
        // /typo'd id settles funds on-chain and then returns "Not found", keeping the buyer's
        // money with nothing delivered and no refund path.
        switch (store.getMetadata(contentId)) {
          case (null) { return #error("Not found") };
          case (?_) {};
        };
        // 2.22.0: likewise refuse BEFORE settling what issueGrant (below) would trap on after it:
        // the grant key not seeded yet (startTimers seeds it from raw_rand just after install), or
        // a content id with '|'. A trap after the settle keeps the payment and delivers nothing.
        if (not gate.grantsReady()) {
          return #error("Content delivery is starting up (the grant key is not ready yet) — nothing was charged; retry in a minute.");
        };
        if (Text.contains(contentId, #char '|')) {
          return #error("Content ids containing '|' cannot be granted — nothing was charged.");
        };
        switch (await gate.settleFrom(msg.caller, sig, ?amount)) { // 2.17.0: caller must be sig.sender (ICP)
          case (#ok(receipt)) {
            // settle(sig, ?amount) enforces the cross-resource amount internally, so receipt.amount == amount here.
            let metadata = switch (store.getMetadata(contentId)) {
              case (null) { return #error("Not found") };
              case (?m) { m };
            };
            let contentRef = switch (store.toContentRef(contentId)) {
              case (?ref) { ref };
              case (null) { return #error("Not found") };
            };
            let grant = gate.issueGrant(contentRef, msg.caller, receipt.id, 5 * 60 * 1_000_000_000);
            if (metadata.chunkCount <= 1) {
              switch (store.get(contentId)) {
                case (?blob) { #ok({ grant; delivery = #inline(blob); settlementTxHash = receipt.txHash }) };
                case (null) { #error("Read failed") };
              };
            } else {
              #ok({ grant; delivery = #canisterQuery({ method = "getChunk"; chunkCount = metadata.chunkCount }); settlementTxHash = receipt.txHash });
            };
          };
          case (#policyDenied(r)) { #error("Policy: " # r) };
          case (#invalidSignature(r)) { #error("Invalid signature: " # r) };
          case (#networkNotSupported(r)) { #error("Network: " # r) };
          case (#settlementFailed(r)) { #error("Settlement: " # r) };
          case (#expired(r)) { #error("Expired: " # r) };
          case (#insufficientFunds(r)) { #error("Funds: " # r) };
          // M13: broadcast-but-unconfirmed — surface the pending tx, don't re-challenge (see search).
          case (#settlementPending(r)) { #error("Settlement pending — do NOT retry payment with a new nonce: " # r) };
          case (_) { #paymentRequired(gate.requireAll(amount)) };
        };
      };
    };
  };

  // H-8/M-3: caller-aware — only the grantee may fetch chunks (grants are not
  // transferable bearer tokens). `shared query (msg)` exposes the caller.
  public shared query (msg) func getChunk(grant : Ic402.AccessGrant, index : Nat) : async ?Blob {
    switch (gate.verifyGrant(msg.caller, grant)) {
      case (#ok) { store.getChunk(grant.contentRef.id, index) };
      case (_) { null };
    };
  };

  // ═══════════════════════════════════════════════════════════════════════
  // OPTIONAL: Service Marketplace (Coordinator Pattern)
  //
  // The canister coordinates paid services. Operators register services,
  // buyers pay via x402, operators compute off-chain, canister verifies
  // results and settles payment. The canister never does the work — it
  // holds funds and ensures the buyer gets what they paid for.
  //
  // Remove this section if you only need content or sync charges.
  // ═══════════════════════════════════════════════════════════════════════

  // (registry is declared at top for stable state loading)

  // What a per-request service payment must settle for: price + ledger fee (#Upto: the maximum
  // price + fee) — the amount the 402 is minted for and validateSubmittable is given. null for
  // #Session, which bills against a session deposit, so both per-request routes refuse it.
  func serviceCharge(svc : Ic402.ServiceDefinition) : ?Nat {
    switch (svc.pricing) {
      case (#Exact(p)) { ?(p + CKUSDC_FEE) };
      case (#Upto(p)) { ?(p + CKUSDC_FEE) };
      case (#Session) { null };
    };
  };

  // Admin: register and manage services
  public shared(msg) func registerService(
    name : Text,
    description : Text,
    serviceType : Ic402.ServiceType,
    pricing : Ic402.PricingScheme,
    // "AutoSettle", "HashMatch", "BuyerConfirm:<seconds>", "ZkGroth16" or "ZkGroth16:bind"; anything
    // else is refused. BuyerConfirm:<seconds> is the dispute window: once it ends with no dispute,
    // the job sweep pays the operator (0 = no window: the job is refunded at its timeout unless
    // the buyer confirms first).
    verificationMethod : Text,
    verifierCanisterId : ?Text,
    verificationKey : ?Blob,
    delivery : Ic402.ServiceDeliveryMethod,
    timeout : Nat,
  ) : async { #ok : Text; #err : Text } {
    requireController(msg.caller);
    let verification : Ic402.VerificationMethod = switch (verificationMethod) {
      case ("AutoSettle") { #AutoSettle };
      case ("HashMatch") { #HashMatch };
      // "ZkGroth16" = params-only public inputs (default). "ZkGroth16:bind" = also bind
      // SHA-256(result) as public input 0 — only with a circuit built to commit to it.
      case ("ZkGroth16" or "ZkGroth16:bind") {
        switch (verifierCanisterId, verificationKey) {
          case (?cid, ?vk) {
            #ZkGroth16({
              verifierCanister = Principal.fromText(cid);
              verificationKey = vk;
              bindResult = (verificationMethod == "ZkGroth16:bind");
            });
          };
          case (_, _) { return #err("ZkGroth16 requires verifierCanisterId and verificationKey") };
        };
      };
      case (other) {
        // 2.22.0: an unrecognised method is refused. It used to register #AutoSettle (pay on
        // submit), and a malformed BuyerConfirm window used to become 3600.
        switch (Text.stripStart(other, #text "BuyerConfirm:")) {
          case (?s) {
            switch (Nat.fromText(s)) {
              case (?n) { #BuyerConfirm({ disputeWindowSeconds = n }) };
              case (null) { return #err("BuyerConfirm needs a window in seconds, e.g. BuyerConfirm:3600") };
            };
          };
          case (null) { return #err("Unknown verification method: " # other # " (expected AutoSettle, HashMatch, BuyerConfirm:<seconds>, ZkGroth16 or ZkGroth16:bind)") };
        };
      };
    };
    registry.registerService(msg.caller, {
      id = "";
      name;
      description;
      serviceType;
      pricing;
      verification;
      delivery;
      timeout;
      operatorId = msg.caller;
      enabled = false;
      createdAt = 0;
    });
  };

  public shared(msg) func enableService(id : Text) : async { #ok; #err : Text } {
    requireController(msg.caller);
    registry.enableService(msg.caller, id);
  };

  public shared(msg) func disableService(id : Text) : async { #ok; #err : Text } {
    requireController(msg.caller);
    registry.disableService(msg.caller, id);
  };

  public query func listServices() : async [Ic402.ServiceDefinition] {
    registry.listServices(true);
  };

  // C4: read-only price quote for a service. Lets a client (e.g. the MCP) discover the amount
  // to enforce its spend cap WITHOUT invoking the state-changing submitServiceRequest probe
  // (which mints a nonce). A query — no state change, no inter-canister calls.
  // A1: the quote is the transparency surface for the ledger fee. `amount` is the service
  // price; `fee` is the ckUSDC transfer fee added on top; `total` (= amount + fee) is what the
  // buyer must actually pay. #Session services bill against a deposit, so no per-request fee.
  public query func quoteServiceRequest(serviceId : Text) : async {
    #ok : { amount : Nat; fee : Nat; total : Nat; pricingKind : Text; enabled : Bool };
    #err : Text;
  } {
    switch (registry.getService(serviceId)) {
      case (null) { #err("Service not found") };
      case (?svc) {
        let (amount, kind) = switch (svc.pricing) {
          case (#Exact(p)) { (p, "Exact") };
          case (#Upto(p)) { (p, "Upto") };
          case (#Session) { (0, "Session") };
        };
        let fee = switch (svc.pricing) { case (#Session) { 0 }; case (_) { CKUSDC_FEE } };
        #ok({ amount; fee; total = amount + fee; pricingKind = kind; enabled = svc.enabled });
      };
    };
  };

  // Paid: submit a service request (charge per request, then create job)
  public shared(msg) func submitServiceRequest(
    serviceId : Text,
    params : Blob,
    paymentSig : ?Ic402.PaymentSignature,
  ) : async {
    #paymentRequired : [Ic402.PaymentRequirement];
    #ok : { jobId : Text };
    #error : Text;
  } {
    let svc = switch (registry.getService(serviceId)) {
      case (null) { return #error("Service not found") };
      case (?s) { s };
    };
    // M14: reject a disabled service BEFORE settling (and before quoting) — otherwise
    // submitRequest rejects after the funds have moved, keeping the buyer's payment with no job.
    if (not svc.enabled) { return #error("Service not available") };
    // #Session pricing is billed against a session deposit, not per request (and requireAll(0)
    // would trap), so it is refused with or without a payment.
    let charge = switch (serviceCharge(svc)) {
      case (?c) { c };
      case (null) { return #error("Service uses session billing — open a session instead") };
    };
    switch (paymentSig) {
      // A1: quote price + ledger fee (matches quoteServiceRequest.total).
      case (null) {
        // Offer only what validateSubmittable accepts below.
        #paymentRequired(gate.requireAll(charge));
      };
      case (?sig) {
        if (paymentBelowFloor(sig.network, #settle)) { return #error(LOW_CYCLES) }; // 2.26.0; EVM floor: see paymentBelowFloor
        // Option A: validate BEFORE settling so a #ok settle always yields a job (money-moved ⇒
        // job-exists), closing the settled-then-no-job strand. expectedAmount is what settle will
        // produce — the 402 nonce was minted via requireAll(charge) above.
        // See docs/decisions/settled-then-job-failed.md (Option A).
        // The buyer as the job will record it (below): an EVM payment's is the paying address.
        let payer = switch (Text.startsWith(sig.network, #text "eip155:"), sig.authorization) {
          case (true, ?a) { a.from };
          case (_, _) { Principal.toText(msg.caller) };
        };
        switch (registry.validateSubmittable(payer, serviceId, charge)) {
          case (#err(e)) { return #error(e) }; // rejected before any funds move
          case (#ok) {};
        };
        switch (registry.validatePayload(params)) {
          case (#err(e)) { return #error(e) };
          case (#ok) {};
        };
        // Arm the job-expiry sweep BEFORE settling — see the /service/ handler for why the arm
        // belongs on this side of the fund move rather than next to createJobFromReceipt.
        registry.armExpiryTimer<system>();
        // 2.22.0: settle for `charge` — with null a nonce minted for another resource (a 1,000-unit
        // search) bought this service. 2.17.0: the caller must be sig.sender (ICP).
        switch (await gate.settleFrom(msg.caller, sig, ?charge)) {
          case (#ok(receipt)) {
            // createJobFromReceipt is infallible → after a #ok settle a job ALWAYS exists.
            // G2: record the ACTUAL payer as buyer. For an EVM payment the payer is the on-chain
            // sender (authz.from, in receipt.sender), NOT msg.caller (the ICP caller) — using
            // msg.caller would mislabel the job as an ICP-principal buyer with no EVM rail, so a
            // later settle/refund would draw the wrong pool and misdirect the refund. Mirror the
            // HTTP /service/ handler, which uses receipt.sender. ICP payer stays authenticated
            // (msg.caller). Rail is keyed off receipt.network (set by the settle path, not spoofable).
            let buyer = if (Text.startsWith(receipt.network, #text "eip155:")) { receipt.sender } else { Principal.toText(msg.caller) };
            #ok({ jobId = registry.createJobFromReceipt(buyer, serviceId, params, receipt, null) });
          };
          case (#policyDenied(r)) { #error("Policy: " # r) };
          case (#expired(r)) { #error("Nonce expired: " # r) };
          case (#invalidSignature(r)) { #error("Invalid signature: " # r) };
          case (#insufficientFunds(r)) { #error("Insufficient funds: " # r) };
          case (#settlementFailed(r)) { #error("Settlement failed: " # r) };
          case (#networkNotSupported(r)) { #error("Network not supported: " # r) };
          case (#tokenNotAccepted(r)) { #error("Token not accepted: " # r) };
          // M13: an EVM transfer was BROADCAST but not yet confirmed. Do NOT report a flat failure —
          // that reads as "retry" and invites a double-payment for a tx that may still mine. Mirror
          // the search/serve/open-session paths (main.mo:250, :735, :632) and surface the pending
          // state with its tx hash so the caller re-polls instead of re-paying.
          case (#settlementPending(r)) { #error("Settlement pending — do NOT retry payment with a new nonce: " # r) };
          // No wildcard: handle every PaymentResult variant explicitly so moc's exhaustiveness check
          // fails the build if a new variant is added — the guard that keeps #settlementPending (and
          // the reject arms below) from being silently swallowed as a flat "settlement failed" again.
          case (#reputationTooLow(min)) { #error("Reputation too low: minimum " # Nat.toText(min)) };
          case (#depositBelowMinimum(min)) { #error("Min deposit: " # Nat.toText(min)) };
        };
      };
    };
  };

  // Operator: claim and fulfill jobs
  public shared(msg) func claimJob(jobId : Text) : async { #ok; #err : Text } {
    registry.claimJob(msg.caller, jobId);
  };

  // 1a: operators register their EVM payout address so EVM-paid jobs they fulfil are settled
  // on-chain to it (rather than from the ICP pool — audit C3). The library refuses a caller that
  // operates no registered service.
  public shared(msg) func setEvmPayout(address : Text) : async { #ok; #err : Text } {
    registry.setOperatorEvmPayout(msg.caller, address);
  };

  public shared(msg) func submitJobResult(jobId : Text, result : Blob, proof : ?Blob, actualCost : ?Nat) : async { #ok; #err : Text } {
    await registry.submitResult(msg.caller, jobId, result, proof, actualCost);
  };

  // Buyer: confirm or dispute
  public shared(msg) func confirmJob(jobId : Text) : async { #ok; #err : Text } {
    await registry.confirmJob(msg.caller, jobId);
  };

  public shared(msg) func disputeJob(jobId : Text, reason : Text) : async { #ok; #err : Text } {
    registry.disputeJob(msg.caller, jobId, reason);
  };

  // 2.22.0: an EVM-paid buyer (job.buyer is a 0x address) has no principal for confirmJob /
  // disputeJob, so it confirms or disputes with a signature instead — without these, its
  // BuyerConfirm job could only end with the operator paid when the dispute window closed.
  // 2.34.0: the buyer signs EIP-712 typed data, as any wallet can, with the key of its 0x address
  // (@ic402/client's buyerActionTypedData builds it; the library's buyerActionDigest describes it).
  // Before, only keccak256(buyerActionMessage(action, jobId)) as a RAW 32-byte digest (no EIP-191
  // "\x19Ethereum Signed Message" prefix), which most wallets refuse to sign; still accepted.
  // `signature` is r ‖ s ‖ v (65 bytes). It binds the action, the job and this canister. Anyone may
  // relay the signature. Recovering the signer is costly, so these share the global admission gate
  // (the settle path's rate limit and cycle floor). 2.26.0: taken only after the
  // cheap checks (a 65-byte signature, a #Submitted job), so a malformed request spends no token.
  public query func buyerActionMessage(action : Text, jobId : Text) : async Text {
    registry.buyerActionMessage(action, jobId);
  };

  func evmBuyerAdmit() : ?Text {
    switch (gate.facilitatorAdmit()) {
      case (#ok) { null };
      case (#throttled) { ?"Rate limited: signature checks share the facilitator's admission limit — retry shortly" };
      case (#lowCycles) { ?"The canister's cycles are below the facilitator floor — try again later" };
    };
  };

  // 2.26.0: the cheap checks the registry makes again, before any rate token is spent.
  func evmBuyerActionPrecheck(jobId : Text, signature : Blob) : ?Text {
    if (signature.size() != 65) { return ?"The signature must be r ‖ s ‖ v, 65 bytes" };
    switch (registry.getJob(jobId)) {
      case (null) { ?"Job not found" };
      case (?job) { if (job.status != #Submitted) { ?"Job not in submitted status" } else { null } };
    };
  };

  public func confirmJobEvm(jobId : Text, signature : Blob) : async { #ok; #err : Text } {
    switch (evmBuyerActionPrecheck(jobId, signature)) { case (?refusal) { return #err(refusal) }; case (null) {} };
    switch (evmBuyerAdmit()) { case (?refusal) { return #err(refusal) }; case (null) {} };
    await registry.confirmJobEvm(jobId, Blob.toArray(signature));
  };

  public func disputeJobEvm(jobId : Text, signature : Blob, reason : Text) : async { #ok; #err : Text } {
    switch (evmBuyerActionPrecheck(jobId, signature)) { case (?refusal) { return #err(refusal) }; case (null) {} };
    // Not the cycle floor: a dispute refused for it until the window closes pays the operator. For
    // the same reason the rate limit is not the one payments use. Anyone can still use it up with bad
    // signatures; a buyer who cannot get through asks a controller for resolveDispute.
    if (not gate.admitSignatureCheck()) { return #err("Rate limited: too many disputes are being checked — retry shortly") };
    registry.disputeJobEvm(jobId, Blob.toArray(signature), reason);
  };

  // Controller-only: settle (refundBuyer = false) or refund (true) a #Submitted, #Disputed or
  // #Verified job — how a disputed BuyerConfirm job is decided before its timeout refunds it, and
  // how a job a failed operator payment left #Verified is re-driven.
  public shared(msg) func resolveDispute(jobId : Text, refundBuyer : Bool) : async { #ok; #err : Text } {
    requireController(msg.caller);
    await registry.resolveDispute(jobId, refundBuyer);
  };

  // Query: job status and results
  public query func getJobStatus(jobId : Text) : async ?Ic402.JobStatus {
    registry.getJobStatus(jobId);
  };

  // 2.22.0: a job's params, result and proof are for its buyer, its assigned operator and the
  // controllers; anyone else gets null (job ids are sequential, so they are easy to guess). An
  // EVM-paid buyer (a 0x address) has no principal to call as: getJobResultEvm. getJobStatus stays public.
  func canReadJob(caller : Principal, job : Ic402.Job) : Bool {
    job.buyer == Principal.toText(caller) or job.operator == ?caller or Principal.isController(caller);
  };

  public shared query (msg) func getJob(jobId : Text) : async ?Ic402.Job {
    switch (registry.getJob(jobId)) {
      case (?job) { if (canReadJob(msg.caller, job)) { ?job } else { null } };
      case (null) { null };
    };
  };

  // 2.34.0: the result for the buyer of a job paid on an EVM chain, on its "read" signature.
  public query func getJobResultEvm(jobId : Text, signature : Blob) : async { #ok : ?Blob; #err : Text } {
    registry.getJobResultEvm(jobId, Blob.toArray(signature));
  };

  // Observability (controller-only): list a service's jobs, optionally filtered by status —
  // e.g. statusFilter = ?#Settling to enumerate jobs parked mid-settlement.
  public shared query (msg) func listJobs(serviceId : Text, statusFilter : ?Ic402.JobStatus) : async [Ic402.Job] {
    requireController(msg.caller);
    registry.listJobs(serviceId, statusFilter);
  };

  public shared query (msg) func getJobResult(jobId : Text) : async ?Blob {
    switch (registry.getJob(jobId)) {
      case (?job) { if (canReadJob(msg.caller, job)) { registry.getJobResult(jobId) } else { null } };
      case (null) { null };
    };
  };

  // ═══════════════════════════════════════════════════════════════════════
  // OPTIONAL: EVM Remote Signer
  //
  // The canister signs EVM transactions using tECDSA. The client handles
  // RPC submission, receipt polling, and HTTP requests. This eliminates
  // EVM RPC calls from the canister.
  //
  // Requires: USDC/ETH at the canister's EVM address on the target chain.
  // Remove this section if you only need ICP payments.
  // ═══════════════════════════════════════════════════════════════════════

  transient let signer = Ic402.EvmSigner.EvmSigner("key_1");

  /// Sign an EIP-3009 authorization for x402 payment.
  /// Client probes the URL, extracts chain/token/recipient/amount from the 402, and calls this.
  /// Canister signs → returns header → client retries with header.
  public shared(msg) func signX402Payment(
    chainId : Nat,
    tokenAddress : Text,
    recipient : Text,
    amount : Nat,
    tokenName : Text,
    tokenVersion : Text,
  ) : async { #ok : Ic402.SignedAuthorization; #err : Text } {
    requireController(msg.caller);
    await signer.signEip3009Authorization(chainId, tokenAddress, recipient, amount, tokenName, tokenVersion);
  };

  /// Sign an ERC-20 transfer. Client provides nonce + gas from their RPC.
  public shared(msg) func signErc20Transfer(
    chainId : Nat,
    tokenAddress : Text,
    recipientAddress : Text,
    amount : Nat,
    nonce : Nat,
    maxFeePerGas : Nat,
    maxPriorityFeePerGas : Nat,
  ) : async { #ok : Ic402.SignedTransaction; #err : Text } {
    requireController(msg.caller);
    await signer.signErc20Transfer(chainId, tokenAddress, recipientAddress, amount, nonce, maxFeePerGas, maxPriorityFeePerGas);
  };

  /// Sign a native ETH transfer. Client provides nonce + gas from their RPC.
  public shared(msg) func signEthTransfer(
    chainId : Nat,
    recipientAddress : Text,
    amountWei : Nat,
    gasLimit : Nat,
    nonce : Nat,
    maxFeePerGas : Nat,
    maxPriorityFeePerGas : Nat,
  ) : async { #ok : Ic402.SignedTransaction; #err : Text } {
    requireController(msg.caller);
    await signer.signEthTransfer(chainId, recipientAddress, amountWei, gasLimit, nonce, maxFeePerGas, maxPriorityFeePerGas);
  };

  /// Sign an ERC-8004 agent registration tx.
  /// Client provides nonce + gas from their RPC, broadcasts + polls receipt.
  public shared(msg) func signAgentRegistration(
    nonce : Nat,
    maxFeePerGas : Nat,
    maxPriorityFeePerGas : Nat,
  ) : async { #ok : Ic402.SignedTransaction; #err : Text } {
    requireController(msg.caller);
    await signer.signRegistration(
      "0x140D228d099367c273fDCD3C4Bfd87342ad7a8D2",
      84532,
      identity.getCard(),
      // register(string,string,string,string[],string[],bool) writes 5 strings/arrays and
      // emits AgentRegistered; 350_000 was insufficient (reverted out of gas, gasUsed ==
      // limit). An observed successful mint on Base Sepolia used ~396,621 gas; 600_000
      // gives headroom (unused gas is refunded — only consumed gas is charged).
      600_000,
      nonce,
      maxFeePerGas,
      maxPriorityFeePerGas,
    );
  };

  /// Sign arbitrary EIP-712 typed data. The generic primitive for DEX integration.
  /// The caller provides pre-computed domainSeparator and structHash (32 bytes each).
  /// The canister computes the EIP-712 digest and signs with tECDSA.
  public shared(msg) func signTypedData(
    domainSeparator : [Nat8],
    structHash : [Nat8],
  ) : async { #ok : Ic402.SignedTypedData; #err : Text } {
    requireController(msg.caller);
    await signer.signTypedData(domainSeparator, structHash);
  };

  // ── Derivation-path signers (2.15.0) ──
  //
  // `signer` above is constructed with the one-argument form, so it signs on the
  // canister's own root key — the empty path. That is the library default, not a
  // recommendation: a deployment running more than one purpose off one key name should
  // give each purpose its own labelled path, e.g. ["myapp", "payments", "secp256k1", "1"].
  //
  // The choice is permanent. The address derived under a path gets published to payers,
  // and a published address must never move — so pick the path BEFORE anyone sends funds
  // to the address it derives.

  /// The EVM address derived under an explicit derivation path.
  /// Refuses an over-limit path with `#err` rather than trapping.
  public shared (msg) func evmAddressAt(derivationPath : [Blob]) : async {
    #ok : Text;
    #err : Text;
  } {
    requireController(msg.caller);
    switch (Ic402.EvmSigner.EvmSignerAt("key_1", derivationPath)) {
      case (#err(e)) { #err(e) };
      case (#ok(s)) {
        let addr = await s.getEvmAddress();
        if (addr == "") { #err("address derivation failed") } else { #ok(addr) };
      };
    };
  };

  /// Sign EIP-712 typed data under an explicit derivation path.
  /// The returned digest + r/s/v let a caller recover the signer independently.
  public shared (msg) func signTypedDataAt(
    derivationPath : [Blob],
    domainSeparator : [Nat8],
    structHash : [Nat8],
  ) : async { #ok : Ic402.SignedTypedData; #err : Text } {
    requireController(msg.caller);
    switch (Ic402.EvmSigner.EvmSignerAt("key_1", derivationPath)) {
      case (#err(e)) { #err(e) };
      case (#ok(s)) { await s.signTypedData(domainSeparator, structHash) };
    };
  };

  /// The EVM address an EvmSender derives under an explicit path.
  /// Must equal `evmAddressAt(path)` and `gatewayRecipientAt(path)` for the same path —
  /// the signer, the outbound sender and the inbound recipient are one address.
  public shared (msg) func senderAddressAt(derivationPath : [Blob]) : async {
    #ok : Text;
    #err : Text;
  } {
    requireController(msg.caller);
    switch (Ic402.EvmSender.EvmSenderAt("key_1", null, derivationPath)) {
      case (#err(e)) { #err(e) };
      case (#ok(snd)) {
        let addr = await snd.getEvmAddress();
        if (addr == "") { #err("address derivation failed") } else { #ok(addr) };
      };
    };
  };

  /// The identity public key under an explicit path, as a 0x-prefixed EVM address.
  public shared (msg) func identityAddressAt(derivationPath : [Blob]) : async {
    #ok : Text;
    #err : Text;
  } {
    requireController(msg.caller);
    switch (await identity.getPublicKeyAt("key_1", derivationPath)) {
      case (#err(e)) { #err(e) };
      case (#ok(pk)) {
        switch (Ic402.EvmAddress.fromCompressedPublicKey(Blob.toArray(pk))) {
          case (#ok(a)) { #ok(a) };
          case (#err(m)) { #err(m) };
        };
      };
    };
  };

  /// Move the gateway's EVM keys — outbound sender and inbound recipient — onto one path.
  ///
  /// NOT PERSISTED: a production consumer re-applies this after every upgrade, in the same
  /// init block that calls loadStable and AFTER loadStable, exactly as it would for setEvmChains
  /// (see Gateway.setEvmDerivationPath).
  public shared (msg) func setGatewayDerivationPath(derivationPath : [Blob]) : async {
    #ok;
    #err : Text;
  } {
    requireController(msg.caller);
    gate.setEvmDerivationPath(derivationPath);
  };

  /// The path the gateway's EVM keys derive under.
  public query func gatewayDerivationPath() : async [Blob] { gate.getEvmDerivationPath() };

  /// 2.23.1: lift every EVM payer cooldown (see Gateway.clearEvmPayerCooldowns). Controller-only.
  public shared (msg) func clearEvmPayerCooldowns() : async Nat {
    requireController(msg.caller);
    gate.clearEvmPayerCooldowns();
  };

  /// 2.23.1: lift one EVM payer's cooldown (see Gateway.liftEvmPayerCooldown). Controller-only.
  public shared (msg) func liftEvmPayerCooldown(chainId : Nat, token : Text, from : Text) : async Bool {
    requireController(msg.caller);
    gate.liftEvmPayerCooldown(chainId, token, from);
  };

  /// 2.23.2: lift the gas stop on a chain (see Gateway.liftEvmGasStop). Controller-only.
  public shared (msg) func liftEvmGasStop(chainId : Nat) : async Bool {
    requireController(msg.caller);
    gate.liftEvmGasStop(chainId);
  };

  /// 2.24.0: the split-payee ceiling, in basis points, or null for off (see
  /// Gateway.setEvmSplitCeiling). Controller-only.
  public shared (msg) func setEvmSplitCeiling(bps : ?Nat) : async { #ok; #err : Text } {
    requireController(msg.caller);
    gate.setEvmSplitCeiling(bps);
  };

  /// ICP payments over HTTP (see Gateway.setIcpOverHttp): off by default, and an upgrade turns them
  /// off again. While on, anyone can spend any approval given to this canister by naming the
  /// approver. Controller-only; the integration tests use it to cover both settings.
  public shared (msg) func setIcpOverHttp(on : Bool) : async () {
    requireController(msg.caller);
    gate.setIcpOverHttp(on);
  };

  /// 2.27.0: bound how long the library's EVM-RPC and ledger READ calls may wait for an answer
  /// (see Gateway.setReadWaits; null waits for it, the default here). Transient: a real integrator
  /// applies it in its init block, after loadStable. Controller-only; the replica suites use it.
  public shared (msg) func setReadWaits(w : { evmSecs : ?Nat; ledgerSecs : ?Nat }) : async { #ok; #err : Text } {
    requireController(msg.caller);
    gate.setReadWaits(w);
  };

  /// 2.27.0: the global rate limit on EVM signature checks (see Gateway.setSignatureCheckRate;
  /// defaults 60 at once, 120 a minute). Transient: a real integrator applies it in its init block.
  /// Controller-only.
  public shared (msg) func setSignatureCheckRate(r : { burst : Nat; perMinute : Nat }) : async { #ok; #err : Text } {
    requireController(msg.caller);
    gate.setSignatureCheckRate(r);
  };

  /// 2.24.0: settle an EVM charge paid to a split payee (see Gateway.settleToSplit). Controller-
  /// only, because the finder and share must come from the operator's own records, never from the
  /// payer: a real integrator calls it from its own paid route with the codes it honours.
  public shared (msg) func settleToSplit(sig : Ic402.PaymentSignature, expectedAmount : ?Nat, finder : Text, finderShareBps : Nat) : async Ic402.PaymentResult {
    requireController(msg.caller);
    await gate.settleToSplit(sig, expectedAmount, { finder; finderShareBps });
  };

  /// The cheap checks settle makes on an EVM payment before its signature (see
  /// Gateway.precheckEvmPayment). A real integrator calls it from its `system func inspect`.
  /// Controller-only; the replica suite uses it.
  public shared query (msg) func precheckEvmPayment(sig : Ic402.PaymentSignature, expectedAmount : Nat) : async { #ok; #err : Text } {
    requireController(msg.caller);
    gate.precheckEvmPayment(sig, expectedAmount, null);
  };

  /// The address the gateway's OWN outbound sender signs from — the one that must equal the
  /// published recipient. Derived here through the same path the gateway holds.
  public shared (msg) func gatewaySenderAddress() : async { #ok : Text; #err : Text } {
    requireController(msg.caller);
    switch (Ic402.EvmSender.EvmSenderAt("key_1", null, gate.getEvmDerivationPath())) {
      case (#err(e)) { #err(e) };
      case (#ok(snd)) {
        let addr = await snd.getEvmAddress();
        if (addr == "") { #err("address derivation failed") } else { #ok(addr) };
      };
    };
  };

  /// Derive the gateway's inbound EVM recipient under an explicit path.
  ///
  /// The recipient is a SINGLE persisted slot, so the first successful derivation wins and
  /// later calls return `#ok` without re-deriving — a gateway has one recipient and a
  /// published address must never move. Validation still runs first, so an invalid path is
  /// refused even when the slot is already filled.
  public shared (msg) func deriveGatewayRecipientAt(derivationPath : [Blob]) : async {
    #ok;
    #err : Text;
  } {
    requireController(msg.caller);
    await gate.deriveEvmRecipientAt("key_1", derivationPath);
  };

  /// The gateway's current inbound EVM recipient, if derived.
  public query func gatewayRecipient() : async ?Text { gate.getEvmRecipient() };

  /// Helper: compute keccak256 hash of a byte array. Useful for building type hashes.
  /// Controller-only, as the diagnostics below: a query can also be called as an update, which this
  /// canister pays for.
  public shared query (msg) func keccak256(data : [Nat8]) : async [Nat8] {
    requireController(msg.caller);
    Ic402.EvmAddress.keccak256(data);
  };

  // ═══════════════════════════════════════════════════════════════════════
  // DIAGNOSTICS: Ed25519 verification
  //
  // The raw RFC 8032 check behind Ic402.verifyCallerEd25519 and the session voucher gate —
  // exposed so a client can confirm the canister agrees with its own Ed25519 library, and
  // so CI can check that agreement against OpenSSL over thousands of fresh signatures.
  //
  // Policy: canonical S (< L), canonical A and R, cofactorless [S]B = R + [k]A, small-order
  // public keys refused, and false — never a trap — for any malformed input.
  //
  // Queries, controller-only: verification costs no state, but anyone (another canister included)
  // can call a query as an update, and each check would then cost this canister about 200M
  // instructions, outside every rate limit. Remove this section if unwanted.
  // ═══════════════════════════════════════════════════════════════════════

  /// True iff `signature` (64 bytes, R ‖ S) is a valid Ed25519 signature of `message` under the
  /// raw 32-byte `publicKey`. False for anything malformed.
  /// Controller-only.
  public shared query (msg) func ed25519Verify(signature : Blob, message : Blob, publicKey : Blob) : async Bool {
    requireController(msg.caller);
    Ed25519.verify(signature, message, publicKey);
  };

  /// The same check, plus what it cost: instructions, and bytes allocated during the call.
  /// Before 2.16.1 one verification allocated ~245 MB and burned ~4.96 billion instructions. On
  /// an update path (a voucher, a caller check) wasm memory never shrinks, so that peak stayed
  /// as canister memory; a query's growth is discarded. Controller-only.
  public shared query (msg) func ed25519VerifyCost(signature : Blob, message : Blob, publicKey : Blob) : async {
    valid : Bool;
    instructions : Nat64;
    allocatedBytes : Nat;
  } {
    requireController(msg.caller);
    var valid = false;
    let before = Prim.rts_total_allocation();
    let instructions = IC.countInstructions(func() { valid := Ed25519.verify(signature, message, publicKey) });
    { valid; instructions; allocatedBytes = Prim.rts_total_allocation() - before };
  };

  // ═══════════════════════════════════════════════════════════════════════
  // OPTIONAL: Threshold Schnorr signing (Ed25519 / BIP340-secp256k1)
  //
  // A second signing rail beside tECDSA, for protocols that need Schnorr:
  // Ed25519 (Solana, RFC8032 consumers) and BIP340-secp256k1 (Bitcoin taproot,
  // Nostr). The library module is a bare primitive — it holds no policy and no
  // audit log. THIS canister is where that policy lives, which is why both
  // endpoints below are controller-gated.
  //
  // Note the derivation path is a PARAMETER, not a constant. A published key is
  // permanent once a customer uses it, so the choice belongs to the deployment,
  // not to ic402. Passing `[]` signs with the canister's own root key.
  //
  // Remove this section if you only need ECDSA.
  // ═══════════════════════════════════════════════════════════════════════

  transient let schnorr = Ic402.SchnorrSigner.SchnorrSigner("key_1"); // patched to "dfx_test_key" for local

  /// Derive a threshold Schnorr public key. Costs no cycles.
  ///
  /// Returns the 32-byte RFC8032 key for `#ed25519`, or the 33-byte SEC1-compressed
  /// key for `#bip340secp256k1` — drop its first byte for BIP340's x-only form.
  /// `chainCode` accompanies the key for BIP32-style off-chain derivation.
  public shared (msg) func schnorrPublicKey(
    algorithm : Ic402.SchnorrAlgorithm,
    derivationPath : [Blob],
  ) : async { #ok : Ic402.SchnorrPublicKey; #err : Text } {
    requireController(msg.caller);
    await schnorr.getPublicKey(algorithm, derivationPath);
  };

  /// Sign a message with the canister's threshold Schnorr key.
  ///
  /// `aux` carries the BIP341 taproot tweak and is valid only for
  /// `#bip340secp256k1`; when supplied, the signature verifies against the TWEAKED
  /// output key, not the key `schnorrPublicKey` returns.
  ///
  /// Returns 64 raw signature bytes. Ed25519 threshold signatures are
  /// non-deterministic — the same message signs to different bytes each time, so
  /// verify rather than compare.
  ///
  /// A real deployment would record the (caller, path, message hash) here before
  /// returning, and check a spend policy first. The library deliberately does
  /// neither — see the SchnorrSigner doc comment.
  public shared (msg) func schnorrSign(
    algorithm : Ic402.SchnorrAlgorithm,
    derivationPath : [Blob],
    message : Blob,
    aux : ?Ic402.SchnorrAux,
  ) : async { #ok : [Nat8]; #err : Text } {
    requireController(msg.caller);
    await schnorr.sign(algorithm, derivationPath, message, aux);
  };

  // ═══════════════════════════════════════════════════════════════════════
  // OPTIONAL: ERC-8004 Identity Metadata
  //
  // Stores agent metadata for discovery. Registration is done via
  // signAgentRegistration() + client-side broadcast.
  //
  // Remove this section if you don't need cross-chain agent discovery.
  // ═══════════════════════════════════════════════════════════════════════

  // (identity is declared at top for stable state loading)

  public query func getAgentCard() : async Ic402.AgentCard { identity.getCard() };
  public query func getAgentId() : async ?Nat { identity.getAgentId() };
  public func getEvmPublicKey() : async Blob { await identity.getPublicKey("key_1") };
  public func getEvmAddress() : async Text { await identity.getEvmAddress() };

  // Admin
  // ═══════════════════════════════════════════════════════════════════════

  public shared(msg) func setPolicy(p : Ic402.SpendingPolicy) : async () {
    requireController(msg.caller);
    gate.setPolicy(null, p);
  };

  // Read back the LIVE global spending policy (the one set via setPolicy(null, _)).
  // Public read-only query: the limits are non-secret (they're advertised in the 402
  // challenge anyway) and this lets clients/the demo display the in-canister policy
  // instead of hardcoding it.
  public query func getPolicyConfig() : async Ic402.SpendingPolicy {
    // SEC-4: this is a PUBLIC query, so redact the access-control roster — the spend
    // limits are non-secret (advertised in the 402 challenge) but allowedCallers /
    // blockedCallers are an access-control list that shouldn't be world-readable.
    let p = gate.getGlobalPolicy();
    { p with allowedCallers = null; blockedCallers = null };
  };

  // Operator health / metrics (controller-only): cycle balance + job/session status counts.
  // NEW-4 observability: watch `jobs.parked` and `sessions.closing` — those are funds parked
  // mid-settlement (an EVM transfer that broadcast but hasn't confirmed); reconcileJob /
  // forceResolveSession clear them. Each EVM settle burns ~100B cycles (~7 EVM-RPC outcalls + a
  // tECDSA sign), so cyclesBalance is the other key thing to watch — and EvmSender refuses to
  // broadcast below a 120B floor (MIN_BROADCAST_CYCLES).
  public shared query (msg) func health() : async {
    cyclesBalance : Nat;
    jobs : { total : Nat; settling : Nat; settled : Nat; refunded : Nat; expired : Nat; active : Nat; parked : Nat };
    sessions : { total : Nat; open : Nat; closing : Nat; closed : Nat; expired : Nat; refundOwed : Nat };
    timers : { sessionExpiryArmed : Bool; jobExpiryArmed : Bool; jobExpiryActive : Bool; maintenanceArmed : Bool };
  } {
    requireController(msg.caller);
    {
      cyclesBalance = Cycles.balance();
      jobs = registry.jobCounts();
      sessions = gate.sessionCounts();
      // Cycles observability: a recurring timer is billed per TICK regardless of what its
      // callback finds, so these three booleans explain the canister's fixed burn. Steady state
      // on an idle canister is sessionExpiryArmed = false (nothing to expire ⇒ nothing ticking;
      // since 2.17.5 that includes a canister whose sessions are all #closed)
      // and jobExpiryActive = false (the job sweep idle-polls hourly). Both go true while there
      // is real work. Right after an install or upgrade those two read true with zero
      // sessions/jobs for up to one interval — startTimers arms unconditionally (the init body
      // re-runs BEFORE postupgrade restores stable state) and the first tick is what disarms;
      // staying true past that is a bug. jobExpiryArmed, by contrast, stays true on an idle
      // canister by design: that is the hourly idle poll, not the working cadence.
      // maintenanceArmed is the gateway's hourly clean-up (2.19.0): true here, since this example
      // calls startTimers; false on a host that starts with startTimersWith({ hourlyGc = false })
      // and runs gate.runMaintenance() itself.
      timers = {
        sessionExpiryArmed = gate.sessionExpiryTimerArmed();
        jobExpiryArmed = registry.expiryTimerArmed();
        jobExpiryActive = registry.expiryTimerActive();
        maintenanceArmed = gate.maintenanceTimerArmed();
      };
    };
  };

  public shared(msg) func forceCloseSession(sessionId : Text) : async Ic402.PaymentResult {
    requireController(msg.caller);
    await gate.forceCloseSession(sessionId);
  };

  // Recovery (controller-only): CONFIRM-ONLY auto-reconcile of a job parked mid-settlement. Finds
  // the stored parked tx, re-polls it on-chain, and finalizes #Settled/#Refunded ONLY on a mined
  // status==1 — never re-broadcasts. Use `health`/`listJobs` to find parked jobs (#Settling).
  public shared(msg) func reconcileJob(jobId : Text) : async { #ok : Text; #err : Text } {
    requireController(msg.caller);
    await registry.reconcileJob(jobId);
  };

  // Manual escape hatches (controller-only) for a parked record whose tx is genuinely dead
  // (reverted / never mined, so reconcileJob can't finalize it). Verify the on-chain outcome
  // yourself, then force the record to a terminal state so it stops pinning memory. STATE
  // assertion only — these move NO funds; reconcile any real fund movement out-of-band.
  public shared(msg) func resolveJob(jobId : Text, terminal : Ic402.JobStatus) : async { #ok; #err : Text } {
    requireController(msg.caller);
    registry.resolveJob(jobId, terminal);
  };

  // For an ICP session only after reconcileSession, with the ledger reachable, said that it cannot
  // finish: forcing one leaves the recipient's consumed share in the escrow. sweepIcp moves it, but only once
  // the payer has recovered what is owed to them (docs/recovery-runbook.md, "Moving ICP by hand").
  public shared(msg) func forceResolveSession(sessionId : Text) : async { #ok; #err : Text } {
    requireController(msg.caller);
    gate.forceResolveSession(sessionId);
  };

  // Controller-only: the limits on opening EVM sessions (Gateway.setEvmSessionLimits). Until an
  // upgrade, which restores the library's defaults: a real deployment sets its own at init.
  public shared(msg) func setEvmSessionLimits(limits : { reopenDelaySeconds : Nat; maxPerHour : ?Nat }) : async { #ok; #err : Text } {
    requireController(msg.caller);
    gate.setEvmSessionLimits(limits);
  };

  // Controller-only: after a snapshot of the canister was loaded, payouts are held, because its
  // records may be older than what it has paid. checkPayouts looks now, and says why each kind is
  // held. Close what was already paid (forceResolveSession, resolveJob), then resumePayouts.
  // docs/recovery-runbook.md has the steps.
  public shared(msg) func checkPayouts() : async { sessions : ?Text; jobs : ?Text } {
    requireController(msg.caller);
    { sessions = await gate.checkPayouts(); jobs = await registry.checkPayouts() };
  };

  public shared(msg) func resumePayouts() : async { sessions : Bool; jobs : Bool } {
    requireController(msg.caller);
    { sessions = gate.resumePayouts(); jobs = registry.resumePayouts() };
  };

  // Controller-only: every session that has not ended, to compare with the ledger and the chain.
  // 2.34.0: also those that ended owing their payer, and what an unfinished close last sent.
  public shared query (msg) func listUnfinishedSessions() : async [Ic402.UnfinishedSession] {
    requireController(msg.caller);
    gate.unfinishedSessions();
  };

  // Controller-only: EVM charges that were sent but got no receipt. Check each tx on chain, then
  // deliver or refund (sweepEvm). In memory: read it before an upgrade.
  public shared query (msg) func listUnconfirmedCharges() : async [Ic402.EvmSender.UnconfirmedCharge] {
    requireController(msg.caller);
    gate.unconfirmedCharges();
  };

  // Controller-only: before an upgrade, stop starting anything that moves money, then wait until the
  // counts are 0. docs/upgrade-safety.md has the steps. An upgrade ends the pause.
  public shared (msg) func pauseMoney(on : Bool) : async () {
    requireController(msg.caller);
    gate.pauseMoney(on);
    registry.pauseMoney(on);
  };

  public shared query (msg) func moneyInFlight() : async { paused : Bool; payments : Nat; jobPayouts : Nat; evmDeposits : Nat } {
    requireController(msg.caller);
    {
      paused = gate.moneyPaused();
      payments = gate.moneyMovesInFlight();
      jobPayouts = registry.moneyMovesInFlight();
      evmDeposits = gate.pendingEvmDepositCount();
    };
  };

  // Controller-only: drop an owed-refund entry (health().sessions.refundOwed) whose escrow is in
  // fact empty — a refund the close reported as failed that had landed. Check the escrow balance
  // first: afterwards recoverEscrow refuses the session. Moves no funds.
  public shared(msg) func clearRefundOwed(sessionId : Text) : async { #ok; #err : Text } {
    requireController(msg.caller);
    gate.clearRefundOwed(sessionId);
  };

  // Recovery (controller-only): reconcile a session left in #closing. EVM: CONFIRM-ONLY re-poll of
  // the stored parked close tx; finalizes #closed only on a mined status==1 (never re-broadcasts).
  // A confirmed settle with a remainder still owed can't be auto-completed (the refund is unsent) —
  // use forceResolveSession + sweepEvm there. ICP (2.20.0): after a settle rejected with an unknown
  // outcome, reads the escrow balance and reopens the session (nothing paid) or closes it with the
  // remainder recoverable by the payer (paid). Find such sessions via `health` (sessions.closing).
  public shared(msg) func reconcileSession(sessionId : Text) : async { #ok : Text; #err : Text } {
    requireController(msg.caller);
    await gate.reconcileSession(sessionId);
  };

  // Operator EVM escape hatch (controller-only): transfer `amount` of an ERC-20 (e.g. USDC) from
  // the canister's OWN tECDSA-derived EVM address to `to` on `chainId`, via the confirmed-transfer
  // sender (reports #confirmed only after a mined status==1). Use it to evacuate the address on a
  // key/subnet-compromise suspicion, or to settle a never-landed refund for a job/session you had
  // to force-resolve. The operator supplies `amount` (read the on-chain balance off-chain) so no
  // balanceOf RPC is needed; the chain enforces the actual balance.
  public shared(msg) func sweepEvm(chainId : Nat, token : Text, to : Text, amount : Nat) : async {
    #confirmed : Text;
    #reverted : Text;
    #pending : Text;
    #err : Text;
  } {
    requireController(msg.caller);
    await gate.sendErc20TransferConfirmed(chainId, token, to, amount);
  };

  // The same for ICP-ledger money (controller-only): out of the account charges and jobs are paid into
  // (#main), or out of the escrow of a session that has ended (#session). docs/recovery-runbook.md says
  // when. The ledger's fee comes on top of `amount`.
  public shared(msg) func sweepIcp(ledger : Principal, from : { #main; #session : Text }, to : Ic402.Account, amount : Nat) : async { #ok : Nat; #err : Text } {
    requireController(msg.caller);
    await gate.sweepIcp(ledger, from, to, amount);
  };

  // ── M8: inbound EVM deposit drain + reconcile (controller-only) ──
  //
  // An inbound EVM session deposit that was broadcast but not confirmed within openSession's poll
  // budget is tracked so it can be refunded if it later mines, rather than stranding in the shared
  // pool. The tracker does NOT survive an upgrade: pauseMoney(true), then reconcileEvmDeposit(txHash)
  // each straggler until moneyInFlight() is all 0 (docs/upgrade-safety.md). setEvmDrainMode(true) stops
  // only new EVM session opens.

  public shared query (msg) func pendingEvmDepositCount() : async Nat {
    requireController(msg.caller);
    gate.pendingEvmDepositCount();
  };

  public shared query (msg) func listPendingEvmDeposits() : async [{
    txHash : Text; payer : Principal; payerEvmAddress : Text; chainId : Nat; token : Text; amount : Nat; createdAt : Int;
  }] {
    requireController(msg.caller);
    gate.listPendingEvmDeposits();
  };

  public shared (msg) func setEvmDrainMode(on : Bool) : async () {
    requireController(msg.caller);
    gate.setEvmDrainMode(on);
  };

  // ── Runtime EVM chain reconfiguration (controller-only) ──
  //
  // Repoint the EVM rail (402 `accepts`, verify/settle, session opens) at a different chain
  // set — e.g. Base Sepolia ↔ Base mainnet — without redeploying. Open sessions and in-flight
  // requests keep the chains they started on and drain naturally (see Gateway.setEvmChains).
  // NB TRANSIENT: this demo does NOT persist the override, so an upgrade reverts to the
  // compiled-in config. A production consumer should persist its choice in ITS stable state
  // (e.g. `stable var evmChainsOverride : ?[Ic402.EvmChainConfig]`) and re-apply it after
  // loadStable in the actor body — then verify with getEvmChains.
  public shared (msg) func setEvmChains(chains : [Ic402.EvmChainConfig]) : async { #ok; #err : Text } {
    requireController(msg.caller);
    gate.setEvmChains(chains);
  };

  public shared query (msg) func getEvmChains() : async [Ic402.EvmChainConfig] {
    requireController(msg.caller);
    gate.getEvmChains();
  };

  public shared query (msg) func getEvmDrainMode() : async Bool {
    requireController(msg.caller);
    gate.getEvmDrainMode();
  };

  // Reconcile a pending inbound deposit: on a mined deposit, REFUND it to the payer's EVM address;
  // drop it if the deposit reverted; otherwise leave it for a later retry.
  public shared (msg) func reconcileEvmDeposit(txHash : Text) : async {
    #refunded : Text; #reverted; #stillPending; #notFound; #err : Text;
  } {
    requireController(msg.caller);
    await gate.reconcileEvmDeposit(txHash);
  };

  public shared query (msg) func verifyGrant(grant : Ic402.AccessGrant) : async Ic402.AccessGrantResult {
    gate.verifyGrant(msg.caller, grant);
  };

  // ── Internal stubs ──

  // Controller-only guard for admin/observability endpoints. Named (vs a bare `assert`) so the
  // auth policy lives in one place, an omission on a new endpoint is visible in review, and the
  // trap carries a clear reason instead of "assertion failed".
  func requireController(caller : Principal) {
    if (not Principal.isController(caller)) { Debug.trap("Unauthorized: controller-only endpoint") };
  };

  func doSearch(q : Text) : [Text] {
    ["ic402: payment library for ICP canisters", "Query: " # q]
  };
  func doQuery(question : Text) : Text { "Answer to: " # question };
};
