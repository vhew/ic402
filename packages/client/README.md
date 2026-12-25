# @ic402/client

TypeScript client SDK for [ic402](https://github.com/vhew/ic402)-enabled ICP canisters. Handles x402 charge payments (auto 402 → approve → retry), streaming micropayment sessions with Ed25519 vouchers, EIP-3009 EVM payments, encrypted content delivery, the paid-service marketplace, and the client half of the canister's remote EVM signing (canister signs, you broadcast).

## Install

```bash
npm install @ic402/client
```

Requires Node.js ≥ 20.19 (Web Crypto API; the floor of `@icp-sdk/core`'s `@noble/*` dependencies). Runtime dependencies (`@icp-sdk/core`, `viem`, `cborg`) install automatically; if your app also uses `@icp-sdk/core` directly, use the same version (6.1.1) so npm installs a single copy.

## Quick start

```ts
import { Actor, HttpAgent } from '@icp-sdk/core/agent';
import { Ic402Client, exampleIdlFactory } from '@ic402/client';

const agent = await HttpAgent.create({ host: 'https://icp-api.io', identity });

const client = new Ic402Client({
  canisterId: '<your-canister-id>',
  actorFactory: (id) => Actor.createActor(exampleIdlFactory, { agent, canisterId: id }),
  identity, // the SAME identity the agent uses
  network: 'icp:1',
  autoPayment: true,
  ledger: 'xevnm-gaaaa-aaaar-qafnq-cai', // ckUSDC
  ledgerActorFactory: (id) => createLedgerActor(id), // any actor exposing icrc2_approve
});

// Trailing [] = the Candid `opt PaymentSignature` argument, empty on the first attempt.
// 402 → ICRC-2 approve → retry with signature → result, all handled for you.
const results = await client.call('search', ['what is x402?', []]);
```

`exampleIdlFactory` matches the reference canister ([`example/main.mo`](https://github.com/vhew/ic402/blob/master/example/main.mo)); pass your own IDL factory for a custom canister.

### Streaming session

```ts
import { Ed25519KeyIdentity } from '@icp-sdk/core/identity';

const voucherKey = Ed25519KeyIdentity.generate();
const sessionAgent = await HttpAgent.create({ host: 'https://icp-api.io', identity: voucherKey });
const session = await client.openSession(
  {},
  {
    sign: (payload) => voucherKey.sign(payload),
    getPublicKey: async () => voucherKey.getPublicKey().toRaw(),
    actorFactory: (id) => Actor.createActor(exampleIdlFactory, { agent: sessionAgent, canisterId: id }),
  },
);

const answer = await session.call('sessionQuery', ['question']); // sent as the session key, no on-chain tx
console.log(session.consumed, session.remaining);

const receipt = await session.close(); // settle consumed + refund remainder
```

One escrow deposit on open, settle + refund on close — every call in between is a cumulative voucher, with no ledger call and no gas. Two modes (2.17.0): with `actorFactory` on the signer, each call is made **as the session key**, the IC authenticates it, and the canister (`consumeVoucherFrom`) runs no signature check (~8M cycles); without it, calls go through the client's actor and the canister verifies the voucher's Ed25519 signature (~420M cycles; see [costs-and-rails.md](https://github.com/vhew/ic402/blob/master/docs/costs-and-rails.md)) — only while its signed-voucher fallback is on (the library default; the example turns it off). Vouchers are signed either way, so a new client also works against older canisters. A session-paid endpoint that issues a content grant binds it to `msg.caller`, i.e. the session key: redeem it through the session agent (`fetchContent(delivery, { canisterId, actorFactory: (id) => Actor.createActor(exampleIdlFactory, { agent: sessionAgent, canisterId: id }) })`). `open`/`close` stay on the payer's actor.

### EIP-3009 EVM payment

Build and sign the `TransferWithAuthorization` a standard x402 EVM payment needs, with any EIP-712 signer (viem, ethers, MetaMask):

```ts
import {
  usdcDomain,
  TRANSFER_WITH_AUTHORIZATION_TYPES,
  buildTransferAuthorizationMessage,
} from '@ic402/client';

const message = buildTransferAuthorizationMessage({
  from: payerAddress,
  to: canisterEvmAddress, // the 402's `recipient` / `payTo`
  value: 1_000_000n,      // must EQUAL the required amount
});

const signature = await walletClient.signTypedData({
  domain: usdcDomain(8453, usdcAddress),
  types: TRANSFER_WITH_AUTHORIZATION_TYPES,
  primaryType: 'TransferWithAuthorization',
  message,
});
```

Submit the signed authorization either in an x402 `X-PAYMENT` header (HTTP rail) or as the `authorization` field of the Candid `PaymentSignature` your paid method accepts — see the [getting-started walkthrough](https://github.com/vhew/ic402/blob/master/docs/getting-started.md) for the full submission flow.

## API

### `new Ic402Client(config: Ic402ClientConfig)`

| Field | Type | Description |
|-------|------|-------------|
| `canisterId` | `string` | Target canister. **Required.** |
| `actorFactory` | `(canisterId: string) => any` | Creates actors for canister calls. **Required.** |
| `identity` | `Ic402Identity \| null` | Anything with `getPrincipal(): { toText(): string }`; fills the payment `sender`. **Required** (may be `null`). |
| `network` | `string` | CAIP-2 id: `"icp:1"`, `"eip155:84532"`, … **Required.** |
| `autoPayment?` | `boolean` | Auto-handle 402 responses (ICP: ICRC-2 approve + retry). |
| `sessions?` | `SessionPreferences` | Default session preferences. |
| `ledger?` | `string` | Ledger canister id for ICRC-2 auto-approval. |
| `ledgerActorFactory?` | `(ledgerCanisterId: string) => any` | Required for ICP auto-payment. |
| `evmRpcUrl?` | `string` | Custom EVM RPC. The default is an unauthenticated public endpoint per chain, with no availability promise: set your own in production. |
| `approvalFeeBuffer?` | `bigint` | When set, used as the ledger fee instead of querying `icrc1_fee()`. ICRC-2 approvals are exactly `amount + fee` and expire after 5 minutes (a ledger actor without `icrc1_fee` uses `100_000n`). |

Approvals replace the allowance, so two payments from one identity in flight at once may fail with `InsufficientAllowance` — never a double payment; retry the one that failed. The payment `sender` must be the principal the `actorFactory`'s agent calls with: Candid paths refuse a mismatch (`Gateway.settleFrom`).

### `Ic402Client` methods

| Method | Description |
|--------|-------------|
| `call(method: string, args: unknown[], canisterId?: string, options?: { maxAmount?: bigint }): Promise<unknown>` | Call a paid method with auto-402 handling. The method's **last argument must be the `opt PaymentSignature`** — pass `[]` and the client retries with the signature in that slot. Unwraps `{ ok }` variants. `maxAmount` (2.22.0) is the most this call may pay, in atomic units, excluding the ledger fee that is approved on top: a `paymentRequired` above it throws before anything is approved. After paying, an `{ error }` answer or a fresh `paymentRequired` throws an `Ic402Error` instead of being returned. |
| `openSession(sessionConfig: Partial<SessionPreferences> \| undefined, signer: VoucherSigner, canisterId?: string): Promise<SessionHandle>` | Open a streaming session (`signer` is required since 2.17.0; it throws without one): fetch `requestSession()` intent → ICRC-2 approve the deposit, `min(suggestedDeposit, maxDeposit)` + fee (ICP, when `autoPayment`) → `openSession` on the canister. EVM sessions: pass `evmNetwork`/`evmSender`/`authorization` (and optionally `evmTxHash`/`evmToken`/`evmRecipient`) in `sessionConfig`. |
| `fetchContent(delivery: ContentDelivery, options?: { canisterId?: string; actorFactory?: (id: string) => any }): Promise<Uint8Array>` | Fetch paid content for any `DeliveryMethod`: `inline`, `httpUrl`, `assetCanister`, or chunked `canisterQuery` (needs `options`). |
| `fetchX402(url: string, options?: { init?: RequestInit; chainId?: number }): Promise<FetchX402Result>` | Buy from an external x402 API: probe → the canister signs the EIP-3009 header (`signX402Payment`) → retry with `X-Payment`. Requires an `eip155:*` network or explicit `chainId`. |
| `registerAgent(rpcUrl?: string, chainId?: number): Promise<{ tokenId: bigint \| null; txHash: string }>` | ERC-8004 registration: fetch nonce/fees → canister signs → broadcast → poll receipt (throws on revert). |
| `sendErc20Transfer(tokenAddress: string, recipient: string, amount: bigint, rpcUrl?: string): Promise<{ txHash: string }>` | Canister signs an ERC-20 transfer, client broadcasts. |
| `sendEthTransfer(recipient: string, amountWei: bigint, rpcUrl?: string): Promise<{ txHash: string }>` | Canister signs a native transfer, client broadcasts. |
| `listServices(): Promise<ServiceDefinition[]>` | Marketplace service discovery. |
| `submitServiceRequest(serviceId: string, params: Uint8Array, options?: { maxAmount?: bigint }): Promise<{ jobId: string; paidAmount?: bigint }>` | Create a paid job, auto-handling the x402 payment. `maxAmount` (2.22.0) works as in `call`; pass `0n` to submit only if the service is free. When the call paid, `paidAmount` is the amount it approved and paid (the ledger fee is extra). `paidAmount` is a `bigint`, so `JSON.stringify` of a paid result throws without a replacer. |
| `pollJobResult(jobId: string, maxAttempts = 30, intervalMs = 2000): Promise<Job>` | Poll until the job settles/verifies (throws on dispute/expiry/refund). |
| `disputeJob(jobId: string, reason: string): Promise<void>` | Dispute a job result (`BuyerConfirm` verification). |
| `discoverAgents(query): Promise<Array<{...}>>` | **Stub** — returns `[]` until ERC-8004 registries carry real agent data. |

### `SessionHandle`

Returned by `openSession`:

| Property / method | Description |
|-------------------|-------------|
| `id` | Session id |
| `deposited` | Escrowed deposit |
| `consumed` / `remaining` | Local accounting, committed only after the canister accepts each voucher |
| `call(method, args)` | Invokes `actor[method](voucher, ...args)` — the signed voucher is prepended as the **first** argument |
| `callForContent(method, args)` | Same, expecting a `ContentDelivery` result |
| `close()` | Calls the canister's `endSession(id)`; returns the settlement `PaymentReceipt` (with `refunded`) |

### Voucher signing

| Export | Signature |
|--------|-----------|
| `signVoucher` | `(signer: VoucherSigner, canisterId: string, sessionId: string, cumulativeAmount: bigint, sequence: bigint) => Promise<Uint8Array>` |
| `encodeVoucherPayload` | `(canisterId: string, sessionId: string, cumulativeAmount: bigint, sequence: bigint) => Uint8Array` |

`encodeVoucherPayload` produces canonical CBOR — `array(4)` of `[canisterId, sessionId, cumulativeAmount, sequence]` — matching the Motoko verifier's field order exactly. The verifying canister's principal is bound into every signature so a voucher for one canister can't be replayed against another. `VoucherSigner` is `{ sign(payload: Uint8Array): Promise<Uint8Array>; getPublicKey(): Promise<Uint8Array> }`.

### EIP-712 helpers

| Export | Description |
|--------|-------------|
| `usdcDomain(chainId: number, tokenAddress: string)` | EIP-712 domain for USDC (Circle FiatTokenV2: name `"USD Coin"`, version `"2"`) |
| `TRANSFER_WITH_AUTHORIZATION_TYPES` | The `TransferWithAuthorization` type definition |
| `buildTransferAuthorizationMessage(params: { from, to, value, validAfter?, validBefore? })` | Builds the message with a cryptographically random `bytes32` nonce; `validBefore` defaults to now + 5 minutes |

### Multi-token (v2.5.0)

The Candid `PaymentSignature` gained an optional `asset` field: the **EVM token contract (the EIP-712 `verifyingContract`) the payer actually signed for**. Omit it (`asset: []`) and the canister settles against the chain's **first configured token** — the pre-2.5.0 behavior, so existing clients keep working unchanged. Set it only when the canister configures more than one token on a chain:

```ts
const paymentSig = {
  // ...scheme, network, sender, nonce, authorization...
  asset: ['0x036CbD53842c5426634e7929541eC2318f3dCF7e'], // the token you signed against
};
```

The signatures this SDK constructs internally (`call`, `submitServiceRequest`, `openSession`) send `asset: []`; sessions key the token off the session intent instead.

### Errors

Failed EVM/x402 flows throw or return `Ic402Error` — `{ kind: Ic402ErrorKind; retryable: boolean; detail?: unknown; fundsMoved: boolean; paymentNotSent: boolean }`, where `retryable` is true for `transient` and `nonce_error`.

Two flags tell a caller whether money may have moved. Check them before you pay again or release a spend budget:

| Flag | Set when | What to do |
|------|----------|------------|
| `fundsMoved` | The canister says the payment already settled or was broadcast (its error carries "do NOT retry payment": settled then failed, or a settlement still pending), or an x402 paid request failed after the signed payment was sent (network error, timeout, unreadable body, a non-402 status — 2.22.0). | Do not pay again and do not release the budget. Check the ledger or chain; the payment may complete. |
| `paymentNotSent` (2.22.0) | The client stopped before it sent the paying call: the price was above `maxAmount`, autoPayment or the ledger was not configured, the ledger answered the approve with `#Err`, or the canister refused the unpaid request. | Nothing was paid. You may release the budget and pay again later. |
| neither | The paying call may have been sent: a timeout or reject after it, or a canister error after payment. | Treat as possibly paid: keep the budget. Do not pay with a new nonce until you know the first payment did not settle. |

The canister's busy answer ("already in progress — retry this same payment") comes back as `transient` (retryable) with both flags false: another caller's attempt with that payment is running, and your funds did not move through it. Retrying the same payment is preferred; a new payment is also safe. Since 2.23.1 the EVM refusals that sent nothing come back the same way: another payment from the payer is still settling, the chain could not be checked, or too many checks failed recently. Over HTTP they arrive as a 402 with `errorReason: "settlement_retry"` (`isSettlementRetryBody`).


| `Ic402ErrorKind` | Meaning |
|------------------|---------|
| `transient` | Network timeout / RPC rate limit — safe to retry |
| `no_match` | No payment option for the requested chain in the 402, or the price is above `maxAmount` |
| `sign_failed` | Canister refused to sign (policy, frozen, …) |
| `settlement_failed` | Server rejected the signed payment |
| `broadcast_failed` | EVM RPC rejected the transaction |
| `insufficient_funds` | Not enough ETH for gas or USDC for payment |
| `nonce_error` | Nonce too low/high — stale or concurrent tx |
| `not_confirmed` | Broadcast but not confirmed within the poll window |
| `http_error` | Non-402 HTTP error |
| `config_error` | Missing required config (network, chainId, …) |
| `unknown` | Unclassified |

### Lower-level exports

For building custom flows, the pieces behind `fetchX402`/`registerAgent` are exported directly: `probeX402`, `fetchX402` (function form taking a `signPayment` callback), `findPaymentOption`, `applyVerbatimAccepted`, `classifyNetworkError`, `paidRequestError` (2.22.0: the possibly-paid error for a failure after a paid request was sent), `createEvmClient`, `getEvmNonce`, `getFeeData`, `broadcastTransaction`, `pollReceipt`, `parseAgentRegisteredEvent`, `registerAgent` (function form), plus the `exampleIdlFactory` Candid IDL and the full type surface (`PaymentRequirement`, `PaymentReceipt`, `SessionIntent`, `SessionState`, `Voucher`, `ContentDelivery`, `Eip3009Authorization`, `X402PaymentRequirement`, `SignedTransaction`, `SignedAuthorization`, `SignedTypedData`, `ServiceDefinition`, `Job`, `PaymentOption`, `FetchX402Result`, `ProbeResult`, …).

## Requirements

- Node.js ≥ 20.19 (Web Crypto API; the floor of `@icp-sdk/core`'s `@noble/*` dependencies)
- `@icp-sdk/core` 6.1.1 (a regular dependency; match it in your app to avoid a second copy)

## License

[Apache-2.0](./LICENSE)
