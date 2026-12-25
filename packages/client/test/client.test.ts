import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { Ic402Client, type Ic402ClientConfig } from '../src/client.js';
import { Ic402Error, X402_USDC_BY_CHAIN } from '../src/evm.js';
import type { Job, ServiceDefinition } from '../src/types.js';

function makeConfig(overrides?: Partial<Ic402ClientConfig>): Ic402ClientConfig {
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const defaultActorFactory = (cid: string) => ({ _cid: cid }) as any;
  return {
    canisterId: 'test-canister',
    actorFactory: defaultActorFactory,
    identity: { getPrincipal: () => ({ toText: () => 'test-principal' }) },
    network: 'icp:1',
    ...overrides,
  };
}

/** The rail of an ICP payment requirement; most clients below have 'aaaaa-aa' as their ledger. */
const ICP = { network: 'icp:1', token: 'aaaaa-aa' };
const RYJL3 = 'ryjl3-tyaaa-aaaaa-aaaba-cai';

const BASE_SEPOLIA_USDC = X402_USDC_BY_CHAIN[84532]!;

// openSession requires a signer (2.17.0); a real-looking, non-zero key.
const testSigner = {
  sign: async () => new Uint8Array(64),
  getPublicKey: async () => new Uint8Array(32).fill(2),
};

// eslint-disable-next-line @typescript-eslint/no-explicit-any
function mockActorFactory(actor: Record<string, unknown>): (cid: string) => any {
  return () => actor;
}

function makeJob(overrides?: Partial<Job>): Job {
  return {
    id: 'job-1',
    serviceId: 'svc-1',
    buyer: 'buyer-principal',
    operator: [],
    params: new Uint8Array([1, 2, 3]),
    paymentReceiptId: 'receipt-1',
    amount: 100n,
    actualCost: [],
    status: { Pending: null },
    result: [],
    proof: [],
    createdAt: 0n,
    expiresAt: 0n,
    completedAt: [],
    deliveryCallback: [],
    ...overrides,
  };
}

describe('Ic402Client', () => {
  describe('call()', () => {
    it('unwraps { ok: ... } result', async () => {
      const mockActor = {
        getData: async () => ({ ok: { value: 42 } }),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      const result = await client.call('getData', []);
      expect(result).toEqual({ value: 42 });
    });

    it('throws on paymentRequired when autoPayment is false', async () => {
      const mockActor = {
        paidMethod: async () => ({
          paymentRequired: { amount: 100n, nonce: new Uint8Array(32) },
        }),
      };

      const client = new Ic402Client(
        makeConfig({
          autoPayment: false,
          actorFactory: mockActorFactory(mockActor),
        }),
      );

      await expect(client.call('paidMethod', [null])).rejects.toThrow('autoPayment is disabled');
    });

    it('H5: auto-pays against the real `vec PaymentRequirement` wire shape', async () => {
      const nonce = new Uint8Array(32).fill(7);
      let approvedAmount: bigint | undefined;
      let retried = false;
      const mockActor = {
        // opt PaymentSignature arg: [] (none) on the first call, [sig] on the retry.
        paidMethod: async (optSig: unknown[]) => {
          if (Array.isArray(optSig) && optSig.length > 0) {
            retried = true;
            return { ok: { value: 'delivered' } };
          }
          // Candid `vec PaymentRequirement` decodes to a JS array, NOT a bare record.
          return { paymentRequired: [{ ...ICP, token: RYJL3, amount: 5_000n, nonce }] };
        },
      };
      const mockLedger = {
        icrc2_approve: async (arg: { amount: bigint }) => {
          approvedAmount = arg.amount;
          return { Ok: 1n };
        },
      };
      const client = new Ic402Client(
        makeConfig({
          canisterId: RYJL3, // valid principal — call() does Principal.fromText(cid)
          autoPayment: true,
          ledger: RYJL3,
          actorFactory: mockActorFactory(mockActor),
          ledgerActorFactory: mockActorFactory(mockLedger),
        }),
      );

      const result = await client.call('paidMethod', [[]], undefined, { maxAmount: 5_000n });
      // S3 (2.17.0): this ledger has no icrc1_fee → the legacy +100_000 is kept, no crash
      expect(approvedAmount).toBe(5_000n + 100_000n);
      expect(retried).toBe(true);
      expect(result).toEqual({ value: 'delivered' });
    });

    // S2 (2.17.0). Fails on: `+ 100_000n` restored; `expires_at: []`.
    it('approves exactly amount + icrc1_fee() with a 5-minute expires_at', async () => {
      const seen: { amount: bigint; expires_at: bigint[] }[] = [];
      const nonce = new Uint8Array(32).fill(7);
      const cid = RYJL3;
      const client = new Ic402Client(
        makeConfig({
          canisterId: cid,
          autoPayment: true,
          ledger: cid,
          actorFactory: mockActorFactory({
            paidMethod: async (optSig: unknown[]) =>
              optSig.length > 0
                ? { ok: 'delivered' }
                : { paymentRequired: [{ ...ICP, token: RYJL3, amount: 1_000n, nonce }] },
          }),
          ledgerActorFactory: mockActorFactory({
            icrc1_fee: async () => 10_000n,
            icrc2_approve: async (arg: { amount: bigint; expires_at: bigint[] }) => {
              seen.push(arg);
              return { Ok: 1n };
            },
          }),
        }),
      );
      const now = BigInt(Date.now()) * 1_000_000n;
      await client.call('paidMethod', [[]], undefined, { maxAmount: 1_000n });
      expect(seen[0]!.amount).toBe(11_000n);
      expect(seen[0]!.expires_at).toHaveLength(1);
      expect(seen[0]!.expires_at[0]!).toBeGreaterThan(now);
      expect(seen[0]!.expires_at[0]!).toBeLessThanOrEqual(now + 360_000_000_000n);
    });

    it('returns raw result when not { ok } or { paymentRequired }', async () => {
      const mockActor = {
        rawMethod: async () => 'raw-result',
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      const result = await client.call('rawMethod', []);
      expect(result).toBe('raw-result');
    });
  });

  describe('fetchContent() canisterQuery (H6)', () => {
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    const grant = { grantId: 'g1' } as any;

    it('unwraps the `opt blob` chunk and returns the real bytes, not zero bytes', async () => {
      const chunkA = new Uint8Array([1, 2, 3]);
      const chunkB = new Uint8Array([4, 5]);
      const mockActor = {
        // getChunk : (AccessGrant, nat) -> (opt blob) — agent-js yields [] | [Uint8Array].
        getChunk: async (_g: unknown, i: number) => (i === 0 ? [chunkA] : [chunkB]),
      };
      const client = new Ic402Client(makeConfig());
      const delivery = {
        grant,
        delivery: { canisterQuery: { method: 'getChunk', chunkCount: 2n } },
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
      } as any;

      const bytes = await client.fetchContent(delivery, {
        canisterId: 'content-canister',
        actorFactory: mockActorFactory(mockActor),
      });
      expect(Array.from(bytes)).toEqual([1, 2, 3, 4, 5]);
    });

    it('throws when a chunk opt is empty (expired grant / index out of range)', async () => {
      const mockActor = { getChunk: async () => [] as unknown[] };
      const client = new Ic402Client(makeConfig());
      const delivery = {
        grant,
        delivery: { canisterQuery: { method: 'getChunk', chunkCount: 1n } },
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
      } as any;

      await expect(
        client.fetchContent(delivery, {
          canisterId: 'content-canister',
          actorFactory: mockActorFactory(mockActor),
        }),
      ).rejects.toThrow('unavailable');
    });
  });

  describe('SessionHandle.call() accounting (C8)', () => {
    // Minimal mock-actor pieces to obtain a real SessionHandle from openSession().
    const intent = {
      suggestedDeposit: 10_000n,
      costPerCall: [500n],
      minDeposit: [],
      network: 'icp:1',
      token: 'tok',
      recipient: 'r',
      expiry: 0n,
      description: [],
    };
    const sessionBoilerplate = {
      requestSession: async () => intent,
      openSession: async () => ({ ok: { id: 'sess-1', deposited: 10_000n } }),
    };

    it('does NOT advance consumed/sequence when the canister call throws (transient failure)', async () => {
      const mockActor = {
        ...sessionBoilerplate,
        useService: async () => {
          throw new Error('transient RPC failure');
        },
      };
      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));
      const handle = await client.openSession({ maxDeposit: 10_000n }, testSigner);
      expect(handle.consumed).toBe(0n);

      await expect(handle.call('useService', [])).rejects.toThrow('transient RPC failure');

      // The session must remain usable: a desynced cumulative/sequence here would brick
      // every subsequent voucher.
      expect(handle.consumed).toBe(0n);
      expect(handle.remaining).toBe(10_000n);
    });

    it('does NOT advance consumed when the canister returns an error variant', async () => {
      const mockActor = {
        ...sessionBoilerplate,
        useService: async () => ({ error: 'Budget exhausted' }),
      };
      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));
      const handle = await client.openSession({ maxDeposit: 10_000n }, testSigner);

      await expect(handle.call('useService', [])).rejects.toThrow('Budget exhausted');
      expect(handle.consumed).toBe(0n);
    });

    /** Counts vouchers as the canister does. `drop` makes one answer get lost, `before` or `after`
     *  the canister counted the voucher. */
    function countingSession() {
      const taken = { sequence: 0n, cumulative: 0n, served: 0 };
      const state = { taken, drop: undefined as 'before' | 'after' | undefined };
      const useService = async (v: { sequence: bigint; cumulativeAmount: bigint }) => {
        const drop = state.drop;
        state.drop = undefined;
        if (drop === 'before') throw new Error('Request timed out');
        if (v.sequence <= taken.sequence || v.cumulativeAmount <= taken.cumulative) {
          return { error: 'Invalid voucher: sequence/cumulativeAmount not strictly increasing' };
        }
        taken.sequence = v.sequence;
        taken.cumulative = v.cumulativeAmount;
        taken.served += 1;
        if (drop === 'after') throw new Error('Request timed out');
        return { ok: `answer ${taken.served}` };
      };
      const actorFactory = mockActorFactory({ ...sessionBoilerplate, useService });
      const opened = new Ic402Client(makeConfig({ actorFactory })).openSession(
        { maxDeposit: 10_000n },
        testSigner,
      );
      return { state, opened };
    }

    // Fails on: a voucher whose answer was lost left uncounted for good (each later call is refused
    // as stale, so the rest of the deposit cannot be used), or counted without asking (overpaid).
    it('goes on after a lost answer, whether or not the canister took the voucher', async () => {
      for (const drop of ['before', 'after'] as const) {
        const { state, opened } = countingSession();
        const handle = await opened;
        expect(await handle.call('useService', [])).toBe('answer 1');
        state.drop = drop;
        await expect(handle.call('useService', [])).rejects.toThrow('timed out');
        await handle.call('useService', []);
        await handle.callForContent('useService', []);
        // Each call served was paid once, and the handle agrees with the canister.
        expect(state.taken.served, drop).toBe(drop === 'after' ? 4 : 3);
        expect(state.taken.cumulative, drop).toBe(500n * BigInt(state.taken.served));
        expect(handle.consumed, drop).toBe(state.taken.cumulative);
      }
    });

    // Fails on: any stale answer read as "the canister took it". With no answer lost, it says that
    // something else spends from this session; a voucher for more would hide that.
    it('reports a stale voucher when no answer was lost', async () => {
      const { state, opened } = countingSession();
      const handle = await opened;
      state.taken.sequence = 5n;
      await expect(handle.call('useService', [])).rejects.toThrow('not strictly increasing');
      expect(handle.consumed).toBe(0n);
      expect(state.taken.served).toBe(0);
    });

    // Fails on: recoverEscrow missing from the handle or the client, not asking for all by default, or
    // sent as the session key (the canister takes both calls from the payer only).
    it('closes and recovers by handle or by session id, as the payer', async () => {
      const receipt = { amount: 500n };
      const endSession = vi.fn().mockResolvedValue({ ok: receipt });
      const recoverEscrow = vi.fn().mockResolvedValue({ ok: 77n });
      const client = new Ic402Client(
        makeConfig({
          actorFactory: mockActorFactory({ ...sessionBoilerplate, endSession, recoverEscrow }),
        }),
      );
      const handle = await client.openSession(
        { maxDeposit: 10_000n },
        { ...testSigner, actorFactory: () => ({}) },
      );
      expect(await handle.recoverEscrow()).toBe(77n);
      expect(await client.recoverEscrow('sess-2', 9n)).toBe(77n);
      expect(recoverEscrow.mock.calls).toEqual([
        ['sess-1', 2n ** 64n - 1n],
        ['sess-2', 9n],
      ]);
      expect(await client.closeSession('sess-2')).toBe(receipt);
      expect(endSession).toHaveBeenLastCalledWith('sess-2');

      recoverEscrow.mockResolvedValue({ err: 'nothing to recover' });
      await expect(handle.recoverEscrow()).rejects.toThrow('nothing to recover');
      const refundFailed = 'refund failed — session marked #closed; recoverable via recoverEscrow';
      for (const [answer, fundsMoved] of [
        [{ err: refundFailed }, true],
        [{ settlementPending: 'sent' }, true],
        [{ err: 'not the payer' }, false],
      ] as const) {
        endSession.mockResolvedValue(answer);
        await expect(handle.close()).rejects.toMatchObject({
          kind: 'settlement_failed',
          detail: answer,
          retryable: false,
          fundsMoved,
        });
      }
    });

    // S1 (2.17.0). Fails on: vouchers (call or callForContent) sent via the client's actor;
    // close() via the session actor.
    it('sends vouchers through signer.actorFactory and close() through the client actor', async () => {
      const sessionActor = {
        sessionQuery: vi.fn().mockResolvedValue({ ok: 'a' }),
        sessionContent: vi.fn().mockResolvedValue({ ok: {} }),
        endSession: vi.fn(),
      };
      const clientActor = {
        ...sessionBoilerplate,
        sessionQuery: vi.fn(),
        endSession: vi.fn().mockResolvedValue({ ok: { amount: 500n } }),
      };
      const signer = {
        sign: async () => new Uint8Array(64),
        getPublicKey: async () => new Uint8Array(32),
        actorFactory: () => sessionActor,
      };
      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(clientActor) }));
      const handle = await client.openSession({ maxDeposit: 10_000n }, signer);
      await handle.call('sessionQuery', ['q']);
      await handle.callForContent('sessionContent', ['c']);
      await handle.close();
      expect(sessionActor.sessionQuery).toHaveBeenCalledOnce();
      expect(sessionActor.sessionContent).toHaveBeenCalledOnce();
      expect(clientActor.sessionQuery).not.toHaveBeenCalled();
      expect(clientActor.endSession).toHaveBeenCalledOnce();
      expect(sessionActor.endSession).not.toHaveBeenCalled();
    });

    it('DOES advance consumed after a successful call', async () => {
      const mockActor = {
        ...sessionBoilerplate,
        useService: async () => ({ ok: 'served' }),
      };
      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));
      const handle = await client.openSession({ maxDeposit: 10_000n }, testSigner);

      const r = await handle.call('useService', []);
      expect(r).toBe('served');
      expect(handle.consumed).toBe(500n);
      expect(handle.remaining).toBe(9_500n);
    });

    // S4 (2.17.0). Fails on: a zero key sent without a signer; approving the cap (maxDeposit)
    // rather than the deposit the canister pulls; approvalFeeBuffer ignored; no expiry.
    it('openSession needs a signer and approves min(suggestedDeposit, maxDeposit) + fee, expiring', async () => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const client = new Ic402Client(
        makeConfig({
          canisterId: 'aaaaa-aa',
          autoPayment: true,
          ledger: 'aaaaa-aa',
          approvalFeeBuffer: 7n,
          sessions: { maxDeposit: 100_000n },
          actorFactory: mockActorFactory(sessionBoilerplate),
          ledgerActorFactory: () => ({ icrc1_fee: async () => 10_000n, icrc2_approve: approve }),
        }),
      );
      await expect(client.openSession()).rejects.toThrow('VoucherSigner');
      expect(approve).not.toHaveBeenCalled();
      await client.openSession(undefined, testSigner);
      expect(approve.mock.calls[0]![0].amount).toBe(10_007n); // the intent suggests 10_000
      expect(approve.mock.calls[0]![0].expires_at).toHaveLength(1);
    });
  });

  describe('fetchContent', () => {
    it('inline delivery returns blob', async () => {
      const client = new Ic402Client(makeConfig());
      const delivery = {
        grant: {} as never,
        delivery: { inline: new Uint8Array([1, 2, 3]) },
      };

      const result = await client.fetchContent(delivery);
      expect(result).toEqual(new Uint8Array([1, 2, 3]));
    });

    it('unknown delivery method throws', async () => {
      const client = new Ic402Client(makeConfig());
      const delivery = {
        grant: {} as never,
        delivery: { unknownMethod: 'foo' } as never,
      };

      await expect(client.fetchContent(delivery)).rejects.toThrow('Unknown delivery method');
    });
  });

  // The canister writes the delivery: which URL is fetched, which method is called, how often.
  describe('fetchContent holds the delivery to limits', () => {
    const client = new Ic402Client(makeConfig());
    const deliver = (delivery: unknown) =>
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      ({ grant: { grantId: 'g1' }, delivery }) as any;
    // It answers after a tick, as a check that resolves the host would.
    const noLoopback = vi.fn(async (url: string) => {
      await new Promise((r) => setTimeout(r, 0));
      if (/^(127\.|localhost$)/.test(new URL(url).hostname)) throw new Error(`blocked ${url}`);
    });
    const asset = { canisterId: 'aaaaa-aa', path: '/a.txt' };
    afterEach(() => {
      vi.unstubAllGlobals();
      noLoopback.mockClear();
    });

    // Fails on: validateUrl not called, not awaited, or called after the fetch.
    it('asks validateUrl before fetching an httpUrl or assetCanister delivery', async () => {
      const fetched = vi.fn(async () => new Response('bytes'));
      vi.stubGlobal('fetch', fetched);
      const options = { validateUrl: noLoopback };
      await expect(
        client.fetchContent(deliver({ httpUrl: 'http://127.0.0.1:8080/admin' }), options),
      ).rejects.toThrow('blocked');
      expect(fetched).not.toHaveBeenCalled();

      const got = await client.fetchContent(deliver({ httpUrl: 'https://cdn.example/a' }), options);
      expect(new TextDecoder().decode(got)).toBe('bytes');
      await client.fetchContent(deliver({ assetCanister: asset }), options);
      expect(noLoopback).toHaveBeenLastCalledWith('https://aaaaa-aa.icp0.io/a.txt');
    });

    // Fails on: fetch called with its default redirect mode (it follows, past validateUrl).
    it('refuses a redirect instead of following it', async () => {
      const fetched = vi.fn(async (_url: string, init?: RequestInit): Promise<Response> =>
        init?.redirect === 'manual'
          ? new Response(null, { status: 302, headers: { location: 'http://127.0.0.1/admin' } })
          : new Response('followed'),
      );
      vi.stubGlobal('fetch', fetched);
      for (const d of [{ httpUrl: 'https://cdn.example/a' }, { assetCanister: asset }]) {
        await expect(client.fetchContent(deliver(d), { validateUrl: noLoopback })).rejects.toThrow(
          'redirect',
        );
      }
      expect(fetched).toHaveBeenCalledTimes(2);
    });

    // Fails on: the body read without a cap (this one never ends).
    it('stops reading a body over maxBytes', async () => {
      const endless = new ReadableStream({
        pull(c) {
          c.enqueue(new Uint8Array(1024));
        },
      });
      vi.stubGlobal('fetch', async () => new Response(endless));
      await expect(
        client.fetchContent(deliver({ httpUrl: 'https://cdn.example/a' }), { maxBytes: 10_000 }),
      ).rejects.toThrow('maxBytes (10000)');
    });

    // Fails on: a cap off by one, or none on a response without a body stream (React Native), which
    // used to come back as 0 bytes and no error.
    it('returns a body of exactly maxBytes, streamed or not, and refuses one byte more', async () => {
      const bytes = new Uint8Array(1_000).fill(7);
      const noStream = { ok: true, status: 200, arrayBuffer: async () => bytes.buffer };
      for (const respond of [() => new Response(bytes), () => noStream]) {
        vi.stubGlobal('fetch', async () => respond());
        const read = (maxBytes: number) =>
          client.fetchContent(deliver({ httpUrl: 'https://cdn.example/a' }), { maxBytes });
        expect(await read(1_000)).toEqual(bytes);
        await expect(read(999)).rejects.toThrow('maxBytes (999)');
      }
    });

    // Fails on: no default cap (the 112 MiB body is then returned).
    it('caps a body at 100 MiB when no maxBytes is given', async () => {
      const chunk = new Uint8Array(16 * 1024 * 1024);
      let sent = 0;
      const body = new ReadableStream({
        pull(c) {
          if (++sent > 7) c.close();
          else c.enqueue(chunk);
        },
      });
      vi.stubGlobal('fetch', async () => new Response(body));
      // Only the length: a failing run must not print 112 MiB.
      const read = client.fetchContent(deliver({ httpUrl: 'https://cdn.example/a' }));
      await expect(read.then((bytes) => bytes.length)).rejects.toThrow('maxBytes (104857600)');
    });

    const query = (method: string, chunkCount: bigint) =>
      deliver({ canisterQuery: { method, chunkCount } });

    // Fails on: actor[method] called with whatever name the canister sent.
    it('calls only an allowed chunk method', async () => {
      const actor = {
        getChunk: vi.fn(async () => [new Uint8Array([1])]),
        endSession: vi.fn(),
        readPart: vi.fn(async () => [new Uint8Array([2])]),
      };
      const options = { canisterId: 'c', actorFactory: mockActorFactory(actor) };
      await expect(client.fetchContent(query('endSession', 1n), options)).rejects.toThrow(
        'endSession',
      );
      expect(actor.endSession).not.toHaveBeenCalled();
      await expect(client.fetchContent(query('readPart', 1n), options)).rejects.toThrow();
      const named = { ...options, chunkMethods: ['readPart'] };
      expect(await client.fetchContent(query('readPart', 1n), named)).toEqual(new Uint8Array([2]));
    });

    // Fails on: the chunkCount cap dropped (it would loop 2^62 times); the byte cap dropped.
    it('refuses a huge chunkCount before any call, and stops over maxBytes', async () => {
      let calls = 0;
      const getChunk = async () => {
        if (++calls > 20_000) throw new Error('ran away');
        return [new Uint8Array(100)];
      };
      const options = { canisterId: 'c', actorFactory: mockActorFactory({ getChunk }) };
      await expect(client.fetchContent(query('getChunk', 2n ** 62n), options)).rejects.toThrow(
        'exceeds the limit',
      );
      expect(calls).toBe(0);
      await expect(
        client.fetchContent(query('getChunk', 10_000n), { ...options, maxBytes: 250 }),
      ).rejects.toThrow('maxBytes (250)');
      expect(calls).toBe(3);
    });
  });

  describe('fetchX402', () => {
    let originalFetch: typeof globalThis.fetch;

    beforeEach(() => {
      originalFetch = globalThis.fetch;
    });

    afterEach(() => {
      globalThis.fetch = originalFetch;
    });

    it('returns free result for non-402 response', async () => {
      globalThis.fetch = vi.fn().mockResolvedValue(new Response('hello world', { status: 200 }));

      const client = new Ic402Client(makeConfig({ network: 'eip155:84532' }));

      const result = await client.fetchX402('https://example.com/data');
      expect(result.status).toBe('free');
      if (result.status === 'free') {
        expect(result.code).toBe(200);
        expect(result.body).toBe('hello world');
      }
    });

    it('returns error when no payment option matches chain', async () => {
      const paymentBody = JSON.stringify({
        accepts: [
          {
            network: 'eip155:8453',
            payTo: '0xRecipient',
            amount: '1000',
            asset: BASE_SEPOLIA_USDC,
          },
        ],
      });

      globalThis.fetch = vi.fn().mockResolvedValue(new Response(paymentBody, { status: 402 }));

      // chainId 1 (ethereum) won't match the eip155:8453 option
      const client = new Ic402Client(makeConfig({ network: 'eip155:1' }));

      const result = await client.fetchX402('https://example.com/paid', { maxAmount: 100n });
      expect(result.status).toBe('error');
      if (result.status === 'error') {
        expect(result.error.kind).toBe('no_match');
      }
    });

    it('signs and retries on 402', async () => {
      const paymentBody = JSON.stringify({
        accepts: [
          {
            network: 'eip155:84532',
            payTo: '0xRecipient',
            amount: '100',
            asset: BASE_SEPOLIA_USDC,
            extra: { name: 'USD Coin', version: '2' },
          },
        ],
      });

      let callCount = 0;
      globalThis.fetch = vi.fn().mockImplementation(async (_url: string, init?: RequestInit) => {
        callCount++;
        if (callCount === 1) {
          // First call: return 402
          return new Response(paymentBody, { status: 402 });
        }
        // Second call: check for payment header and return 200
        const headers = new Headers(init?.headers);
        expect(headers.get('X-Payment')).toBe('signed-header-base64');
        expect(headers.get('Payment-Signature')).toBe('signed-header-base64');
        return new Response('paid content', { status: 200 });
      });

      const mockActor = {
        signX402Payment: vi.fn().mockResolvedValue({
          ok: {
            header: 'signed-header-base64',
            paidAmount: 100n,
            authorization: {
              from: '0xPayer',
              to: '0xRecipient',
              value: 100n,
              validAfter: 0n,
              validBefore: 999999999999n,
              nonce: '0x1234',
              signature: '0xsig',
            },
          },
        }),
      };

      const client = new Ic402Client(
        makeConfig({
          network: 'eip155:84532',
          actorFactory: mockActorFactory(mockActor),
        }),
      );

      const result = await client.fetchX402('https://example.com/paid', { maxAmount: 100n });
      expect(result.status).toBe('ok');
      if (result.status === 'ok') {
        expect(result.body).toBe('paid content');
        expect(result.paidAmount).toBe(100n);
      }

      expect(mockActor.signX402Payment).toHaveBeenCalledOnce();
      expect(callCount).toBe(2);
    });

    // Fails on: the class method not passing the caller's limits on, or signing for a chain or
    // token other than the option that was checked.
    it('signs the checked option, and nothing outside maxAmount, asset or payTo', async () => {
      const payTo = '0x' + '11'.repeat(20);
      const body = JSON.stringify({
        accepts: [{ network: 'eip155:84532', payTo, amount: '100', asset: BASE_SEPOLIA_USDC }],
      });
      globalThis.fetch = vi
        .fn()
        .mockImplementation(async () => new Response(body, { status: 402 }));
      const sign = vi.fn(async (..._args: unknown[]) => ({ err: 'stop here' }));
      const client = new Ic402Client(
        makeConfig({
          network: 'eip155:84532',
          actorFactory: mockActorFactory({ signX402Payment: sign }),
        }),
      );
      const url = 'https://example.com/paid';
      for (const limits of [
        undefined,
        { maxAmount: 99n },
        { maxAmount: 100n, asset: '0x' + '22'.repeat(20) },
        { maxAmount: 100n, payTo: '0x' + '22'.repeat(20) },
      ]) {
        const r = await client.fetchX402(url, limits);
        expect(r.status === 'error' && r.error.paymentNotSent).toBe(true);
      }
      expect(sign).not.toHaveBeenCalled();
      await client.fetchX402(url, { maxAmount: 100n, asset: BASE_SEPOLIA_USDC, payTo });
      expect(sign.mock.calls).toEqual([[84532, BASE_SEPOLIA_USDC, payTo, 100n, 'USD Coin', '2']]);
    });

    it('returns config_error when no chainId available', async () => {
      const client = new Ic402Client(
        makeConfig({ network: 'icp:1' }), // non-EVM network
      );

      const result = await client.fetchX402('https://example.com/paid', { maxAmount: 100n });
      expect(result.status).toBe('error');
      if (result.status === 'error') {
        expect(result.error.kind).toBe('config_error');
      }
    });

    // 2.22.0: after the paid request is sent, a failure is possibly paid — fundsMoved, not
    // retryable (a retry signs a second authorization).
    // Fails on: the paid-request catch using classifyNetworkError (transient, retryable), the
    // body-read failure escaping, or a non-402 status after paying without fundsMoved.
    it('a failure after the paid request is sent is possibly paid, never retryable', async () => {
      const challenge = JSON.stringify({
        accepts: [
          { network: 'eip155:84532', payTo: '0xR', amount: '100', asset: BASE_SEPOLIA_USDC },
        ],
      });
      const actor = {
        signX402Payment: vi.fn().mockResolvedValue({
          ok: { header: 'h', paidAmount: 100n, authorization: {} },
        }),
      };
      const client = new Ic402Client(
        makeConfig({ network: 'eip155:84532', actorFactory: mockActorFactory(actor) }),
      );
      const broken = new ReadableStream({
        start(c) {
          c.error(new Error('connection reset'));
        },
      });
      for (const answer of [
        async () => {
          throw new Error('The operation was aborted due to timeout');
        },
        async () => new Response(broken, { status: 200 }),
        async () => new Response('upstream error', { status: 502 }),
      ]) {
        let n = 0;
        globalThis.fetch = vi
          .fn()
          .mockImplementation(async () =>
            ++n === 1 ? new Response(challenge, { status: 402 }) : answer(),
          );
        const options = { maxAmount: 100n, resendAfterMs: [] };
        const r = await client.fetchX402('https://example.com/paid', options);
        expect(r.status).toBe('error');
        if (r.status === 'error') {
          expect(r.error.fundsMoved).toBe(true);
          expect(r.error.retryable).toBe(false);
        }
      }
    });

    it('returns sign_failed when actor returns err', async () => {
      const paymentBody = JSON.stringify({
        accepts: [
          {
            network: 'eip155:84532',
            payTo: '0xRecipient',
            amount: '100',
            asset: BASE_SEPOLIA_USDC,
          },
        ],
      });

      globalThis.fetch = vi.fn().mockResolvedValue(new Response(paymentBody, { status: 402 }));

      const mockActor = {
        signX402Payment: vi.fn().mockResolvedValue({
          err: 'Signing policy violation',
        }),
      };

      const client = new Ic402Client(
        makeConfig({
          network: 'eip155:84532',
          actorFactory: mockActorFactory(mockActor),
        }),
      );

      const result = await client.fetchX402('https://example.com/paid', { maxAmount: 100n });
      expect(result.status).toBe('error');
      if (result.status === 'error') {
        expect(result.error.kind).toBe('sign_failed');
      }
    });
  });

  describe('submitServiceRequest', () => {
    it('handles paymentRequired and auto-pays', async () => {
      // Use a valid ICP principal ID for canisterId (aaaaa-aa is the management canister)
      const validCanisterId = 'aaaaa-aa';
      let submitCallCount = 0;
      const mockActor = {
        submitServiceRequest: vi.fn().mockImplementation(async () => {
          submitCallCount++;
          if (submitCallCount === 1) {
            return {
              paymentRequired: [{ ...ICP, amount: 50n, nonce: new Uint8Array(32) }],
            };
          }
          return { ok: { jobId: 'job-1' } };
        }),
      };

      const ledgerActor = {
        icrc2_approve: vi.fn().mockResolvedValue({ Ok: 0n }),
      };

      const client = new Ic402Client(
        makeConfig({
          canisterId: validCanisterId,
          autoPayment: true,
          ledger: 'aaaaa-aa',
          ledgerActorFactory: () => ledgerActor,
          actorFactory: mockActorFactory(mockActor),
        }),
      );

      const result = await client.submitServiceRequest('svc-1', new Uint8Array([1]), {
        maxAmount: 50n,
      });
      expect(result).toEqual({ jobId: 'job-1', paidAmount: 50n });
      expect(ledgerActor.icrc2_approve).toHaveBeenCalledOnce();
      expect(ledgerActor.icrc2_approve.mock.calls[0]![0].expires_at).toHaveLength(1);
      expect(mockActor.submitServiceRequest).toHaveBeenCalledTimes(2);
    });

    it('throws when autoPayment disabled', async () => {
      const mockActor = {
        submitServiceRequest: vi.fn().mockResolvedValue({
          paymentRequired: [{ ...ICP, amount: 50n, nonce: new Uint8Array(32) }],
        }),
      };

      const client = new Ic402Client(
        makeConfig({
          autoPayment: false,
          actorFactory: mockActorFactory(mockActor),
        }),
      );

      await expect(client.submitServiceRequest('svc-1', new Uint8Array([1]))).rejects.toThrow(
        'autoPayment is disabled',
      );
    });

    it('throws when ledger not configured', async () => {
      const mockActor = {
        submitServiceRequest: vi.fn().mockResolvedValue({
          paymentRequired: [{ ...ICP, amount: 50n, nonce: new Uint8Array(32) }],
        }),
      };

      const client = new Ic402Client(
        makeConfig({
          autoPayment: true,
          // no ledger or ledgerActorFactory
          actorFactory: mockActorFactory(mockActor),
        }),
      );

      await expect(client.submitServiceRequest('svc-1', new Uint8Array([1]))).rejects.toThrow(
        'ledger',
      );
    });

    it('returns ok result without payment flow', async () => {
      const mockActor = {
        submitServiceRequest: vi.fn().mockResolvedValue({
          ok: { jobId: 'free-job' },
        }),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      const result = await client.submitServiceRequest('svc-1', new Uint8Array([1]));
      expect(result).toEqual({ jobId: 'free-job' });
    });

    it('throws on error result', async () => {
      const mockActor = {
        submitServiceRequest: vi.fn().mockResolvedValue({
          error: 'Service unavailable',
        }),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.submitServiceRequest('svc-1', new Uint8Array([1]))).rejects.toThrow(
        'Service unavailable',
      );
    });
  });

  describe('pollJobResult', () => {
    it('returns job when status is Settled', async () => {
      const settledJob = makeJob({ status: { Settled: null } });
      const mockActor = {
        getJob: vi.fn().mockResolvedValue([settledJob]),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      const result = await client.pollJobResult('job-1', 5, 10);
      expect(result).toEqual(settledJob);
      expect(mockActor.getJob).toHaveBeenCalledTimes(1);
    });

    it('returns job when status is Verified', async () => {
      const verifiedJob = makeJob({ status: { Verified: null } });
      const mockActor = {
        getJob: vi.fn().mockResolvedValue([verifiedJob]),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      const result = await client.pollJobResult('job-1', 5, 10);
      expect(result).toEqual(verifiedJob);
    });

    it('returns job when status is Submitted', async () => {
      const submittedJob = makeJob({ status: { Submitted: null } });
      const mockActor = {
        getJob: vi.fn().mockResolvedValue([submittedJob]),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      const result = await client.pollJobResult('job-1', 5, 10);
      expect(result).toEqual(submittedJob);
    });

    it('polls until job completes', async () => {
      let callCount = 0;
      const mockActor = {
        getJob: vi.fn().mockImplementation(async () => {
          callCount++;
          if (callCount < 3) {
            return [makeJob({ status: { Pending: null } })];
          }
          return [makeJob({ status: { Settled: null } })];
        }),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      const result = await client.pollJobResult('job-1', 5, 10);
      expect(result.status).toEqual({ Settled: null });
      expect(mockActor.getJob).toHaveBeenCalledTimes(3);
    });

    it('throws on Disputed status', async () => {
      const disputedJob = makeJob({ status: { Disputed: null } });
      const mockActor = {
        getJob: vi.fn().mockResolvedValue([disputedJob]),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.pollJobResult('job-1', 5, 10)).rejects.toThrow('disputed');
    });

    it('throws on Expired status', async () => {
      const expiredJob = makeJob({ status: { Expired: null } });
      const mockActor = {
        getJob: vi.fn().mockResolvedValue([expiredJob]),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.pollJobResult('job-1', 5, 10)).rejects.toThrow('expired or refunded');
    });

    it('throws on Refunded status', async () => {
      const refundedJob = makeJob({ status: { Refunded: null } });
      const mockActor = {
        getJob: vi.fn().mockResolvedValue([refundedJob]),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.pollJobResult('job-1', 5, 10)).rejects.toThrow('expired or refunded');
    });

    it('throws on timeout', async () => {
      const mockActor = {
        getJob: vi.fn().mockResolvedValue([makeJob({ status: { Pending: null } })]),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.pollJobResult('job-1', 2, 10)).rejects.toThrow(
        'not completed within 2 attempts',
      );
    });

    it('throws when job not found (null)', async () => {
      const mockActor = {
        getJob: vi.fn().mockResolvedValue(null),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.pollJobResult('nonexistent', 2, 10)).rejects.toThrow('Job not found');
    });

    it('throws when job not found (undefined)', async () => {
      const mockActor = {
        getJob: vi.fn().mockResolvedValue(undefined),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.pollJobResult('nonexistent', 2, 10)).rejects.toThrow('Job not found');
    });
  });

  describe('listServices', () => {
    it('returns services from actor', async () => {
      const services: ServiceDefinition[] = [
        {
          id: 'svc-1',
          name: 'Summarize',
          description: 'Text summarization',
          serviceType: { Async: null },
          pricing: { Exact: 100n },
          verification: { AutoSettle: null },
          delivery: { Poll: null },
          timeout: 60_000_000_000n,
          operatorId: 'operator-1',
          enabled: true,
          createdAt: 0n,
        },
        {
          id: 'svc-2',
          name: 'Translate',
          description: 'Translation service',
          serviceType: { Sync: null },
          pricing: { Upto: 200n },
          verification: { BuyerConfirm: { disputeWindowSeconds: 3600n } },
          delivery: { Both: null },
          timeout: 120_000_000_000n,
          operatorId: 'operator-2',
          enabled: true,
          createdAt: 0n,
        },
      ];

      const mockActor = {
        listServices: vi.fn().mockResolvedValue(services),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      const result = await client.listServices();
      expect(result).toEqual(services);
      expect(result).toHaveLength(2);
      expect(mockActor.listServices).toHaveBeenCalledOnce();
    });

    it('returns empty array when no services', async () => {
      const mockActor = {
        listServices: vi.fn().mockResolvedValue([]),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      const result = await client.listServices();
      expect(result).toEqual([]);
    });
  });

  describe('disputeJob', () => {
    it('calls actor disputeJob successfully', async () => {
      const mockActor = {
        disputeJob: vi.fn().mockResolvedValue({ ok: null }),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.disputeJob('job-1', 'Result is incorrect')).resolves.toBeUndefined();

      expect(mockActor.disputeJob).toHaveBeenCalledWith('job-1', 'Result is incorrect');
    });

    it('throws on error result', async () => {
      const mockActor = {
        disputeJob: vi.fn().mockResolvedValue({ err: 'Not the buyer' }),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.disputeJob('job-1', 'Bad result')).rejects.toThrow('Not the buyer');
    });

    it('does not throw when result has no err', async () => {
      const mockActor = {
        disputeJob: vi.fn().mockResolvedValue(null),
      };

      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));

      await expect(client.disputeJob('job-1', 'reason')).resolves.toBeUndefined();
    });
  });

  // 2.22.0 (M4/I2): a per-call ceiling the SDK enforces BEFORE approving, so a caller (the MCP)
  // that confirmed and reserved an amount from one canister answer cannot be made to approve what a
  // second answer asks.
  // A canister lists one requirement per rail, in its own order.
  describe('pays the requirement on the configured network and ledger', () => {
    const nonce = new Uint8Array(32).fill(7);
    const evm = { network: 'eip155:8453', token: '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913' };
    const offers = [
      { ...evm, amount: 1n, nonce: new Uint8Array(32).fill(1) },
      { ...ICP, token: RYJL3, amount: 2n, nonce: new Uint8Array(32).fill(2) },
      { ...ICP, amount: 50n, nonce },
    ];
    const setup = (paymentRequired: unknown, over: Partial<Ic402ClientConfig> = {}) => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const answer = (sig: unknown[]) =>
        sig.length ? { ok: { jobId: 'j1' } } : { paymentRequired };
      const buy = vi.fn(async (sig: unknown[]) => answer(sig));
      const submit = vi.fn(async (_id: string, _params: number[], sig: unknown[]) => answer(sig));
      const client = new Ic402Client(
        makeConfig({
          canisterId: RYJL3,
          actorFactory: mockActorFactory({ buy, submitServiceRequest: submit }),
          autoPayment: true,
          ledger: ICP.token,
          ledgerActorFactory: () => ({ icrc1_fee: async () => 1n, icrc2_approve: approve }),
          ...over,
        }),
      );
      return { client, approve, buy, submit };
    };
    const max = { maxAmount: 1_000n };

    // Fails on: the first entry taken whatever its rail (approves 1 or 2 units of the wrong token).
    it('wherever it stands in the list', async () => {
      const { client, approve, buy, submit } = setup(offers);
      await client.call('buy', [[]], undefined, max);
      expect(await client.submitServiceRequest('svc', new Uint8Array(), max)).toMatchObject({
        paidAmount: 50n,
      });
      expect(approve.mock.calls.map(([a]) => a.amount)).toEqual([51n, 51n]);
      for (const sig of [buy.mock.calls[1][0], submit.mock.calls[1][2]]) {
        expect(sig[0]).toMatchObject({ network: 'icp:1', nonce: Array.from(nonce) });
      }
    });

    // Fails on: a payment approved on config.ledger for an amount counted in another token.
    it('and refuses before approving when there is none', async () => {
      for (const [paymentRequired, over] of [
        [offers.slice(0, 2), {}],
        [offers, { ledger: 'xevnm-gaaaa-aaaar-qafnq-cai' }],
        [offers, { network: 'icp:2' }],
      ] as Array<[unknown, Partial<Ic402ClientConfig>]>) {
        const { client, approve, buy, submit } = setup(paymentRequired, over);
        for (const paying of [
          client.call('buy', [[]], undefined, max),
          client.submitServiceRequest('svc', new Uint8Array(), max),
        ]) {
          const err = await paying.then(
            () => undefined,
            (e: Ic402Error) => e,
          );
          expect(err).toMatchObject({ kind: 'no_match', paymentNotSent: true, retryable: false });
          expect(err!.message).toContain(`icp:1 in ${RYJL3}`); // what the canister does take
        }
        expect(approve).not.toHaveBeenCalled();
        expect(buy).toHaveBeenCalledOnce();
        expect(submit).toHaveBeenCalledOnce();
      }
    });

    // Fails on: the deposit approved on config.ledger while the session names another one.
    it('and opens no session whose deposit is in another ledger', async () => {
      const intent = { ...ICP, token: RYJL3, suggestedDeposit: 100n, costPerCall: [1n] };
      const openSession = vi.fn();
      const { client, approve } = setup([], {
        actorFactory: mockActorFactory({ requestSession: async () => intent, openSession }),
      });
      await expect(client.openSession({ maxDeposit: 100n }, testSigner)).rejects.toMatchObject({
        kind: 'no_match',
        paymentNotSent: true,
      });
      expect(approve).not.toHaveBeenCalled();
      expect(openSession).not.toHaveBeenCalled();
    });
  });

  describe('payment ceiling (maxAmount, M4)', () => {
    const cid = 'aaaaa-aa';
    const nonce = new Uint8Array(32).fill(7);

    // Fails on: call()'s checkCeiling removed (approves 5_000 + fee and pays).
    it('call() refuses a paymentRequired above maxAmount before approving', async () => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const paidMethod = vi
        .fn()
        .mockResolvedValue({ paymentRequired: [{ ...ICP, amount: 5_000n, nonce }] });
      const client = new Ic402Client(
        makeConfig({
          canisterId: cid,
          autoPayment: true,
          ledger: cid,
          actorFactory: mockActorFactory({ paidMethod }),
          ledgerActorFactory: () => ({ icrc2_approve: approve }),
        }),
      );
      await expect(
        client.call('paidMethod', [[]], undefined, { maxAmount: 4_999n }),
      ).rejects.toThrow('above maxAmount');
      expect(approve).not.toHaveBeenCalled();
      expect(paidMethod).toHaveBeenCalledOnce(); // no paid retry
    });

    // Fails on: submitServiceRequest's checkCeiling removed. A 0 quote must not mean "unlimited".
    it('submitServiceRequest with maxAmount 0n refuses any payment before approving', async () => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const submit = vi
        .fn()
        .mockResolvedValue({ paymentRequired: [{ ...ICP, amount: 50n, nonce }] });
      const client = new Ic402Client(
        makeConfig({
          canisterId: cid,
          autoPayment: true,
          ledger: cid,
          actorFactory: mockActorFactory({ submitServiceRequest: submit }),
          ledgerActorFactory: () => ({ icrc2_approve: approve }),
        }),
      );
      const err = await client
        .submitServiceRequest('svc', new Uint8Array([1]), { maxAmount: 0n })
        .catch((e) => e);
      expect(err).toBeInstanceOf(Ic402Error);
      expect(err.paymentNotSent).toBe(true);
      expect(approve).not.toHaveBeenCalled();
      expect(submit).toHaveBeenCalledOnce();
    });

    // Fails on: the ceiling compared with >= (an amount equal to the confirmed one refused), or
    // paidAmount taken from anything but the requirement the SDK approved.
    it('submitServiceRequest pays an amount equal to maxAmount and reports it as paidAmount', async () => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const submit = vi
        .fn()
        .mockResolvedValueOnce({ paymentRequired: [{ ...ICP, amount: 50n, nonce }] })
        .mockResolvedValueOnce({ ok: { jobId: 'job-9' } });
      const client = new Ic402Client(
        makeConfig({
          canisterId: cid,
          autoPayment: true,
          ledger: cid,
          approvalFeeBuffer: 10n,
          actorFactory: mockActorFactory({ submitServiceRequest: submit }),
          ledgerActorFactory: () => ({ icrc2_approve: approve }),
        }),
      );
      const r = await client.submitServiceRequest('svc', new Uint8Array([1]), { maxAmount: 50n });
      expect(r).toEqual({ jobId: 'job-9', paidAmount: 50n });
      expect(approve.mock.calls[0]![0].amount).toBe(60n); // amount + fee, the fee on top
    });
  });

  // The canister names the price, so with no ceiling it would choose what the payer approves.
  describe('no ceiling, no payment', () => {
    const cid = 'aaaaa-aa';
    const nonce = new Uint8Array(32).fill(7);
    const make = (actor: Record<string, unknown>, extra: Partial<Ic402ClientConfig> = {}) => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const client = new Ic402Client(
        makeConfig({
          canisterId: cid,
          autoPayment: true,
          ledger: cid,
          approvalFeeBuffer: 0n,
          actorFactory: mockActorFactory(actor),
          ledgerActorFactory: () => ({ icrc2_approve: approve }),
          ...extra,
        }),
      );
      return { client, approve };
    };

    // Fails on: checkCeiling letting an undefined maxAmount through, or testing only `=== undefined`
    // (5000n > NaN is false).
    it('call() and submitServiceRequest() refuse a price when maxAmount is missing', async () => {
      const priced = vi
        .fn()
        .mockResolvedValue({ paymentRequired: [{ ...ICP, amount: 5_000n, nonce }] });
      const { client, approve } = make({ paid: priced, submitServiceRequest: priced });
      const nan = { maxAmount: NaN } as unknown as { maxAmount: bigint };
      for (const attempt of [
        () => client.call('paid', [[]]),
        () => client.call('paid', [[]], undefined, nan),
        () => client.submitServiceRequest('svc', new Uint8Array([1])),
        () => client.submitServiceRequest('svc', new Uint8Array([1]), nan),
      ]) {
        const e = await attempt().catch((x) => x);
        expect(e).toBeInstanceOf(Ic402Error);
        expect(e.kind).toBe('config_error');
        expect(e.message).toContain('asks 5000');
        expect(e.message).toContain('nothing was paid');
        expect(e.message).toContain('maxAmount');
        expect(e.paymentNotSent).toBe(true);
        expect(e.retryable).toBe(false);
      }
      expect(approve).not.toHaveBeenCalled();
      expect(priced).toHaveBeenCalledTimes(4); // the unpaid request only, never a paid one
    });

    // Fails on: maxDeposit falling back to the canister's suggestedDeposit.
    it('openSession() refuses without a maxDeposit from the call or config.sessions', async () => {
      const openSession = vi.fn().mockResolvedValue({ ok: { id: 's', deposited: 10_000n } });
      const actor = { requestSession: async () => ({ suggestedDeposit: 10_000n }), openSession };
      const { client, approve } = make(actor);
      const e = await client.openSession({}, testSigner).catch((x) => x);
      expect(e).toBeInstanceOf(Ic402Error);
      expect(e.kind).toBe('config_error');
      expect(e.message).toContain('suggests a deposit of 10000');
      expect(e.message).toContain('nothing was paid');
      expect(e.message).toContain('maxDeposit');
      expect(e.paymentNotSent).toBe(true);
      expect(approve).not.toHaveBeenCalled();
      expect(openSession).not.toHaveBeenCalled();

      const capped = make(actor, { sessions: { maxDeposit: 4_000n } });
      await capped.client.openSession({}, testSigner);
      expect(capped.approve.mock.calls[0]![0].amount).toBe(4_000n);
      expect(openSession.mock.calls[0]![0].maxDeposit).toBe(4_000n);
    });
  });

  // The canister picks the rail by the network alone. An EVM session is paid by the EIP-3009
  // authorization, and an ICRC-2 approval beside it would stand as a second deposit; on an ICP
  // network the canister ignores the EVM fields and pulls an ICP deposit instead.
  describe('openSession takes the rail from the network', () => {
    const authorization = {
      from: '0x1',
      to: '0x2',
      value: 10_000n,
      validAfter: 0n,
      validBefore: 9n,
      nonce: [0],
      v: 27,
      r: [0],
      s: [0],
    };
    const evmNetwork = 'eip155:8453';
    const make = (network: string) => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const openSession = vi.fn().mockResolvedValue({ ok: { id: 's', deposited: 10_000n } });
      const client = new Ic402Client(
        makeConfig({
          canisterId: 'aaaaa-aa',
          network,
          autoPayment: true,
          ledger: 'aaaaa-aa',
          actorFactory: mockActorFactory({
            requestSession: async () => ({ network: 'icp:1', suggestedDeposit: 10_000n }),
            openSession,
          }),
          ledgerActorFactory: () => ({ icrc1_fee: async () => 10n, icrc2_approve: approve }),
        }),
      );
      return { client, approve, openSession };
    };

    // Fails on: the rail read from evmTxHash alone (the first three approve), or the network from
    // only one of its two places.
    it('approves nothing on the ICP ledger for an EVM session', async () => {
      for (const [prefs, network] of [
        [{ evmNetwork, evmSender: '0x1', authorization }, 'icp:1'],
        [{ authorization }, evmNetwork],
        [{}, evmNetwork],
        [{ evmNetwork, authorization, evmTxHash: '0xabc' }, 'icp:1'],
      ] as const) {
        const { client, approve, openSession } = make(network);
        await client.openSession({ ...prefs, maxDeposit: 10_000n }, testSigner);
        expect(approve).not.toHaveBeenCalled();
        const sig = openSession.mock.calls[0]![1];
        expect(sig.network).toBe(evmNetwork);
        expect(sig.authorization).toHaveLength('authorization' in prefs ? 1 : 0);
        expect(new TextDecoder().decode(new Uint8Array(sig.signature))).toBe(
          'evmTxHash' in prefs ? '0xabc' : '',
        );
      }
    });

    // Fails on: only maxDeposit checked, while the canister can take the whole signed value.
    it('refuses an authorization for more than maxDeposit', async () => {
      for (const value of [10_001n, '10001']) {
        const { client, openSession } = make(evmNetwork);
        const e = await client
          .openSession(
            { authorization: { ...authorization, value } as never, maxDeposit: 10_000n },
            testSigner,
          )
          .catch((x) => x);
        expect(e).toBeInstanceOf(Ic402Error);
        expect(e.message).toContain('above maxDeposit 10000');
        expect(e.paymentNotSent).toBe(true);
        expect(openSession).not.toHaveBeenCalled();
      }
    });

    // Fails on: a demand for 0 paid, which costs two ledger fees each time and passes maxAmount 0n.
    it('refuses a demand for a payment of 0', async () => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const zero = async () => ({
        paymentRequired: [{ ...ICP, amount: 0n, nonce: new Uint8Array(32) }],
      });
      const client = new Ic402Client(
        makeConfig({
          canisterId: 'aaaaa-aa',
          autoPayment: true,
          ledger: 'aaaaa-aa',
          actorFactory: mockActorFactory({ buy: zero, submitServiceRequest: zero }),
          ledgerActorFactory: () => ({ icrc1_fee: async () => 10n, icrc2_approve: approve }),
        }),
      );
      for (const run of [
        () => client.call('buy', [], undefined, { maxAmount: 0n }),
        () => client.submitServiceRequest('svc', new Uint8Array(), { maxAmount: 5n }),
      ]) {
        const e = await run().catch((x) => x);
        expect(e.message).toContain('asks for a payment of 0');
        expect(e.paymentNotSent).toBe(true);
      }
      expect(approve).not.toHaveBeenCalled();
    });

    // Fails on: an ICP approval left standing beside an EVM-network payment the canister refuses.
    it('call() and submitServiceRequest() approve nothing while the network is EVM', async () => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const paid = vi.fn().mockResolvedValue({
        paymentRequired: [{ ...ICP, amount: 5n, nonce: new Uint8Array(32) }],
      });
      const client = new Ic402Client(
        makeConfig({
          canisterId: 'aaaaa-aa',
          network: evmNetwork,
          autoPayment: true,
          ledger: 'aaaaa-aa',
          actorFactory: mockActorFactory({ buy: paid, submitServiceRequest: paid }),
          ledgerActorFactory: () => ({ icrc1_fee: async () => 10n, icrc2_approve: approve }),
        }),
      );
      for (const run of [
        () => client.call('buy', [], undefined, { maxAmount: 5n }),
        () => client.submitServiceRequest('svc', new Uint8Array(), { maxAmount: 5n }),
      ]) {
        paid.mockClear();
        const e = await run().catch((x) => x);
        expect(e.message).toContain('Automatic payment is ICP only');
        expect(e.paymentNotSent).toBe(true);
        expect(paid).toHaveBeenCalledTimes(1);
      }
      expect(approve).not.toHaveBeenCalled();
    });

    // Fails on: either field sent with an ICP network, where it opens an ICP session.
    it('refuses an authorization or evmTxHash without an EVM network', async () => {
      for (const prefs of [{ authorization }, { evmTxHash: '0xabc' }]) {
        const { client, approve, openSession } = make('icp:1');
        const e = await client
          .openSession({ ...prefs, maxDeposit: 10_000n }, testSigner)
          .catch((x) => x);
        expect(e).toBeInstanceOf(Ic402Error);
        expect(e.kind).toBe('config_error');
        expect(e.message).toContain('Pass evmNetwork');
        expect(e.paymentNotSent).toBe(true);
        expect(approve).not.toHaveBeenCalled();
        expect(openSession).not.toHaveBeenCalled();
      }
    });
  });

  // 2.22.0 (I5): the MCP releases a spend reservation only on errors raised BEFORE the paying call.
  describe('paymentNotSent marks refusals before the paying call (I5)', () => {
    const cid = 'aaaaa-aa';
    const nonce = new Uint8Array(32).fill(7);
    const intent = {
      suggestedDeposit: 10_000n,
      costPerCall: [500n],
      minDeposit: [],
      network: 'icp:1',
      token: 'tok',
      recipient: 'r',
      expiry: 0n,
      description: [],
    };

    // Fails on: submitServiceRequest's approve #Err thrown without paymentNotSent; the unpaid
    // request's {error} thrown without it; a post-payment {error} thrown WITH it.
    it('submitServiceRequest: approve #Err and an unpaid refusal are not-sent; a paid error is not', async () => {
      const make = (submit: unknown, approveResult: unknown) =>
        new Ic402Client(
          makeConfig({
            canisterId: cid,
            autoPayment: true,
            ledger: cid,
            actorFactory: mockActorFactory({ submitServiceRequest: submit }),
            ledgerActorFactory: () => ({
              icrc2_approve: vi.fn().mockResolvedValue(approveResult),
            }),
          }),
        );
      const required = { paymentRequired: [{ ...ICP, amount: 50n, nonce }] };

      const approveErr = await make(vi.fn().mockResolvedValue(required), {
        Err: { InsufficientFunds: null },
      })
        .submitServiceRequest('svc', new Uint8Array([1]), { maxAmount: 50n })
        .catch((e) => e);
      expect(approveErr.paymentNotSent).toBe(true);

      const unpaid = await make(vi.fn().mockResolvedValue({ error: 'Service disabled' }), {
        Ok: 1n,
      })
        .submitServiceRequest('svc', new Uint8Array([1]), { maxAmount: 50n })
        .catch((e) => e);
      expect(unpaid.paymentNotSent).toBe(true);

      const paidSubmit = vi
        .fn()
        .mockResolvedValueOnce(required)
        .mockResolvedValueOnce({ error: 'Payment expired' });
      const paid = await make(paidSubmit, { Ok: 1n })
        .submitServiceRequest('svc', new Uint8Array([1]), { maxAmount: 50n })
        .catch((e) => e);
      expect(paid).toBeInstanceOf(Ic402Error);
      expect(paid.paymentNotSent).toBe(false);
    });

    // Fails on: openSession's approve #Err thrown as a plain Error (no paymentNotSent).
    it('openSession: approve #Err is not-sent; an openSession #err after it is not', async () => {
      const make = (approveResult: unknown, openSession: unknown) =>
        new Ic402Client(
          makeConfig({
            canisterId: cid,
            autoPayment: true,
            ledger: cid,
            approvalFeeBuffer: 0n,
            actorFactory: mockActorFactory({ requestSession: async () => intent, openSession }),
            ledgerActorFactory: () => ({
              icrc2_approve: vi.fn().mockResolvedValue(approveResult),
            }),
          }),
        );
      const approveErr = await make({ Err: { TemporarilyUnavailable: null } }, vi.fn())
        .openSession({ maxDeposit: 10_000n }, testSigner)
        .catch((e) => e);
      expect(approveErr).toBeInstanceOf(Ic402Error);
      expect(approveErr.paymentNotSent).toBe(true);

      const openErr = await make({ Ok: 1n }, async () => ({ err: 'Insufficient allowance' }))
        .openSession({ maxDeposit: 10_000n }, testSigner)
        .catch((e) => e);
      expect(openErr.paymentNotSent).toBe(false);
    });
  });

  // 2.22.0 (I6): after paying, call() never hands back a non-ok answer as a plain value.
  describe('call() after payment (I6)', () => {
    const cid = 'aaaaa-aa';
    const nonce = new Uint8Array(32).fill(7);
    const paying = (retryAnswer: unknown, approve = vi.fn().mockResolvedValue({ Ok: 1n })) =>
      new Ic402Client(
        makeConfig({
          canisterId: cid,
          autoPayment: true,
          ledger: cid,
          actorFactory: mockActorFactory({
            paidMethod: async (optSig: unknown[]) =>
              optSig.length > 0
                ? retryAnswer
                : { paymentRequired: [{ ...ICP, amount: 10n, nonce }] },
          }),
          ledgerActorFactory: () => ({ icrc2_approve: approve }),
        }),
      );

    // Fails on: the post-payment {error} branch removed (the error came back as a value).
    it('throws a post-payment {error}, fundsMoved when the canister says the payment moved', async () => {
      const err = await paying({
        error:
          'Settlement pending — do NOT retry payment with a new nonce: ledger call rejected after it may have run',
      })
        .call('paidMethod', [[]], undefined, { maxAmount: 10n })
        .catch((e) => e);
      expect(err).toBeInstanceOf(Ic402Error);
      expect(err.fundsMoved).toBe(true);
    });

    // Fails on: the post-payment {paymentRequired} branch removed (a fresh 402 came back as a value).
    it('throws on a fresh paymentRequired after paying, and pays only once', async () => {
      const approve = vi.fn().mockResolvedValue({ Ok: 1n });
      const err = await paying({ paymentRequired: [{ ...ICP, amount: 10n, nonce }] }, approve)
        .call('paidMethod', [[]], undefined, { maxAmount: 10n })
        .catch((e) => e);
      expect(err).toBeInstanceOf(Ic402Error);
      expect(err.kind).toBe('settlement_failed');
      expect(approve).toHaveBeenCalledOnce();
    });
  });

  // The canister's busy answer (2.22.0: #policyDenied("…already in progress — retry this same
  // payment…")) invites the SAME payment again, which the SDK cannot send: a retry approves and pays
  // anew. Only the canister vouches that nothing moved, so its text must not make a paid call
  // retryable; neither flag is set (the MCP keeps its reservation).
  // Fails on: settleError mapping "retry this same payment" to a transient error.
  it('a busy answer to a paid call is not retryable, and neither flag is set', async () => {
    const nonce = new Uint8Array(32).fill(7);
    const submit = vi
      .fn()
      .mockResolvedValueOnce({ paymentRequired: [{ ...ICP, amount: 50n, nonce }] })
      .mockResolvedValueOnce({
        error:
          'Policy: A settlement with this payment is already in progress — retry this same payment in a few seconds; do not pay with a new nonce.',
      });
    const client = new Ic402Client(
      makeConfig({
        canisterId: 'aaaaa-aa',
        autoPayment: true,
        ledger: 'aaaaa-aa',
        actorFactory: mockActorFactory({ submitServiceRequest: submit }),
        ledgerActorFactory: () => ({ icrc2_approve: vi.fn().mockResolvedValue({ Ok: 1n }) }),
      }),
    );
    const err = await client
      .submitServiceRequest('svc', new Uint8Array([1]), { maxAmount: 50n })
      .catch((e) => e);
    expect(err).toBeInstanceOf(Ic402Error);
    expect(err.retryable).toBe(false);
    expect(err.fundsMoved).toBe(false);
    expect(err.paymentNotSent).toBe(false);
  });

  // Option C — the settle boundary tags Ic402Error.fundsMoved when the canister marks the payment as
  // already moved (settle #ok then job failed, or #settlementPending). The MCP keys its refund guard
  // off this flag, so pin it here at the single string-match seam. See docs/decisions/settled-then-job-failed.md.
  describe('funds-moved signal at the settle boundary (Option C)', () => {
    const intent = {
      suggestedDeposit: 10_000n,
      costPerCall: [500n],
      minDeposit: [],
      network: 'icp:1',
      token: 'tok',
      recipient: 'r',
      expiry: 0n,
      description: [],
    };

    it('openSession #settlementPending → Ic402Error.fundsMoved=true (MCP must KEEP the reservation)', async () => {
      const mockActor = {
        requestSession: async () => intent,
        openSession: async () => ({
          err: 'Settlement pending — do NOT retry payment: EVM deposit broadcast but not yet confirmed (tx 0xabc)',
        }),
      };
      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));
      const err = await client.openSession({ maxDeposit: 10_000n }, testSigner).catch((e) => e);
      expect(err).toBeInstanceOf(Ic402Error);
      expect(err.fundsMoved).toBe(true);
      expect(err.retryable).toBe(false);
    });

    // The canister's answer to a deposit authorization that already settled (EvmSender.alreadySettledText).
    // Fails on: the words "do NOT retry payment" no longer read as funds moved.
    it('openSession on a deposit that already settled → fundsMoved=true, not retryable', async () => {
      const mockActor = {
        requestSession: async () => intent,
        openSession: async () => ({
          err: "Settlement pending — do NOT retry payment with a new nonce: This EIP-3009 authorization was already broadcast by this canister in tx 0xfeed and settled there: a receipt was already issued for it (or a session opened on it) and nothing more is owed — do NOT retry payment. It is not sent again, and this answer delivers nothing. If the first answer was lost, give this canister's operator that tx.",
        }),
      };
      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));
      const err = await client.openSession({ maxDeposit: 10_000n }, testSigner).catch((e) => e);
      expect(err).toBeInstanceOf(Ic402Error);
      expect(err.fundsMoved).toBe(true);
      expect(err.retryable).toBe(false);
    });

    it('openSession with a no-funds-moved error → fundsMoved=false (safe to refund the reservation)', async () => {
      const mockActor = {
        requestSession: async () => intent,
        openSession: async () => ({ err: 'Policy: rate limit exceeded' }),
      };
      const client = new Ic402Client(makeConfig({ actorFactory: mockActorFactory(mockActor) }));
      const err = await client.openSession({ maxDeposit: 10_000n }, testSigner).catch((e) => e);
      expect(err).toBeInstanceOf(Ic402Error);
      expect(err.fundsMoved).toBe(false);
    });
  });
});
