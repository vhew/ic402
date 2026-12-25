import { hexToBytes } from 'viem';
import { Principal } from '@icp-sdk/core/principal';
import { unwrapOpt, unwrapOptNat, toByteArray, toBytes } from './candid.js';

/** Minimal identity interface — any ICP identity that can provide a principal. */
export interface Ic402Identity {
  getPrincipal(): { toText(): string };
}

/** A signature as a wallet returns it (`0x…`, 65 bytes: r, s, v), or its bytes. */
function signatureBytes(signature: Uint8Array | string): Uint8Array {
  return typeof signature === 'string' ? hexToBytes(signature as `0x${string}`) : signature;
}

/** JSON.stringify that handles BigInt values. */
function safeStringify(value: unknown): string {
  return JSON.stringify(value, (_key: string, val: unknown) =>
    typeof val === 'bigint' ? val.toString() : val,
  );
}
import type {
  ContentDelivery,
  Job,
  PaymentReceipt,
  ServiceDefinition,
  SessionIntent,
  SessionState,
  Voucher,
} from './types.js';
import { signVoucher, type VoucherSigner } from './voucher.js';
import {
  Ic402Error,
  fetchX402 as fetchX402Url,
  createEvmClient,
  getEvmNonce,
  getFeeData,
  broadcastTransaction as broadcastTx,
  registerAgent as registerAgentFlow,
  type FetchX402Result,
  type Ic402ErrorKind,
  type X402PaymentLimits,
  type X402ResendOptions,
} from './evm.js';

export interface SessionPreferences {
  preferSession?: boolean;
  /** The most a session may deposit, in atomic units. openSession refuses to open without one. */
  maxDeposit?: bigint;
  autoClose?: boolean;
  idleTimeout?: bigint;
  /** For EVM sessions: sent as the payment's `signature`. Not a way to deposit: ic402 canisters do
   *  not read it, and USDC sent to one beforehand opens no session. Pass `authorization`. */
  evmTxHash?: string;
  /** For EVM sessions: the CAIP-2 network (e.g., "eip155:84532"). Overrides config.network. The
   *  network alone makes a session an EVM one. */
  evmNetwork?: string;
  /** For EVM sessions: the payer's EVM address. (The refund on close goes to authorization.from.) */
  evmSender?: string;
  /** For EVM sessions: the ERC-20 token contract address. */
  evmToken?: string;
  /** For EVM sessions: the canister's EVM address (settlement recipient). */
  evmRecipient?: string;
  /** For EVM sessions, required: the EIP-3009 authorization, signed by the payer, that the canister
   *  pulls the deposit with. */
  authorization?: {
    from: string;
    to: string;
    value: number | bigint;
    validAfter: number | bigint;
    validBefore: number | bigint;
    nonce: number[];
    v: number;
    r: number[];
    s: number[];
  };
}

export interface Ic402ClientConfig {
  /** Target canister ID. Required for all operations. */
  canisterId: string;
  /** Factory to create actors for canister calls. Required for all operations. */
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  actorFactory: (canisterId: string) => any;
  /** ICP identity for signing payments */
  identity: Ic402Identity | null;
  /** CAIP-2 network identifier (e.g., "icp:1" for ICP, "eip155:84532" for Base Sepolia) */
  network: string;
  /** Automatically handle 402 responses, up to the call's maxAmount (ICP: ICRC-2 approve + retry) */
  autoPayment?: boolean;
  /** Session preferences */
  sessions?: SessionPreferences;
  /** Ledger canister ID for ICRC-2 auto-approval (ICP payments) */
  ledger?: string;
  /** Factory for ledger actors. Required for ICP auto-payment. */
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  ledgerActorFactory?: (ledgerCanisterId: string) => any;
  /** Custom EVM RPC URL. If omitted, uses a public RPC for the chain. */
  evmRpcUrl?: string;
  /**
   * When set, used as the ledger fee instead of querying `icrc1_fee()` (approvals are exactly
   * `amount + fee`, expiring after 5 minutes). A ledger actor without `icrc1_fee` uses 100_000.
   */
  approvalFeeBuffer?: bigint;
}

export interface SessionHandle {
  id: string;
  deposited: bigint;
  /** What the canister is known to have counted. After a call that threw it may be one call behind,
   *  until the next call finds out. */
  consumed: bigint;
  remaining: bigint;
  /** Each call pays costPerCall once. One that throws (a lost reply) may have been paid. */
  call(method: string, args: unknown[]): Promise<unknown>;
  callForContent(method: string, args: unknown[]): Promise<ContentDelivery>;
  /** Settle what was consumed and refund the rest. A refusal is an Ic402Error with the canister's
   *  answer as `detail`. */
  close(): Promise<PaymentReceipt>;
  /**
   * After a close whose refund failed (the canister then says the remainder is recoverable via
   * recoverEscrow): move it from the session's escrow back to the payer. Answers the ledger block.
   * The canister pays at most what it recorded as owed; `amount` asks for less. ICP sessions only.
   */
  recoverEscrow(amount?: bigint): Promise<bigint>;
}

/**
 * Canonical marker the canister prefixes on every error arm reached AFTER a payment has settled or
 * been broadcast (settle #ok then job-create failed; an EVM settlement/deposit still pending
 * on-chain). Its presence is the money-moved signal — see docs/decisions/settled-then-job-failed.md.
 */
const FUNDS_MOVED_MARKER = 'do NOT retry payment';

/**
 * Build the Ic402Error for a canister-returned settle/session error, tagging `fundsMoved` when the
 * canister marked the payment as already moved. Keeps the brittle string match confined to this one
 * spot so downstream (the MCP refund guard) can rely on the structured `fundsMoved` flag instead.
 * `paymentNotSent` is true only for an answer to the UNPAID request (no payment was attached).
 *
 * Never retryable, even when the canister says "retry this same payment" (its busy answer): the SDK
 * cannot re-send a payment, so a retry approves and sends a new one, on the canister's word alone.
 */
function settleError(text: string, paymentNotSent = false): Ic402Error {
  const fundsMoved = text.includes(FUNDS_MOVED_MARKER);
  return new Ic402Error('sign_failed', text, undefined, fundsMoved, paymentNotSent);
}

/** A refusal raised before any paying call was sent (Ic402Error.paymentNotSent). */
function notSentError(kind: Ic402ErrorKind, text: string): Ic402Error {
  return new Ic402Error(kind, text, undefined, false, true);
}

/**
 * 2.22.0: refuse a payment requirement above the caller's ceiling BEFORE approving anything, and
 * refuse when there is no ceiling: the canister names the price, so without one it would choose how
 * much the payer approves. The ceiling bounds the payment amount; the ledger fee is approved on top
 * (approvalFor).
 */
function checkCeiling(amount: bigint, maxAmount: bigint | undefined): void {
  // Not `=== undefined`: a ceiling that is not a bigint (NaN from a bad parse) would compare as "not above".
  if (typeof maxAmount !== 'bigint') {
    throw notSentError(
      'config_error',
      `The canister asks ${amount} and no maxAmount was given — refused before approving; nothing was paid. Pass options.maxAmount (a bigint, in atomic units): the most this call may pay.`,
    );
  }
  // A demand for nothing would still cost the approve and transfer fees, each time it is made.
  if (amount <= 0n) {
    throw notSentError(
      'no_match',
      `The canister asks for a payment of ${amount} — refused before approving; nothing was paid.`,
    );
  }
  if (amount > maxAmount) {
    throw notSentError(
      'no_match',
      `The canister asks ${amount}, above maxAmount ${maxAmount} — refused before approving; nothing was paid.`,
    );
  }
}

/**
 * Automatic payment approves on the ICP ledger, so on an EVM network it would leave an approval
 * standing beside a payment the canister refuses (it carries no authorization).
 */
function requireIcpNetwork(network: string): void {
  if (network.startsWith('eip155:')) {
    throw notSentError(
      'config_error',
      `Automatic payment is ICP only, but the network is ${network} — refused before approving; nothing was paid. Set config.network to an ICP network, or attach an EVM PaymentSignature yourself.`,
    );
  }
}

/** `text` as a principal, or null: a session's token may also be a symbol. */
function principalOrNull(text: unknown): Principal | null {
  try {
    return Principal.fromText(String(text));
  } catch {
    return null;
  }
}

/**
 * The paymentRequired entry that automatic payment pays: the one on `network` in the token of
 * `ledger`. A canister lists one entry per rail in its own order, so the first may be in another
 * token, whose amount approved on `ledger` is another sum of money.
 */
function requirementToPay(
  raw: unknown,
  network: string,
  ledger: string,
): { amount: bigint; nonce: unknown } {
  type Requirement = { network?: unknown; token?: unknown; amount: bigint; nonce: unknown };
  // Candid `vec PaymentRequirement` decodes to an array; a bare record is tolerated.
  const offered = (Array.isArray(raw) ? raw : [raw]) as Array<Requirement | null | undefined>;
  if (offered.length === 0 || offered.some((o) => typeof o?.amount !== 'bigint')) {
    throw notSentError('unknown', `Malformed paymentRequired response: ${safeStringify(raw)}`);
  }
  const match = offered.find((o) => o!.network === network && o!.token === ledger);
  if (!match) {
    const offers = offered.map((o) => `${o!.network} in ${o!.token}`).join(', ');
    throw notSentError(
      'no_match',
      `The canister asks for no payment on ${network} in ledger ${ledger} — refused before approving; nothing was paid. It takes: ${offers.slice(0, 500)}. Set config.network and config.ledger to one it takes.`,
    );
  }
  return match;
}

/** Answers that say a voucher is not newer than the last one the canister took. */
const STALE_VOUCHER = /invalidSequence|not strictly increasing/i;

/** A recovery amount above any deposit: the canister pays what it recorded as owed and no more. */
const ALL_OWED = 2n ** 64n - 1n;

/** Close a session as the payer whose actor this is. */
async function closeSessionOn(
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  actor: any,
  sessionId: string,
): Promise<PaymentReceipt> {
  const result = await actor.endSession(sessionId);
  if ('ok' in result) return result.ok;
  const text = safeStringify(result);
  throw new Ic402Error(
    'settlement_failed',
    `Failed to close session: ${text}`,
    result,
    // The recipient may have been paid, or was and only the refund failed (recoverEscrow).
    'settlementPending' in result || text.includes('session marked #closed'),
  );
}

/** Recover a closed session's escrow as the payer whose actor this is. */
async function recoverEscrowOn(
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  actor: any,
  sessionId: string,
  amount: bigint = ALL_OWED,
): Promise<bigint> {
  const result = await actor.recoverEscrow(sessionId, amount);
  if ('ok' in result) return result.ok;
  throw new Ic402Error('settlement_failed', `Failed to recover escrow: ${result.err}`, result);
}

/** The most chunks fetchContent reads for one delivery: a count over it is refused before any call. */
const MAX_CONTENT_CHUNKS = 10_000n;

/** fetchContent's default `maxBytes`. */
const DEFAULT_MAX_CONTENT_BYTES = 100 * 1024 * 1024;

function tooLarge(maxBytes: number): Error {
  return new Error(`Content is larger than maxBytes (${maxBytes})`);
}

function concatBytes(chunks: Uint8Array[], totalLength: number): Uint8Array {
  const result = new Uint8Array(totalLength);
  let offset = 0;
  for (const chunk of chunks) {
    result.set(chunk, offset);
    offset += chunk.length;
  }
  return result;
}

/** Read a response body, stopping (and cancelling it) once it is over `maxBytes`. */
async function readCapped(response: Response, maxBytes: number): Promise<Uint8Array> {
  if (!response.body) {
    // An empty body, or a fetch that has no streams (React Native): only whole reads work there.
    const whole = new Uint8Array(await response.arrayBuffer());
    if (whole.length > maxBytes) throw tooLarge(maxBytes);
    return whole;
  }
  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let totalLength = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    totalLength += value.length;
    if (totalLength > maxBytes) {
      await reader.cancel().catch(() => {});
      throw tooLarge(maxBytes);
    }
    chunks.push(value);
  }
  return concatBytes(chunks, totalLength);
}

/**
 * ic402 TypeScript client SDK.
 *
 * Handles x402 charge payments and streaming sessions against
 * ic402-enabled ICP canisters.
 */
export class Ic402Client {
  private config: Ic402ClientConfig;

  constructor(config: Ic402ClientConfig) {
    this.config = config;
  }

  /**
   * 2.17.0: approve exactly `amount` + the ledger fee (what `icrc2_transfer_from` deducts on top),
   * expiring in 5 minutes (the canister's default nonce expiry), to keep what stands small and
   * short-lived. It does not make the allowance safe while it stands: on a canister that has turned
   * on ICP payments over HTTP (Gateway.setIcpOverHttp, off by default), anyone can spend it by
   * naming this principal until it is used or expires. Approvals REPLACE the allowance, so two
   * overlapping payments from one identity may fail with InsufficientAllowance (never double-pay).
   */
  private async approvalFor(
    ledgerActor: { icrc1_fee?: () => Promise<bigint | number> },
    amount: bigint,
  ): Promise<{ amount: bigint; expires_at: [bigint] }> {
    const fee =
      this.config.approvalFeeBuffer ??
      (typeof ledgerActor.icrc1_fee === 'function'
        ? BigInt(await ledgerActor.icrc1_fee())
        : 100_000n);
    return { amount: amount + fee, expires_at: [BigInt(Date.now() + 300_000) * 1_000_000n] };
  }

  /**
   * Call a canister method, auto-handling 402 payment if needed.
   *
   * Flow: call method → if #paymentRequired → icrc2_approve → create sig → retry
   *
   * `options.maxAmount` (2.22.0): the most this call may pay (atomic units; the ledger fee is
   * approved on top). A #paymentRequired above it, or without it, is refused before anything is
   * approved; a call that asks for no payment does not need it. After paying, an `error` answer
   * throws an Ic402Error (fundsMoved when the canister says the payment moved) and a fresh
   * `paymentRequired` throws instead of being returned.
   */
  async call(
    method: string,
    args: unknown[],
    canisterId?: string,
    options?: { maxAmount?: bigint },
  ): Promise<unknown> {
    const cid = canisterId ?? this.config.canisterId;
    const actor = this.config.actorFactory(cid);
    const result = await actor[method](...args);

    // Check for payment required response
    if (result && typeof result === 'object' && 'paymentRequired' in result) {
      if (!this.config.autoPayment) {
        throw notSentError(
          'config_error',
          'Payment required but autoPayment is disabled — set autoPayment: true (plus ledger + ledgerActorFactory for ICP), or handle the paymentRequired response and retry the call with a PaymentSignature yourself.',
        );
      }

      requireIcpNetwork(this.config.network);
      if (!this.config.ledger || !this.config.ledgerActorFactory) {
        throw notSentError(
          'config_error',
          'Auto-approval requires ledger and ledgerActorFactory in config',
        );
      }
      const requirement = requirementToPay(
        result.paymentRequired,
        this.config.network,
        this.config.ledger,
      );
      checkCeiling(requirement.amount, options?.maxAmount);

      // ICRC-2 approve: allow the target canister to spend exactly amount + fee (approvalFor)
      const ledgerActor = this.config.ledgerActorFactory(this.config.ledger);
      const approval = await this.approvalFor(ledgerActor, requirement.amount);
      const approveResult = await ledgerActor.icrc2_approve({
        spender: { owner: Principal.fromText(cid), subaccount: [] },
        amount: approval.amount,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: approval.expires_at,
      });

      if (approveResult && typeof approveResult === 'object' && 'Err' in approveResult) {
        throw notSentError(
          'sign_failed',
          `ICRC-2 approve failed: ${safeStringify(approveResult.Err)}`,
        );
      }

      // Construct PaymentSignature from the requirement's nonce and retry. `sender` MUST be the
      // principal the actor calls with: Candid paths refuse a mismatch (Gateway.settleFrom).
      const nonce = toByteArray(requirement.nonce ?? new Uint8Array(32));
      const sender = this.config.identity?.getPrincipal().toText() ?? '';
      const sig = {
        scheme: 'exact',
        network: this.config.network,
        signature: nonce,
        publicKey: [],
        sender,
        nonce,
        authorization: [],
        asset: [], // ICP rail — no EVM token; empty => canister uses the chain's first token
      };

      // Retry: replace the last arg (optional PaymentSignature) with our sig
      const retryArgs = [...args];
      retryArgs[retryArgs.length - 1] = [sig];
      const retryResult = await actor[method](...retryArgs);

      if (retryResult && typeof retryResult === 'object') {
        if ('ok' in retryResult) return retryResult.ok;
        // 2.22.0 (I6): a non-ok answer AFTER paying is an error, never a value: a returned
        // {error} hid the funds-moved marker, and a fresh {paymentRequired} invited a second payment.
        if ('error' in retryResult) throw settleError(String(retryResult.error));
        if ('paymentRequired' in retryResult) {
          throw new Ic402Error(
            'settlement_failed',
            'The paid call answered with a new paymentRequired: the payment was sent but not accepted. Not paying again automatically — check whether it settled before paying anew.',
            retryResult.paymentRequired,
          );
        }
      }
      return retryResult;
    }

    if (result && typeof result === 'object' && 'ok' in result) {
      return result.ok;
    }

    return result;
  }

  /**
   * Open a streaming session with escrow deposit.
   *
   * Flow: requestSession → calculate deposit → icrc2_approve → openSession → SessionHandle
   *
   * `maxDeposit`, from this call or from config.sessions, is the ceiling: the deposit approved and
   * pulled is min(suggestedDeposit, maxDeposit), whatever this call's own requestSession() answers.
   * Without one it refuses before approving or opening anything. A caller that confirmed an amount
   * elsewhere passes it as maxDeposit.
   *
   * An EVM session needs an `eip155:` network (evmNetwork, or config.network) and `authorization`.
   */
  async openSession(
    sessionConfig: Partial<SessionPreferences> | undefined,
    signer: VoucherSigner,
    canisterId?: string,
  ): Promise<SessionHandle> {
    // 2.17.0: no signer used to register an all-zero key, a small-order key anyone can sign as
    // (the IC's ingress check is cofactored); canisters now refuse one, so fail before approving.
    // Typed required since 2.17.1; the guard stays for JavaScript callers.
    if (!signer) throw new Error('openSession requires a VoucherSigner (the session key)');
    const cid = canisterId ?? this.config.canisterId;
    const config = sessionConfig;
    const network = config?.evmNetwork ?? this.config.network;
    // The canister picks the rail by the network alone, so nothing else may decide it here.
    const isEvm = network.startsWith('eip155:');
    if (!isEvm && (config?.authorization || config?.evmTxHash)) {
      throw notSentError(
        'config_error',
        `authorization and evmTxHash are for an EVM session, but the network is ${network}: the canister would ignore them and pull an ICP deposit — refused before approving or opening; nothing was paid. Pass evmNetwork ("eip155:<chainId>").`,
      );
    }
    const actor = this.config.actorFactory(cid);
    // 2.17.0: session calls go out AS the session key when the signer supplies a factory (the
    // canister then skips the signature check); open/close stay on the payer's actor.
    const sessionActor = signer.actorFactory ? signer.actorFactory(cid) : actor;
    let intent: SessionIntent = await actor.requestSession();

    // For EVM sessions, override the intent's network, token, and recipient
    if (config?.evmNetwork) {
      intent = {
        ...intent,
        network: config.evmNetwork,
        ...(config.evmToken ? { token: config.evmToken } : {}),
        ...(config.evmRecipient ? { recipient: config.evmRecipient } : {}),
      };
    }

    // suggestedDeposit is the canister's number, so it is never the ceiling.
    const maxDeposit = config?.maxDeposit ?? this.config.sessions?.maxDeposit;
    if (typeof maxDeposit !== 'bigint') {
      throw notSentError(
        'config_error',
        `The canister suggests a deposit of ${intent.suggestedDeposit} and no maxDeposit was given — refused before approving or opening; nothing was paid. Set maxDeposit (a bigint, in atomic units) in this call or in config.sessions: the most this session may deposit.`,
      );
    }
    // The signed value, not maxDeposit, is what the canister can take.
    if (config?.authorization && BigInt(config.authorization.value) > maxDeposit) {
      throw notSentError(
        'no_match',
        `The authorization is for ${config.authorization.value}, above maxDeposit ${maxDeposit} — refused before opening; nothing was sent to the canister.`,
      );
    }
    const autoClose = config?.autoClose ?? this.config.sessions?.autoClose ?? true;
    const idleTimeout = config?.idleTimeout ?? this.config.sessions?.idleTimeout;

    // ICRC-2 approve deposit amount (ICP sessions only: beside an EVM deposit it would stand as a
    // second one)
    if (!isEvm && this.config.autoPayment && this.config.ledger && this.config.ledgerActorFactory) {
      // As requirementToPay: the deposit counts units of the token the session names.
      const token = principalOrNull(intent.token);
      if (token && token.toText() !== this.config.ledger) {
        throw notSentError(
          'no_match',
          `The canister takes the deposit in ledger ${token.toText()}, not in ${this.config.ledger} (config.ledger) — refused before approving or opening; nothing was paid.`,
        );
      }
      const ledgerActor = this.config.ledgerActorFactory(this.config.ledger);
      // Approve what the canister pulls, min(suggestedDeposit, maxDeposit) (Sessions.openSession),
      // not the cap: any excess would stand as an allowance an HTTP settle could spend.
      const deposit = maxDeposit < intent.suggestedDeposit ? maxDeposit : intent.suggestedDeposit;
      const approval = await this.approvalFor(ledgerActor, deposit);
      const approveResult = await ledgerActor.icrc2_approve({
        spender: { owner: Principal.fromText(cid), subaccount: [] },
        amount: approval.amount,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: approval.expires_at,
      });

      if (approveResult && typeof approveResult === 'object' && 'Err' in approveResult) {
        throw notSentError(
          'sign_failed',
          `ICRC-2 approve failed: ${safeStringify(approveResult.Err)}`,
        );
      }
    }

    const openConfig = {
      maxDeposit,
      autoClose,
      idleTimeout: idleTimeout ? [idleTimeout] : [],
    };

    // Construct a payment signature.
    // publicKey: Ed25519 public key for voucher verification (both ICP and EVM).
    // signature: the EVM tx hash bytes when given, else empty.
    // sender: empty for ICP (filled by identity), payer's EVM address for EVM.
    const pubKey = new Uint8Array(await signer.getPublicKey());

    const evmAuth = config?.authorization;
    const sig = {
      scheme: 'exact',
      network,
      signature: config?.evmTxHash
        ? Array.from(new TextEncoder().encode(config.evmTxHash))
        : new Uint8Array(0),
      publicKey: [pubKey],
      asset: [], // sessions key the token off the session intent, not this field
      sender: config?.evmSender ?? '',
      nonce: new Uint8Array(32),
      authorization: evmAuth
        ? [
            {
              from: evmAuth.from,
              to: evmAuth.to,
              value: typeof evmAuth.value === 'bigint' ? evmAuth.value : BigInt(evmAuth.value),
              validAfter:
                typeof evmAuth.validAfter === 'bigint'
                  ? evmAuth.validAfter
                  : BigInt(evmAuth.validAfter),
              validBefore:
                typeof evmAuth.validBefore === 'bigint'
                  ? evmAuth.validBefore
                  : BigInt(evmAuth.validBefore),
              nonce: evmAuth.nonce,
              v: evmAuth.v,
              r: evmAuth.r,
              s: evmAuth.s,
            },
          ]
        : [],
    };

    const result = await actor.openSession(openConfig, sig);

    if ('err' in result) {
      // Route through settleError so a #settlementPending open (EVM deposit broadcast, may still
      // mine) carries fundsMoved=true — the MCP must then KEEP the reservation, not refund it.
      throw settleError(`Failed to open session: ${result.err as string}`);
    }

    const state: SessionState = result.ok;
    let sequence = 0n;
    let consumed = 0n;
    // The newest voucher sent without an answer (the call threw): the canister may have taken it.
    let unansweredSequence = 0n;
    // M-7: bind the verifying canister's principal into every voucher signature.
    // M-7: bind to the canister the session was actually opened on (the resolved
    // `cid`, which honors the per-call canisterId override) — not config.canisterId,
    // or vouchers would bind to the wrong canister and be rejected on the override path.
    const canisterIdText = cid;

    const paidCall = async (method: string, callArgs: unknown[]): Promise<unknown> => {
      // costPerCall is a Candid `opt nat`, decoded as [bigint] or []; without one, 1 unit.
      const cost = unwrapOptNat(intent.costPerCall, 1n);
      for (;;) {
        // C8: compute the next cumulative/sequence locally and COMMIT them only after the
        // canister accepts the voucher. Previously these were incremented before the await,
        // so a transient failure (throw) or an error variant left consumed/sequence advanced,
        // desyncing every subsequent voucher (cumulative too high, sequence gap) and bricking
        // the session — the canister rejects all further vouchers as #invalidSequence.
        const nextConsumed = consumed + cost;
        const nextSequence = sequence + 1n;
        const accepted = () => {
          if (nextSequence <= sequence) return; // an overlapping call got here first
          consumed = nextConsumed;
          sequence = nextSequence;
        };

        const voucher: Voucher = {
          sessionId: state.id,
          cumulativeAmount: nextConsumed,
          sequence: nextSequence,
          signature: new Uint8Array(
            await signVoucher(signer, canisterIdText, state.id, nextConsumed, nextSequence),
          ),
        };

        let callResult;
        try {
          callResult = await sessionActor[method](voucher, ...callArgs);
        } catch (e) {
          // Not advanced: the canister takes one voucher per sequence number, so the next call sends
          // this number again and pays once, whether or not this one arrived.
          if (nextSequence > unansweredSequence) unansweredSequence = nextSequence;
          throw e;
        }
        if (callResult && typeof callResult === 'object' && 'error' in callResult) {
          const refusal = callResult.error;
          const text = typeof refusal === 'string' ? refusal : safeStringify(refusal);
          if (nextSequence <= unansweredSequence && STALE_VOUCHER.test(text)) {
            // The unanswered voucher did arrive, and paid for its own call. This one was refused, so
            // it paid nothing: count the earlier one and send this call with the next voucher.
            accepted();
            continue;
          }
          throw new Error(text);
        }
        accepted();
        if (callResult && typeof callResult === 'object' && 'ok' in callResult) {
          return callResult.ok;
        }
        return callResult;
      }
    };

    const handle: SessionHandle = {
      id: state.id,
      deposited: state.deposited,
      get consumed() {
        return consumed;
      },
      get remaining() {
        return state.deposited - consumed;
      },
      call: paidCall,
      callForContent: (method, callArgs) => paidCall(method, callArgs) as Promise<ContentDelivery>,
      close: () => closeSessionOn(actor, state.id),
      recoverEscrow: (amount) => recoverEscrowOn(actor, state.id, amount),
    };

    return handle;
  }

  /**
   * Close a session by its id, without its SessionHandle (after a restart, for example): settles what
   * was consumed and refunds the rest. The canister accepts it only from the session's payer.
   */
  async closeSession(sessionId: string, canisterId?: string): Promise<PaymentReceipt> {
    return closeSessionOn(
      this.config.actorFactory(canisterId ?? this.config.canisterId),
      sessionId,
    );
  }

  /** SessionHandle.recoverEscrow by session id, without the handle. */
  async recoverEscrow(sessionId: string, amount?: bigint, canisterId?: string): Promise<bigint> {
    return recoverEscrowOn(
      this.config.actorFactory(canisterId ?? this.config.canisterId),
      sessionId,
      amount,
    );
  }

  /**
   * Fetch content from a ContentDelivery response.
   * Handles all delivery methods: inline, httpUrl, canisterQuery, assetCanister.
   *
   * The canister writes the delivery, so it picks the URL, the query method and the chunk count.
   * Redirects, query methods outside `chunkMethods`, more than 10,000 chunks and content over
   * `maxBytes` are refused. The host in an httpUrl is checked only by your `validateUrl`: without
   * one, any http(s) address your machine can reach is fetched.
   */
  async fetchContent(
    delivery: ContentDelivery,
    options?: {
      canisterId?: string;
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      actorFactory?: (canisterId: string) => any;
      /** Called with the URL of an httpUrl or assetCanister delivery before it is fetched; throw to
       *  refuse it (a private or loopback host, for example). */
      validateUrl?: (url: string) => void | Promise<void>;
      /** Query methods a canisterQuery delivery may name. Default: ['getChunk']. */
      chunkMethods?: string[];
      /** The most content bytes to read. Default: 100 MiB. */
      maxBytes?: number;
    },
  ): Promise<Uint8Array> {
    const method = delivery.delivery;
    const maxBytes = options?.maxBytes ?? DEFAULT_MAX_CONTENT_BYTES;

    const fetchUrl = async (url: string, label: string): Promise<Uint8Array> => {
      await options?.validateUrl?.(url);
      // A redirect would lead past validateUrl. ('opaqueredirect' is what browsers answer.)
      const response = await fetch(url, { redirect: 'manual' });
      if (response.type === 'opaqueredirect' || (response.status >= 300 && response.status < 400)) {
        throw new Error(`Refusing to follow a redirect from ${url}`);
      }
      if (!response.ok) throw new Error(`${label} ${response.status}: ${response.statusText}`);
      return readCapped(response, maxBytes);
    };

    if ('inline' in method) {
      return method.inline;
    }

    if ('httpUrl' in method) {
      // M-4: Validate URL scheme before fetching
      const httpUrl = method.httpUrl;
      if (!/^https?:\/\//i.test(httpUrl)) {
        throw new Error(`Invalid httpUrl: must use http(s) scheme`);
      }
      return fetchUrl(httpUrl, 'HTTP');
    }

    if ('assetCanister' in method) {
      const { canisterId, path } = method.assetCanister;
      // M-4: Validate canisterId format (ICP principal) and path (no traversal)
      const cidStr = String(canisterId);
      if (!/^[a-z0-9-]+$/.test(cidStr)) {
        throw new Error(`Invalid canisterId format: ${cidStr}`);
      }
      if (typeof path !== 'string' || !path.startsWith('/') || path.includes('..')) {
        throw new Error(`Invalid asset path: must start with / and not contain ..`);
      }
      return fetchUrl(`https://${cidStr}.icp0.io${path}`, 'Asset canister');
    }

    if ('canisterQuery' in method) {
      const { method: queryMethod, chunkCount } = method.canisterQuery;
      const cid = options?.canisterId;
      if (!cid || !options?.actorFactory) {
        throw new Error('canisterId and actorFactory required for canisterQuery delivery');
      }
      const allowed = options.chunkMethods ?? ['getChunk'];
      if (!allowed.includes(queryMethod)) {
        throw new Error(
          `Refusing to call "${queryMethod}" for content chunks: allowed methods are ${allowed.join(', ')} (chunkMethods)`,
        );
      }
      if (chunkCount > MAX_CONTENT_CHUNKS) {
        throw new Error(`chunkCount ${chunkCount} exceeds the limit of ${MAX_CONTENT_CHUNKS}`);
      }
      const actor = options.actorFactory(cid);
      const chunks: Uint8Array[] = [];
      let totalLength = 0;
      for (let i = 0n; i < chunkCount; i++) {
        const raw = await actor[queryMethod](delivery.grant, Number(i));
        // H6: getChunk is declared `opt blob`, so agent-js decodes it as [] (None) |
        // [Uint8Array] (Some). Wrapping the opt array directly — new Uint8Array([bytes]) —
        // coerces the single element to NaN → a 1-byte [0] per chunk, silently returning
        // garbage for paid content. Unwrap the opt, then normalize the blob to bytes.
        const some = unwrapOpt(raw);
        if (some === undefined || some === null) {
          throw new Error(`Content chunk ${i} unavailable (grant expired or index out of range)`);
        }
        const chunk = toBytes(some);
        totalLength += chunk.length;
        if (totalLength > maxBytes) throw tooLarge(maxBytes);
        chunks.push(chunk);
      }
      return concatBytes(chunks, totalLength);
    }

    throw new Error('Unknown delivery method');
  }

  // ── EVM Remote Signing ──

  /**
   * Fetch from an x402-gated URL. The full flow:
   * 1. Client probes the URL → gets 402 with payment requirements
   * 2. Client checks them against `maxAmount`, `asset` and `payTo`
   * 3. Client calls canister signX402Payment → gets signed EIP-3009 header
   * 4. Client retries the URL with the signed X-Payment header, and sends the same header again
   *    after 5, 15 and 30 s (`resendAfterMs`) while there is no verdict on the payment
   *
   * An error after step 3 carries the signed payment as `payment`. Go on with
   * `resendX402(url, payment, init)`: calling this again would sign a second payment.
   *
   * The server writes the requirements, so a 402 is refused, with nothing signed, unless the caller
   * gave `maxAmount`. It pays only in the chain's USDC unless `asset` names another token.
   *
   * @param url - The x402-gated URL to fetch
   * @param options - Fetch init, the chain to pay on, and what it may pay (X402PaymentLimits)
   */
  async fetchX402(
    url: string,
    options?: { init?: RequestInit; chainId?: number } & X402PaymentLimits & X402ResendOptions,
  ): Promise<FetchX402Result> {
    const { init, chainId, ...limits } = options ?? {};
    const cid = chainId ?? this.tryExtractChainId();
    if (!cid) {
      return {
        status: 'error',
        error: new Ic402Error(
          'config_error',
          'EVM chain ID required: set config.network to "eip155:<chainId>" or pass chainId to fetchX402',
        ),
      };
    }
    const actor = this.config.actorFactory(this.config.canisterId);

    return fetchX402Url(
      url,
      cid,
      async (recipient, amount, tokenName, tokenVersion, asset) => {
        try {
          const result = await actor.signX402Payment(
            cid,
            asset,
            recipient,
            amount,
            tokenName,
            tokenVersion,
          );
          if ('err' in result) throw new Ic402Error('sign_failed', result.err);
          return result.ok;
        } catch (e) {
          if (e instanceof Ic402Error) throw e;
          throw new Ic402Error('sign_failed', e instanceof Error ? e.message : String(e), e);
        }
      },
      init,
      limits,
    );
  }

  /**
   * Register the canister as an agent on the ERC-8004 IdentityRegistry.
   * Full flow: get chain state → canister signs → client broadcasts → poll receipt.
   *
   * @param actorFactory - Factory to create canister actor
   * @param rpcUrl - Optional custom RPC URL for the target chain
   */
  async registerAgent(
    rpcUrl?: string,
    chainId?: number,
  ): Promise<{ tokenId: bigint | null; txHash: string }> {
    const cid = chainId ?? this.extractChainId();
    const actor = this.config.actorFactory(this.config.canisterId);
    const evmAddress: string = await actor.getEvmAddress();
    const rpc = rpcUrl ?? this.config.evmRpcUrl;

    const result = await registerAgentFlow(
      async (nonce, maxFee, priorityFee) => {
        const r = await actor.signAgentRegistration(nonce, maxFee, priorityFee);
        if ('err' in r) throw new Ic402Error('sign_failed', r.err);
        return r.ok;
      },
      evmAddress,
      cid,
      rpc,
    );

    if (result.tokenId != null) {
      try {
        await actor.setAgentId?.(result.tokenId);
      } catch {
        /* optional */
      }
    }

    return { tokenId: result.tokenId, txHash: result.txHash };
  }

  /**
   * Sign and broadcast an ERC-20 transfer.
   * Client fetches chain state, canister signs, client broadcasts.
   */
  async sendErc20Transfer(
    tokenAddress: string,
    recipient: string,
    amount: bigint,
    rpcUrl?: string,
  ): Promise<{ txHash: string }> {
    const chainId = this.extractChainId();
    const actor = this.config.actorFactory(this.config.canisterId);
    const evmAddress: string = await actor.getEvmAddress();
    const rpc = rpcUrl ?? this.config.evmRpcUrl;

    const client = createEvmClient(chainId, rpc);
    const [nonce, fees] = await Promise.all([getEvmNonce(client, evmAddress), getFeeData(client)]);

    const result = await actor.signErc20Transfer(
      chainId,
      tokenAddress,
      recipient,
      amount,
      nonce,
      fees.maxFeePerGas,
      fees.maxPriorityFeePerGas,
    );
    if ('err' in result) throw new Ic402Error('sign_failed', result.err);

    const txHash = await broadcastTx(client, result.ok.rawTx);
    return { txHash };
  }

  /**
   * Sign and broadcast a native ETH transfer.
   */
  async sendEthTransfer(
    recipient: string,
    amountWei: bigint,
    rpcUrl?: string,
  ): Promise<{ txHash: string }> {
    const chainId = this.extractChainId();
    const actor = this.config.actorFactory(this.config.canisterId);
    const evmAddress: string = await actor.getEvmAddress();
    const rpc = rpcUrl ?? this.config.evmRpcUrl;

    const client = createEvmClient(chainId, rpc);
    const [nonce, fees] = await Promise.all([getEvmNonce(client, evmAddress), getFeeData(client)]);

    const result = await actor.signEthTransfer(
      chainId,
      recipient,
      amountWei,
      21000,
      nonce,
      fees.maxFeePerGas,
      fees.maxPriorityFeePerGas,
    );
    if ('err' in result) throw new Ic402Error('sign_failed', result.err);

    const txHash = await broadcastTx(client, result.ok.rawTx);
    return { txHash };
  }

  /** Extract numeric chain ID from CAIP-2 network string, or null if not EVM. */
  private tryExtractChainId(): number | null {
    const match = this.config.network.match(/^eip155:(\d+)$/);
    return match ? parseInt(match[1]!, 10) : null;
  }

  /** Extract chain ID or throw. */
  private extractChainId(): number {
    const id = this.tryExtractChainId();
    if (id == null)
      throw new Ic402Error(
        'config_error',
        `Expected EVM network (eip155:*), got: ${this.config.network}`,
      );
    return id;
  }

  // ── Service Marketplace ──

  /**
   * List available services from the canister.
   */
  async listServices(): Promise<ServiceDefinition[]> {
    const actor = this.config.actorFactory(this.config.canisterId);
    return actor.listServices();
  }

  /**
   * Submit a paid service request. Handles x402 payment automatically.
   * Returns the job ID for polling, plus `paidAmount` (2.22.0) when this call paid: the payment
   * amount approved and sent (the ledger fee is approved on top).
   *
   * `options.maxAmount` (2.22.0): the most this request may pay (atomic units, excluding the
   * ledger fee). A #paymentRequired above it, or without it, is refused before anything is
   * approved; a free service does not need it. Pass 0n to submit only if the service is free.
   */
  async submitServiceRequest(
    serviceId: string,
    params: Uint8Array,
    options?: { maxAmount?: bigint },
  ): Promise<{ jobId: string; paidAmount?: bigint }> {
    const actor = this.config.actorFactory(this.config.canisterId);
    const result = await actor.submitServiceRequest(serviceId, Array.from(params), []);

    if (result && typeof result === 'object' && 'paymentRequired' in result) {
      if (!this.config.autoPayment) {
        throw notSentError(
          'config_error',
          'Payment required but autoPayment is disabled — set autoPayment: true (plus ledger + ledgerActorFactory for ICP), or handle the paymentRequired response and retry the call with a PaymentSignature yourself.',
        );
      }
      if (!this.config.ledger || !this.config.ledgerActorFactory) {
        throw notSentError('config_error', 'Auto-approval requires ledger and ledgerActorFactory');
      }

      requireIcpNetwork(this.config.network);
      const requirement = requirementToPay(
        result.paymentRequired,
        this.config.network,
        this.config.ledger,
      );
      const amount = requirement.amount;
      checkCeiling(amount, options?.maxAmount);

      // Approve exactly amount + fee (ICRC-2 transfer_from deducts the fee from the allowance)
      const ledgerActor = this.config.ledgerActorFactory(this.config.ledger);
      const approval = await this.approvalFor(ledgerActor, amount);
      const approveResult = await ledgerActor.icrc2_approve({
        spender: { owner: Principal.fromText(this.config.canisterId), subaccount: [] },
        amount: approval.amount,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: approval.expires_at,
      });
      if (approveResult && typeof approveResult === 'object' && 'Err' in approveResult) {
        throw notSentError(
          'sign_failed',
          `ICRC-2 approve failed: ${safeStringify(approveResult.Err)}`,
        );
      }

      const nonce = toByteArray(requirement.nonce ?? new Uint8Array(32));
      // Sender must be the caller's principal — derive from identity if available
      const sender = this.config.identity?.getPrincipal().toText() ?? '';
      const sig = {
        scheme: 'exact',
        network: this.config.network,
        signature: nonce,
        publicKey: [],
        sender,
        nonce,
        authorization: [],
        asset: [], // ICP rail — no EVM token; empty => canister uses the chain's first token
      };
      const retryResult = await actor.submitServiceRequest(serviceId, Array.from(params), [sig]);

      if (retryResult && typeof retryResult === 'object' && 'ok' in retryResult) {
        return { ...(retryResult.ok as { jobId: string }), paidAmount: amount };
      }
      if (retryResult && typeof retryResult === 'object' && 'error' in retryResult) {
        throw settleError(retryResult.error as string);
      }
      throw new Ic402Error('unknown', `Unexpected result: ${safeStringify(retryResult)}`);
    }

    // The unpaid request: no payment was attached, so nothing below can have moved funds.
    if (result && typeof result === 'object' && 'ok' in result) {
      return result.ok as { jobId: string };
    }
    if (result && typeof result === 'object' && 'error' in result) {
      throw settleError(result.error as string, true);
    }
    throw notSentError('unknown', `Unexpected result: ${safeStringify(result)}`);
  }

  /**
   * Poll for a job result until completed or max attempts reached.
   * Returns the full job record when done.
   */
  async pollJobResult(jobId: string, maxAttempts = 30, intervalMs = 2000): Promise<Job> {
    const actor = this.config.actorFactory(this.config.canisterId);

    for (let i = 0; i < maxAttempts; i++) {
      const job = await actor.getJob(jobId);
      // Candid opt returns [job] or []
      // unwrapOpt returns null for an empty opt (job not found) — the old inline form returned the
      // empty array `[]` (truthy), so the `if (!j)` not-found guard below never fired.
      const j: Job | null = unwrapOpt<Job>(job) ?? null;
      if (!j) throw new Ic402Error('unknown', `Job not found: ${jobId}`);

      const status = j.status;
      if ('Settled' in status || 'Verified' in status || 'Submitted' in status) {
        return j;
      }
      if ('Disputed' in status) {
        throw new Ic402Error('sign_failed', `Job disputed: ${jobId}`);
      }
      if ('Expired' in status || 'Refunded' in status) {
        throw new Ic402Error('not_confirmed', `Job expired or refunded: ${jobId}`);
      }

      if (i < maxAttempts - 1) {
        await new Promise((r) => setTimeout(r, intervalMs));
      }
    }
    throw new Ic402Error(
      'not_confirmed',
      `Job ${jobId} not completed within ${maxAttempts} attempts`,
    );
  }

  /**
   * Dispute a job result (for BuyerConfirm verification).
   */
  async disputeJob(jobId: string, reason: string): Promise<void> {
    const actor = this.config.actorFactory(this.config.canisterId);
    const result = await actor.disputeJob(jobId, reason);
    if (result && typeof result === 'object' && 'err' in result) {
      throw new Ic402Error('unknown', result.err as string);
    }
  }

  /**
   * Confirm a job paid on an EVM chain, with its buyer's signature over
   * `buyerActionTypedData({ action: 'confirm', … })`. The caller only relays it.
   */
  async confirmJobEvm(jobId: string, signature: Uint8Array | string): Promise<void> {
    const actor = this.config.actorFactory(this.config.canisterId);
    const result = await actor.confirmJobEvm(jobId, signatureBytes(signature));
    if ('err' in result) throw new Ic402Error('unknown', result.err as string);
  }

  /** As confirmJobEvm, for `action: 'dispute'`. */
  async disputeJobEvm(
    jobId: string,
    reason: string,
    signature: Uint8Array | string,
  ): Promise<void> {
    const actor = this.config.actorFactory(this.config.canisterId);
    const result = await actor.disputeJobEvm(jobId, signatureBytes(signature), reason);
    if ('err' in result) throw new Ic402Error('unknown', result.err as string);
  }

  /** The result of a job paid on an EVM chain (`action: 'read'`), or null while there is none. */
  async getJobResultEvm(jobId: string, signature: Uint8Array | string): Promise<Uint8Array | null> {
    const actor = this.config.actorFactory(this.config.canisterId);
    const result = await actor.getJobResultEvm(jobId, signatureBytes(signature));
    if ('err' in result) throw new Ic402Error('unknown', result.err as string);
    return unwrapOpt<Uint8Array>(result.ok) ?? null;
  }

  /**
   * Discover agents via ERC-8004 registries.
   *
   * Stub: returns empty array. ERC-8004 IdentityRegistry and ReputationRegistry
   * contracts are deployed but registries are sparse — no real agent data to
   * query yet. When registries are populated, this will use viem to query
   * on-chain agent cards filtered by chain, skills, and reputation.
   */
  async discoverAgents(_query: {
    chain: string;
    skills?: string[];
    x402Support?: boolean;
    minReputation?: number;
  }): Promise<Array<{ agentId: number; name: string; endpoint: string; reputation: number }>> {
    return [];
  }
}
