import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { inspect } from 'node:util';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { keccak256 } from 'viem';
import { Ic402Client } from '../src/client.js';
import {
  findPaymentOption,
  applyVerbatimAccepted,
  Ic402Error,
  probeX402,
  isSettlementPendingBody,
  isSettlementRetryBody,
  settlementError402,
  fetchX402,
  resendX402,
  sendX402Payment,
  createEvmClient,
  broadcastTransaction,
  X402_USDC_BY_CHAIN,
  type X402PaymentLimits,
} from '../src/evm.js';
import type { SignedAuthorization } from '../src/types.js';

// The default RPC per chain is a third-party endpoint compiled into the published client, and no
// test or CI job contacts one. Two of them (Ethereum mainnet and Sepolia) were dead for months
// before anyone noticed. This pins the table without touching the network, so a change to it is
// deliberate; RELEASING.md has the probe that checks the endpoints still answer.
describe('default RPC per chain', () => {
  const DEFAULTS: Record<number, string> = {
    1: 'https://ethereum-rpc.publicnode.com',
    11155111: 'https://ethereum-sepolia-rpc.publicnode.com',
    8453: 'https://mainnet.base.org',
    84532: 'https://sepolia.base.org',
    43114: 'https://api.avax.network/ext/bc/C/rpc',
    43113: 'https://api.avax-test.network/ext/bc/C/rpc',
    10: 'https://mainnet.optimism.io',
    11155420: 'https://sepolia.optimism.io',
    42161: 'https://arb1.arbitrum.io/rpc',
    421614: 'https://sepolia-rollup.arbitrum.io/rpc',
  };

  for (const [id, url] of Object.entries(DEFAULTS)) {
    it(`chain ${id} defaults to ${url}`, () => {
      const client = createEvmClient(Number(id));
      expect(client.chain?.rpcUrls.default.http).toEqual([url]);
      expect(client.transport.url).toBe(url);
    });
  }

  it("a caller's rpcUrl replaces the default", () => {
    const client = createEvmClient(1, 'https://rpc.example.test');
    expect(client.chain?.rpcUrls.default.http).toEqual(['https://rpc.example.test']);
    expect(client.transport.url).toBe('https://rpc.example.test');
  });

  it('a chain with no default and no rpcUrl is a config_error', () => {
    expect(() => createEvmClient(999_999)).toThrowError(/No default RPC for chain 999999/);
  });
});

describe('probeX402 redirect re-validation (S2)', () => {
  let originalFetch: typeof globalThis.fetch;
  beforeEach(() => {
    originalFetch = globalThis.fetch;
  });
  afterEach(() => {
    globalThis.fetch = originalFetch;
  });

  it('BLOCKS a redirect to a private host (validateRedirect throws) and never fetches it', async () => {
    const seen: string[] = [];
    globalThis.fetch = vi.fn(async (u: string | URL | Request) => {
      seen.push(String(u));
      return new Response(null, {
        status: 302,
        headers: { location: 'https://169.254.169.254/latest/' },
      });
    }) as unknown as typeof globalThis.fetch;

    const block = (u: string) => {
      if (u.includes('169.254')) throw new Error('blocked: cloud metadata');
    };
    const res = await probeX402('https://safe.example/x', 8453, undefined, {
      validateRedirect: block,
    });

    expect(res.status).toBe('error');
    // The validated origin was fetched once; the redirect target never was.
    expect(seen).toEqual(['https://safe.example/x']);
  });

  it('follows a re-validated redirect to the final 402 and returns the payment option', async () => {
    const paymentBody = JSON.stringify({
      accepts: [{ network: 'eip155:8453', payTo: '0xRecipient', amount: '100', asset: '0xUSDC' }],
    });
    let call = 0;
    globalThis.fetch = vi.fn(async () => {
      call++;
      if (call === 1)
        return new Response(null, {
          status: 301,
          headers: { location: 'https://safe.example/final' },
        });
      return new Response(paymentBody, { status: 402 });
    }) as unknown as typeof globalThis.fetch;

    const res = await probeX402('https://safe.example/start', 8453, undefined, {
      validateRedirect: () => {}, // allow
    });
    expect(res.status).toBe('payment_required');
    expect(call).toBe(2);
  });
});

describe('findPaymentOption', () => {
  it('finds option by CAIP-2 network', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'eip155:84532',
          payTo: '0xRecipient',
          amount: '1000',
          asset: '0xUSDC',
        },
      ],
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    expect(option!.recipient).toBe('0xRecipient');
    expect(option!.amount).toBe(1000n);
    expect(option!.network).toBe('eip155:84532');
    expect(option!.asset).toBe('0xUSDC');
  });

  it('finds option by chain alias', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'base-sepolia',
          payTo: '0xRecipient',
          amount: '500',
          asset: '0xUSDC',
        },
      ],
    });

    // chainId 84532 has alias "base-sepolia"
    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    expect(option!.recipient).toBe('0xRecipient');
    expect(option!.amount).toBe(500n);
    expect(option!.network).toBe('eip155:84532');
  });

  it('picks cheapest option', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'eip155:84532',
          payTo: '0xExpensive',
          amount: '1000',
          asset: '0xUSDC',
        },
        {
          network: 'eip155:84532',
          payTo: '0xCheap',
          amount: '50',
          asset: '0xUSDC',
        },
        {
          network: 'eip155:84532',
          payTo: '0xMedium',
          amount: '500',
          asset: '0xUSDC',
        },
      ],
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    expect(option!.recipient).toBe('0xCheap');
    expect(option!.amount).toBe(50n);
  });

  it('returns null for unmatched chain', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'eip155:8453',
          payTo: '0xRecipient',
          amount: '100',
          asset: '0xUSDC',
        },
      ],
    });

    // chainId 1 (ethereum) does not match eip155:8453 (base)
    const option = findPaymentOption(body, 1);
    expect(option).toBeNull();
  });

  it('parses GoldRush-style 402 response', () => {
    // GoldRush uses the x402 field with accepts array
    const body = JSON.stringify({
      x402: {
        accepts: [
          {
            network: 'eip155:84532',
            payTo: '0xGoldRushRecipient',
            amount: '2000',
            asset: '0xUSDCBase',
            extra: {
              name: 'USD Coin',
              version: '2',
            },
          },
        ],
      },
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    expect(option!.recipient).toBe('0xGoldRushRecipient');
    expect(option!.amount).toBe(2000n);
    expect(option!.tokenName).toBe('USD Coin');
    expect(option!.tokenVersion).toBe('2');
    expect(option!.asset).toBe('0xUSDCBase');
  });

  it('handles maxAmountRequired field', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'eip155:84532',
          payTo: '0xRecipient',
          maxAmountRequired: '3000',
          asset: '0xUSDC',
        },
      ],
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    expect(option!.amount).toBe(3000n);
  });

  it('prefers maxAmountRequired over amount', () => {
    // When both fields are present, maxAmountRequired takes priority
    const body = JSON.stringify({
      accepts: [
        {
          network: 'eip155:84532',
          payTo: '0xRecipient',
          amount: '100',
          maxAmountRequired: '200',
          asset: '0xUSDC',
        },
      ],
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    // maxAmountRequired is checked first in the code
    expect(option!.amount).toBe(200n);
  });

  it('provides default tokenName and tokenVersion', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'eip155:84532',
          payTo: '0xRecipient',
          amount: '100',
          asset: '0xUSDC',
        },
      ],
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    expect(option!.tokenName).toBe('USD Coin');
    expect(option!.tokenVersion).toBe('2');
  });

  it('uses extra field for tokenName and tokenVersion', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'eip155:84532',
          payTo: '0xRecipient',
          amount: '100',
          asset: '0xToken',
          extra: { name: 'Dai Stablecoin', version: '1' },
        },
      ],
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    expect(option!.tokenName).toBe('Dai Stablecoin');
    expect(option!.tokenVersion).toBe('1');
  });

  it('handles flat object without accepts array', () => {
    // When the body is a single payment object, not wrapped in accepts
    const body = JSON.stringify({
      network: 'eip155:84532',
      payTo: '0xDirect',
      amount: '777',
      asset: '0xUSDC',
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    expect(option!.recipient).toBe('0xDirect');
    expect(option!.amount).toBe(777n);
  });

  it('skips entries with zero or missing amount', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'eip155:84532',
          payTo: '0xZero',
          amount: '0',
          asset: '0xUSDC',
        },
        {
          network: 'eip155:84532',
          payTo: '0xValid',
          amount: '100',
          asset: '0xUSDC',
        },
      ],
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    expect(option!.recipient).toBe('0xValid');
    expect(option!.amount).toBe(100n);
  });

  it('skips entries with missing payTo', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'eip155:84532',
          amount: '100',
          asset: '0xUSDC',
          // no payTo
        },
        {
          network: 'eip155:84532',
          payTo: '0xHasPayTo',
          amount: '200',
          asset: '0xUSDC',
        },
      ],
    });

    const option = findPaymentOption(body, 84532);
    expect(option).not.toBeNull();
    // First entry has empty payTo after String() conversion, so it's skipped
    // findPaymentOption checks if (!payTo) continue
    expect(option!.amount).toBe(200n);
  });

  it('matches ethereum alias for chainId 1', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'ethereum',
          payTo: '0xEthRecipient',
          amount: '1500',
          asset: '0xUSDC',
        },
      ],
    });

    const option = findPaymentOption(body, 1);
    expect(option).not.toBeNull();
    expect(option!.recipient).toBe('0xEthRecipient');
    expect(option!.network).toBe('eip155:1');
  });

  it('matches base alias for chainId 8453', () => {
    const body = JSON.stringify({
      accepts: [
        {
          network: 'base',
          payTo: '0xBaseRecipient',
          amount: '300',
          asset: '0xUSDC',
        },
      ],
    });

    const option = findPaymentOption(body, 8453);
    expect(option).not.toBeNull();
    expect(option!.recipient).toBe('0xBaseRecipient');
  });

  it('returns null for invalid JSON body', () => {
    // Text fallback parsing should not find a match for a chain that's not in the text
    const option = findPaymentOption('not valid json at all', 84532);
    expect(option).toBeNull();
  });
});

describe('Ic402Error', () => {
  it('transient errors are retryable', () => {
    const err = new Ic402Error('transient', 'timeout');
    expect(err.retryable).toBe(true);
    expect(err.kind).toBe('transient');
    expect(err.message).toBe('timeout');
    expect(err.name).toBe('Ic402Error');
  });

  it('nonce errors are retryable', () => {
    const err = new Ic402Error('nonce_error', 'nonce too low');
    expect(err.retryable).toBe(true);
    expect(err.kind).toBe('nonce_error');
  });

  it('settlement errors are not retryable', () => {
    const err = new Ic402Error('settlement_failed', 'rejected');
    expect(err.retryable).toBe(false);
    expect(err.kind).toBe('settlement_failed');
  });

  it('sign_failed errors are not retryable', () => {
    const err = new Ic402Error('sign_failed', 'policy violation');
    expect(err.retryable).toBe(false);
  });

  it('config_error errors are not retryable', () => {
    const err = new Ic402Error('config_error', 'missing canisterId');
    expect(err.retryable).toBe(false);
  });

  it('broadcast_failed errors are not retryable', () => {
    const err = new Ic402Error('broadcast_failed', 'rejected by RPC');
    expect(err.retryable).toBe(false);
  });

  it('insufficient_funds errors are not retryable', () => {
    const err = new Ic402Error('insufficient_funds', 'not enough ETH');
    expect(err.retryable).toBe(false);
  });

  it('fundsMoved defaults to false and is set by the 4th arg (Option C)', () => {
    expect(new Ic402Error('sign_failed', 'job create failed').fundsMoved).toBe(false);
    expect(new Ic402Error('sign_failed', 'settled', undefined, true).fundsMoved).toBe(true);
  });

  it('no_match errors are not retryable', () => {
    const err = new Ic402Error('no_match', 'no option');
    expect(err.retryable).toBe(false);
  });

  it('http_error errors are not retryable', () => {
    const err = new Ic402Error('http_error', 'HTTP 500');
    expect(err.retryable).toBe(false);
  });

  it('unknown errors are not retryable', () => {
    const err = new Ic402Error('unknown', 'something went wrong');
    expect(err.retryable).toBe(false);
  });

  it('preserves detail', () => {
    const cause = new TypeError('original error');
    const err = new Ic402Error('transient', 'wrapped', cause);
    expect(err.detail).toBe(cause);
  });

  it('is instanceof Error', () => {
    const err = new Ic402Error('transient', 'test');
    expect(err).toBeInstanceOf(Error);
    expect(err).toBeInstanceOf(Ic402Error);
  });
});

describe('SignedTypedData type', () => {
  it('has expected fields', () => {
    // Verify the type shape matches what signTypedData returns
    const mock = {
      signature: '0x' + 'ab'.repeat(65),
      signer: '0x' + '12'.repeat(20),
      digest: '0x' + 'cd'.repeat(32),
      v: 28,
      r: '0x' + 'ef'.repeat(32),
      s: '0x' + '01'.repeat(32),
    };
    expect(mock.signature).toHaveLength(132);
    expect(mock.signer).toHaveLength(42);
    expect(mock.digest).toHaveLength(66);
    expect(mock.v).toBeGreaterThanOrEqual(27);
    expect(mock.r).toHaveLength(66);
    expect(mock.s).toHaveLength(66);
  });
});

describe('applyVerbatimAccepted (echo advertised requirement as v2 `accepted`)', () => {
  it('findPaymentOption captures the advertised requirement verbatim', () => {
    const req = {
      scheme: 'exact',
      network: 'eip155:84532',
      payTo: '0xRecipient',
      amount: '1000',
      asset: '0xUSDC',
      maxTimeoutSeconds: 120,
      extra: { name: 'USDC', version: '2', assetTransferMethod: 'eip3009' },
    };
    const option = findPaymentOption(JSON.stringify({ accepts: [req] }), 84532);
    expect(option!.rawRequirement).toBeDefined();
    expect(JSON.parse(option!.rawRequirement!)).toMatchObject({
      amount: '1000',
      maxTimeoutSeconds: 120,
    });
  });

  it('rewrites `accepted` verbatim and leaves the signed authorization untouched', () => {
    const header = btoa(
      JSON.stringify({
        x402Version: 2,
        accepted: { scheme: 'exact', amount: '1000', maxTimeoutSeconds: 300 }, // reconstructed
        payload: { signature: '0xsig', authorization: { from: '0xA', to: '0xB', value: '1000' } },
      }),
    );
    const raw = JSON.stringify({
      scheme: 'exact',
      amount: '1000',
      maxTimeoutSeconds: 120,
      extra: { name: 'USDC', version: '2' },
    });
    const decoded = JSON.parse(atob(applyVerbatimAccepted(header, raw)));
    expect(decoded.accepted.maxTimeoutSeconds).toBe(120); // verbatim, not the reconstructed 300
    expect(decoded.accepted.extra.name).toBe('USDC');
    expect(decoded.payload.authorization.value).toBe('1000'); // authorization untouched
  });

  it('returns the header unchanged when there is no raw requirement', () => {
    const header = btoa(JSON.stringify({ x402Version: 2, payload: {} }));
    expect(applyVerbatimAccepted(header, undefined)).toBe(header);
  });
});

describe('settlement_pending 402 (2.20.0)', () => {
  const pending = JSON.stringify({
    success: false,
    errorReason: 'settlement_pending',
    network: 'icp:1',
  });
  const failed = JSON.stringify({ success: false, errorReason: 'invalid_transaction_state' });

  it('recognises only a SettlementResponse whose errorReason is settlement_pending', () => {
    expect(isSettlementPendingBody(pending)).toBe(true);
    expect(isSettlementPendingBody(failed)).toBe(false);
    expect(isSettlementPendingBody('not json')).toBe(false);
    expect(isSettlementPendingBody('null')).toBe(false);
    expect(isSettlementPendingBody('"settlement_pending"')).toBe(false);
  });

  it('a pending 402 becomes an error with fundsMoved; any other 402 does not', () => {
    const e = settlementError402(pending);
    expect(e).toBeInstanceOf(Ic402Error);
    expect(e.kind).toBe('settlement_failed');
    expect(e.fundsMoved).toBe(true);
    expect(e.retryable).toBe(false);
    expect(settlementError402(failed).fundsMoved).toBe(false);
  });

  // Fails on: settlementError402 mapping errorReason settlement_retry to a transient error.
  it('a settlement_retry 402 is not retryable, and says how long the signed payment stands', () => {
    const retry = JSON.stringify({
      success: false,
      errorReason: 'settlement_retry',
      transaction: '',
    });
    expect(isSettlementRetryBody(retry)).toBe(true);
    expect(isSettlementRetryBody(failed)).toBe(false);
    expect(isSettlementRetryBody(pending)).toBe(false);
    const e = settlementError402(retry);
    expect(e.kind).toBe('settlement_failed');
    expect(e.retryable).toBe(false);
    expect(e.fundsMoved).toBe(false);
    expect(e.message).toContain('settlement_retry');
    expect(e.message).toContain('until it expires');
    expect(settlementError402(retry, 1_766_000_000n).message).toContain(
      'until unix time 1766000000',
    );
    expect(settlementError402(failed).retryable).toBe(false);
  });

  // Fails on: the server's answer or the deadline left only in the prose of the message.
  it('carries the whole body and the deadline in detail', () => {
    const long = JSON.stringify({ note: 'x'.repeat(300), errorReason: 'settlement_pending' });
    const e = settlementError402(long, 1_766_000_000n);
    expect(e.detail).toEqual({ body: long, validBefore: 1_766_000_000n });
    expect(isSettlementPendingBody((e.detail as { body: string }).body)).toBe(true);
  });
});

// 2.22.0: once the paid request has gone out with the signed header, a failure gives no verdict on
// the payment — the server may have settled it. Possibly paid: fundsMoved, never retryable (a retry
// would sign a second authorization).
describe('fetchX402 (function form): failures after the paid request is sent', () => {
  let originalFetch: typeof globalThis.fetch;
  beforeEach(() => {
    originalFetch = globalThis.fetch;
  });
  afterEach(() => {
    globalThis.fetch = originalFetch;
  });
  const challenge = JSON.stringify({
    accepts: [
      {
        network: 'eip155:84532',
        payTo: '0xRecipient',
        amount: '100',
        asset: X402_USDC_BY_CHAIN[84532],
      },
    ],
  });
  const sign = async () => ({
    header: 'signed-header',
    paidAmount: 100n,
    authorization: {
      from: '0xa',
      to: '0xb',
      value: 100n,
      validAfter: 0n,
      validBefore: 1n,
      nonce: '0x',
      signature: '0x',
    },
  });
  const paidAnswer = async (answer: () => Promise<Response>) => {
    let n = 0;
    globalThis.fetch = vi
      .fn()
      .mockImplementation(async () =>
        ++n === 1 ? new Response(challenge, { status: 402 }) : answer(),
      );
    const limits = { maxAmount: 100n, resendAfterMs: [] };
    return fetchX402('https://example.com/paid', 84532, sign, undefined, limits);
  };

  // Fails on: the paid-request catch classifying the error as a (retryable) network error, the
  // body-read failure escaping, or a non-402 status after paying carrying no fundsMoved.
  it('a network error, an unreadable body or a non-402 status is possibly paid', async () => {
    const broken = new ReadableStream({
      start(c) {
        c.error(new Error('connection reset'));
      },
    });
    for (const answer of [
      async () => {
        throw new Error('fetch failed: ETIMEDOUT');
      },
      async () => new Response(broken, { status: 200 }),
      async () => new Response('upstream error', { status: 500 }),
    ]) {
      const r = await paidAnswer(answer);
      expect(r.status).toBe('error');
      if (r.status === 'error') {
        expect(r.error.fundsMoved).toBe(true);
        expect(r.error.retryable).toBe(false);
      }
    }
  });
});

// The 402 is written by the server: its amount, token and recipient are signed only within what the
// caller allowed, and the check runs on the option the signer is handed.
describe('fetchX402 signs only within the caller limits', () => {
  const USDC = X402_USDC_BY_CHAIN[8453]!;
  const OTHER_TOKEN = '0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42';
  const PAYEE = '0x1111111111111111111111111111111111111111';
  const offer = (over: Record<string, unknown> = {}) => ({
    scheme: 'exact',
    network: 'eip155:8453',
    amount: '10000',
    payTo: PAYEE,
    asset: USDC,
    extra: { name: 'USD Coin', version: '2' },
    ...over,
  });
  const answer402 = (...accepts: unknown[]) =>
    new Response(JSON.stringify({ x402Version: 2, accepts }), { status: 402 });

  /** Serve `probe` to the first request and `paid` to later ones; report what was signed and sent. */
  const pay = async (
    probe: () => Response,
    limits?: X402PaymentLimits,
    { chainId = 8453, paid = () => new Response('content', { status: 200 }) } = {},
  ) => {
    let requests = 0;
    vi.stubGlobal('fetch', async () => (++requests === 1 ? probe() : paid()));
    const sign = vi.fn(async (_to: string, amount: bigint, ..._rest: string[]) => ({
      header: btoa('{}'),
      paidAmount: amount,
      authorization: {
        from: '0xa',
        to: '0xb',
        value: amount,
        validAfter: 0n,
        validBefore: 1_766_000_000n,
        nonce: '0x',
        signature: '0x',
      },
    }));
    const result = await fetchX402('https://api.example/x', chainId, sign, undefined, {
      resendAfterMs: [],
      ...limits,
    });
    return { result, sign, requests: () => requests };
  };
  const expectRefused = ({ result, sign, requests }: Awaited<ReturnType<typeof pay>>) => {
    expect(sign).not.toHaveBeenCalled();
    expect(requests()).toBe(1); // the probe only
    if (result.status !== 'error') throw new Error(`expected a refusal, got ${result.status}`);
    expect(result.error.paymentNotSent).toBe(true);
    expect(result.error.fundsMoved).toBe(false);
    expect(result.error.retryable).toBe(false);
    return result.error;
  };
  afterEach(() => vi.unstubAllGlobals());

  // Fails on: the maxAmount check dropped, or a missing ceiling treated as "no limit".
  it('refuses a 402 when no maxAmount was given, naming the price and the option', async () => {
    const e = expectRefused(await pay(() => answer402(offer())));
    expect(e.kind).toBe('config_error');
    expect(e.message).toContain('10000');
    expect(e.message).toContain('maxAmount');
    expect(e.message).toContain('Nothing was signed or paid');
  });

  // Fails on: a ceiling checked with `=== undefined` only (10000n > NaN is false, so it would pay).
  it('refuses a ceiling that is not a bigint', async () => {
    const limits = { maxAmount: Number('not a number') } as unknown as X402PaymentLimits;
    expectRefused(await pay(() => answer402(offer()), limits));
  });

  // Fails on: the amount check dropped, or compared with >=.
  it('refuses an amount above maxAmount and pays one equal to it', async () => {
    const e = expectRefused(await pay(() => answer402(offer()), { maxAmount: 9_999n }));
    expect(e.message).toContain('above maxAmount 9999');
    const { result, sign } = await pay(() => answer402(offer()), { maxAmount: 10_000n });
    expect(result.status).toBe('ok');
    expect(sign.mock.calls[0]).toEqual([PAYEE, 10_000n, 'USD Coin', '2', USDC, 'eip155:8453']);
  });

  // Fails on: the limits checked against an earlier probe instead of the option being signed.
  it('holds the terms it signs to the ceiling, not the ones an earlier probe saw', async () => {
    vi.stubGlobal('fetch', async () => answer402(offer()));
    const seen = await probeX402('https://api.example/x', 8453);
    expect(seen.status === 'payment_required' && seen.paymentOption.amount).toBe(10_000n);
    expectRefused(
      await pay(() => answer402(offer({ amount: '5000000000', payTo: '0x' + 'aa'.repeat(20) })), {
        maxAmount: 10_000n,
      }),
    );
  });

  // Fails on: the asset default dropped (any token the server names would be signed).
  it('refuses any token but the USDC of the chain, unless the caller names it', async () => {
    const other = () => answer402(offer({ asset: OTHER_TOKEN }));
    expectRefused(await pay(other, { maxAmount: 10_000n }));
    expectRefused(await pay(() => answer402(offer({ asset: undefined })), { maxAmount: 10_000n }));
    const named = await pay(other, { maxAmount: 10_000n, asset: OTHER_TOKEN.toLowerCase() });
    expect(named.result.status).toBe('ok');
    expect(named.sign.mock.calls[0]![4]).toBe(OTHER_TOKEN);
    // Naming a token replaces the default: USDC is then refused too.
    expectRefused(await pay(() => answer402(offer()), { maxAmount: 10_000n, asset: OTHER_TOKEN }));
  });

  // Fails on: the probe picking the cheapest option in any token (an honest server that also takes
  // a cheaper one would be refused).
  it('picks the USDC option when the server also takes another token', async () => {
    const both = () => answer402(offer({ asset: OTHER_TOKEN, amount: '9000' }), offer());
    const { result, sign } = await pay(both, { maxAmount: 10_000n });
    expect(result.status).toBe('ok');
    expect(sign.mock.calls[0]!.slice(1, 5)).toEqual([10_000n, 'USD Coin', '2', USDC]);
    // The same from a 402 that is not valid JSON, which the text parser reads.
    const body = `x402: ${await both().text()}`;
    const parsed = await pay(() => new Response(body, { status: 402 }), { maxAmount: 10_000n });
    expect(parsed.result.status).toBe('ok');
    expect(parsed.sign.mock.calls[0]![4]).toBe(USDC);
  });

  // Fails on: the signer's own Ic402Error wrapped in a new one, which loses its kind and flags.
  it('returns an Ic402Error from the signer as it is', async () => {
    vi.stubGlobal('fetch', async () => answer402(offer()));
    const refusal = new Ic402Error('config_error', 'no key', undefined, false, true);
    const sign = async () => {
      throw refusal;
    };
    const url = 'https://api.example/x';
    const r = await fetchX402(url, 8453, sign, undefined, { maxAmount: 10_000n });
    expect(r.status === 'error' && r.error).toBe(refusal);
  });

  // Fails on: a chain missing from the table accepting whatever token the server names.
  it('needs the token named on a chain with no known USDC', async () => {
    const polygon = () => answer402(offer({ network: 'eip155:137', asset: OTHER_TOKEN }));
    const e = expectRefused(await pay(polygon, { maxAmount: 10_000n }, { chainId: 137 }));
    expect(e.kind).toBe('config_error');
    expect(e.message).toContain('asset');
    const named = { maxAmount: 10_000n, asset: OTHER_TOKEN };
    expect((await pay(polygon, named, { chainId: 137 })).result.status).toBe('ok');
  });

  // Fails on: the payTo check dropped, or compared case-sensitively.
  it('pays only the expected payTo when one is given', async () => {
    const limits = { maxAmount: 10_000n, payTo: '0x' + 'AB'.repeat(20) };
    expectRefused(await pay(() => answer402(offer()), limits));
    const same = await pay(() => answer402(offer({ payTo: '0x' + 'ab'.repeat(20) })), limits);
    expect(same.result.status).toBe('ok');
  });

  it('fetches a free URL with no limits', async () => {
    const { result, sign } = await pay(() => new Response('free', { status: 200 }));
    expect(result.status).toBe('free');
    expect(sign).not.toHaveBeenCalled();
  });

  // Fails on: settlementError402 mapping settlement_retry to a retryable error (this loop then
  // signs one authorization per round, each redeemable on its own).
  it('a caller that retries while retryable signs once, whatever the server answers', async () => {
    const rounds = 5;
    for (const reason of ['settlement_retry', 'settlement_pending', 'timeout, rate limit']) {
      let signed = 0;
      for (let i = 0; i < rounds; i++) {
        const { result, sign } = await pay(
          () => answer402(offer()),
          { maxAmount: 10_000n },
          { paid: () => new Response(JSON.stringify({ errorReason: reason }), { status: 402 }) },
        );
        signed += sign.mock.calls.length;
        if (result.status !== 'error') throw new Error('expected an error');
        expect(result.error.paymentNotSent).toBe(false);
        expect(result.error.message).toContain('until unix time 1766000000');
        if (!result.error.retryable) break;
      }
      expect(signed).toBe(1);
    }
  });
});

// The answer to a payment can be lost while the payment goes through: the public HTTP gateway waits 60 s
// for a canister, and an EVM settle can take longer. The same signed payment is then sent again.
describe('a payment without a verdict is sent again', () => {
  type Answer = 'drop' | { status: number; body?: unknown };
  const pending = { status: 402, body: { errorReason: 'settlement_pending' } };
  const retry = { status: 402, body: { errorReason: 'settlement_retry' } };
  const refused = { status: 402, body: { errorReason: 'invalid_transaction_state' } };
  const content = { status: 200, body: 'content' };
  const init = { method: 'POST', body: 'question', headers: { 'x-mine': '1' } };
  let server: Server | undefined;
  afterEach(async () => {
    vi.useRealTimers();
    server?.closeAllConnections();
    await new Promise((r) => (server ? server.close(r) : r(undefined)));
    server = undefined;
  });

  /** A seller on loopback: a request with no payment gets the challenge, each paid one the next answer. */
  const buy = async (answers: Answer[], resendAfterMs = [1, 1, 1]) => {
    const requests: Array<{ payment?: string; signature?: string; rest: unknown[] }> = [];
    server = createServer((req, res) => {
      let body = '';
      req.on('data', (d) => (body += d));
      req.on('end', () => {
        const header = (name: string) => req.headers[name] as string | undefined;
        const payment = header('x-payment');
        const rest = [req.method, req.url, header('x-mine'), body];
        requests.push({ payment, signature: header('payment-signature'), rest });
        const answer = payment ? answers.shift()! : { status: 402, body: challenge };
        if (answer === 'drop') return void req.socket.destroy();
        res.statusCode = answer.status;
        const text = answer.body ?? '';
        res.end(typeof text === 'string' ? text : JSON.stringify(text));
      });
    });
    const challenge = {
      accepts: [
        {
          network: 'eip155:8453',
          payTo: '0x' + '11'.repeat(20),
          amount: '100',
          asset: X402_USDC_BY_CHAIN[8453],
          extra: { ic402Nonce: 'ab12' },
        },
      ],
    };
    await new Promise<void>((r) => server!.listen(0, '127.0.0.1', r));
    const url = `http://127.0.0.1:${(server.address() as AddressInfo).port}/item?id=1`;
    const sign = vi.fn(async () => ({
      header: btoa(JSON.stringify({ n: sign.mock.calls.length })),
      paidAmount: 100n,
      authorization: { validBefore: 1_766_000_000n } as SignedAuthorization['authorization'],
    }));
    const limits = { maxAmount: 100n, resendAfterMs };
    const result = await fetchX402(url, 8453, sign, init, limits);
    return { url, sign, result, paid: () => requests.filter((r) => r.payment), requests };
  };
  const failure = (result: Awaited<ReturnType<typeof fetchX402>>) => {
    if (result.status !== 'error') throw new Error(`expected an error, got ${result.status}`);
    expect(result.error.retryable).toBe(false);
    expect(result.error.paymentNotSent).toBe(false);
    return result;
  };

  // Fails on: any of these answers taken as the end, a second signature, or another request than the
  // one that was paid for (its method, body, headers and payment, byte for byte).
  it('with the same header, until the content comes', async () => {
    const cases: Answer[][] = [
      [{ status: 503 }, content],
      [{ status: 502 }, { status: 504 }, content],
      ['drop', content],
      [pending, content],
      [retry, pending, 'drop', content],
    ];
    for (const answers of cases) {
      const sends = answers.length;
      const { result, sign, paid } = await buy(answers);
      expect(result).toEqual({ status: 'ok', code: 200, body: 'content', paidAmount: 100n });
      expect(sign).toHaveBeenCalledOnce();
      expect(paid()).toHaveLength(sends);
      for (const request of paid()) {
        expect(request).toEqual(paid()[0]);
        expect(request.signature).toBe(request.payment);
        expect(request.rest).toEqual(['POST', '/item?id=1', '1', 'question']);
      }
      // What an ic402 canister knows a repeat by.
      expect(JSON.parse(atob(paid()[0]!.payment!)).ic402Nonce).toBe('ab12');
      server!.close();
    }
  });

  // Fails on: sending for ever, or an error that leaves the caller nothing to go on with but a new
  // payment.
  it('then hands the payment to the caller, who can send it again without a signature', async () => {
    const lost: Answer[] = [{ status: 503 }, pending, 'drop', { status: 503 }];
    const { url, result, sign, paid } = await buy([...lost, { status: 503 }, content]);
    const { error, payment } = failure(result);
    expect(paid()).toHaveLength(4);
    expect(error.fundsMoved).toBe(true);
    expect(payment).toEqual({
      header: paid()[0]!.payment,
      paidAmount: 100n,
      validBefore: 1_766_000_000n,
      possiblyPaid: true,
    });
    // The header is a means of payment: not in the error, which callers log.
    expect(inspect(error, { depth: null })).toContain('503');
    expect(inspect(error, { depth: null })).not.toContain(payment!.header);

    const again = await resendX402(url, payment!, init, { resendAfterMs: [1] });
    expect(again).toMatchObject({ status: 'ok', body: 'content', paidAmount: 100n });
    expect(sign).toHaveBeenCalledOnce();
    expect(paid()).toHaveLength(6);
    expect(new Set(paid().map((r) => JSON.stringify(r))).size).toBe(1);
  });

  // Fails on: fundsMoved taken from the last answer only. A payment an earlier send had charged hears
  // "already used", or a fresh challenge from a seller that does not know it.
  it('stays possibly paid when a later send is refused', async () => {
    for (const refusal of [refused, { status: 402, body: { accepts: [] } }]) {
      const { url, result, paid } = await buy([{ status: 503 }, refusal, refusal]);
      const { error, payment } = failure(result);
      expect(paid()).toHaveLength(2); // a refusal is a verdict: not sent again
      expect(error).toMatchObject({ kind: 'settlement_failed', fundsMoved: true });
      expect(error.message).toContain('may have been charged');
      // And across calls: what the first one could not tell, the next one's refusal does not settle.
      const next = failure(await resendX402(url, payment!, init));
      expect(next.error.fundsMoved).toBe(true);
      expect(next.payment!.possiblyPaid).toBe(true);
      server!.close();
    }
  });

  // Fails on: every failure reported as possibly paid, or other statuses sent again.
  it('a first refusal and other statuses keep their meaning, and are not sent again', async () => {
    for (const [answers, fundsMoved, sends] of [
      [[refused], false, 1],
      [[retry, refused], false, 2],
      [[{ status: 500 }], true, 1],
      [[{ status: 404 }], true, 1],
    ] as Array<[Answer[], boolean, number]>) {
      const { result, paid } = await buy(answers);
      expect(failure(result).error.fundsMoved).toBe(fundsMoved);
      expect(paid()).toHaveLength(sends);
      server!.close();
    }
  });

  // Fails on: other pauses than documented, or a caller's abort that does not end them.
  it('after 5, 15 and 30 s, or until the caller gives up', async () => {
    vi.useFakeTimers();
    const payment = { header: 'h', paidAmount: 1n, possiblyPaid: false };
    const start = Date.now();
    const at: number[] = [];
    const send = async () => {
      at.push((Date.now() - start) / 1000);
      return { status: 503, body: '' };
    };
    const all = sendX402Payment(payment, send);
    await vi.advanceTimersByTimeAsync(60_000);
    expect((await all).status).toBe('error');
    expect(at).toEqual([0, 5, 20, 50]);

    at.length = 0;
    const caller = new AbortController();
    const stopped = sendX402Payment(payment, send, { signal: caller.signal });
    await vi.advanceTimersByTimeAsync(1_000);
    caller.abort();
    expect((await stopped).status).toBe('error');
    await vi.advanceTimersByTimeAsync(60_000);
    expect(at).toHaveLength(1);
  });
});

// A stub RPC node on loopback. `send` answers eth_sendRawTransaction: an error message, 'ok', 'other'
// (the hash of some other transaction) or
// 'lost' (the node takes the transaction and the connection drops before the reply).
describe('broadcastTransaction: a lost or refused broadcast is possibly sent', () => {
  const RAW = '0x02f86b8221058001';
  const HASH = keccak256(RAW);
  let server: Server | undefined;
  let methods: string[] = [];
  const sends = () => methods.filter((m) => m === 'eth_sendRawTransaction').length;

  const node = async (
    send: string,
    knowsTx: boolean,
    baseFeePerGas = '0x3b9aca00',
  ): Promise<string> => {
    methods = [];
    server = createServer((req, res) => {
      let body = '';
      req.on('data', (d) => (body += d));
      req.on('end', () => {
        const { id, method, params } = JSON.parse(body);
        methods.push(method);
        const reply = (r: unknown) => {
          res.setHeader('content-type', 'application/json');
          res.end(JSON.stringify({ jsonrpc: '2.0', id, ...(r as object) }));
        };
        if (method === 'eth_sendRawTransaction') {
          if (send === 'lost') return void req.socket.destroy();
          if (send === 'ok') return reply({ result: HASH });
          if (send === 'other') return reply({ result: '0x' + '00'.repeat(32) });
          return reply({ error: { code: -32000, message: send } });
        }
        if (method === 'eth_getTransactionByHash') {
          return reply({ result: knowsTx ? { hash: params[0], nonce: '0x1' } : null });
        }
        if (method === 'eth_getTransactionCount') return reply({ result: '0x1' });
        return reply({ result: { number: '0x1', baseFeePerGas, transactions: [] } });
      });
    });
    await new Promise<void>((r) => server!.listen(0, '127.0.0.1', r));
    return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  };
  afterEach(async () => {
    server?.closeAllConnections();
    await new Promise((r) => (server ? server.close(r) : r(undefined)));
    server = undefined;
  });

  it('returns the hash of the bytes it sent', async () => {
    const client = createEvmClient(8453, await node('ok', false));
    expect(await broadcastTransaction(client, RAW)).toBe(HASH);
    expect(methods).toEqual(['eth_sendRawTransaction']);
  });

  // Fails on: the hash look-up dropped (the send is then reported as unknown, or as refused).
  it('a transaction the RPC knows is returned as sent, whatever the send answered', async () => {
    for (const send of ['lost', 'already known', 'nonce too low']) {
      const client = createEvmClient(8453, await node(send, true));
      expect(await broadcastTransaction(client, RAW)).toBe(HASH);
      expect(sends()).toBe(1);
      server!.closeAllConnections();
      server!.close();
    }
  });

  // Fails on: viem's transport retry left on (4 posts for a lost reply); "nonce too low" mapped to
  // the retryable nonce_error; any of these reported with fundsMoved false. "insufficient funds" is
  // no exception: the RPC keeps a signed transaction it can deliver after a top-up.
  it('otherwise it is possibly sent: posted once, fundsMoved, never retryable', async () => {
    for (const [send, kind] of [
      ['lost', 'not_confirmed'],
      ['nonce too low', 'not_confirmed'],
      ['request timeout', 'not_confirmed'],
      ['429 too many requests', 'not_confirmed'],
      ['insufficient funds for gas * price + value', 'insufficient_funds'],
    ] as const) {
      const client = createEvmClient(8453, await node(send, false));
      const e = await broadcastTransaction(client, RAW).catch((x) => x);
      expect(e).toBeInstanceOf(Ic402Error);
      expect(e.kind).toBe(kind);
      expect(e.fundsMoved).toBe(true);
      expect(e.retryable).toBe(false);
      expect(e.paymentNotSent).toBe(false);
      expect(e.detail.txHash).toBe(HASH);
      expect(e.message).toContain(HASH);
      if (send !== 'lost') expect(e.message).toContain(`(${send})`);
      expect(sends()).toBe(1);
      server!.closeAllConnections();
      server!.close();
    }
  });

  // Fails on: any answer taken as a yes.
  it("an answer that is not the transaction's own hash is not a yes", async () => {
    const known = createEvmClient(8453, await node('other', true));
    expect(await broadcastTransaction(known, RAW)).toBe(HASH);
    server!.closeAllConnections();
    server!.close();
    const unknown = createEvmClient(8453, await node('other', false));
    const e = await broadcastTransaction(unknown, RAW).catch((x) => x);
    expect([e.kind, e.fundsMoved, e.retryable]).toEqual(['not_confirmed', true, false]);
  });

  // Fails on: no ceiling, or one checked against the base fee instead of what the canister would sign.
  it('registerAgent signs nothing when the RPC reports a gas price over 500 gwei', async () => {
    const register = async (baseFeePerGas: string) => {
      const sign = vi.fn(async () => ({ ok: { rawTx: RAW, txHash: '0x' } }));
      const client = new Ic402Client({
        canisterId: 'aaaaa-aa',
        actorFactory: () => ({
          getEvmAddress: async () => '0x' + '22'.repeat(20),
          signAgentRegistration: sign,
        }),
        identity: null,
        network: 'eip155:8453',
        evmRpcUrl: await node('lost', false, baseFeePerGas),
      });
      const error = await client.registerAgent().catch((x) => x);
      server!.closeAllConnections();
      server!.close();
      return { error, signed: sign.mock.calls.length };
    };
    const over = await register('0x3a35294400'); // 250 gwei: 2 x that + the tip is over
    expect(over.signed).toBe(0);
    expect(over.error.message).toContain('Nothing was signed');
    expect((await register('0x37e11d6000')).signed).toBe(1); // 240 gwei
  });

  // Fails on: a high-level send that broadcasts any other way than through broadcastTransaction.
  it('sendErc20Transfer, sendEthTransfer and registerAgent all go through it', async () => {
    const sign = vi.fn(async () => ({ ok: { rawTx: RAW, txHash: '0x' } }));
    const rpc = await node('lost', false);
    const client = new Ic402Client({
      canisterId: 'aaaaa-aa',
      actorFactory: () => ({
        getEvmAddress: async () => '0x' + '22'.repeat(20),
        signErc20Transfer: sign,
        signEthTransfer: sign,
        signAgentRegistration: sign,
      }),
      identity: null,
      network: 'eip155:8453',
      evmRpcUrl: rpc,
    });
    const to = '0x' + '33'.repeat(20);
    for (const send of [
      () => client.sendErc20Transfer(X402_USDC_BY_CHAIN[8453]!, to, 1n),
      () => client.sendEthTransfer(to, 1n),
      () => client.registerAgent(),
    ]) {
      methods = [];
      sign.mockClear();
      const e = await send().catch((x) => x);
      expect(e.fundsMoved).toBe(true);
      expect(e.retryable).toBe(false);
      expect(sign).toHaveBeenCalledOnce();
      expect(sends()).toBe(1);
    }
  });
});
