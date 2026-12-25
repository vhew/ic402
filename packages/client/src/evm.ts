/// EVM client-side utilities for ic402 remote signing.
///
/// Handles the client half of the remote signing pattern:
/// probing x402 URLs, broadcasting signed transactions,
/// polling receipts, and fetching chain state.

import {
  createPublicClient,
  http,
  defineChain,
  keccak256,
  toHex,
  type Hash,
  type TransactionReceipt,
  type PublicClient,
  type Chain,
} from 'viem';
import type { SignedTransaction, SignedAuthorization } from './types.js';

// ── Error classification ──

export type Ic402ErrorKind =
  | 'transient' // Network timeout or RPC rate limit before anything was signed or sent — safe to retry
  | 'no_match' // No payment option for the requested chain
  | 'sign_failed' // Canister refused to sign (policy, frozen, etc.)
  | 'settlement_failed' // Server rejected the signed payment
  | 'broadcast_failed' // The transaction was mined but reverted
  | 'insufficient_funds' // The RPC says the sender cannot pay for the transaction's gas or value
  | 'nonce_error' // No longer raised: a "nonce too low" answer may be about the tx just sent
  | 'not_confirmed' // Sent, or possibly sent, and not seen confirmed
  | 'http_error' // Non-402 HTTP error from the server
  | 'config_error' // Missing required config (canisterId, network, etc.)
  | 'unknown'; // Unclassified error

/**
 * 2.20.0: true when a 402 body is an x402 SettlementResponse whose `errorReason` is
 * `settlement_pending`: the canister could not tell whether the payment moved (an EVM broadcast not
 * yet confirmed, or an ICP ledger call rejected after it may have run). The caller must not pay
 * again or refund a spend reservation; the resulting Ic402Error carries `fundsMoved = true`.
 * A repeat of the SAME payment hears this while the first is still settling, so fetchX402 sends it
 * again a few times (sendX402Payment). A NEW payment is still wrong. 2.21.0: on a canister with
 * `setLedgerDedup` on, a payment made through its Candid `settleFrom` is resolved the same way, by
 * calling `settleFrom` again; the SDK does not do that by itself.
 */
export function isSettlementPendingBody(body: string): boolean {
  try {
    const parsed: unknown = JSON.parse(body);
    return (
      typeof parsed === 'object' &&
      parsed !== null &&
      (parsed as { errorReason?: unknown }).errorReason === 'settlement_pending'
    );
  } catch {
    return false;
  }
}

/**
 * 2.22.0: the Ic402Error for a failure AFTER the paid x402 request went out with the signed payment
 * header — a network error, a timeout, an unreadable or oversized body. The server may have settled
 * the authorization, so it is not retryable and carries fundsMoved: paying again signs a second
 * authorization.
 */
export function paidRequestError(e: unknown): Ic402Error {
  const msg = e instanceof Error ? e.message : String(e);
  return new Ic402Error(
    'not_confirmed',
    `The paid request failed after the signed payment was sent, so it may have settled — do NOT retry payment until you have checked: ${msg}`,
    e,
    true,
  );
}

/**
 * 2.23.1: true for a 402 body whose `errorReason` is `settlement_retry`: the server says it sent
 * nothing of the payment and asks for the SAME payment again shortly (the payer has another payment
 * still settling, the chain could not be checked, or too many payments are being checked at once).
 * fetchX402 sends it again (sendX402Payment). That nothing was sent is the server's word only, so the
 * error is still not `retryable` (settlementError402): a new payment would be a second one.
 */
export function isSettlementRetryBody(body: string): boolean {
  try {
    const parsed: unknown = JSON.parse(body);
    return (
      typeof parsed === 'object' &&
      parsed !== null &&
      (parsed as { errorReason?: unknown }).errorReason === 'settlement_retry'
    );
  } catch {
    return false;
  }
}

/**
 * The Ic402Error for a 402 answer to a paid request: fundsMoved when settlement is pending, and
 * never retryable, whatever the body says. The server holds a signed authorization that can still be
 * settled, and a retry would sign a second one beside it.
 * `validBefore` (unix seconds) is when that authorization lapses. `detail` is `{ body, validBefore }`:
 * the server's whole answer, for isSettlementPendingBody and isSettlementRetryBody, and that time.
 */
export function settlementError402(body: string, validBefore?: bigint): Ic402Error {
  const until = validBefore === undefined ? 'it expires' : `unix time ${validBefore}`;
  return new Ic402Error(
    'settlement_failed',
    `${body.slice(0, 200)} — the signed payment sent with this request can still be settled until ${until}. Do not pay again before then, and check first that it did not settle.`,
    { body, validBefore },
    isSettlementPendingBody(body),
  );
}

export class Ic402Error extends Error {
  readonly kind: Ic402ErrorKind;
  readonly retryable: boolean;
  readonly detail?: unknown;
  /**
   * True when the canister signalled the payment already SETTLED or was BROADCAST (funds moved)
   * before this failure — e.g. settle #ok then job-create failed, or an EVM settlement/deposit that
   * is broadcast-but-unconfirmed. Also true when the SDK cannot rule it out: a failure after the
   * signed payment left, or a transaction broadcast without a clear answer. A caller or facilitator
   * MUST NOT refund a spend reservation or retry the payment on such an error (either would
   * misaccount or double-pay). Default false.
   */
  readonly fundsMoved: boolean;
  /**
   * 2.22.0: true only when the SDK stopped BEFORE sending the paying call: the caller set no
   * ceiling, the price was above it, an x402 server asked for another token or recipient, a session
   * carried an EVM authorization without an EVM network, autoPayment or the ledger was not
   * configured, the ledger answered the approve with #Err, or the canister refused the unpaid
   * request. Nothing that could move funds was submitted, so a spend reservation may be released.
   * False (the default) means the paying call may have been sent: keep any reservation.
   */
  readonly paymentNotSent: boolean;

  constructor(
    kind: Ic402ErrorKind,
    message: string,
    detail?: unknown,
    fundsMoved = false,
    paymentNotSent = false,
  ) {
    super(message);
    this.name = 'Ic402Error';
    this.kind = kind;
    this.retryable = kind === 'transient' || kind === 'nonce_error';
    this.detail = detail;
    this.fundsMoved = fundsMoved;
    this.paymentNotSent = paymentNotSent;
  }
}

export function classifyNetworkError(e: unknown): Ic402Error {
  const msg = e instanceof Error ? e.message : String(e);
  if (/timeout|ETIMEDOUT|ECONNREFUSED|ENOTFOUND|fetch failed/i.test(msg)) {
    return new Ic402Error('transient', msg, e);
  }
  if (/rate.?limit|429|too many/i.test(msg)) {
    return new Ic402Error('transient', msg, e);
  }
  return new Ic402Error('unknown', msg, e);
}

// ── Chain alias mapping (matches Motoko EvmSigner) ──

const CHAIN_ALIASES: Record<number, string> = {
  8453: 'base',
  84532: 'base-sepolia',
  1: 'ethereum',
  11155111: 'ethereum-sepolia',
  43114: 'avalanche',
  43113: 'avalanche-fuji',
  10: 'optimism',
  11155420: 'optimism-sepolia',
  42161: 'arbitrum',
  421614: 'arbitrum-sepolia',
};

// Default public RPCs per chain (free, no API key required). These are unauthenticated
// third-party endpoints, and nothing in CI contacts them: a production caller should pass its own
// `evmRpcUrl`. RELEASING.md probes them before each release, and test/evm.test.ts pins the table
// so that an edit here is deliberate.
const DEFAULT_RPC: Record<number, string> = {
  8453: 'https://mainnet.base.org',
  84532: 'https://sepolia.base.org',
  1: 'https://ethereum-rpc.publicnode.com',
  11155111: 'https://ethereum-sepolia-rpc.publicnode.com',
  43114: 'https://api.avax.network/ext/bc/C/rpc',
  43113: 'https://api.avax-test.network/ext/bc/C/rpc',
  10: 'https://mainnet.optimism.io',
  11155420: 'https://sepolia.optimism.io',
  42161: 'https://arb1.arbitrum.io/rpc',
  421614: 'https://sepolia-rollup.arbitrum.io/rpc',
};

/**
 * Circle's USDC per chain: the only token fetchX402 pays in unless the caller names an `asset`. A
 * `maxAmount` counts atomic units, so it means nothing for a token the server picked.
 */
export const X402_USDC_BY_CHAIN: Readonly<Record<number, string>> = {
  8453: '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913', // Base
  1: '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48', // Ethereum
  43114: '0xB97EF9Ef8734C71904D8002F8b6Bc66Dd9c48a6E', // Avalanche C-Chain
  10: '0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85', // Optimism
  42161: '0xaf88d065e77c8cC2239327C5EDb3A432268e5831', // Arbitrum One
  84532: '0x036CbD53842c5426634e7929541eC2318f3dCF7e', // Base Sepolia
  11155111: '0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238', // Ethereum Sepolia
  43113: '0x5425890298aed601595a70AB815c96711a31Bc65', // Avalanche Fuji
  11155420: '0x5fd84259d66Cd46123540766Be93DFE6D43130D7', // Optimism Sepolia
  421614: '0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d', // Arbitrum Sepolia
};

/** Build a minimal viem Chain from a chain ID and optional RPC URL. */
function chainForId(chainId: number, rpcUrl?: string): Chain {
  const url = rpcUrl ?? DEFAULT_RPC[chainId];
  if (!url)
    throw new Ic402Error('config_error', `No default RPC for chain ${chainId}. Provide rpcUrl.`);
  return defineChain({
    id: chainId,
    name: CHAIN_ALIASES[chainId] ?? `eip155:${chainId}`,
    nativeCurrency: { name: 'ETH', symbol: 'ETH', decimals: 18 },
    rpcUrls: {
      default: { http: [url] },
    },
  });
}

// ── Payment option parsing ──

export interface PaymentOption {
  recipient: string; // 0x-prefixed
  amount: bigint;
  tokenName: string; // EIP-712 domain name
  tokenVersion: string; // EIP-712 domain version
  network: string; // CAIP-2 network string
  asset: string; // token contract address
  ic402Nonce?: string; // H-10: ic402 server nonce (hex) to echo back so settle() can bind the amount
  rawRequirement?: string; // the verbatim advertised PaymentRequirements entry (JSON), to echo as `accepted`
}

/**
 * Echo the server's advertised PaymentRequirements VERBATIM as the v2 PaymentPayload `accepted`,
 * replacing the field the canister reconstructed. The `accepted` object is NOT covered by the
 * EIP-712 signature (only the authorization is), so rewriting it post-signing is safe and makes
 * a strict facilitator's `accepted`-vs-advertised check pass. Returns the header unchanged if
 * there is no raw requirement or the header can't be parsed.
 */
export function applyVerbatimAccepted(headerB64: string, rawRequirementJson?: string): string {
  if (!rawRequirementJson) return headerB64;
  try {
    const payload = JSON.parse(atob(headerB64));
    payload.accepted = JSON.parse(rawRequirementJson);
    return btoa(JSON.stringify(payload));
  } catch {
    return headerB64;
  }
}

/** Two EVM addresses are the same whatever the case of their hex digits. */
function sameAddress(a: string, b: string): boolean {
  return a.toLowerCase() === b.toLowerCase();
}

/**
 * Parse a 402 response and find the cheapest payment option matching the given chain, and the given
 * token contract when `asset` is set.
 * Matches by CAIP-2 network string (eip155:{chainId}) or common alias (e.g., "base").
 */
export function findPaymentOption(
  body: string,
  chainId: number,
  asset?: string,
): PaymentOption | null {
  const caip2 = `eip155:${chainId}`;
  const alias = CHAIN_ALIASES[chainId] ?? '';

  // Try to parse as JSON first (structured format)
  try {
    const parsed = JSON.parse(body);
    const accepts: unknown[] = parsed.accepts ?? parsed.x402?.accepts ?? [parsed];

    let best: PaymentOption | null = null;
    let bestAmount = BigInt('0xFFFFFFFFFFFFFFFF');

    for (const entry of accepts) {
      const e = entry as Record<string, unknown>;
      const network = String(e.network ?? '');
      if (network !== caip2 && network !== alias) continue;
      if (asset !== undefined && !sameAddress(String(e.asset ?? ''), asset)) continue;

      const rawAmount = e.maxAmountRequired ?? e.amount;
      const amount = BigInt(String(rawAmount ?? '0'));
      if (amount <= 0n || amount >= bestAmount) continue;

      const payTo = String(e.payTo ?? '');
      if (!payTo) continue;

      const extra = (e.extra ?? {}) as Record<string, string>;
      best = {
        recipient: payTo,
        amount,
        tokenName: extra.name || 'USD Coin',
        tokenVersion: extra.version || '2',
        network: caip2,
        asset: String(e.asset ?? ''),
        // v2: the non-standard ic402 server nonce lives under `extra` (was top-level in the old
        // wire). Fall back to the top level for backward compatibility.
        ic402Nonce: extra.ic402Nonce
          ? String(extra.ic402Nonce)
          : e.ic402Nonce
            ? String(e.ic402Nonce)
            : undefined,
        // keep the advertised entry verbatim so it can be echoed as the v2 `accepted`
        rawRequirement: JSON.stringify(e),
      };
      bestAmount = amount;
    }

    return best;
  } catch {
    // Fall back to string splitting (handles non-standard JSON or partial responses)
    return findPaymentOptionFromText(body, chainId, caip2, alias, asset);
  }
}

function findPaymentOptionFromText(
  body: string,
  chainId: number,
  caip2: string,
  alias: string,
  asset?: string,
): PaymentOption | null {
  const needles = [`"network":"${caip2}"`, ...(alias ? [`"network":"${alias}"`] : [])];

  let best: PaymentOption | null = null;
  let bestAmount = BigInt('0xFFFFFFFFFFFFFFFF');

  for (const needle of needles) {
    const parts = body.split(needle);
    for (let i = 1; i < parts.length; i++) {
      const entry = parts[i]!;
      const payTo = extractJsonField(entry, 'payTo');
      let amount = extractJsonNat(entry, 'maxAmountRequired');
      if (amount === 0n) amount = extractJsonNat(entry, 'amount');
      if (!payTo || amount <= 0n || amount >= bestAmount) continue;
      const entryAsset = extractJsonField(entry, 'asset');
      if (asset !== undefined && !sameAddress(entryAsset, asset)) continue;

      const name = extractJsonField(entry, 'name') || 'USD Coin';
      const version = extractJsonField(entry, 'version') || '2';
      best = {
        recipient: payTo,
        amount,
        tokenName: name,
        tokenVersion: version,
        network: `eip155:${chainId}`,
        asset: entryAsset,
        ic402Nonce: extractJsonField(entry, 'ic402Nonce') || undefined,
      };
      bestAmount = amount;
    }
  }

  return best;
}

function extractJsonField(text: string, field: string): string {
  const needle = `"${field}":"`;
  const idx = text.indexOf(needle);
  if (idx === -1) return '';
  const start = idx + needle.length;
  const end = text.indexOf('"', start);
  if (end === -1) return '';
  return text.slice(start, end);
}

function extractJsonNat(text: string, field: string): bigint {
  const needle = `"${field}":"`;
  const idx = text.indexOf(needle);
  if (idx === -1) {
    // Try without quotes around value
    const needle2 = `"${field}":`;
    const idx2 = text.indexOf(needle2);
    if (idx2 === -1) return 0n;
    const start = idx2 + needle2.length;
    const match = text.slice(start, start + 30).match(/^"?(\d+)"?/);
    return match ? BigInt(match[1]!) : 0n;
  }
  const start = idx + needle.length;
  const end = text.indexOf('"', start);
  if (end === -1) return 0n;
  try {
    return BigInt(text.slice(start, end));
  } catch {
    return 0n;
  }
}

// ── x402 probe and fetch ──

export type FetchX402Result =
  | { status: 'ok'; code: number; body: string; paidAmount: bigint }
  | { status: 'free'; code: number; body: string }
  /** `payment` is there once a payment was signed and sent: resendX402 sends it again. */
  | { status: 'error'; error: Ic402Error; payment?: X402Payment };

/**
 * A signed payment that was sent. Sending it again cannot charge twice, because the token contract
 * takes an authorization once. Whoever has `header` can use it (to collect what it bought, for one),
 * so keep it out of logs.
 */
export interface X402Payment {
  /** The payment header, byte for byte as it was sent. */
  header: string;
  paidAmount: bigint;
  /** Unix seconds until which it can still be charged. */
  validBefore?: bigint;
  /** A send of it ended without word that nothing was charged. It stays so whatever a later one hears. */
  possiblyPaid: boolean;
}

/** What came of sending a signed payment. */
export type X402PaymentResult = Exclude<FetchX402Result, { status: 'free' }>;

/** When a payment without a verdict is sent again. */
export interface X402ResendOptions {
  /** The pause before each further send, in ms. Default: 5, 15 and 30 s. `[]` sends once. */
  resendAfterMs?: readonly number[];
}

/**
 * Probe a URL for x402 payment requirements.
 * Returns the payment option if 402, or the response if free/error.
 */
export type ProbeResult =
  | { status: 'payment_required'; paymentOption: PaymentOption }
  | { status: 'free'; code: number; body: string }
  | { status: 'error'; error: Ic402Error };

/**
 * Probe a URL for x402 payment requirements.
 * Returns the payment option if 402, or the response if free/error.
 */
export interface ProbeOptions {
  /**
   * Re-validate each redirect target before following it (SSRF). When provided, redirects
   * are followed MANUALLY and every Location is passed to this callback, which must THROW
   * to block an unsafe target. When omitted, redirects are followed normally (the caller is
   * trusted). The ic402 MCP passes its SSRF validator here so an allowlisted origin cannot
   * 30x the canister-controller host to an internal/metadata address (audit S2).
   */
  validateRedirect?: (url: string) => void;
  /** Max redirect hops to follow when validateRedirect is set. Default 5. */
  maxRedirects?: number;
  /** Return the cheapest option in this token contract only. Default: in any token. */
  asset?: string;
}

async function fetchWithValidatedRedirects(
  url: string,
  init: RequestInit | undefined,
  validateRedirect: (url: string) => void,
  maxRedirects: number,
): Promise<Response> {
  let current = url;
  for (let hop = 0; hop <= maxRedirects; hop++) {
    const resp = await fetch(current, { ...init, redirect: 'manual' });
    if (resp.status >= 300 && resp.status < 400) {
      const location = resp.headers.get('location');
      if (!location) return resp;
      const next = new URL(location, current).toString();
      validateRedirect(next); // throws to block an unsafe redirect target
      current = next;
      continue;
    }
    return resp;
  }
  throw new Error(`Too many redirects (> ${maxRedirects}) while probing ${url}`);
}

export async function probeX402(
  url: string,
  chainId: number,
  init?: RequestInit,
  opts?: ProbeOptions,
): Promise<ProbeResult> {
  let response: Response;
  try {
    response = opts?.validateRedirect
      ? await fetchWithValidatedRedirects(url, init, opts.validateRedirect, opts.maxRedirects ?? 5)
      : await fetch(url, { ...init, redirect: 'follow' });
  } catch (e) {
    return { status: 'error', error: classifyNetworkError(e) };
  }

  if (response.status !== 402) {
    const body = await response.text();
    if (response.ok) return { status: 'free', code: response.status, body };
    return {
      status: 'error',
      error: new Ic402Error('http_error', `HTTP ${response.status}: ${body.slice(0, 200)}`, {
        code: response.status,
        body,
      }),
    };
  }

  // Parse 402 — check payment-required header first, then body
  let paymentJson = '';
  const paymentHeader = response.headers.get('payment-required');
  if (paymentHeader) {
    try {
      paymentJson = atob(paymentHeader);
    } catch {
      paymentJson = paymentHeader;
    }
  }
  if (!paymentJson) {
    paymentJson = await response.text();
  }

  const option = findPaymentOption(paymentJson, chainId, opts?.asset);
  if (!option) {
    const why = opts?.asset
      ? `No payment option for eip155:${chainId} in token ${opts.asset} in the 402 response. fetchX402 pays in the chain's USDC unless you pass \`asset\`. Inspect the accepts[] entries in the 402 body for the chains and tokens the server takes.`
      : `No payment option for eip155:${chainId} in the 402 response — the server does not advertise that chain. Inspect the accepts[] networks in the 402 body and set config.network (or the chainId arg) to one of them.`;
    return {
      status: 'error',
      error: new Ic402Error('no_match', why, undefined, false, true),
    };
  }

  return { status: 'payment_required', paymentOption: option };
}

/** What the caller allows one fetchX402 to pay. */
export interface X402PaymentLimits {
  /** The most it may pay, in atomic units of the token. A 402 is refused, unsigned, without it. */
  maxAmount?: bigint;
  /** The token contract it may pay in. Default: the chain's USDC (X402_USDC_BY_CHAIN). */
  asset?: string;
  /** The only recipient it may pay. Default: whoever the server names. */
  payTo?: string;
}

/**
 * Why `option` must not be signed, or null when it may be. Every term in it was written by the
 * server, so each is held against what the caller allowed.
 */
function refuseOption(
  option: PaymentOption,
  chainId: number,
  asset: string | undefined,
  { maxAmount, payTo }: X402PaymentLimits,
): Ic402Error | null {
  const refuse = (kind: Ic402ErrorKind, why: string) =>
    new Ic402Error(kind, `${why} Nothing was signed or paid.`, undefined, false, true);

  if (option.network !== `eip155:${chainId}`) {
    return refuse(
      'no_match',
      `The server asks for payment on ${option.network}, not on ${chainId}.`,
    );
  }
  if (!asset) {
    return refuse(
      'config_error',
      `No USDC contract is known for eip155:${chainId}: pass \`asset\` (the token contract) to fetchX402.`,
    );
  }
  if (!sameAddress(option.asset, asset)) {
    return refuse(
      'no_match',
      `The server asks for token ${option.asset || '(none)'}, not ${asset}.`,
    );
  }
  if (payTo !== undefined && !sameAddress(option.recipient, payTo)) {
    return refuse('no_match', `The server asks to pay ${option.recipient}, not payTo ${payTo}.`);
  }
  // Not `=== undefined`: a ceiling that is not a bigint (NaN from a bad parse) would compare as "not above".
  if (typeof maxAmount !== 'bigint') {
    return refuse(
      'config_error',
      `The server asks ${option.amount} and no maxAmount was given: pass \`maxAmount\` (a bigint, in atomic units), the most this fetch may pay.`,
    );
  }
  if (option.amount > maxAmount) {
    return refuse('no_match', `The server asks ${option.amount}, above maxAmount ${maxAmount}.`);
  }
  return null;
}

const RESEND_AFTER_MS = [5_000, 15_000, 30_000];

/** Resolves after `ms`, or as soon as `signal` aborts. */
function pause(ms: number, signal?: AbortSignal | null): Promise<void> {
  return new Promise((resolve) => {
    if (signal?.aborted) return resolve();
    const done = () => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', done);
      resolve();
    };
    const timer = setTimeout(done, ms);
    signal?.addEventListener('abort', done);
  });
}

/**
 * Send a signed payment until the seller gives a verdict on it, a few times at most. Without one (no
 * answer, HTTP 502/503/504, `settlement_pending`, `settlement_retry`) the SAME header goes again: the
 * public HTTP gateway of an ic402 canister gives up after 60 s while the canister goes on and charges,
 * and the canister then hands over what was bought to a repeat of the payment (Gateway.settledReceipt).
 *
 * `send` makes one request with the given headers; what it throws counts as no answer. `signal` ends
 * the pauses and the sending.
 */
export async function sendX402Payment(
  payment: X402Payment,
  send: (headers: Record<string, string>) => Promise<{ status: number; body: string }>,
  {
    resendAfterMs = RESEND_AFTER_MS,
    signal,
  }: X402ResendOptions & { signal?: AbortSignal | null } = {},
): Promise<X402PaymentResult> {
  const headers = { 'X-Payment': payment.header, 'Payment-Signature': payment.header };
  let { possiblyPaid } = payment;
  for (let sent = 1; ; sent++) {
    let error: Ic402Error;
    let verdict = false;
    try {
      const { status, body } = await send(headers);
      if (status >= 200 && status < 300) {
        return { status: 'ok', code: status, body, paidAmount: payment.paidAmount };
      }
      if (status === 402) {
        error = settlementError402(body, payment.validBefore);
        verdict = !isSettlementPendingBody(body) && !isSettlementRetryBody(body);
      } else {
        // 2.22.0: any other status after paying says nothing about the payment: possibly paid.
        const text = `HTTP ${status}: ${body.slice(0, 200)}`;
        error = new Ic402Error('http_error', text, { code: status }, true);
        verdict = ![502, 503, 504].includes(status);
      }
    } catch (e) {
      // 2.22.0: the payment header may have reached the server: possibly paid, not retryable.
      error = paidRequestError(e);
    }
    if (possiblyPaid && !error.fundsMoved) {
      // This send was refused ("expired", "already used"), which is also what a payment that was
      // charged by an earlier one hears.
      const text = `${error.message} An earlier send of this payment got no clear answer, so it may have been charged.`;
      error = new Ic402Error(error.kind, text, error.detail, true);
    }
    possiblyPaid = error.fundsMoved;
    const failed = { status: 'error' as const, error, payment: { ...payment, possiblyPaid } };
    if (verdict || sent > resendAfterMs.length) return failed;
    await pause(resendAfterMs[sent - 1]!, signal);
    if (signal?.aborted) return failed;
  }
}

/**
 * Go on with a payment that fetchX402 signed and got no content for: send `payment` (from its error
 * result) again, with the same `init`. Nothing is signed. An ic402 canister hands over what it bought
 * for an hour after it settled.
 */
export async function resendX402(
  url: string,
  payment: X402Payment,
  init?: RequestInit,
  { resendAfterMs }: X402ResendOptions = {},
): Promise<X402PaymentResult> {
  const send = async (paymentHeaders: Record<string, string>) => {
    const headers = new Headers(init?.headers);
    for (const [name, value] of Object.entries(paymentHeaders)) headers.set(name, value);
    const response = await fetch(url, { ...init, headers });
    return { status: response.status, body: await response.text() };
  };
  return sendX402Payment(payment, send, { resendAfterMs, signal: init?.signal });
}

/**
 * Complete x402 fetch: probe → check the terms against `limits` → sign via canister → retry with
 * payment header, again while there is no verdict on the payment (sendX402Payment). A free URL needs
 * no limits; a 402 is paid only within them. An error after the payment was sent carries it as
 * `payment`: go on with resendX402, never with a second fetchX402, which signs a new one.
 *
 * @param url - The x402-gated URL
 * @param chainId - EVM chain to pay on
 * @param signPayment - Function that calls the canister's signX402Payment endpoint. It must sign for
 *   the `asset` and `network` it is given: those are the ones that were checked.
 * @param init - Optional fetch init (method, headers, body)
 * @param limits - What it may pay; `maxAmount` is required to pay at all. And when to send again.
 */
export async function fetchX402(
  url: string,
  chainId: number,
  signPayment: (
    recipient: string,
    amount: bigint,
    tokenName: string,
    tokenVersion: string,
    asset: string,
    network: string,
  ) => Promise<SignedAuthorization>,
  init?: RequestInit,
  limits: X402PaymentLimits & X402ResendOptions = {},
): Promise<FetchX402Result> {
  // 1. Probe
  const asset = limits.asset ?? X402_USDC_BY_CHAIN[chainId];
  const probeResult = await probeX402(url, chainId, init, { asset });
  if (probeResult.status === 'free') return probeResult;
  if (probeResult.status === 'error') return probeResult;

  const { paymentOption } = probeResult;
  const refusal = refuseOption(paymentOption, chainId, asset, limits);
  if (refusal) return { status: 'error', error: refusal };

  // 2. Sign via canister
  let signed: SignedAuthorization;
  try {
    signed = await signPayment(
      paymentOption.recipient,
      paymentOption.amount,
      paymentOption.tokenName,
      paymentOption.tokenVersion,
      paymentOption.asset,
      paymentOption.network,
    );
  } catch (e) {
    if (e instanceof Ic402Error) return { status: 'error', error: e };
    const msg = e instanceof Error ? e.message : String(e);
    const kind: Ic402ErrorKind = /policy|frozen|not.*owner|not.*operator/i.test(msg)
      ? 'sign_failed'
      : 'unknown';
    return { status: 'error', error: new Ic402Error(kind, msg, e) };
  }

  // 3. Retry with payment header.
  // H-10: echo the ic402 server nonce from the 402 challenge into the payment
  // payload so the canister can lock the bound amount (server-nonce → amount
  // binding). Without it, an EVM-over-HTTP settlement returns #expired.
  // Echo the advertised requirement VERBATIM as `accepted` (so a strict facilitator's
  // accepted-vs-advertised check passes), and echo the ic402 server nonce for the ic402/legacy
  // rail. Neither is part of the EIP-712-signed authorization, so rewriting is safe.
  let headerToSend = signed.header;
  if (paymentOption.rawRequirement || paymentOption.ic402Nonce) {
    try {
      const obj = JSON.parse(atob(signed.header));
      if (paymentOption.rawRequirement) obj.accepted = JSON.parse(paymentOption.rawRequirement);
      if (paymentOption.ic402Nonce) obj.ic402Nonce = paymentOption.ic402Nonce;
      headerToSend = btoa(JSON.stringify(obj));
    } catch {
      headerToSend = signed.header; // fall back to the canister-signed header as-is
    }
  }
  const payment = {
    header: headerToSend,
    paidAmount: signed.paidAmount,
    validBefore: signed.authorization?.validBefore,
    possiblyPaid: false,
  };
  return resendX402(url, payment, init, limits);
}

// ── EVM RPC utilities ──

/**
 * Create a viem public client for the given chain.
 * Uses the chain's default public RPC, or a custom URL.
 */
export function createEvmClient(chainId: number, rpcUrl?: string): PublicClient {
  const chain = chainForId(chainId, rpcUrl);
  // No redirects: an RPC node does not send any, and following one would reach a host the caller never
  // checked (the MCP server allows only public addresses).
  const transport = http(rpcUrl, { fetchOptions: { redirect: 'error' } });
  return createPublicClient({ chain, transport }) as PublicClient;
}

/**
 * Get the current nonce for an address.
 */
export async function getEvmNonce(client: PublicClient, address: string): Promise<bigint> {
  return BigInt(await client.getTransactionCount({ address: address as `0x${string}` }));
}

/**
 * Get current fee data (maxFeePerGas, maxPriorityFeePerGas).
 */
export async function getFeeData(
  client: PublicClient,
): Promise<{ maxFeePerGas: bigint; maxPriorityFeePerGas: bigint }> {
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const block = await (client as any).getBlock({ blockTag: 'latest' });
  const baseFee: bigint = block.baseFeePerGas ?? 1_000_000_000n;
  const minPriority = 1_000_000n;
  const priorityFee =
    baseFee > 1_500_000_000n ? 1_500_000_000n : baseFee > minPriority ? baseFee : minPriority;
  return {
    maxFeePerGas: 2n * baseFee + priorityFee,
    maxPriorityFeePerGas: priorityFee,
  };
}

/**
 * Broadcast a signed raw transaction and return its hash.
 *
 * It is posted once: a transport retry after a lost reply would hear "nonce too low" or "already
 * known" about the transaction it had just delivered. On any error the hash of the bytes sent is
 * looked up, and a transaction the RPC knows is returned as sent. Anything else is possibly sent:
 * fundsMoved, not retryable. That includes a clear refusal such as "insufficient funds", because
 * the RPC still holds a signed transaction that stays valid until its nonce is used. It can be
 * mined later, after a top-up for example, and the next send would then pay a second time.
 */
export async function broadcastTransaction(client: PublicClient, rawTx: string): Promise<Hash> {
  const raw = rawTx as `0x${string}`;
  const hash = keccak256(raw);
  try {
    const answer: unknown = await client.request(
      { method: 'eth_sendRawTransaction', params: [raw] },
      { retryCount: 0 },
    );
    // Any other answer does not say that this transaction was taken.
    if (String(answer).toLowerCase() !== hash) {
      throw new Error(`the RPC answered ${String(answer).slice(0, 80)}`);
    }
    return hash;
  } catch (e) {
    const known = await client.getTransaction({ hash }).catch(() => null);
    if (known) return hash;
    // viem's `details` is the RPC's own answer; its `message` also embeds the request body.
    const why = (e as { details?: string }).details || (e instanceof Error ? e.message : String(e));
    throw new Ic402Error(
      /insufficient funds/i.test(why) ? 'insufficient_funds' : 'not_confirmed',
      `The broadcast of tx ${hash} was not acknowledged (${why}) and the RPC does not know the tx. It may still have been sent, and it stays valid until its nonce is used — do NOT send again until you have checked that hash on a block explorer: another send signs a second transaction.`,
      { txHash: hash, cause: e },
      true,
    );
  }
}

/**
 * Poll for a transaction receipt until confirmed or max attempts reached.
 */
export async function pollReceipt(
  client: PublicClient,
  txHash: Hash,
  maxAttempts = 10,
  intervalMs = 3000,
): Promise<TransactionReceipt | null> {
  for (let i = 0; i < maxAttempts; i++) {
    try {
      const receipt = await client.getTransactionReceipt({ hash: txHash });
      if (receipt) return receipt;
    } catch {
      // Not yet mined
    }
    if (i < maxAttempts - 1) {
      await new Promise((r) => setTimeout(r, intervalMs));
    }
  }
  return null;
}

/**
 * Parse AgentRegistered event from transaction logs.
 * event AgentRegistered(uint256 indexed tokenId, address indexed owner, ...)
 */
export function parseAgentRegisteredEvent(receipt: TransactionReceipt): bigint | null {
  // M-8: Hash the event signature and compare against topics[0]
  const eventSigHash = keccak256(toHex('AgentRegistered(uint256,address,string,string,bool)'));
  for (const log of receipt.logs) {
    if (log.topics.length >= 2 && log.topics[0] === eventSigHash) {
      // topics[1] is the indexed tokenId
      const tokenId = log.topics[1];
      if (tokenId) {
        try {
          return BigInt(tokenId);
        } catch {
          continue;
        }
      }
    }
  }
  return null;
}

// ── High-level workflows ──

/** The most a registration may offer per unit of gas: 500 gwei. */
const MAX_REGISTRATION_FEE_PER_GAS = 500_000_000_000n;

/**
 * Full agent registration flow: get chain state → sign via canister → broadcast → poll.
 *
 * @param signRegistration - Function that calls the canister's signAgentRegistration endpoint
 * @param chainId - Target EVM chain
 * @param rpcUrl - Optional custom RPC URL
 */
export async function registerAgent(
  signRegistration: (
    nonce: bigint,
    maxFeePerGas: bigint,
    maxPriorityFeePerGas: bigint,
  ) => Promise<SignedTransaction>,
  canisterEvmAddress: string,
  chainId: number,
  rpcUrl?: string,
): Promise<{ tokenId: bigint | null; txHash: Hash; receipt: TransactionReceipt | null }> {
  let client: PublicClient;
  try {
    client = createEvmClient(chainId, rpcUrl);
  } catch (e) {
    throw new Ic402Error(
      'config_error',
      `Failed to create EVM client: ${e instanceof Error ? e.message : String(e)}`,
    );
  }

  // 1. Get chain state
  let nonce: bigint;
  let fees: { maxFeePerGas: bigint; maxPriorityFeePerGas: bigint };
  try {
    [nonce, fees] = await Promise.all([
      getEvmNonce(client, canisterEvmAddress),
      getFeeData(client),
    ]);
  } catch (e) {
    throw classifyNetworkError(e);
  }
  // The RPC decides the fee the canister signs, and the transaction can cost up to it.
  if (fees.maxFeePerGas > MAX_REGISTRATION_FEE_PER_GAS) {
    throw new Ic402Error(
      'config_error',
      `The RPC reports a gas price that would allow ${fees.maxFeePerGas} wei per gas, over the ${MAX_REGISTRATION_FEE_PER_GAS} wei a registration may pay. Nothing was signed. Check the RPC, or register when gas is cheaper.`,
    );
  }

  // 2. Sign via canister
  let signed: SignedTransaction;
  try {
    signed = await signRegistration(nonce, fees.maxFeePerGas, fees.maxPriorityFeePerGas);
  } catch (e) {
    throw new Ic402Error('sign_failed', e instanceof Error ? e.message : String(e), e);
  }

  // 3. Broadcast (throws "possibly sent" when the RPC gives no clear yes)
  const txHash = await broadcastTransaction(client, signed.rawTx);

  // 4. Poll for receipt
  const receipt = await pollReceipt(client, txHash);
  if (!receipt) {
    throw new Ic402Error(
      'not_confirmed',
      `Tx ${txHash} submitted but not confirmed within the poll window — it may still mine. Check the hash on a block explorer or re-poll pollReceipt before retrying; re-broadcasting signs a new tx and can double-register.`,
    );
  }

  // 4b. The tx was mined but may have REVERTED on-chain (status 0). A revert still
  // produces a receipt and emits no AgentRegistered event, so without this check the flow
  // would silently return { tokenId: null } as a "success" — and the caller would print
  // "Awaiting confirmation" over a registration that never happened. Surface the revert.
  if (receipt.status === 'reverted') {
    throw new Ic402Error(
      'broadcast_failed',
      `Registration tx ${txHash} reverted on-chain (status 0) — registration did not complete`,
      { txHash, receipt },
    );
  }

  // 5. Parse event
  const tokenId = parseAgentRegisteredEvent(receipt);

  return { tokenId, txHash, receipt };
}
