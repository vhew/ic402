/// ic402 — EVM remote signer (sign-only mode).
///
/// Signs EVM transactions using the canister's threshold ECDSA key
/// but does NOT broadcast them. The client library handles RPC submission.
///
/// This eliminates EVM RPC calls from the canister, reducing cycles cost
/// by 40-85% for outbound operations.
///
/// NO ACCESS CONTROL, NO POLICY. The signer checks nothing: no caller, no spend cap, no
/// recipient or amount limit, no log. Whoever reaches a sign method signs with the
/// canister's key, so a public wrapper lets any caller sign a transfer of everything the
/// canister's EVM address holds. Gate every method you expose to the controller
/// (`assert(Principal.isController(msg.caller))`, as example/main.mo does) and put any
/// limits in that wrapper.
///
/// Usage:
/// ```motoko
/// transient let signer = EvmSigner.EvmSigner("dfx_test_key");
/// public shared (msg) func signErc20Transfer(/* … */) : async { #ok : EvmSigner.SignedTransaction; #err : Text } {
///   assert (Principal.isController(msg.caller)); // the signer itself checks nothing
///   await signer.signErc20Transfer(chainId, token, to, amount, nonce, maxFee, priorityFee);
///   // #ok({ rawTx; txHash }): the client broadcasts rawTx via its own RPC provider
/// };
/// ```

import EvmUtils "EvmUtils";
import EvmAddress "EvmAddress";
import Blob "mo:base/Blob";
import Array "mo:base/Array";
import Nat "mo:base/Nat";
import Nat8 "mo:base/Nat8";
import Int "mo:base/Int";
import Time "mo:base/Time";
import Text "mo:base/Text";
import Error "mo:base/Error";
import IC "mo:ic";
import Call "mo:ic/Call";
import Eip712 "Eip712";
import Utils "Utils";
import SchnorrSigner "SchnorrSigner";

module {

  /// Signed EVM transaction ready for client-side broadcast.
  public type SignedTransaction = {
    rawTx : Text;     // 0x-prefixed hex RLP-encoded signed tx
    txHash : Text;     // 0x-prefixed hash of the unsigned tx (for tracking)
  };

  /// Signed EIP-3009 authorization for x402 payment headers.
  public type SignedAuthorization = {
    header : Text;     // Base64-encoded x402 v2 payment header
    paidAmount : Nat;  // Amount authorized (token smallest unit)
    authorization : {  // Raw fields for client verification
      from : Text;
      to : Text;
      value : Nat;
      validAfter : Nat;
      validBefore : Nat;
      nonce : Text;    // hex
      signature : Text; // hex (r || s || v)
    };
  };

  /// Signed EIP-712 typed data — the generic signing primitive.
  /// Used for DEX agent wallet registration, trading actions, and any protocol
  /// that uses EIP-712 for off-chain signed messages.
  public type SignedTypedData = {
    signature : Text;  // 0x-prefixed hex (r || s || v, 65 bytes = 130 hex chars)
    signer : Text;     // signer's EVM address (0x-prefixed)
    digest : Text;     // the EIP-712 digest that was signed (0x-prefixed hex)
    v : Nat8;
    r : Text;          // 0x-prefixed hex, 32 bytes
    s : Text;          // 0x-prefixed hex, 32 bytes
  };

  /// EVM transaction signer using canister's tECDSA key.
  /// Does not make any EVM RPC calls — the client provides chain state
  /// (nonce, gas prices) and handles broadcasting.
  ///
  /// `derivationPath` is fixed for the life of the instance — there is no setter and no
  /// per-call override. An EVM address derived under a path is PUBLISHED, and a published
  /// address must never move; letting it change after construction would silently strand
  /// funds sent to the old one. One signer per purpose, constructed once.
  ///
  /// Construct it through `EvmSigner(keyName)` (empty path, the 2.14.0 behaviour) or
  /// `EvmSignerAt(keyName, path)` (validated). This class is not called directly in the
  /// one-argument case only because Motoko has no constructor overloading — see the
  /// factories below.
  public class Signer(ecdsaKeyName : Text, derivationPath : [Blob]) {

    var cachedPubKey : ?[Nat8] = null;
    var cachedEvmAddr : ?Text = null;
    // M-6: nonceCounter removed — was not persisted across upgrades.
    // 2.22.0: Time.now() alone was not unique — it is the same for every message in a round, so
    // two signs in one round produced the same EIP-3009 nonce and the second authorization could
    // never execute (the token marks the nonce used). The nonce is now the time AND this per-call
    // sequence number; the sequence resets on upgrade, but the time cannot repeat across one.
    var authNonceSeq : Nat = 0;

    /// 2.22.0: the EIP-3009 nonce for the next authorization this signer signs — the time in
    /// nanoseconds in the high 128 bits and a per-call sequence number in the low 64, so it is
    /// unique per call on this signer even within one round. signEip3009Authorization takes one
    /// per call; each call of this function consumes one.
    public func nextAuthorizationNonce() : [Nat8] {
      authNonceSeq += 1;
      EvmUtils.natToBytes(Int.abs(Time.now()) * 2 ** 64 + authNonceSeq % 2 ** 64, 32);
    };

    /// Get or cache the canister's compressed secp256k1 public key.
    public func getPublicKey() : async [Nat8] {
      switch (cachedPubKey) {
        case (?pk) { pk };
        case (null) {
          let result = await IC.ic.ecdsa_public_key({
            key_id = { name = ecdsaKeyName; curve = #secp256k1 };
            canister_id = null;
            derivation_path = derivationPath;
          });
          let pk = Blob.toArray(result.public_key);
          cachedPubKey := ?pk;
          pk;
        };
      };
    };

    /// Get or derive the canister's EVM address (0x-prefixed).
    public func getEvmAddress() : async Text {
      switch (cachedEvmAddr) {
        case (?addr) { addr };
        case (null) {
          let pk = await getPublicKey();
          switch (EvmAddress.fromCompressedPublicKey(pk)) {
            // C2: cache ONLY on success. Previously a transient #err cached "" permanently,
            // poisoning the signer — every later send used the empty/zero sender address.
            // Returning "" without caching lets the next call retry the derivation.
            case (#ok(a)) { cachedEvmAddr := ?a; a };
            case (#err(_)) { "" };
          };
        };
      };
    };

    /// Sign a generic EVM transaction. Client provides nonce and gas data.
    /// Returns the signed raw transaction hex for client-side broadcast.
    /// No access control, no policy: any destination, value and calldata. Gate it to the controller.
    public func signTransaction(
      chainId : Nat,
      toAddress : Text,
      calldata : [Nat8],
      value : Nat,
      gasLimit : Nat,
      nonce : Nat,
      maxFeePerGas : Nat,
      maxPriorityFeePerGas : Nat,
    ) : async { #ok : SignedTransaction; #err : Text } {
      // Malformed hex (odd length / invalid chars → []) or a wrong-length address would
      // hit addressToBytes' assert — an uncatchable local trap surfacing as an opaque
      // IC0503 instead of this module's structured errors. Reject up front.
      let toBytes = EvmUtils.hexToBytes(toAddress);
      if (toBytes.size() != 20) {
        return #err("Invalid 'to' address (expected a 20-byte / 40-hex-char address): " # toAddress);
      };
      try {
        let pubKey = await getPublicKey();

        let txParams : EvmUtils.TxParams = {
          chainId;
          nonce;
          maxPriorityFeePerGas;
          maxFeePerGas;
          gasLimit;
          to = toBytes;
          value;
          data = calldata;
        };
        let signingHash = EvmUtils.unsignedTxHash(txParams);

        let signResult = await Call.signWithEcdsa({
          key_id = { name = ecdsaKeyName; curve = #secp256k1 };
          derivation_path = derivationPath;
          message_hash = Blob.fromArray(signingHash);
        });
        let sigBytes = Blob.toArray(signResult.signature);
        let r = Array.subArray(sigBytes, 0, 32);
        // Normalize BEFORE parity recovery, so no manual yParity flip is needed.
        let (s, _) = EvmAddress.normalizeS(Array.subArray(sigBytes, 32, 32));
        let yParity = EvmAddress.recoverYParity(signingHash, r, s, pubKey);

        let rawTxBytes = EvmUtils.signedRawTx(txParams, r, s, yParity);
        #ok({
          rawTx = EvmUtils.bytesToHex(rawTxBytes);
          // The hash the chain lists it under: of the signed bytes, not the hash that was signed.
          txHash = EvmUtils.bytesToHex(EvmAddress.keccak256(rawTxBytes));
        });
      } catch (e) {
        #err("Signing failed: " # Error.message(e));
      };
    };

    /// Sign an ERC-20 `transfer(address,uint256)` transaction.
    /// Client provides nonce and gas data from their own RPC.
    /// No access control, no policy: any amount to any recipient. Gate it to the controller.
    public func signErc20Transfer(
      chainId : Nat,
      tokenAddress : Text,
      recipientAddress : Text,
      amount : Nat,
      nonce : Nat,
      maxFeePerGas : Nat,
      maxPriorityFeePerGas : Nat,
    ) : async { #ok : SignedTransaction; #err : Text } {
      let selector = EvmUtils.functionSelector("transfer(address,uint256)");
      let recipientBytes = EvmUtils.hexToBytes(recipientAddress);
      // L21 (same hazard as EvmSender.sendErc20Transfer): a malformed recipient (odd/invalid
      // hex → [], or truncated even-length hex) would be silently zero-extended to address(0)
      // or left-padded into a DIFFERENT valid address, then signed and handed to the client as
      // a broadcastable tx. Reject pre-sign. (signTransaction validates the TOKEN address; the
      // recipient is encoded into calldata HERE, so it needs its own check.)
      if (recipientBytes.size() != 20) {
        return #err("Invalid recipient address (expected a 20-byte / 40-hex-char address): " # recipientAddress);
      };
      // 2.22.0: the ABI encoder truncates to 32 bytes; an amount past uint256 would sign a different one.
      if (not EvmUtils.isUint256(amount)) {
        return #err("Amount does not fit uint256; nothing was signed");
      };
      let calldata = EvmUtils.abiEncodeFunctionCall(
        selector,
        [
          #static_(EvmUtils.natToBytes(EvmUtils.bytesToNat(recipientBytes), 32)),
          #static_(EvmUtils.abiEncodeUint256(amount)),
        ],
      );
      // 2.22.0: 100_000, was 65_000 — see EvmUtils.ERC20_TRANSFER_GAS.
      await signTransaction(chainId, tokenAddress, calldata, 0, EvmUtils.ERC20_TRANSFER_GAS, nonce, maxFeePerGas, maxPriorityFeePerGas);
    };

    /// Sign a native ETH transfer transaction.
    /// Client provides nonce and gas data from their own RPC.
    /// No access control, no policy: any amount to any recipient. Gate it to the controller.
    public func signEthTransfer(
      chainId : Nat,
      recipientAddress : Text,
      amountWei : Nat,
      gasLimit : Nat,
      nonce : Nat,
      maxFeePerGas : Nat,
      maxPriorityFeePerGas : Nat,
    ) : async { #ok : SignedTransaction; #err : Text } {
      await signTransaction(chainId, recipientAddress, [], amountWei, gasLimit, nonce, maxFeePerGas, maxPriorityFeePerGas);
    };

    /// Sign an EIP-3009 TransferWithAuthorization for x402 payments.
    /// Returns a base64-encoded x402 v2 payment header that the client
    /// includes as the X-Payment HTTP header.
    /// No access control, no policy: the authorization lets whoever holds it move `amount` to
    /// `recipient`, both caller-chosen. Gate it to the controller.
    public func signEip3009Authorization(
      chainId : Nat,
      tokenAddress : Text,
      recipient : Text,
      amount : Nat,
      tokenName : Text,
      tokenVersion : Text,
    ) : async { #ok : SignedAuthorization; #err : Text } {
      // 2.22.0: the EIP-712 encoder truncates to 32 bytes; an amount past uint256 would sign a different one.
      if (not EvmUtils.isUint256(amount)) {
        return #err("Amount does not fit uint256; nothing was signed");
      };
      // Taken before the first await, once per call: unique even for two calls in one round.
      let nonceBytes = nextAuthorizationNonce();
      try {
        let fromAddr = await getEvmAddress();
        let pubKey = await getPublicKey();
        let tokenAddr = EvmUtils.hexToBytes(tokenAddress);
        let now : Nat = Int.abs(Time.now() / 1_000_000_000);
        let validAfter = Utils.satSub(now, 600);
        let validBefore = now + 300;

        // EIP-712 digest
        let domSep = Eip712.domainSeparator(tokenName, tokenVersion, chainId, tokenAddr);
        let structHash = Eip712.hashTransferWithAuthorization(
          EvmUtils.hexToBytes(fromAddr),
          EvmUtils.hexToBytes(recipient),
          amount, validAfter, validBefore, nonceBytes,
        );
        let digest = Eip712.digest(domSep, structHash);

        // Sign with tECDSA
        let signResult = await Call.signWithEcdsa({
          key_id = { name = ecdsaKeyName; curve = #secp256k1 };
          derivation_path = derivationPath;
          message_hash = Blob.fromArray(digest);
        });
        let sigBytes = Blob.toArray(signResult.signature);
        let r = Array.subArray(sigBytes, 0, 32);
        // USDC's on-chain ECRecover requires low-s; normalize before parity recovery.
        let (s, _) = EvmAddress.normalizeS(Array.subArray(sigBytes, 32, 32));
        let v = EvmAddress.recoverYParity(digest, r, s, pubKey);

        let sigHex = EvmUtils.bytesToHex(Array.append(Array.append(r, s), [v + 27]));
        let networkStr = "eip155:" # Nat.toText(chainId);

        // Build the x402 v2 PaymentPayload header. `resource` is optional in the payload and we
        // don't have a valid ResourceInfo.url here (the canister is paying an external endpoint),
        // so it is omitted rather than emitted as an invalid empty object. `accepted` echoes the
        // requirement the caller extracted from the target's 402 challenge.
        let paymentPayload = "{\"x402Version\":2"
          # ",\"accepted\":{\"scheme\":\"exact\""
          # ",\"network\":\"" # networkStr # "\""
          # ",\"amount\":\"" # Nat.toText(amount) # "\""
          # ",\"asset\":\"" # tokenAddress # "\""
          # ",\"payTo\":\"" # recipient # "\""
          # ",\"maxTimeoutSeconds\":300"
          # ",\"extra\":{\"name\":\"" # Utils.escapeJsonString(tokenName) # "\",\"version\":\"" # Utils.escapeJsonString(tokenVersion) # "\"}}"
          # ",\"payload\":{\"signature\":\"" # sigHex # "\""
          # ",\"authorization\":{\"from\":\"" # fromAddr # "\""
          # ",\"to\":\"" # recipient # "\""
          # ",\"value\":\"" # Nat.toText(amount) # "\""
          # ",\"validAfter\":\"" # Nat.toText(validAfter) # "\""
          # ",\"validBefore\":\"" # Nat.toText(validBefore) # "\""
          # ",\"nonce\":\"" # EvmUtils.bytesToHex(nonceBytes) # "\""
          # "}}}";
        let header = Utils.base64Encode(Blob.toArray(Text.encodeUtf8(paymentPayload)));

        #ok({
          header;
          paidAmount = amount;
          authorization = {
            from = fromAddr;
            to = recipient;
            value = amount;
            validAfter;
            validBefore;
            nonce = EvmUtils.bytesToHex(nonceBytes);
            signature = sigHex;
          };
        });
      } catch (e) {
        #err("EIP-3009 signing failed: " # Error.message(e));
      };
    };

    /// Sign an ERC-8004 agent registration transaction.
    /// Client provides nonce and gas data from their own RPC.
    /// No access control, no policy: the registry address is caller-chosen. Gate it to the controller.
    public func signRegistration(
      registryAddress : Text,
      chainId : Nat,
      card : { name : Text; description : Text; services : [{ name : Text; endpoint : Text; version : Text; skills : [Text]; domains : [Text] }]; x402Support : Bool },
      gasLimit : Nat,
      nonce : Nat,
      maxFeePerGas : Nat,
      maxPriorityFeePerGas : Nat,
    ) : async { #ok : SignedTransaction; #err : Text } {
      let service = if (card.services.size() > 0) {
        card.services[0];
      } else {
        { name = ""; endpoint = ""; version = ""; skills = [] : [Text]; domains = [] : [Text] };
      };

      let selector = EvmUtils.functionSelector("register(string,string,string,string[],string[],bool)");
      let calldata = EvmUtils.abiEncodeFunctionCall(
        selector,
        [
          #dynamic(EvmUtils.abiEncodeString(card.name)),
          #dynamic(EvmUtils.abiEncodeString(card.description)),
          #dynamic(EvmUtils.abiEncodeString(service.endpoint)),
          #dynamic(EvmUtils.abiEncodeStringArray(service.skills)),
          #dynamic(EvmUtils.abiEncodeStringArray(service.domains)),
          #static_(EvmUtils.abiEncodeBool(card.x402Support)),
        ],
      );
      await signTransaction(chainId, registryAddress, calldata, 0, gasLimit, nonce, maxFeePerGas, maxPriorityFeePerGas);
    };

    /// Sign arbitrary EIP-712 typed data.
    ///
    /// This is the generic signing primitive for any protocol that uses EIP-712:
    /// DEX agent wallet registration, trading actions, permit signatures, etc.
    ///
    /// The caller provides the pre-computed domain separator and struct hash.
    /// The canister computes the EIP-712 digest and signs it with tECDSA.
    ///
    /// For security: the consuming canister should construct the domainSeparator
    /// and structHash itself from validated parameters — do NOT pass pre-computed
    /// values from an untrusted client. Since 2.13.0 the library provides the
    /// construction path: Eip712.hashStructOf(structName, fields, values) (with
    /// Eip712.domainSeparator for the domain) builds the structHash from a visible,
    /// validated field list — flat atomic types only, fail-closed — so what gets
    /// signed is auditable field-by-field instead of arriving as an opaque hash.
    ///
    /// No access control, no policy: it signs any 32-byte digest pair, so a public wrapper is a
    /// blind signing oracle (permits included). Gate it to the controller.
    public func signTypedData(
      domainSeparator : [Nat8], // 32 bytes: keccak256(EIP712Domain(...))
      structHash : [Nat8],      // 32 bytes: keccak256(typeHash || encodedFields)
    ) : async { #ok : SignedTypedData; #err : Text } {
      try {
        let pubKey = await getPublicKey();
        let fromAddr = await getEvmAddress();

        // EIP-712 digest: keccak256(0x19 || 0x01 || domainSeparator || structHash)
        let eip712Digest = Eip712.digest(domainSeparator, structHash);

        // Sign with tECDSA
        let signResult = await Call.signWithEcdsa({
          key_id = { name = ecdsaKeyName; curve = #secp256k1 };
          derivation_path = derivationPath;
          message_hash = Blob.fromArray(eip712Digest);
        });
        let sigBytes = Blob.toArray(signResult.signature);
        let r = Array.subArray(sigBytes, 0, 32);
        // OpenZeppelin ECDSA (and EIP-2 generally) rejects high-s; normalize before recovery.
        let (s, _) = EvmAddress.normalizeS(Array.subArray(sigBytes, 32, 32));
        let v = EvmAddress.recoverYParity(eip712Digest, r, s, pubKey);

        let rHex = EvmUtils.bytesToHex(r);
        let sHex = EvmUtils.bytesToHex(s);
        let sigHex = EvmUtils.bytesToHex(Array.append(Array.append(r, s), [v + 27]));

        #ok({
          signature = sigHex;
          signer = fromAddr;
          digest = EvmUtils.bytesToHex(eip712Digest);
          v = v + 27;
          r = rHex;
          s = sHex;
        });
      } catch (e) {
        #err("EIP-712 signing failed: " # Error.message(e));
      };
    };
  };
  // ── Construction ──
  //
  // Motoko has no constructor overloading (two classes of one name is M0051), and a class
  // constructor cannot return a Result (M0134). So the two forms are factory functions over
  // one class. `EvmSigner` stays both a TYPE and a one-argument constructor, so every 2.14.0
  // caller — `EvmSigner.EvmSigner("key_1")`, and any `: EvmSigner.EvmSigner` annotation —
  // compiles unchanged.

  /// The signer type. Unchanged name so existing annotations keep resolving.
  public type EvmSigner = Signer;

  /// Signer on the canister's own root key — the 2.14.0 behaviour, byte for byte.
  ///
  /// The empty path is a DEFAULT, not a decision: it is what this library did before paths
  /// existed, kept so no caller has to change. It is not a recommendation. A deployment that
  /// runs more than one purpose off one key name should give each purpose its own labelled
  /// path via `EvmSignerAt` — and must choose before publishing an address, because the
  /// address cannot move afterwards.
  public func EvmSigner(ecdsaKeyName : Text) : Signer = Signer(ecdsaKeyName, []);

  /// Signer on an explicit derivation path, validated.
  ///
  /// Refuses rather than traps, the way the rest of the library refuses: the bounds are
  /// SchnorrSigner's own `validateDerivationPath` (at most `MAX_DERIVATION_PATH_ELEMENTS`
  /// elements totalling at most `MAX_DERIVATION_PATH_BYTES` bytes) — reused, not restated,
  /// so the two signers can never drift apart on what a valid path is.
  ///
  /// The path is permanent from here: the address derived from it gets published, and a
  /// published address must never move.
  public func EvmSignerAt(
    ecdsaKeyName : Text,
    derivationPath : [Blob],
  ) : { #ok : Signer; #err : Text } {
    switch (SchnorrSigner.validateDerivationPath(derivationPath)) {
      case (#err(e)) { #err(e) };
      case (#ok) { #ok(Signer(ecdsaKeyName, derivationPath)) };
    };
  };
};
