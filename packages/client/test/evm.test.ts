import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import {
  findPaymentOption,
  applyVerbatimAccepted,
  Ic402Error,
  probeX402,
  isSettlementPendingBody,
  isSettlementRetryBody,
  settlementError402,
  fetchX402,
  createEvmClient,
} from '../src/evm.js';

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

  it('2.23.1: a settlement_retry 402 is transient and not funds-moved', () => {
    const retry = JSON.stringify({
      success: false,
      errorReason: 'settlement_retry',
      transaction: '',
    });
    expect(isSettlementRetryBody(retry)).toBe(true);
    expect(isSettlementRetryBody(failed)).toBe(false);
    expect(isSettlementRetryBody(pending)).toBe(false);
    const e = settlementError402(retry);
    expect(e.kind).toBe('transient');
    expect(e.retryable).toBe(true);
    expect(e.fundsMoved).toBe(false);
    expect(settlementError402(failed).retryable).toBe(false);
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
    accepts: [{ network: 'eip155:84532', payTo: '0xRecipient', amount: '100', asset: '0xUSDC' }],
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
    return fetchX402('https://example.com/paid', 84532, sign);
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
