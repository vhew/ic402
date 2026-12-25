# ic402 ↔ x402 compliance

**Target: x402 v2** (the launched current spec, 2025‑12‑11). This document is both the
design spec and the live status of bringing ic402's **EVM rail** to genuine v2 conformance,
and the explicit statement of what stays non‑standard by nature.

> Sources: `github.com/coinbase/x402` — `specs/x402-specification-v2.md`,
> `specs/schemes/exact/scheme_exact_evm.md`, `specs/transports-v2/http.md`; `x402.org`
> (v2 launch). Cross‑checked against the ic402 code in this repo.

---

## TL;DR

- **The EVM (`eip155:*`, `exact` scheme) rail is what can be made x402‑compliant**, and is the
  focus here.
- **The ICP / ckUSDC (ICRC‑2) rail and the streaming‑session / voucher subsystem cannot be
  "compliant"** — no x402 scheme exists for them (the community ICP scheme PR #543
  `scheme_exact_icp.md` was closed *unmerged* 2026‑02‑16). They are kept as clearly‑labelled
  non‑standard extensions and are gated so they don't break a strict v2 client.
- ic402 is a **resource server that self‑hosts the facilitator role** (it verifies the EIP‑712
  signature and broadcasts `transferWithAuthorization` itself, via threshold‑ECDSA; since 2.23.1
  it first simulates the call and signs only what the chain says will succeed; a refusal that
  sent nothing and invites the same payment again carries the ic402 `errorReason`
  `settlement_retry`, beside `settlement_pending`; 2.31.0: a replay of a payment that already
  settled carries `settlement_pending` with the settling tx in `transaction`, which is
  otherwise empty). The spec
  explicitly blesses "server‑as‑its‑own‑facilitator", so the fused `Gateway.settle` model is
  conformant. 2.24.0: an integrator may offer `payTo` = a 0xSplits referral split and settle it
  with `settleToSplit` (its own route; the library's built-in challenges and `settle` keep the
  canister's address). The standalone facilitator HTTP API (`/verify`, `/settle`, `/supported`) and the
  discovery Bazaar are **optional** for resource‑server compliance. The example serves the Bazaar
  listing but **not the facilitator API**: there the caller names the price, so on a public route
  anyone could have the canister sign, send and pay the gas for a payment of one unit. The library
  has the functions for a canister that authenticates its resource servers (see Status).

## Why this was more than a rename

Before this work ic402 was a v1/v2 hybrid that **no off‑the‑shelf v2 client could actually
pay**, for two architectural reasons beyond field names:

1. The server read only the `x-payment` header; a stock v2 client sends **`PAYMENT-SIGNATURE`**.
2. Settlement was keyed on a **server‑minted nonce** the client had to echo back as a
   non‑standard `ic402Nonce` field. A conformant client never sends it, so `nonceManager.lock`
   returned `#expired` and **every** stock payment was rejected. (That echo was the v2.0.0 H‑10
   amount‑binding fix — and it is exactly what made the rail non‑standard.)

The clean resolution: **v2's exact‑equality rule (`value == amount`)** is what lets us drop the
server nonce on the EVM rail. With the amount advertised per‑resource and `value == amount`
enforced, amount‑binding is structural and replay protection comes from the EIP‑3009
`authorization.nonce` plus the on‑chain single‑use `transferWithAuthorization`. Adopting v2
*removes* the non‑standard machinery rather than adding more.

---

## v2 wire format (what ic402 now emits)

### 402 challenge — `PaymentRequired`

Transport is **headers**: the 402 carries a base64 `PAYMENT-REQUIRED` header (the JSON body is
served too, as an implementation convenience / for non‑browser tooling).

```jsonc
{
  "x402Version": 2,
  "error": "PAYMENT-SIGNATURE header is required",   // on the initial challenge
  "resource": { "url": "https://<host>/content/<id>", "description": "...", "mimeType": "..." },
  "accepts": [
    {
      "scheme": "exact",
      "network": "eip155:84532",          // CAIP-2
      "amount": "5000",                    // renamed from maxAmountRequired
      "asset": "0x036CbD…",                // token address
      "payTo": "0x…canister EVM address…",
      "maxTimeoutSeconds": 300,            // the time left on the challenge (nonceExpirySeconds)
      "extra": {
        "name": "USDC", "version": "2",    // EIP-712 domain (load-bearing for sig verify)
        "assetTransferMethod": "eip3009",  // default method
        "ic402Nonce": "…", "ic402Expiry": …   // NON-STANDARD flat keys: ic402-only, ignored by stock clients
      }
    }
    // …one entry per configured EVM chain; the ICP entry is gated (see below)
  ]
}
```

Notes:
- `ResourceInfo.url` is built from the request `Host` header + path (ICP `request.url` is
  path‑only). `description`/`mimeType` are optional.
- The non‑standard `ic402Nonce`/`ic402Expiry` no longer sit as bare top‑level
  `PaymentRequirements` fields — they live as FLAT keys inside `extra` (the only
  spec‑sanctioned bag), so a stock client ignores them and is unaffected. The distinct key
  names (`ic402Nonce`, capital N) are deliberate: the canister reads headers with a flat
  JSON field scanner, and unique names guarantee no collision with `authorization.nonce`.
- **How long a client has.** `maxTimeoutSeconds` is the time left on the challenge (`nonceExpirySeconds`,
  300 by default), and stock clients sign `validBefore` = now + that. The canister refuses an
  authorization with less than 120 seconds left, because a send takes time to be mined. So with the
  default a stock client must deliver its payment within about 180 seconds of signing, and **with
  `nonceExpirySeconds` at 120 or less no stock client can pay on EVM at all**. Use 300 or more there.
- **How long a settle takes, and the gateway's deadline.** The answer to a paid EVM request comes only
  once the transfer is confirmed on chain. That takes 6 to 12 calls to other subnets, one after another
  (simulation, account nonce, fees, signature, send, up to 4 receipt reads): we estimate 30 to 80
  seconds on a 13-node subnet and have not measured it on mainnet. The public HTTP gateway gives up
  after 60 seconds (its default since December 2026) and answers 503, **while the canister carries on
  and charges the payer**. So:
  - **Clients** allow more than 60 seconds, and after a 503 or a timeout send the **same request with
    the same payment header** again, never a new payment. The library does not charge twice for it. A
    repeat that arrives while the first is still settling hears a 402 with `settlement_pending`: send
    it again a little later. `@ic402/client` (`fetchX402`) and `@ic402/mcp` (`fetch_x402`) do this
    after 5, 15 and 30 seconds. If there is still no answer, `fetchX402` returns the payment for
    `resendX402`, and the next `fetch_x402` call for the same URL and chain sends it again.
  - **Your routes** must answer that repeat with what was bought. `gate.settledReceipt(sig)` returns
    the receipt when a repeat carries a payment this canister settled, with the server nonce it
    settled under. The example's `/content`, `/search` and `/service` use it (2.34.0) and bind it to the
    URL that was paid for. It works for an hour after the payment settled, or until an upgrade or
    10,000 later payments if that comes first. A client that sent no server nonce hears
    `settlement_pending` with the transaction instead, because everything else in its payment is
    public on chain.
  - Routes that take long payments seriously should offer the Candid method too, which has no such limit.
- **Client generation matters:** ic402 speaks x402 **v2 only**. The stock npm client of the
  v1 generation (`x402-fetch@1.x` / `x402@1.x`) validates 402 bodies against the v1 schema
  (network name enums, `maxAmountRequired`, top‑level string `resource`) and rejects ic402's
  v2 challenge — and its v1 headers (`network: "base-sepolia"`) are not routable by ic402.
  Use a v2‑generation client (`@x402/*` packages, or `@ic402/client`).

### Retry — `PAYMENT-SIGNATURE` header (base64 `PaymentPayload`)

```jsonc
{
  "x402Version": 2,
  "accepted": { /* the chosen PaymentRequirements echoed back verbatim */ },
  "payload": {
    "signature": "0x…",
    "authorization": { "from","to","value","validAfter","validBefore","nonce" }
  }
}
```

The server reads `PAYMENT-SIGNATURE` (case‑insensitive) as the primary header and still accepts
the legacy `x-payment` as a fallback.

### Success — `PAYMENT-RESPONSE` header (base64 `SettlementResponse`)

```jsonc
{ "success": true, "transaction": "0x…txhash", "network": "eip155:84532",
  "payer": "0x…", "amount": "5000" }
// failure: { "success": false, "errorReason": "<v2 code>", "transaction": "", "network": "…" }
```

### exact‑EVM verify rule

`authorization.value == amount` (exact equality, v2 §6.1.2) and `authorization.to == payTo`
(the canister's own EVM address — this is also the C‑1 payment‑bypass guard; `verifyPayment`
refuses any other `payTo` it is given, a referral split included: check a payment to one with
`precheckEvmPayment(..., ?split)`, then `settleToSplit`). On mismatch the error reason maps to the v2 vocabulary
(`invalid_exact_evm_payload_authorization_value_mismatch`,
`invalid_exact_evm_payload_recipient_mismatch`, …). Two are ic402's own: `rate_limited`, and
`evm_address_not_derived` while the canister has no EVM address yet.

---

## The ICP rail & sessions (non‑standard by design)

- The ckUSDC / ICRC‑2 rail emits a clearly non‑standard scheme and **is off over HTTP by
  default**: `settle` (the HTTP path) refuses it unless the operator calls
  `setIcpOverHttp(true)`, and `requireForHttp` / `describeForHttp` leave it out of 402s and
  discovery listings until then, so a v2 client only sees the `eip155:*` `exact` option it can
  pay. HTTP has no authenticated caller, so with it on, an ICP payment is authenticated only by
  the payer's ICRC‑2 allowance, which anyone holding a nonce can spend by naming the payer. ICP
  payments go through the canister's Candid methods (`settleFrom`). The rail is documented as an
  ic402 extension, never claimed as x402‑conformant.
- **`payTo` / `recipient` on `icp:*` networks is the ICRC‑1 textual account encoding** (since
  2.12.0): the bare owner principal for the default subaccount, otherwise
  `<owner>-<crc32‑base32>.<subaccount‑hex, leading zeros stripped>` — the standard "one string"
  form every ICP wallet and ledger tool parses. x402 defines `payTo` as scheme/network‑specific
  text (an EVM address on `eip155:*`), so the `icp:*` mapping is ic402's to define, and this is
  it. Note the field is **informational on the ICP rail**: settlement is an ICRC‑2 *pull* to the
  configured account (`recipientAccount()`), never a push to this string — before 2.12.0 the
  string dropped a configured subaccount and therefore named an account funds never touched.
- The Ed25519 cumulative‑voucher streaming‑session subsystem has no x402 message type and is
  invoked over Candid, **outside** the x402 `accepts[]` envelope. It stays there. v2
  exact‑equality does **not** apply to session cap‑deposits.

---

## Status

| Area | Item | Status |
|---|---|---|
| Wire | `x402Version` → 2, `PaymentRequired` + `ResourceInfo`, `amount` rename, `extra.assetTransferMethod` | ✅ done |
| Wire | `PAYMENT-SIGNATURE` read (primary) + `x-payment` fallback | ✅ done |
| Wire | `SettlementResponse` + `PAYMENT-RESPONSE` header on success | ✅ done |
| Wire | relocate `ic402Nonce`/`expiry` → `extra.ic402`; `maxTimeoutSeconds` from real expiry | ✅ done |
| CORS | `Access-Control-Expose-Headers`, `Allow-Headers`, `OPTIONS` preflight | ✅ done |
| Scheme | `value >= amount` → `value == amount`; v2 error‑reason codes | ✅ done |
| Scheme | EVM rail payable without the server nonce (EIP‑3009 nonce replay + per‑resource amount) | ✅ done |
| Client | real `resource` (drop empty `{}`), `ic402Nonce` under `extra`, remove dead v1 helper | ✅ done |
| Client | echo the advertised `accepts[]` entry *verbatim* as `accepted` | ✅ done (client rewrites the canister-built header post-signing; `applyVerbatimAccepted`) |
| Hardening | cross‑resource amount check on the **HTTP** handlers + at the gateway (before funds move) | ✅ done |
| Facilitator | `/supported` (kinds + signers) | library function only (`Gateway.supportedJson`); not served by the example |
| Facilitator | `/verify` (off‑chain) + `/settle` (v2 `SettlementResponse`) | library functions only, for a trusted caller (`HttpHandler.parseFacilitatorRequest`, `Gateway.verifyPayment` / `settle`); not served by the example |
| Discovery | `GET /discovery/resources` (Bazaar) | ✅ done |
| Wire | HTTP settlement *failures* return a v2 `SettlementResponse` + error‑reason codes | ✅ done |
| N/A | fiat ISO‑4217 `asset` / role‑constant `payTo` | **unsupported** (ic402 settles concrete on‑chain transfers — no settlement path) |
| Deferred | `permit2` / `erc7710` asset‑transfer methods | **not implemented — intentionally.** Only `eip3009` (the v2 default, declared in `extra.assetTransferMethod`) is implemented — and it is now verified accepted on the canonical Base Sepolia USDC with a clean‑EOA payer (see below). permit2/erc7710 are large, security‑sensitive on‑chain calldata encoders (Permit2 `permitWitnessTransferFrom` via the `x402ExactPermit2Proxy`; ERC‑7710 `redeemDelegations`); deferred until there's a concrete need and a funded path to test them end‑to‑end. |

> The two former "Minor" items (HTTP failure SettlementResponse, full error‑reason mapping) are
> now done. `dual X-Payment + PAYMENT-SIGNATURE` request headers are still sent by the client —
> intentionally, as a v1 back‑compat alias; the server reads `PAYMENT-SIGNATURE` first.

### IC boundary-node CORS caveat

The canister sets `Access-Control-Expose-Headers: PAYMENT-REQUIRED, PAYMENT-RESPONSE`,
`Access-Control-Allow-Headers: PAYMENT-SIGNATURE, …`, and answers `OPTIONS` (204). In practice
the **IC HTTP boundary node manages edge CORS** and overrides parts of this: it answers the
`OPTIONS` preflight itself with its own (permissive) header list, and replaces the
`Access-Control-Expose-Headers` value. The custom `PAYMENT-REQUIRED`/`PAYMENT-RESPONSE` headers
are still delivered on the response. Consequences:

- **Non-browser x402 clients** (server-side `fetch`, curl, agents) read all headers regardless of
  CORS — fully unaffected.
- **Browser clients** are subject to the boundary node's CORS policy, not the canister's, for
  reading the custom headers. This is an IC-platform behavior, not an ic402 gap; the canister
  emits the correct headers.

### EVM settlement on testnet — RESOLVED (it was the demo payer, not the contract)

Earlier this looked like "Base Sepolia USDC rejects canonical EIP‑3009". A forked‑node trace
(`anvil --fork` + `cast run`, which return real revert reasons the public RPCs strip) found the
true cause: the demo was signing as **Hardhat #0 (`0xf39f…266`), which has a stray EIP‑7702
delegation** (`0xef0100…`, 23 bytes of code) on Base/ETH/OP/Arb/Amoy Sepolia. Circle's USDC
(FiatToken V2.2) verifies EIP‑3009 via `SignatureChecker`: a pure EOA goes through plain
`ecrecover`, but any address **with code** is routed to the EIP‑1271 `isValidSignature` path,
which rejects a normal ECDSA signature. So a delegated payer is rejected; a **clean EOA is
accepted**.

Proven on‑chain: a clean‑EOA EIP‑3009 transfer against the **canonical Base Sepolia USDC**
(`0x036CbD…`) reverts only with `ERC20: transfer amount exceeds balance` — i.e. the signature is
**accepted**, only the (unfunded) balance fails. ic402's signing was correct all along.

The fix (in the demo): sign with a **clean EOA** (default `IC402_DEMO_EVM_KEY`, or a deterministic
no‑code demo key), with an EIP‑7702 **preflight** (`eth_getCode`) that refuses a code‑bearing
payer and explains why. To get a green EVM settle on Base Sepolia, create a key of your own, set it as
`IC402_DEMO_EVM_KEY` and fund its address with Base Sepolia USDC (faucet.circle.com). Do not fund the
default demo address: its key is public in this repository, so anyone can take what you send there. The
canister's own EVM address pays gas.

So: the v2 wire format, header transport, CORS/OPTIONS, and `PAYMENT‑SIGNATURE` reading are
verified over HTTP on the local replica; the exact‑EVM scheme logic is unit‑tested; and the
exact‑EVM **signature is verified accepted on the canonical Base Sepolia USDC** — a full green
settle only needs the payer funded.
