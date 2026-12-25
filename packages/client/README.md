# @ic402/client

TypeScript client SDK for [ic402](https://github.com/vhew/ic402)-enabled ICP canisters. Handles x402 charge payments (auto 402 → approve → retry), streaming micropayment sessions with Ed25519 vouchers, EIP-3009 EVM payments, encrypted content delivery, the paid-service marketplace, and the client half of the canister's remote EVM signing (canister signs, you broadcast).

## Install

```bash
npm install @ic402/client
```

Requires Node.js ≥ 20.19 (Web Crypto API; the floor of `@icp-sdk/core`'s `@noble/*` dependencies). Runtime dependencies (`@icp-sdk/core`, `viem`, `cborg`) install automatically; if your app also uses `@icp-sdk/core` directly, use the same version (6.1.5) so npm installs a single copy.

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
// maxAmount is the most this call may pay (atomic units: 1_000n = $0.001 of ckUSDC).
const results = await client.call('search', ['what is x402?', []], undefined, { maxAmount: 1_000n });
```

**You always set the ceiling.** The canister or server you pay names the price, so the client pays nothing without a limit from you: `maxAmount` for `call`, `submitServiceRequest` and `fetchX402`, `maxDeposit` for `openSession`. A price above it, or no limit at all, is refused before anything is signed or approved (`paymentNotSent` is set). A free call needs no limit.

`exampleIdlFactory` matches the reference canister ([`example/main.mo`](https://github.com/vhew/ic402/blob/master/example/main.mo)); pass your own IDL factory for a custom canister.

### Streaming session

```ts
import { Ed25519KeyIdentity } from '@icp-sdk/core/identity';

const voucherKey = Ed25519KeyIdentity.generate();
const sessionAgent = await HttpAgent.create({ host: 'https://icp-api.io', identity: voucherKey });
const session = await client.openSession(
  { maxDeposit: 50_000n }, // the most this session may deposit; required
  {
    sign: (payload) => voucherKey.sign(payload),
    getPublicKey: async () => voucherKey.getPublicKey().toRaw(),
    actorFactory: (id) => Actor.createActor(exampleIdlFactory, { agent: sessionAgent, canisterId: id }),
  },
);

const answer = await session.call('sessionQuery', ['question']); // sent as the session key, no on-chain tx
console.log(session.id, session.consumed, session.remaining); // keep the id: closeSession(id) works after a restart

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
  // On a testnet, also pass the requirement's tokenName and tokenVersion: usdcDomain(id, token, name, version)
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
| `autoPayment?` | `boolean` | Auto-handle 402 responses, up to the call's `maxAmount` (ICP: ICRC-2 approve + retry). |
| `sessions?` | `SessionPreferences` | Default session preferences. `sessions.maxDeposit` is the deposit ceiling for an `openSession` that passes none. |
| `ledger?` | `string` | Ledger canister id for ICRC-2 auto-approval. It also picks the token: only a requirement in this ledger's token is paid. |
| `ledgerActorFactory?` | `(ledgerCanisterId: string) => any` | Required for ICP auto-payment. |
| `evmRpcUrl?` | `string` | Custom EVM RPC. The default is an unauthenticated public endpoint per chain, with no availability promise: set your own in production. |
| `approvalFeeBuffer?` | `bigint` | When set, used as the ledger fee instead of querying `icrc1_fee()`. ICRC-2 approvals are exactly `amount + fee` and expire after 5 minutes (a ledger actor without `icrc1_fee` uses `100_000n`). Set it if you know the fee: the query's answer is added to the approval as it comes. |

Approvals replace the allowance, so two payments from one identity in flight at once may fail with `InsufficientAllowance` — never a double payment; retry the one that failed. The payment `sender` must be the principal the `actorFactory`'s agent calls with: Candid paths refuse a mismatch (`Gateway.settleFrom`).

### `Ic402Client` methods

| Method | Description |
|--------|-------------|
| `call(method: string, args: unknown[], canisterId?: string, options?: { maxAmount?: bigint }): Promise<unknown>` | Call a paid method with auto-402 handling. The method's **last argument must be the `opt PaymentSignature`** — pass `[]` and the client retries with the signature in that slot. Unwraps `{ ok }` variants. It pays the requirement on `config.network` in the token of `config.ledger`, wherever it stands in the canister's list; when there is none it throws `no_match` before anything is approved. `maxAmount` (2.22.0) is the most this call may pay, in atomic units, excluding the ledger fee that is approved on top: a `paymentRequired` above it, or without it, throws before anything is approved. A call that asks for no payment does not need it. After paying, an `{ error }` answer or a fresh `paymentRequired` throws an `Ic402Error` instead of being returned. |
| `openSession(sessionConfig: Partial<SessionPreferences> \| undefined, signer: VoucherSigner, canisterId?: string): Promise<SessionHandle>` | Open a streaming session (`signer` is required since 2.17.0; it throws without one): fetch `requestSession()` intent → ICRC-2 approve the deposit, `min(suggestedDeposit, maxDeposit)` + fee (ICP, when `autoPayment`) → `openSession` on the canister. `maxDeposit` is required, here or in `config.sessions`: without it nothing is approved or opened. EVM sessions: pass `evmNetwork` and `authorization` (and optionally `evmSender`/`evmToken`/`evmRecipient`) in `sessionConfig`; nothing is approved on the ICP ledger for them. An `authorization` or `evmTxHash` without an `eip155:` network is refused: the canister would open an ICP session. `evmTxHash` is not a way to deposit: ic402 canisters do not read it. |
| `closeSession(sessionId: string, canisterId?: string): Promise<PaymentReceipt>` | `SessionHandle.close()` by session id, for a session whose handle is gone (after a restart). The canister accepts it only from the payer: the identity that opened the session. |
| `recoverEscrow(sessionId: string, amount?: bigint, canisterId?: string): Promise<bigint>` | `SessionHandle.recoverEscrow()` by session id. |
| `fetchContent(delivery: ContentDelivery, options?: { canisterId?: string; actorFactory?: (id: string) => any; validateUrl?: (url: string) => void \| Promise<void>; chunkMethods?: string[]; maxBytes?: number }): Promise<Uint8Array>` | Fetch paid content for any `DeliveryMethod`: `inline`, `httpUrl`, `assetCanister`, or chunked `canisterQuery` (needs `canisterId` and `actorFactory`). See [Fetching content](#fetching-content) for the limits. |
| `fetchX402(url: string, options?: { init?: RequestInit; chainId?: number; maxAmount?: bigint; asset?: string; payTo?: string; resendAfterMs?: number[] }): Promise<FetchX402Result>` | Buy from an external x402 API: probe → check the terms → the canister signs the EIP-3009 header (`signX402Payment`) → retry with `X-Payment`. `maxAmount` (atomic units) is required to pay. It pays only in the chain's USDC (`X402_USDC_BY_CHAIN`) unless `asset` names another token contract, and only to `payTo` when you give one. While there is no verdict on the payment (no answer, HTTP 502/503/504, `settlement_pending`, `settlement_retry`) it sends the same payment again after 5, 15 and 30 s (`resendAfterMs`; `[]` sends once). See [Sending a payment again](#sending-a-payment-again). Requires an `eip155:*` network or explicit `chainId`. |
| `registerAgent(rpcUrl?: string, chainId?: number): Promise<{ tokenId: bigint \| null; txHash: string }>` | ERC-8004 registration: fetch nonce/fees → canister signs → broadcast → poll receipt (throws on revert). |
| `sendErc20Transfer(tokenAddress: string, recipient: string, amount: bigint, rpcUrl?: string): Promise<{ txHash: string }>` | Canister signs an ERC-20 transfer, client broadcasts. |
| `sendEthTransfer(recipient: string, amountWei: bigint, rpcUrl?: string): Promise<{ txHash: string }>` | Canister signs a native transfer, client broadcasts. |
| `listServices(): Promise<ServiceDefinition[]>` | Marketplace service discovery. |
| `submitServiceRequest(serviceId: string, params: Uint8Array, options?: { maxAmount?: bigint }): Promise<{ jobId: string; paidAmount?: bigint }>` | Create a paid job, auto-handling the x402 payment. `maxAmount` (2.22.0) works as in `call`: a paid service is refused without it, a free one does not need it. Pass `0n` to submit only if the service is free. When the call paid, `paidAmount` is the amount it approved and paid (the ledger fee is extra). `paidAmount` is a `bigint`, so `JSON.stringify` of a paid result throws without a replacer. |
| `pollJobResult(jobId: string, maxAttempts = 30, intervalMs = 2000): Promise<Job>` | Poll until the job settles/verifies (throws on dispute/expiry/refund). |
| `disputeJob(jobId: string, reason: string): Promise<void>` | Dispute a job result (`BuyerConfirm` verification). |
| `confirmJobEvm(jobId, signature)`, `disputeJobEvm(jobId, reason, signature)`, `getJobResultEvm(jobId, signature)` | The same, and reading the result, for a job paid on an EVM chain. The buyer signs `buyerActionTypedData({ action, jobId, canisterId, chainId })` with the paying address (`signTypedData` of viem or ethers); `action` is `'confirm'`, `'dispute'` or `'read'`. |
| `discoverAgents(query): Promise<Array<{...}>>` | **Stub** — returns `[]` until ERC-8004 registries carry real agent data. |

### `SessionHandle`

Returned by `openSession`:

| Property / method | Description |
|-------------------|-------------|
| `id` | Session id |
| `deposited` | Escrowed deposit |
| `consumed` / `remaining` | Local accounting, committed only after the canister accepts each voucher |
| `call(method, args)` | Invokes `actor[method](voucher, ...args)` — the signed voucher is prepended as the **first** argument. If the call throws (a lost answer), the canister may have counted its voucher or not; the session stays usable, and the next call finds out which. The call that threw may have been paid: repeating it pays again if so. |
| `callForContent(method, args)` | Same, expecting a `ContentDelivery` result |
| `close()` | Calls the canister's `endSession(id)`; returns the settlement `PaymentReceipt` (with `refunded`). A refusal is an `Ic402Error` of kind `settlement_failed` with the canister's answer in `detail`, and `fundsMoved` when the consumed part may have been paid already |
| `recoverEscrow(amount?)` | After a `close()` whose refund failed ("recoverable by the payer via recoverEscrow"): moves the remainder from the session's escrow back to the payer and returns the ledger block index. The canister pays at most what it recorded as owed, less the ledger fee; `amount` asks for less. If the ledger answers `InsufficientFunds` (possible for a session its controller resolved by force), pass the balance it names less one ledger fee. ICP sessions only |

### Fetching content

The canister writes the `ContentDelivery`, so it picks the URL, the query method and the chunk count. `fetchContent` refuses redirects, more than 10,000 chunks, content over `maxBytes` (default 100 MiB) and any query method outside `chunkMethods` (default `['getChunk']`).

It does **not** judge the host in an `httpUrl`: without `validateUrl`, any http(s) address your machine can reach is fetched, private and loopback ones included. On a server, or for a canister you do not trust, pass a check. It runs before the fetch and throws to refuse:

```ts
await client.fetchContent(delivery, {
  validateUrl: (url) => {
    if (new URL(url).hostname !== 'cdn.example.com') throw new Error(`refused ${url}`);
  },
});
```

### Voucher signing

| Export | Signature |
|--------|-----------|
| `signVoucher` | `(signer: VoucherSigner, canisterId: string, sessionId: string, cumulativeAmount: bigint, sequence: bigint) => Promise<Uint8Array>` |
| `encodeVoucherPayload` | `(canisterId: string, sessionId: string, cumulativeAmount: bigint, sequence: bigint) => Uint8Array` |

`encodeVoucherPayload` produces canonical CBOR — `array(4)` of `[canisterId, sessionId, cumulativeAmount, sequence]` — matching the Motoko verifier's field order exactly. The verifying canister's principal is bound into every signature so a voucher for one canister can't be replayed against another. `VoucherSigner` is `{ sign(payload: Uint8Array): Promise<Uint8Array>; getPublicKey(): Promise<Uint8Array> }`.

### EIP-712 helpers

| Export | Description |
|--------|-------------|
| `usdcDomain(chainId: number, tokenAddress: string, tokenName?: string, tokenVersion?: string)` | EIP-712 domain for USDC (Circle FiatTokenV2; default name `"USD Coin"`, version `"2"`). Pass the name and version the payment requirement advertises: USDC's name is `"USDC"` on Base Sepolia, OP Sepolia and Ethereum Sepolia |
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

Failed EVM/x402 flows throw or return `Ic402Error` — `{ kind: Ic402ErrorKind; retryable: boolean; detail?: unknown; fundsMoved: boolean; paymentNotSent: boolean }`, where `retryable` is true for `transient`: a failure before anything was signed or sent. Once a signed payment, a paying call or a signed transaction has left, no error is retryable, whatever the server or RPC answered, because a retry would sign and send a second one.

Two flags tell a caller whether money may have moved. Check them before you pay again or release a spend budget:

| Flag | Set when | What to do |
|------|----------|------------|
| `fundsMoved` | The canister says the payment already settled or was broadcast (its error carries "do NOT retry payment": settled then failed, or a settlement still pending), or an x402 paid request failed after the signed payment was sent (network error, timeout, unreadable body, a non-402 status — 2.22.0), or an EVM transaction was broadcast without a clear yes from the RPC. | Do not pay again and do not release the budget. Check the ledger or chain; the payment may complete. |
| `paymentNotSent` (2.22.0) | The client stopped before it sent the paying call: you set no `maxAmount` or `maxDeposit`, the price was above it, the x402 server asked for another token or recipient, a session carried an EVM authorization without an `eip155:` network or above `maxDeposit`, automatic payment (ICP only) was asked for on an `eip155:` network, autoPayment or the ledger was not configured, the canister takes no payment on `config.network` in the token of `config.ledger`, the ledger answered the approve with `#Err`, or the canister refused the unpaid request. | Nothing was paid. You may release the budget and pay again later. |
| neither | The paying call may have been sent: a timeout or reject after it, or a canister error after payment. | Treat as possibly paid: keep the budget. Do not pay with a new nonce until you know the first payment did not settle. |

A canister may answer a payment with "retry this same payment" (over HTTP, a 402 with `errorReason: "settlement_retry"`, see `isSettlementRetryBody`): it says it sent nothing, because the payment or the payer is busy or the chain could not be checked. The error is **not** `retryable` and neither flag is set. That is the server's word only, and a new `call` or `fetchX402` signs or approves a new payment while the first can still be settled. After `fetchX402`, any 402 answer to the paid request names the time until which the signed payment stands (`validBefore`, about 5 minutes), and its `detail` is `{ body, validBefore }`: the server's whole answer, which `isSettlementPendingBody` and `isSettlementRetryBody` read, and that time as a `bigint` in unix seconds. Send the same payment again ([below](#sending-a-payment-again)), or wait until then, check that the payment did not settle, and only then pay again.

A broadcast (`sendErc20Transfer`, `sendEthTransfer`, `registerAgent`, `broadcastTransaction`) posts the signed transaction once. If the RPC does not answer yes, the client looks the transaction up by its hash and returns it as sent if the RPC knows it. Otherwise it throws with `fundsMoved` set and the hash in `detail.txHash`: check that hash on a block explorer before you send again. This holds for a plain "insufficient funds" too. The RPC keeps a signed transaction that stays valid until its nonce is used, so it can still be mined after a top-up.

| `Ic402ErrorKind` | Meaning |
|------------------|---------|
| `transient` | Network timeout / RPC rate limit before anything was signed or sent — safe to retry |
| `no_match` | No payment option for the requested chain and token in the 402 (for a canister: for `config.network` and `config.ledger`), the price is 0 or above `maxAmount`, an `authorization` is above `maxDeposit`, or the recipient is not `payTo` |
| `sign_failed` | Canister refused to sign (policy, frozen, …) |
| `settlement_failed` | Server rejected the signed payment |
| `broadcast_failed` | The registration transaction was mined but reverted |
| `insufficient_funds` | The RPC says the sender cannot pay for the transaction. It is still possibly sent (`fundsMoved`) |
| `nonce_error` | No longer raised: "nonce too low" may be about the transaction just sent, so it is `not_confirmed` |
| `not_confirmed` | Sent, or possibly sent, and not seen confirmed |
| `http_error` | Non-402 HTTP error |
| `config_error` | Missing required config (network, chainId, …) or no `maxAmount`/`maxDeposit` |
| `unknown` | Unclassified |

### Sending a payment again

The answer to a payment can get lost while the payment goes through: the public HTTP gateway of the IC waits 60 s for a canister, and an EVM settle can take longer. An ic402 canister hands over what was bought when the same request comes again with the same payment header, for an hour after it settled. At any seller a repeat cannot charge twice, because the token contract takes an authorization once.

`fetchX402` does this a few times by itself. If it still ends in an error, its result has `payment`: `{ header, paidAmount, validBefore, possiblyPaid }`. Go on with that, not with a second `fetchX402`, which signs a second payment:

```typescript
const result = await client.fetchX402(url, { init, maxAmount: 10_000n });
if (result.status === 'error' && result.payment) {
  // later, with the same init; nothing is signed
  const again = await resendX402(url, result.payment, init);
}
```

Whoever has `header` can use it, so keep it out of logs. Once a send may have been charged, every later error keeps `fundsMoved`, also when the server then says "expired" or "already used". The SDK sets no time limit of its own: `init.signal` ends the requests and the pauses.

### Lower-level exports

For building custom flows, the pieces behind `fetchX402`/`registerAgent` are exported directly: `probeX402`, `fetchX402` (function form: `(url, chainId, signPayment, init?, { maxAmount?, asset?, payTo?, resendAfterMs? })`; `signPayment` is called with `(recipient, amount, tokenName, tokenVersion, asset, network)` and must sign for that `asset` and `network`), `resendX402` (sends a payment of `fetchX402` again), `sendX402Payment` (the same with your own request function), `X402_USDC_BY_CHAIN` (the USDC contract per chain), `findPaymentOption` (takes an optional `asset`), `applyVerbatimAccepted`, `classifyNetworkError`, `paidRequestError` (2.22.0: the possibly-paid error for a failure after a paid request was sent), `createEvmClient`, `getEvmNonce`, `getFeeData`, `broadcastTransaction`, `pollReceipt`, `parseAgentRegisteredEvent`, `registerAgent` (function form), plus the `exampleIdlFactory` Candid IDL and the full type surface (`PaymentRequirement`, `PaymentReceipt`, `SessionIntent`, `SessionState`, `Voucher`, `ContentDelivery`, `Eip3009Authorization`, `X402PaymentRequirement`, `SignedTransaction`, `SignedAuthorization`, `SignedTypedData`, `ServiceDefinition`, `Job`, `PaymentOption`, `FetchX402Result`, `X402PaymentLimits`, `X402Payment`, `X402PaymentResult`, `X402ResendOptions`, `ProbeResult`, …).

## Requirements

- Node.js ≥ 20.19 (Web Crypto API; the floor of `@icp-sdk/core`'s `@noble/*` dependencies)
- `@icp-sdk/core` 6.1.5 (a regular dependency; match it in your app to avoid a second copy)

## License

[Apache-2.0](./LICENSE)
