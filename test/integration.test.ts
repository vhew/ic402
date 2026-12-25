import { describe, it, expect, beforeAll } from 'vitest';
import { execSync } from 'node:child_process';
import {
  createLocalAgent,
  createExampleActor,
  createLedgerActor,
  getCanisterId,
} from './helpers.js';
import { Actor, HttpAgent } from '@icp-sdk/core/agent';
import { Ed25519KeyIdentity } from '@icp-sdk/core/identity';
import { Principal } from '@icp-sdk/core/principal';
import { encodeVoucherPayload } from '../packages/client/src/voucher.js';
// Wire-form type: annotating the hand-built payloads makes `tsc` flag a missing field (e.g. a
// future opt like v2.5.0's `asset`) at compile time, instead of only at agent-js encode against
// a live replica. The idl-encode-contract test keeps this type honest against the IDL.
import type { PaymentSignatureArg } from '../packages/client/src/idl.js';

/**
 * Integration tests for ic402 example canister.
 *
 * Require a running local replica with deployed canisters:
 *   pnpm setup:local
 *
 * Run with:
 *   pnpm test:integration
 */

describe('ic402 integration', () => {
  let agent: HttpAgent;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  let actor: any;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  let ledger: any;
  let exampleId: string;
  let ledgerId: string;
  let skip = false;
  // The id of the service THIS run registers. registerService auto-assigns svc-N and the
  // counter survives prior demo/test runs, so a literal 'svc-1' on a non-pristine replica is
  // some OTHER service with a different price. Capturing the registered id makes the
  // assertions below deterministic regardless of replica state.
  let testSvcId = '';

  beforeAll(async () => {
    try {
      agent = await createLocalAgent();
      exampleId = getCanisterId('example');
      ledgerId = getCanisterId('ckusdc_ledger');
      actor = createExampleActor(agent, exampleId);
      ledger = createLedgerActor(agent, ledgerId);
    } catch {
      skip = true;
    }
  });

  // Skip-enforcement: this suite returns early (green) when no local replica is reachable,
  // which lets a "no replica" CI run look like it passed without testing anything. Set
  // IC402_REQUIRE_REPLICA=1 (e.g. in a replica-backed CI job) to turn that silent skip into
  // a hard failure. Without the flag, a skip just warns so local `vitest run` stays green.
  it('local replica is reachable (enforced when IC402_REQUIRE_REPLICA=1)', () => {
    if (process.env.IC402_REQUIRE_REPLICA === '1') {
      expect(skip).toBe(false);
    } else if (skip) {
      console.warn(
        '[integration] no local replica — suite SKIPPED. Run `pnpm setup:local` and set IC402_REQUIRE_REPLICA=1 to enforce.',
      );
    }
  });

  // ── Charges ──

  describe('charges', () => {
    it('returns paymentRequired without payment', async () => {
      if (skip) return;
      const result = await actor.search('test query', []);
      expect(result).toHaveProperty('paymentRequired');
      const reqs = result.paymentRequired;
      expect(Array.isArray(reqs)).toBe(true);
      expect(reqs.length).toBeGreaterThan(0);
      expect(reqs[0].scheme).toBe('exact');
      expect(reqs[0].network).toBeDefined();
      expect(reqs[0].nonce).toBeDefined();
    });

    it('includes both ICP and EVM payment options', async () => {
      if (skip) return;
      const result = await actor.search('test', []);
      const reqs = result.paymentRequired;
      const icpReq = reqs.find((r: { network: string }) => r.network === 'icp:1');
      const evmReq = reqs.find((r: { network: string }) => r.network.startsWith('eip155:'));
      expect(icpReq).toBeDefined();
      expect(evmReq).toBeDefined();
    });

    it('settles ICP payment and returns search results', async () => {
      if (skip) return;

      // 1. Get payment requirements (nonce)
      const reqResult = await actor.search('settlement test', []);
      expect(reqResult).toHaveProperty('paymentRequired');
      const reqs = reqResult.paymentRequired;
      const icpReq = reqs.find((r: { network: string }) => r.network === 'icp:1');
      expect(icpReq).toBeDefined();

      // 2. ICRC-2 approve the example canister to spend the required amount
      const approveResult = await ledger.icrc2_approve({
        spender: {
          owner: Principal.fromText(exampleId),
          subaccount: [],
        },
        amount: BigInt(icpReq.amount) + 10_000n, // add buffer for fee
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: [],
      });
      expect(approveResult).toHaveProperty('Ok');

      // 3. Get caller principal from the agent
      const callerPrincipal = await agent.getPrincipal();

      // 4. Call search with payment signature
      const paymentSig: PaymentSignatureArg = {
        scheme: icpReq.scheme,
        network: icpReq.network,
        signature: new Uint8Array(0),
        publicKey: [],
        asset: [],
        sender: callerPrincipal.toText(),
        nonce: icpReq.nonce,
        authorization: [],
      };
      const paidResult = await actor.search('settlement test', [paymentSig]);

      // 5. Verify we got actual search results (not paymentRequired)
      expect(paidResult).toHaveProperty('ok');
      expect(Array.isArray(paidResult.ok)).toBe(true);
    });
  });

  // ── Sessions ──

  describe('sessions', () => {
    it('requestSession returns valid intent', async () => {
      if (skip) return;
      const intent = await actor.requestSession();
      expect(intent.network).toBe('icp:1');
      expect(intent.suggestedDeposit).toBeGreaterThan(0n);
      expect(intent.recipient).toBeDefined();
    });

    it('rejects voucher for nonexistent session', async () => {
      if (skip) return;
      const voucher = {
        sessionId: 'nonexistent',
        cumulativeAmount: 1_000n,
        sequence: 1n,
        signature: new Uint8Array(64),
      };
      const result = await actor.sessionQuery(voucher, 'test');
      expect(result).toHaveProperty('error');
    });

    it('endSession rejects nonexistent session', async () => {
      if (skip) return;
      const result = await actor.endSession('nonexistent');
      // Should return a PaymentResult error variant
      expect(result).toBeDefined();
      const hasError = 'settlementFailed' in result || 'expired' in result;
      expect(hasError).toBe(true);
    });
  });

  // ── 2.17.0: caller-authenticated sessions, settleFrom, AUDIT I6 ──

  // The example actor as `identity` (anonymous when omitted) — a caller that is not the payer.
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const actorAs = async (identity?: Ed25519KeyIdentity): Promise<any> => {
    const a = await HttpAgent.create({
      host: 'http://localhost:4944',
      shouldFetchRootKey: true,
      identity,
    });
    return createExampleActor(a, exampleId);
  };

  describe('2.17.0 caller authentication (replica)', () => {
    const zeroSig = new Uint8Array(64);
    // Exact, expiring approval from the test payer — what @ic402/client does since 2.17.0.
    async function approveExact(amount: bigint): Promise<bigint> {
      const fee: bigint = await ledger.icrc1_fee();
      const r = await ledger.icrc2_approve({
        spender: { owner: Principal.fromText(exampleId), subaccount: [] },
        amount: amount + fee,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: [BigInt(Date.now() + 300_000) * 1_000_000n],
      });
      expect(r).toHaveProperty('Ok');
      return fee;
    }
    async function icpReqFor(query: string) {
      const reqs = (await actor.search(query, [])).paymentRequired;
      return reqs.find((r: { network: string }) => r.network === 'icp:1');
    }
    const icpSig = (req: { nonce: Uint8Array }, sender: string): PaymentSignatureArg => ({
      scheme: 'exact',
      network: 'icp:1',
      signature: new Uint8Array(0),
      publicKey: [],
      asset: [],
      sender,
      nonce: req.nonce,
      authorization: [],
    });

    // I1. Fails on: sessionQuery back to consumeVoucher (the zero-signature call errors); the
    // example's fallback left on (the stranger's signed voucher succeeds); the close fix reverted
    // (endSession returns settlementFailed — the escrow cannot pay consumed + fee); a small-order
    // session key accepted at open.
    it('I1: the session key streams with no signature, a signed voucher from anyone else is refused, and a fully consumed session closes', async () => {
      if (skip) return;
      const key = Ed25519KeyIdentity.generate();
      const deposit = 50_000n;
      const fee = await approveExact(deposit);
      const open = (publicKey: Uint8Array) =>
        actor.openSession(
          { maxDeposit: deposit, autoClose: true, idleTimeout: [] },
          { ...icpSig({ nonce: new Uint8Array(32) }, ''), publicKey: [publicKey] },
        );
      // All zeros is a small-order key anyone can call as: refused before the deposit moves.
      expect(String((await open(new Uint8Array(32))).err)).toMatch(/small-order/);
      const opened = await open(new Uint8Array(key.getPublicKey().toRaw()));
      expect(opened).toHaveProperty('ok');
      const id: string = opened.ok.id;
      const v = (cumulativeAmount: bigint, sequence: bigint, signature = zeroSig) => ({
        sessionId: id,
        cumulativeAmount,
        sequence,
        signature,
      });
      const asKey = await actorAs(key);
      try {
        expect(await asKey.sessionQuery(v(1_000n, 1n), 'q')).toHaveProperty('ok');
        const signed = new Uint8Array(
          await key.sign(encodeVoucherPayload(exampleId, id, 2_000n, 2n)),
        );
        const refused = await (await actorAs()).sessionQuery(v(2_000n, 2n, signed), 'q');
        expect(String(refused.error)).toMatch(/session key/);
        expect(await asKey.sessionQuery(v(deposit, 3n), 'q')).toHaveProperty('ok');
        const closed = await actor.endSession(id);
        expect(closed).toHaveProperty('ok');
        expect(closed.ok.amount).toBe(deposit - fee);
        expect(closed.ok.refunded).toEqual([0n]);
      } finally {
        await actor.endSession(id); // no-op once closed; frees the payer's one session slot on failure
      }
    });

    // S2 (2.22.0). Fails on: sessionQuery serving any increase again (the delta-1 voucher answers
    // ok, so a client pays 1 per query against an advertised costPerCall of 500); refusing the
    // short voucher only after consuming it (the same sequence at the full price is then
    // #invalidSequence).
    it('S2: a voucher paying less than costPerCall is refused and left unconsumed', async () => {
      if (skip) return;
      const cost: bigint = (await actor.requestSession()).costPerCall[0];
      expect(cost).toBe(500n);
      const key = Ed25519KeyIdentity.generate();
      const deposit = 50_000n;
      await approveExact(deposit);
      const opened = await actor.openSession(
        { maxDeposit: deposit, autoClose: true, idleTimeout: [] },
        {
          ...icpSig({ nonce: new Uint8Array(32) }, ''),
          publicKey: [new Uint8Array(key.getPublicKey().toRaw())],
        },
      );
      expect(opened).toHaveProperty('ok');
      const id: string = opened.ok.id;
      const v = (cumulativeAmount: bigint, sequence: bigint) => ({
        sessionId: id,
        cumulativeAmount,
        sequence,
        signature: zeroSig,
      });
      const asKey = await actorAs(key);
      try {
        // consumeVoucherFromAtLeast refuses with #policyDenied and consumes nothing, so the same
        // sequence number is still usable with the right amount.
        expect(String((await asKey.sessionQuery(v(1n, 1n), 'q')).error)).toMatch(/per-call price/);
        expect(await asKey.sessionQuery(v(cost, 1n), 'q')).toHaveProperty('ok');
        expect(String((await asKey.sessionQuery(v(2n * cost - 1n, 2n), 'q')).error)).toMatch(
          /per-call price/,
        );
        expect(await asKey.sessionQuery(v(2n * cost, 2n), 'q')).toHaveProperty('ok');
        // More than the price is the payer's choice and is accepted.
        expect(await asKey.sessionQuery(v(4n * cost, 3n), 'q')).toHaveProperty('ok');
      } finally {
        await actor.endSession(id); // frees the payer's one session slot
      }
    });

    // I2. Fails on: search back to gate.settle (the stranger's settle spends the payer's allowance).
    it("I2: a stranger naming the payer on a Candid path is refused before the ledger, even with the payer's allowance standing", async () => {
      if (skip) return;
      const payer = (await agent.getPrincipal()).toText();
      const req = await icpReqFor('theft');
      await approveExact(BigInt(req.amount));
      const stranger = await (await actorAs()).search('theft', [icpSig(req, payer)]);
      expect(String(stranger.error)).toMatch(/Not authorized/);
      expect(await actor.search('theft', [icpSig(req, payer)])).toHaveProperty('ok');
    });

    // I3 (AUDIT I6). Fails on: the ICP settle back to checkCharge (the junk settles record P's
    // hits, so its own settle is "Rate limit exceeded"). P is fresh (empty window) and unfunded.
    it('I3: junk ICP settles naming a principal do not spend its rate budget', async () => {
      if (skip) return;
      const p = Ed25519KeyIdentity.generate();
      const pText = p.getPrincipal().toText();
      const policy = await actor.getPolicyConfig(); // restored below
      await actor.setPolicy({ ...policy, rateLimitPerMinute: [2n] });
      await actor.setIcpOverHttp(true); // the junk settles go over HTTP, which is opt-in for ICP
      try {
        for (let i = 0; i < 3; i++) {
          const nonce = Buffer.from((await icpReqFor(`junk-${i}`)).nonce).toString('hex');
          const header = JSON.stringify({
            scheme: 'exact',
            network: 'icp:1',
            signature: '00',
            sender: pText,
            nonce,
          });
          const res = await fetch(`http://${exampleId}.raw.localhost:4944/search?q=junk`, {
            headers: { 'x-payment': header },
          });
          expect(res.status).toBe(402); // no allowance: the ledger refuses; no hit recorded
          // ...and it was the ledger: with ICP over HTTP off, settle would refuse first.
          expect((await res.json()).errorReason).not.toBe('invalid_network');
        }
        const asP = await actorAs(p);
        const own = await asP.search('mine', [icpSig(await icpReqFor('mine'), pText)]);
        expect(own).toHaveProperty('paymentRequired'); // the ledger's refusal, not "Rate limit exceeded"
      } finally {
        await actor.setIcpOverHttp(false);
        await actor.setPolicy(policy);
      }
    });

    // I3b (AUDIT I6, the other half). Fails if a SUCCESSFUL ICP settle stops recording its hit
    // (the settle rate limit would silently vanish). At a limit of 3 the payer's own paid
    // searches must be refused within 4 attempts, whatever its window already held.
    it('I3b: successful ICP settles still count against the payer rate limit', async () => {
      if (skip) return;
      const payer = (await agent.getPrincipal()).toText();
      const policy = await actor.getPolicyConfig(); // restored below
      await actor.setPolicy({ ...policy, rateLimitPerMinute: [3n] });
      try {
        let refusal = '';
        for (let i = 0; i < 4 && !refusal; i++) {
          const req = await icpReqFor(`rl-${i}`);
          await approveExact(BigInt(req.amount));
          const r = await actor.search(`rl-${i}`, [icpSig(req, payer)]);
          if ('error' in r) refusal = String(r.error);
          else expect(r).toHaveProperty('ok');
        }
        expect(refusal).toMatch(/Rate limit exceeded/);
      } finally {
        await actor.setPolicy(policy);
      }
    });

    // I4 (2.17.2, reported by EngramX). Fails on: a successful ICP close ending #expired again
    // (the re-close passes the guard, fails to settle the drained escrow and reopens the session).
    // The expiry sweep runs on the example's 60 s timer, so this waits for its refund.
    it('I4: a session the expiry sweep settled cannot be closed again', async () => {
      if (skip) return;
      const key = Ed25519KeyIdentity.generate();
      const asKey = await actorAs(key); // built before the open, so the voucher beats the idle timeout
      const deposit = 50_000n;
      await approveExact(deposit);
      const opened = await actor.openSession(
        { maxDeposit: deposit, autoClose: true, idleTimeout: [5_000_000_000n] }, // 5 s idle
        {
          ...icpSig({ nonce: new Uint8Array(32) }, ''),
          publicKey: [new Uint8Array(key.getPublicKey().toRaw())],
        },
      );
      expect(opened).toHaveProperty('ok');
      const id: string = opened.ok.id;
      const payer = { owner: await agent.getPrincipal(), subaccount: [] };
      try {
        const voucher = {
          sessionId: id,
          cumulativeAmount: 1_000n,
          sequence: 1n,
          signature: zeroSig,
        };
        expect(await asKey.sessionQuery(voucher, 'q')).toHaveProperty('ok');
        const counts = async () => (await actor.health()).sessions; // controller-only
        const countsOpen = await counts();
        const before: bigint = await ledger.icrc1_balance_of(payer);
        let settled = false; // the sweep refunds the remainder to the payer
        for (let i = 0; i < 45 && !settled; i++) {
          await new Promise((r) => setTimeout(r, 2_000));
          settled = (await ledger.icrc1_balance_of(payer)) > before;
        }
        expect(settled).toBe(true);
        const after: bigint = await ledger.icrc1_balance_of(payer);
        // The root cause: the sweep's successful close must end #closed, not #expired.
        const countsBefore = await counts();
        expect(countsBefore.closed).toBeGreaterThan(countsOpen.closed);
        expect(countsBefore.expired).toBeLessThanOrEqual(countsOpen.expired);
        for (const reclose of [actor.endSession, actor.forceCloseSession, actor.endSession]) {
          expect(String((await reclose(id)).settlementFailed)).toMatch(/already closed/);
        }
        // Still terminal: a re-close that reopened the session would raise the open count.
        expect((await counts()).open).toBeLessThanOrEqual(countsBefore.open);
        expect(await ledger.icrc1_balance_of(payer)).toBe(after);
      } finally {
        await actor.endSession(id); // refused once settled; closes it if the test failed early
      }
    }, 150_000);

    // 2.21.0: the realistic unknown outcome — a ledger stopped (mid-upgrade) rejects with
    // CANISTER_ERROR, which cannot be told apart from a trap after the transfer committed. The
    // local ckUSDC ledger is stopped with the icp CLI as local-dev, the deployer that controls it
    // (named explicitly: icp's default identity is machine-wide and may be another project's), and
    // always restarted. The example runs with setLedgerDedup(true).
    const ledgerCmd = (verb: 'stop' | 'start') =>
      execSync(`icp canister ${verb} ckusdc_ledger -e local --identity local-dev`, {
        stdio: 'pipe',
      });
    async function whileLedgerStopped<T>(fn: () => Promise<T>): Promise<T> {
      ledgerCmd('stop');
      try {
        return await fn();
      } finally {
        ledgerCmd('start');
      }
    }

    // With setLedgerDedup on, a charge first asks the ledger for its fee. A stopped ledger fails
    // that query, which moves nothing, so the charge is refused cleanly (a fresh 402) instead of
    // going pending, and the same payment settles once the ledger is back. The re-send of a pending
    // charge (a reject after the fee query) is covered by test/chargededup.test.mo.
    // Fails on: a fee-query failure keeping the nonce locked (the retry reads as pending); the
    // receipt path not consuming the nonce (the third submit is not refused).
    it('2.21.0 a stopped ledger: the charge is refused before any transfer, and the same payment then settles once', async () => {
      if (skip) return;
      const payer = await agent.getPrincipal();
      const req = await icpReqFor('stopped-ledger');
      const fee = await approveExact(BigInt(req.amount));
      const sig = icpSig(req, payer.toText());
      const account = { owner: payer, subaccount: [] };
      const before: bigint = await ledger.icrc1_balance_of(account);
      const refused = await whileLedgerStopped(() => actor.search('stopped-ledger', [sig]));
      expect(refused).toHaveProperty('paymentRequired'); // nothing moved: not a pending charge
      expect(await ledger.icrc1_balance_of(account)).toBe(before);
      expect(await actor.search('stopped-ledger', [sig])).toHaveProperty('ok');
      expect(await ledger.icrc1_balance_of(account)).toBe(before - BigInt(req.amount) - fee);
      expect(await actor.search('stopped-ledger', [sig])).not.toHaveProperty('ok');
      expect(await ledger.icrc1_balance_of(account)).toBe(before - BigInt(req.amount) - fee);
    }, 120_000);

    // 2.21.0: openSession asks the ledger for its fee before pulling the deposit, so a stopped
    // ledger refuses the open cleanly: nothing moves and nothing is parked. (A deposit rejected
    // AFTER a fee query that succeeded parks the session; no test can reach that window — the
    // replica cannot stop the ledger between the two calls, and the interpreter cannot run a
    // successful openSession — so it is covered by review, and test/opendeposit.test.mo pins its
    // reconcile.) Fails on: the fee query dropped (the open parks a session); a failed fee query
    // keeping the open lock (the retry is refused as "already in progress").
    it('2.21.0 a stopped ledger: a session open is refused before the deposit, and nothing is parked', async () => {
      if (skip) return;
      const key = Ed25519KeyIdentity.generate();
      const deposit = 50_000n;
      await approveExact(deposit);
      const account = { owner: await agent.getPrincipal(), subaccount: [] };
      const before: bigint = await ledger.icrc1_balance_of(account);
      const counts = async () => (await actor.health()).sessions; // controller-only
      const closingBefore: bigint = (await counts()).closing;
      const open = () =>
        actor.openSession(
          { maxDeposit: deposit, autoClose: true, idleTimeout: [] },
          {
            ...icpSig({ nonce: new Uint8Array(32) }, ''),
            publicKey: [new Uint8Array(key.getPublicKey().toRaw())],
          },
        );
      const refused = await whileLedgerStopped(open);
      expect(String(refused.err)).toMatch(
        /Settlement failed: Ledger fee query failed before the deposit/,
      );
      expect((await counts()).closing).toBe(closingBefore);
      expect(await ledger.icrc1_balance_of(account)).toBe(before); // the deposit never moved
      const opened = await open(); // the ledger is back; the open lock was released
      expect(opened).toHaveProperty('ok');
      await actor.endSession(opened.ok.id); // frees the payer's session slot
    }, 120_000);
  });

  // ── Content ──

  describe('content', () => {
    it('upload and list content', async () => {
      if (skip) return;
      const data = new TextEncoder().encode('integration test content');
      // ContentStore requires encryption seed initialization (async timer).
      // Poll until ready (seed init depends on raw_rand() which can be slow on local replica).
      let uploadResult;
      for (let attempt = 0; attempt < 10; attempt++) {
        try {
          uploadResult = await actor.uploadContent('int-test-doc', 'text/plain', data);
          break;
        } catch (e) {
          if (attempt === 9) throw e;
          await new Promise((r) => setTimeout(r, 2000));
        }
      }
      // ok or contentAlreadyExists (from previous run)
      expect('ok' in uploadResult || 'contentAlreadyExists' in uploadResult).toBe(true);

      const list = await actor.listContent();
      expect(Array.isArray(list)).toBe(true);
      const found = list.find((e: { id: string }) => e.id === 'int-test-doc');
      expect(found).toBeDefined();
      expect(found.mimeType).toBe('text/plain');
    });

    it('getContent returns paymentRequired without payment', async () => {
      if (skip) return;
      const result = await actor.getContent('int-test-doc', []);
      expect(result).toHaveProperty('paymentRequired');
    });

    // v2: full paid delivery — exercises ContentStore seeding (H-6) and the
    // caller-bound, non-transferable access grant (H-8).
    it('settles payment and delivers content with a grant bound to the caller', async () => {
      if (skip) return;

      // 1. Payment requirement (nonce) for the uploaded doc
      const reqResult = await actor.getContent('int-test-doc', []);
      expect(reqResult).toHaveProperty('paymentRequired');
      const icpReq = reqResult.paymentRequired.find(
        (r: { network: string }) => r.network === 'icp:1',
      );
      expect(icpReq).toBeDefined();

      // 2. ICRC-2 approve
      const approveResult = await ledger.icrc2_approve({
        spender: { owner: Principal.fromText(exampleId), subaccount: [] },
        amount: BigInt(icpReq.amount) + 10_000n,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: [],
      });
      expect(approveResult).toHaveProperty('Ok');

      // 3. Settle via getContent
      const callerPrincipal = await agent.getPrincipal();
      const paymentSig: PaymentSignatureArg = {
        scheme: icpReq.scheme,
        network: icpReq.network,
        signature: new Uint8Array(0),
        publicKey: [],
        asset: [],
        sender: callerPrincipal.toText(),
        nonce: icpReq.nonce,
        authorization: [],
      };
      // SETTLE_CALLER_IS_SENDER: a stranger replaying the payer's signature is refused first.
      const stranger = await actorAs(Ed25519KeyIdentity.generate());
      const stolen = await stranger.getContent('int-test-doc', [paymentSig]);
      expect(String(stolen.error)).toMatch(/Not authorized/);
      // 2.31.0: no sale to the anonymous principal, whose grant would work for everyone.
      const anonymous = await (await actorAs()).getContent('int-test-doc', [paymentSig]);
      expect(String(anonymous.error)).toMatch(/Nothing was charged/);
      const paid = await actor.getContent('int-test-doc', [paymentSig]);
      expect(paid).toHaveProperty('ok');

      // 4. H-8: the grant is bound to the paying caller, and verifyGrant
      // (caller-aware) succeeds for that same identity.
      const grant = paid.ok.grant;
      expect(grant.grantee.toText()).toBe(callerPrincipal.toText());
      const verifyResult = await actor.verifyGrant(grant);
      expect(verifyResult).toHaveProperty('ok');
    });

    // C1 finding 2: a nonce binds amount/token/network but NOT the resource. A nonce minted at
    // the cheap `search` endpoint (1000) must not buy the pricier `getContent` (5000). The fix
    // makes each resource reject a settlement that doesn't cover its own price.
    it('rejects a cheap nonce redeemed at a pricier resource (cross-resource underpayment)', async () => {
      if (skip) return;

      // 1. Mint a CHEAP nonce via search (amount 1000), not getContent (5000).
      const searchReq = await actor.search('underpay probe', []);
      const icpReq = searchReq.paymentRequired.find(
        (r: { network: string }) => r.network === 'icp:1',
      );
      expect(BigInt(icpReq.amount)).toBe(1_000n);

      // 2. Approve + present that cheap nonce to getContent.
      await ledger.icrc2_approve({
        spender: { owner: Principal.fromText(exampleId), subaccount: [] },
        amount: 100_000n,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: [],
      });
      const caller = await agent.getPrincipal();
      const cheapSig: PaymentSignatureArg = {
        scheme: icpReq.scheme,
        network: icpReq.network,
        signature: new Uint8Array(0),
        publicKey: [],
        asset: [],
        sender: caller.toText(),
        nonce: icpReq.nonce,
        authorization: [],
      };
      const result = await actor.getContent('int-test-doc', [cheapSig]);

      // The 1000-nonce must NOT unlock the 5000 content. The gateway now rejects the
      // amount/resource mismatch BEFORE settling (no funds move), rather than after.
      expect(result).toHaveProperty('error');
      const err = result.error.toLowerCase();
      expect(err).toContain('does not match the resource price');
    });

    it('delete content', async () => {
      if (skip) return;
      const result = await actor.deleteContent('int-test-doc');
      expect('ok' in result || 'contentNotFound' in result).toBe(true);
    });
  });

  // ── Services ──

  describe('services', () => {
    it('register and enable a service', async () => {
      if (skip) return;
      const result = await actor.registerService(
        'Integration Test Service',
        'Test service for integration tests',
        { Async: null },
        { Exact: 500n },
        'AutoSettle',
        [],
        [],
        { Poll: null },
        300n,
      );
      expect('ok' in result || ('err' in result && result.err.includes('already exists'))).toBe(
        true,
      );

      // Bind to the id we just registered (or look it up by name if it already existed).
      if ('ok' in result) {
        testSvcId = result.ok;
      } else {
        const all = await actor.listServices();
        const mine = all.find(
          (s: { id: string; name: string }) => s.name === 'Integration Test Service',
        );
        testSvcId = mine?.id ?? '';
      }
      expect(testSvcId).not.toBe('');

      const enableResult = await actor.enableService(testSvcId);
      expect('ok' in enableResult).toBe(true);
    });

    it('list services returns enabled services', async () => {
      if (skip) return;
      const services = await actor.listServices();
      expect(Array.isArray(services)).toBe(true);
      expect(services.length).toBeGreaterThan(0);
      const svc = services.find((s: { name: string }) => s.name === 'Integration Test Service');
      expect(svc).toBeDefined();
      expect(svc.enabled).toBe(true);
    });

    it('submitServiceRequest returns paymentRequired', async () => {
      if (skip) return;
      const result = await actor.submitServiceRequest(
        testSvcId,
        new TextEncoder().encode('test params'),
        [],
      );
      expect(result).toHaveProperty('paymentRequired');
      const reqs = result.paymentRequired;
      expect(Array.isArray(reqs)).toBe(true);
      // A1: the buyer is charged price (500) + ledger fee (10_000) so the canister can settle.
      expect(reqs[0].amount).toBe(10_500n);
    });

    it('quoteServiceRequest returns price + fee + total as a read-only query (C4/A1)', async () => {
      if (skip) return;
      const result = await actor.quoteServiceRequest(testSvcId);
      expect(result).toHaveProperty('ok');
      expect(result.ok.amount).toBe(500n); // service price
      expect(result.ok.fee).toBe(10_000n); // ckUSDC ledger fee
      expect(result.ok.total).toBe(10_500n); // what the buyer actually pays
      expect(result.ok.enabled).toBe(true);
      expect(result.ok.pricingKind).toBe('Exact');
    });

    // 2.22.0: the service routes settled with expectedAmount = null, so settle took whatever the
    // nonce was minted for: a 1,000-unit search nonce bought a 10,500 service (operator paid 0).
    it('rejects a search nonce redeemed at a service (cross-resource underpayment)', async () => {
      if (skip) return;
      const searchReq = await actor.search('service underpay probe', []);
      const icpReq = searchReq.paymentRequired.find(
        (r: { network: string }) => r.network === 'icp:1',
      );
      expect(BigInt(icpReq.amount)).toBe(1_000n);
      await ledger.icrc2_approve({
        spender: { owner: Principal.fromText(exampleId), subaccount: [] },
        amount: 100_000n,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: [],
      });
      const caller = await agent.getPrincipal();
      const cheapSig: PaymentSignatureArg = {
        scheme: icpReq.scheme,
        network: icpReq.network,
        signature: new Uint8Array(0),
        publicKey: [],
        asset: [],
        sender: caller.toText(),
        nonce: icpReq.nonce,
        authorization: [],
      };
      const result = await actor.submitServiceRequest(
        testSvcId,
        new TextEncoder().encode('underpay'),
        [cheapSig],
      );
      // Refused before settling: no funds move and no job is created.
      expect(result).toHaveProperty('error');
      expect(String(result.error)).toContain('does not match the resource price');
    });

    it('registerService refuses an unknown verification method (2.22.0)', async () => {
      if (skip) return;
      // It used to register the service as AutoSettle (operator paid on submit).
      const result = await actor.registerService(
        'Typo Service',
        'misspelt verification',
        { Async: null },
        { Exact: 500n },
        'BuyerConfrim:300',
        [],
        [],
        { Poll: null },
        300n,
      );
      expect(result).toHaveProperty('err');
      expect(String(result.err)).toContain('Unknown verification method');
    });

    it('setEvmPayout refuses a caller that operates no service', async () => {
      if (skip) return;
      const agentOfStranger = await HttpAgent.create({
        identity: Ed25519KeyIdentity.generate(),
        host: 'http://localhost:4944',
        shouldFetchRootKey: true,
      });
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      const idl = ({ IDL }: any) =>
        IDL.Service({
          setEvmPayout: IDL.Func([IDL.Text], [IDL.Variant({ ok: IDL.Null, err: IDL.Text })], []),
        });
      const stranger = Actor.createActor(idl, {
        agent: agentOfStranger,
        canisterId: exampleId,
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
      }) as any;
      const result = await stranger.setEvmPayout('0x' + '11'.repeat(20));
      expect(String(result.err)).toContain('register the service first');
    });

    it('quoteServiceRequest errors for a missing service', async () => {
      if (skip) return;
      const result = await actor.quoteServiceRequest('no-such-service');
      expect(result).toHaveProperty('err');
    });

    it('claim nonexistent job fails', async () => {
      if (skip) return;
      const result = await actor.claimJob('nonexistent-job');
      expect(result).toHaveProperty('err');
    });

    it('getJobStatus returns null for nonexistent job', async () => {
      if (skip) return;
      const result = await actor.getJobStatus('nonexistent-job');
      expect(result).toEqual([]);
    });

    it('getJobResult returns null for nonexistent job', async () => {
      if (skip) return;
      const result = await actor.getJobResult('nonexistent-job');
      expect(result).toEqual([]);
    });

    // A1: the full marketplace lifecycle that the prior suite never exercised — the exact path
    // the ledger-fee bug broke. Buyer pays price + fee, operator fulfils, and the job must reach
    // #Settled, which only happens if settleToOperator actually paid out of the pool (a settle
    // that was short by one fee would roll the job back to #Verified instead).
    it('settles a service job to the operator (buyer pays price + fee)', async () => {
      if (skip) return;
      const params = new TextEncoder().encode('settle-flow params');

      // 1. Probe for the payment requirement (mints a nonce). testSvcId is Exact 500 + AutoSettle,
      //    with the test identity as its operator — so the same identity is buyer and operator.
      const probe = await actor.submitServiceRequest(testSvcId, params, []);
      expect(probe).toHaveProperty('paymentRequired');
      const icpReq = probe.paymentRequired.find((r: { network: string }) => r.network === 'icp:1');
      expect(icpReq).toBeDefined();
      expect(BigInt(icpReq.amount)).toBe(10_500n); // 500 price + 10_000 fee

      // 2. Approve the example canister to pull the charge (+ buffer for the transfer_from fee).
      const approve = await ledger.icrc2_approve({
        spender: { owner: Principal.fromText(exampleId), subaccount: [] },
        amount: BigInt(icpReq.amount) + 100_000n,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: [],
      });
      expect(approve).toHaveProperty('Ok');

      // 3. Pay → a job is created.
      const caller = await agent.getPrincipal();
      const paymentSig: PaymentSignatureArg = {
        scheme: icpReq.scheme,
        network: icpReq.network,
        signature: new Uint8Array(0),
        publicKey: [],
        asset: [],
        sender: caller.toText(),
        nonce: icpReq.nonce,
        authorization: [],
      };
      const stolen = await (await actorAs()).submitServiceRequest(testSvcId, params, [paymentSig]);
      expect(String(stolen.error)).toMatch(/Not authorized/); // a stranger cannot pay as the buyer
      const submitted = await actor.submitServiceRequest(testSvcId, params, [paymentSig]);
      expect(submitted).toHaveProperty('ok');
      const jobId = submitted.ok.jobId;
      // 2.22.0: the job record is for its buyer, operator and controllers; a stranger gets none.
      expect((await actor.getJob(jobId)).length).toBe(1);
      expect(await (await actorAs()).getJob(jobId)).toEqual([]);
      // The job is #Pending, so the job sweep must be at its working cadence: example/main.mo arms
      // it right before gate.settle (createJobFromReceipt is synchronous and cannot). Armed but not
      // active means that call site was dropped, and the job's expiry would wait for the hourly poll.
      expect((await actor.health()).timers.jobExpiryActive).toBe(true);

      // 4. Operator claims and submits a result → AutoSettle runs settleJob → pays the operator.
      const claimed = await actor.claimJob(jobId);
      expect(claimed).toHaveProperty('ok');
      const done = await actor.submitJobResult(jobId, new TextEncoder().encode('result'), [], []);
      expect(done).toHaveProperty('ok');

      // 5. Settle succeeded ⇒ terminal status is Settled (not rolled back to Verified).
      const status = await actor.getJobStatus(jobId);
      expect(status.length).toBe(1);
      expect(status[0]).toHaveProperty('Settled');
      expect((await actor.getJobResult(jobId)).length).toBe(1);
      expect(await (await actorAs()).getJobResult(jobId)).toEqual([]);
    });
  });

  // ── Expiry timers (cycle cost) ──
  //
  // A recurring timer is billed per TICK — the message-execution base fee — no matter what its
  // callback finds, so ic402's two 60s sweeps used to cost a canister ~2.8B cycles/hour whether or
  // not it had ever opened a session or created a job. They now arm only while there is state to
  // sweep. This is the ONLY place that can prove it: `mops test` has no timer system API, so a
  // unit test cannot arm a timer, let alone observe a callback disarming one.
  describe('expiry timers', () => {
    it('the session sweep DISARMS itself once no session is unfinished, while #closed ones are retained', async () => {
      if (skip) return;
      const h0 = await actor.health();
      // Precondition: nothing to sweep. Only a session not yet #closed is work; an #open one left
      // by an earlier run (or a failed test above) correctly keeps the sweep armed.
      const unfinished = h0.sessions.open + h0.sessions.closing + h0.sessions.expired;
      if (unfinished > 0n && process.env.IC402_REQUIRE_REPLICA !== '1') {
        console.warn(
          `[integration] ${unfinished} unfinished session(s) present — sweep is correctly still armed; disarm assertion skipped.`,
        );
        return;
      }
      // On CI's fresh canister the cases above must have finished every session they opened;
      // skipping here would pass without checking the disarm at all.
      expect(unfinished).toBe(0n);
      // 2.17.5: the sessions suite above opened, spent and closed sessions (I1 by the payer, I4 by
      // the sweep). Their #closed records are kept 24h for recoverEscrow, and must NOT hold the 60s
      // sweep for that day (EngramX measured ~3.4B cycles/hour while one was retained).
      if (process.env.IC402_REQUIRE_REPLICA === '1') expect(h0.sessions.closed).toBeGreaterThan(0n);
      // 2.18.0: those closes all refunded cleanly, so nothing is owed (a failed refund leg would show here).
      expect(h0.sessions.refundOwed).toBe(0n);
      // startTimers arms unconditionally at install/upgrade (the init body re-runs BEFORE
      // postupgrade restores stable sessions, so it cannot gate on "are there sessions?"), and the
      // FIRST tick — at most one interval later — is what disarms. Poll rather than assume how
      // long ago this canister was deployed.
      const deadline = Date.now() + 90_000;
      let armed = h0.timers.sessionExpiryArmed;
      while (armed && Date.now() < deadline) {
        await new Promise((r) => setTimeout(r, 5_000));
        armed = (await actor.health()).timers.sessionExpiryArmed;
      }
      expect(armed).toBe(false);
      expect((await actor.health()).sessions.closed).toBe(h0.sessions.closed); // still retained
    }, 120_000);

    it("startTimers still arms the gateway's hourly clean-up (2.19.0 leaves the default alone)", async () => {
      if (skip) return;
      // The example calls startTimers, i.e. startTimersWith({ hourlyGc = true }). A host that
      // passes false sees this false, and must call runMaintenance itself.
      expect((await actor.health()).timers.maintenanceArmed).toBe(true);
    });

    it('the job sweep drops to its idle poll once every job is terminal, and stays armed', async () => {
      if (skip) return;
      const h0 = await actor.health();
      // The service suite above settled a job (its arm site is checked there, while the job was
      // #Pending), so there is terminal job state on this canister, retained 24h for GC.
      expect(h0.jobs.total).toBeGreaterThan(0n);
      const unfinished = h0.jobs.active + h0.jobs.settling;
      if (unfinished > 0n && process.env.IC402_REQUIRE_REPLICA !== '1') {
        console.warn(
          '[integration] unfinished job(s) present — job sweep correctly at its working cadence; assertion skipped.',
        );
        return;
      }
      expect(unfinished).toBe(0n); // as for the sessions above
      // 2.17.5: terminal jobs no longer hold the working cadence; the hourly idle poll (which still
      // runs gcTerminalJobs) takes over. That can take two ticks: the settle test's armExpiryTimer
      // counts as work for the tick after it, so a job created mid-settle is never missed.
      const deadline = Date.now() + 150_000;
      let active = h0.timers.jobExpiryActive;
      while (active && Date.now() < deadline) {
        await new Promise((r) => setTimeout(r, 5_000));
        active = (await actor.health()).timers.jobExpiryActive;
      }
      expect(active).toBe(false);
      const h1 = await actor.health();
      expect(h1.timers.jobExpiryArmed).toBe(true); // the idle poll, not a disarm
      expect(h1.jobs.total).toBe(h0.jobs.total); // still retained
    }, 180_000);
  });

  // ── EVM Signer ──

  describe('evm signer', () => {
    it('signX402Payment returns signed authorization', async () => {
      if (skip) return;
      const result = await actor.signX402Payment(
        84532n,
        '0x036CbD53842c5426634e7929541eC2318f3dCF7e',
        '0x0000000000000000000000000000000000000001',
        100n,
        'USDC',
        '2',
      );
      expect(result).toHaveProperty('ok');
      const ok = result.ok;
      expect(ok.header).toBeDefined();
      expect(typeof ok.header).toBe('string');
      expect(ok.header.length).toBeGreaterThan(100);
      expect(ok.paidAmount).toBe(100n);
      expect(ok.authorization).toBeDefined();
      expect(ok.authorization.from).toMatch(/^0x[0-9a-fA-F]{40}$/);
    });

    it('signErc20Transfer returns signed transaction', async () => {
      if (skip) return;
      const result = await actor.signErc20Transfer(
        84532n,
        '0x036CbD53842c5426634e7929541eC2318f3dCF7e',
        '0x0000000000000000000000000000000000000001',
        1000n,
        0n,
        1000000000n,
        1000000n,
      );
      expect(result).toHaveProperty('ok');
      expect(result.ok.rawTx).toBeDefined();
      expect(result.ok.txHash).toBeDefined();
    });

    it('signEthTransfer returns signed transaction', async () => {
      if (skip) return;
      const result = await actor.signEthTransfer(
        84532n,
        '0x0000000000000000000000000000000000000001',
        1000000000000000n,
        21000n,
        0n,
        1000000000n,
        1000000n,
      );
      expect(result).toHaveProperty('ok');
      expect(result.ok.rawTx).toBeDefined();
    });

    it('signAgentRegistration returns signed transaction', async () => {
      if (skip) return;
      const result = await actor.signAgentRegistration(0n, 1000000000n, 1000000n);
      expect(result).toHaveProperty('ok');
      expect(result.ok.rawTx).toBeDefined();
    });
  });

  // ── Identity ──

  describe('identity', () => {
    it('getAgentCard returns card metadata', async () => {
      if (skip) return;
      const card = await actor.getAgentCard();
      expect(card.name).toBe('KnowledgeBase');
      expect(card.x402Support).toBe(true);
      expect(Array.isArray(card.services)).toBe(true);
      expect(card.services.length).toBeGreaterThan(0);
    });

    it('getEvmAddress returns valid EVM address', async () => {
      if (skip) return;
      const addr = await actor.getEvmAddress();
      expect(typeof addr).toBe('string');
      expect(addr).toMatch(/^0x[0-9a-fA-F]{40}$/);
    });

    it('getAgentId returns null before registration', async () => {
      if (skip) return;
      const result = await actor.getAgentId();
      // Opt encoding: [] means null
      expect(result).toEqual([]);
    });
  });

  // ── EIP-712 Generic Signing ──

  describe('eip-712 signing', () => {
    it('keccak256 hashes correctly', async () => {
      if (skip) return;
      // keccak256("") = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470
      const result = await actor.keccak256([]);
      expect(result).toBeInstanceOf(Uint8Array);
      expect(result.length).toBe(32);
      // First byte of keccak256("") is 0xc5
      expect(result[0]).toBe(0xc5);
    });

    it('keccak256 of known string matches expected hash', async () => {
      if (skip) return;
      // keccak256("hello") = 0x1c8aff950685c2ed4bc3174f3472287b56d9517b9c948127319a09a7a36deac8
      const input = Array.from(new TextEncoder().encode('hello'));
      const result = await actor.keccak256(input);
      expect(result[0]).toBe(0x1c);
      expect(result[1]).toBe(0x8a);
    });

    // A query can also be called as an update, which the canister pays for, so an anonymous caller
    // could make it verify signatures at any rate.
    it('the keccak256 and Ed25519 diagnostics refuse a non-controller, as queries and as updates', async () => {
      if (skip) return;
      const stranger = await HttpAgent.create({
        identity: Ed25519KeyIdentity.generate(),
        host: 'http://localhost:4944',
        shouldFetchRootKey: true,
      });
      for (const mode of [['query'], []]) {
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const idl = ({ IDL }: any) => {
          const bytes = IDL.Vec(IDL.Nat8);
          const cost = IDL.Record({ valid: IDL.Bool });
          return IDL.Service({
            keccak256: IDL.Func([bytes], [bytes], mode),
            ed25519Verify: IDL.Func([bytes, bytes, bytes], [IDL.Bool], mode),
            ed25519VerifyCost: IDL.Func([bytes, bytes, bytes], [cost], mode),
          });
        };
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const as = (a: HttpAgent) =>
          Actor.createActor(idl, { agent: a, canisterId: exampleId }) as any;
        await expect(as(stranger).keccak256([])).rejects.toThrow(/controller-only/);
        await expect(as(stranger).ed25519Verify([], [], [])).rejects.toThrow(/controller-only/);
        await expect(as(stranger).ed25519VerifyCost([], [], [])).rejects.toThrow(/controller-only/);
        expect(await as(agent).ed25519Verify([], [], [])).toBe(false); // a controller still can
      }
    });

    it('signTypedData returns valid signature', async () => {
      if (skip) return;
      // Use a simple domain separator and struct hash (32 bytes each)
      const domainSep = new Array(32).fill(0);
      domainSep[0] = 0xab;
      const structHash = new Array(32).fill(0);
      structHash[0] = 0xcd;

      const result = await actor.signTypedData(domainSep, structHash);
      expect(result).toHaveProperty('ok');
      const ok = result.ok;
      expect(ok.signature).toBeDefined();
      expect(typeof ok.signature).toBe('string');
      expect(ok.signature.length).toBe(132); // 0x + 130 hex chars (65 bytes)
      expect(ok.signer).toMatch(/^0x[0-9a-fA-F]{40}$/);
      expect(ok.digest).toBeDefined();
      expect(ok.v).toBeGreaterThanOrEqual(27);
      expect(ok.v).toBeLessThanOrEqual(28);
      expect(ok.r).toBeDefined();
      expect(ok.s).toBeDefined();
    });

    it('signTypedData signer matches getEvmAddress', async () => {
      if (skip) return;
      const evmAddr = await actor.getEvmAddress();
      const domainSep = new Array(32).fill(1);
      const structHash = new Array(32).fill(2);

      const result = await actor.signTypedData(domainSep, structHash);
      expect(result.ok.signer.toLowerCase()).toBe(evmAddr.toLowerCase());
    });

    it('different inputs produce different signatures', async () => {
      if (skip) return;
      const domainSep = new Array(32).fill(0);

      const hash1 = new Array(32).fill(0);
      hash1[0] = 1;
      const hash2 = new Array(32).fill(0);
      hash2[0] = 2;

      const sig1 = await actor.signTypedData(domainSep, hash1);
      const sig2 = await actor.signTypedData(domainSep, hash2);

      expect(sig1.ok.signature).not.toBe(sig2.ok.signature);
      expect(sig1.ok.digest).not.toBe(sig2.ok.digest);
    });

    it('full EIP-712 flow: domain + type hash + sign', async () => {
      if (skip) return;
      // Build EIP-712 hashes client-side (same pattern as production use)
      const { keccak_256 } = await import('@noble/hashes/sha3.js');
      const enc = (s: string) => new TextEncoder().encode(s);
      const uint256 = (n: number) => {
        const b = new Uint8Array(32);
        let v = n;
        for (let i = 31; i >= 0 && v > 0; i--) {
          b[i] = v & 0xff;
          v = Math.floor(v / 256);
        }
        return b;
      };
      const concat = (...a: Uint8Array[]) => {
        const out = new Uint8Array(a.reduce((s, x) => s + x.length, 0));
        let off = 0;
        for (const x of a) {
          out.set(x, off);
          off += x.length;
        }
        return out;
      };

      // Domain separator
      const domainTypeHash = keccak_256(
        enc('EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)'),
      );
      const domainSep = keccak_256(
        concat(
          domainTypeHash,
          keccak_256(enc('TestExchange')),
          keccak_256(enc('1')),
          uint256(84532),
          new Uint8Array(32),
        ),
      );
      expect(domainSep.length).toBe(32);

      // Struct hash
      const actionTypeHash = keccak_256(enc('PlaceOrder(string asset,uint256 size)'));
      const structHash = keccak_256(
        concat(actionTypeHash, keccak_256(enc('BTC-PERP')), uint256(100)),
      );

      // Sign via canister — only this call touches tECDSA
      const result = await actor.signTypedData(Array.from(domainSep), Array.from(structHash));
      expect(result).toHaveProperty('ok');
      expect(result.ok.signer).toMatch(/^0x[0-9a-fA-F]{40}$/);
      expect(result.ok.signature.length).toBe(132);
    });
  });

  // ── HTTP Gateway ──

  describe('http gateway', () => {
    it('/ returns canister info (free)', async () => {
      if (skip) return;
      const response = await fetch(`http://${exampleId}.raw.localhost:4944/`);
      expect(response.ok).toBe(true);
      const body = await response.json();
      expect(body.name).toBe('KnowledgeBase');
      expect(body.x402Support).toBe(true);
    });

    it('/content/<id> returns 402 with payment options', async () => {
      if (skip) return;
      // Upload content first (poll until seed initialized)
      for (let attempt = 0; attempt < 10; attempt++) {
        try {
          await actor.uploadContent('http-test', 'text/plain', new TextEncoder().encode('test'));
          break;
        } catch (e) {
          if (attempt === 9) throw e;
          await new Promise((r) => setTimeout(r, 2000));
        }
      }

      const response = await fetch(`http://${exampleId}.raw.localhost:4944/content/http-test`);
      expect(response.status).toBe(402);

      const body = await response.json();
      expect(body.x402Version).toBeDefined();
      expect(Array.isArray(body.accepts)).toBe(true);
      expect(body.accepts.length).toBeGreaterThan(0);
      expect(body.accepts[0].scheme).toBe('exact');

      // Clean up
      await actor.deleteContent('http-test');
    });

    // I7 (2.22.0). Fails on: httpContentRefusal without its chunked check (multi-chunk content is
    // sold over HTTP, then answered with no grant to fetch the chunks with) or without its
    // completeness check (an unfinished upload is sold, then "Read failed"); getContent without
    // its completeness check (the paid call settles before failing: the payer's balance drops).
    it('I7: multi-chunk content over HTTP and unfinished uploads are refused before any payment', async () => {
      if (skip) return;
      const run = Date.now().toString(36);
      const [whole, chunked, partial] = ['whole', 'chunked', 'partial'].map(
        (k) => `i7-${k}-${run}`,
      );
      const enc = (t: string) => new TextEncoder().encode(t);
      // The store refuses writes until its seed timer has run (see 'upload and list content').
      for (let attempt = 0; attempt < 10; attempt++) {
        try {
          await actor.uploadContent(whole, 'text/plain', enc('whole'));
          break;
        } catch (e) {
          if (attempt === 9) throw e;
          await new Promise((r) => setTimeout(r, 2000));
        }
      }
      try {
        expect(await actor.uploadContentInit(chunked, 'text/plain', 4n, 2n)).toHaveProperty('ok');
        expect(await actor.uploadContentChunk(chunked, 0n, enc('ab'))).toHaveProperty('ok');
        expect(await actor.uploadContentChunk(chunked, 1n, enc('cd'))).toHaveProperty('ok');
        expect(await actor.uploadContentInit(partial, 'text/plain', 4n, 1n)).toHaveProperty('ok');

        const get = (id: string) => fetch(`http://${exampleId}.raw.localhost:4944/content/${id}`);
        const chunkedRes = await get(chunked);
        expect(chunkedRes.status).toBe(501);
        expect((await chunkedRes.json()).error).toMatch(/getContent/);
        const partialRes = await get(partial);
        expect(partialRes.status).toBe(503);
        expect((await partialRes.json()).error).toMatch(/upload incomplete/);
        expect((await get(whole)).status).toBe(402); // complete single-chunk content is still sold

        // Candid: refused at the quote, and with a live payment in hand (a 5000 nonce minted for
        // `whole`, approved) refused before the settle, so the payer's balance does not move.
        expect(String((await actor.getContent(partial, [])).error)).toMatch(/upload incomplete/);
        const req = (await actor.getContent(whole, [])).paymentRequired.find(
          (r: { network: string }) => r.network === 'icp:1',
        );
        const approved = await ledger.icrc2_approve({
          spender: { owner: Principal.fromText(exampleId), subaccount: [] },
          amount: BigInt(req.amount) + 10_000n,
          fee: [],
          memo: [],
          from_subaccount: [],
          created_at_time: [],
          expected_allowance: [],
          expires_at: [],
        });
        expect(approved).toHaveProperty('Ok');
        const payer = await agent.getPrincipal();
        const account = { owner: payer, subaccount: [] };
        const sig: PaymentSignatureArg = {
          scheme: req.scheme,
          network: req.network,
          signature: new Uint8Array(0),
          publicKey: [],
          asset: [],
          sender: payer.toText(),
          nonce: req.nonce,
          authorization: [],
        };
        const before: bigint = await ledger.icrc1_balance_of(account);
        expect(String((await actor.getContent(partial, [sig])).error)).toMatch(/upload incomplete/);
        expect(await ledger.icrc1_balance_of(account)).toBe(before);
        // The same payment still buys content that can be delivered.
        expect(await actor.getContent(whole, [sig])).toHaveProperty('ok');
      } finally {
        for (const id of [whole, chunked, partial]) await actor.deleteContent(id);
      }
    });

    it('/search returns 402', async () => {
      if (skip) return;
      const response = await fetch(`http://${exampleId}.raw.localhost:4944/search?q=test`);
      expect(response.status).toBe(402);
    });

    it('/service/<id> returns 402 or 404', async () => {
      if (skip) return;
      const response = await fetch(
        `http://${exampleId}.raw.localhost:4944/service/${testSvcId || 'svc-1'}`,
      );
      // 402 if the service is registered + enabled, 404 if not
      expect([402, 404]).toContain(response.status);
    });

    it('/job/<id> returns 404 for nonexistent job', async () => {
      if (skip) return;
      const response = await fetch(`http://${exampleId}.raw.localhost:4944/job/nonexistent`);
      expect(response.status).toBe(404);
    });

    it('/nonexistent returns 404', async () => {
      if (skip) return;
      const response = await fetch(`http://${exampleId}.raw.localhost:4944/nonexistent`);
      expect(response.status).toBe(404);
    });
  });

  // ── ZK Verifier ──

  describe('zk verifier', () => {
    it('get_info returns verifier description', async () => {
      if (skip) return;
      let zkId: string;
      try {
        zkId = getCanisterId('zk_verifier');
      } catch {
        expect(process.env.IC402_REQUIRE_REPLICA, 'zk_verifier is not deployed').not.toBe('1');
        return; // not deployed locally
      }

      const { IDL } = await import('@icp-sdk/core/candid');
      const { Actor } = await import('@icp-sdk/core/agent');
      const zkIdl = () =>
        IDL.Service({
          get_info: IDL.Func([], [IDL.Text], ['query']),
        });
      const zkActor = Actor.createActor(zkIdl, { agent, canisterId: zkId });
      const info = await zkActor.get_info();
      expect(typeof info).toBe('string');
      expect(info).toContain('Groth16');
    });
  });

  // ── Policy ──

  describe('policy', () => {
    it('setPolicy updates canister policy', async () => {
      if (skip) return;
      const before = await actor.getPolicyConfig(); // restored below
      const custom = {
        // Never the current value, so that reading it back shows this call's effect.
        maxPerTransaction: [(before.maxPerTransaction[0] ?? 0n) + 1n],
        maxPerDay: [1_000_000n],
        rateLimitPerMinute: [60n],
        maxSessionDeposit: [500_000n],
        maxConcurrentSessions: [2n],
        maxSessionDuration: [86_400_000_000_000n],
        sessionIdleTimeout: [3_600_000_000_000n],
        allowedCallers: [],
        blockedCallers: [],
      };
      try {
        await actor.setPolicy(custom);
        expect(await actor.getPolicyConfig()).toEqual(custom);
      } finally {
        await actor.setPolicy(before);
      }
    });
  });

  // ── x402 v2 HTTP wire format ──

  describe('x402 v2 http', () => {
    const raw = () => `http://${exampleId}.raw.localhost:4944`;

    it('GET a paid resource returns a v2 PaymentRequired challenge', async () => {
      if (skip) return;
      const res = await fetch(`${raw()}/search?q=probe`);
      expect(res.status).toBe(402);
      // v2 header transport: the challenge travels in the base64 PAYMENT-REQUIRED header.
      const hdr = res.headers.get('payment-required');
      expect(hdr).toBeTruthy();
      const fromHeader = JSON.parse(Buffer.from(hdr as string, 'base64').toString('utf8'));
      expect(fromHeader.x402Version).toBe(2);

      const body = await res.json();
      expect(body.x402Version).toBe(2);
      expect(body.error).toBeTruthy();
      expect(typeof body.resource?.url).toBe('string'); // ResourceInfo
      expect(Array.isArray(body.accepts)).toBe(true);
      const evm = body.accepts.find((a: { network: string }) => a.network.startsWith('eip155:'));
      expect(evm).toBeDefined();
      expect(evm.scheme).toBe('exact');
      expect(evm.amount).toBe('1000'); // v2 `amount`, not maxAmountRequired
      expect(evm.payTo).toMatch(/^0x[0-9a-fA-F]{40}$/);
      expect(evm.extra.assetTransferMethod).toBe('eip3009');
      // v1 field name must be gone; non-standard ic402 fields live under extra
      expect(JSON.stringify(body)).not.toContain('maxAmountRequired');
      expect(evm.ic402Nonce).toBeUndefined();
      expect(typeof evm.extra.ic402Nonce).toBe('string');
    });

    it('missing PAYMENT-SIGNATURE on a POST-style retry is reported as such', async () => {
      if (skip) return;
      // No payment header at all → the update path returns the v2 challenge / guidance.
      const res = await fetch(`${raw()}/search?q=x`, { method: 'GET' });
      expect(res.status).toBe(402);
      const body = await res.json();
      expect(body.error).toContain('PAYMENT-SIGNATURE');
    });

    // A paid HTTP /search on the ICP rail (allowance-authenticated): mint a nonce, approve it, and
    // send the legacy X-PAYMENT JSON that `header` builds from the nonce (hex) and the payer.
    // ICP over HTTP is off by default, so callers turn it on (actor.setIcpOverHttp) around this.
    async function paidHttpSearch(q: string, header: (nonce: string, payer: string) => string) {
      const req = (await actor.search('i10', [])).paymentRequired.find(
        (r: { network: string }) => r.network === 'icp:1',
      );
      const approved = await ledger.icrc2_approve({
        spender: { owner: Principal.fromText(exampleId), subaccount: [] },
        amount: BigInt(req.amount) + 10_000n,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: [],
      });
      expect(approved).toHaveProperty('Ok');
      const payer = (await agent.getPrincipal()).toText();
      const nonce = Buffer.from(req.nonce).toString('hex');
      return fetch(`${raw()}/search?q=${q}`, { headers: { 'x-payment': header(nonce, payer) } });
    }

    // I10a (2.22.0). Fails on: extractJsonField requiring `"key":"` with no whitespace again
    // (Python's json.dumps writes `"key": "value"`, and every paid route answered it 400).
    it('I10a: an X-PAYMENT header spaced like Python json.dumps settles', async () => {
      if (skip) return;
      await actor.setIcpOverHttp(true);
      try {
        const res = await paidHttpSearch(
          'spaced',
          (nonce, payer) =>
            `{"scheme": "exact", "network": "icp:1", "signature": "00", "sender": "${payer}", "nonce": "${nonce}"}`,
        );
        expect(res.status).toBe(200);
        expect((await res.json()).results).toContain('Query: spaced');
      } finally {
        await actor.setIcpOverHttp(false);
      }
    });

    // I10b (2.22.0). Fails on: /search interpolating `q` into its JSON unescaped (the body
    // `"Query: x\y"` is not JSON: `\y` is no escape). fetch keeps a backslash in the query raw,
    // and the canister does not percent-decode `q`.
    it('I10b: /search escapes the caller-supplied q in its JSON body', async () => {
      if (skip) return;
      await actor.setIcpOverHttp(true);
      try {
        const res = await paidHttpSearch(
          'x\\y',
          (nonce, payer) =>
            `{"scheme":"exact","network":"icp:1","signature":"00","sender":"${payer}","nonce":"${nonce}"}`,
        );
        expect(res.status).toBe(200);
        expect(JSON.parse(await res.text()).results).toContain('Query: x\\y');
      } finally {
        await actor.setIcpOverHttp(false);
      }
    });

    // I11. Fails on: settle accepting ICP again with setIcpOverHttp off (the anonymous request is
    // served and the payer's approval is spent by a stranger); the HTTP challenge or discovery
    // listing advertising icp:1 while it is off.
    it('I11: with ICP over HTTP off (the default), naming an approver over HTTP spends nothing', async () => {
      if (skip) return;
      const challenge = await (await fetch(`${raw()}/search?q=probe`)).json();
      expect(challenge.accepts.some((a: { network: string }) => a.network === 'icp:1')).toBe(false);
      const listing = await (await fetch(`${raw()}/discovery/resources`)).json();
      expect(JSON.stringify(listing)).not.toContain('"icp:1"');

      // The payer approves for its own Candid payment; a stranger replays it over HTTP first.
      const req = (await actor.search('i11', [])).paymentRequired.find(
        (r: { network: string }) => r.network === 'icp:1',
      );
      const approved = await ledger.icrc2_approve({
        spender: { owner: Principal.fromText(exampleId), subaccount: [] },
        amount: BigInt(req.amount) + 10_000n,
        fee: [],
        memo: [],
        from_subaccount: [],
        created_at_time: [],
        expected_allowance: [],
        expires_at: [],
      });
      expect(approved).toHaveProperty('Ok');
      const payer = (await agent.getPrincipal()).toText();
      const account = { owner: Principal.fromText(payer), subaccount: [] };
      const before: bigint = await ledger.icrc1_balance_of(account);
      const nonce = Buffer.from(req.nonce).toString('hex');
      const res = await fetch(`${raw()}/search?q=stolen`, {
        headers: {
          'x-payment': `{"scheme":"exact","network":"icp:1","signature":"00","sender":"${payer}","nonce":"${nonce}"}`,
        },
      });
      expect(res.status).not.toBe(200);
      expect(await ledger.icrc1_balance_of(account)).toBe(before);
      // The approval and the nonce are intact: the payer's own Candid payment still goes through.
      const own = {
        scheme: 'exact',
        network: 'icp:1',
        signature: new Uint8Array(0),
        publicKey: [],
        asset: [],
        sender: payer,
        nonce: req.nonce,
        authorization: [],
      };
      expect(await actor.search('i11', [own])).toHaveProperty('ok');
    });

    // The example serves no facilitator API: on a public route the caller names the price. The
    // library functions behind it are covered by unit vectors (test/httphandler.test.mo,
    // test/gateway.test.mo).
    it('serves no facilitator routes: /supported, /verify and /settle are 404', async () => {
      if (skip) return;
      expect((await fetch(`${raw()}/supported`)).status).toBe(404);
      for (const path of ['/verify', '/settle']) {
        const res = await fetch(`${raw()}${path}`, { method: 'POST', body: '{}' });
        expect(res.status).toBe(404);
      }
    });

    // The two HTTP methods called on the canister itself, as an attacker can: http_request_update
    // does not have to come through http_request.
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    const httpIdl = ({ IDL }: any) => {
      const req = IDL.Record({
        method: IDL.Text,
        url: IDL.Text,
        headers: IDL.Vec(IDL.Tuple(IDL.Text, IDL.Text)),
        body: IDL.Vec(IDL.Nat8),
      });
      const res = IDL.Record({
        status_code: IDL.Nat16,
        headers: IDL.Vec(IDL.Tuple(IDL.Text, IDL.Text)),
      });
      return IDL.Service({
        http_request: IDL.Func([req], [res], ['query']),
        http_request_update: IDL.Func([req], [res], []),
      });
    };

    it('refuses an oversized request before any work, in the query and in the update', async () => {
      if (skip) return;
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      const http = Actor.createActor(httpIdl, { agent, canisterId: exampleId }) as any;
      const base = { method: 'GET', url: '/search?q=x', headers: [], body: new Uint8Array(0) };
      const longHeader = { ...base, headers: [['payment-signature', 'A'.repeat(16_384)]] };
      const longBody = { ...base, body: new Uint8Array(262_145) };
      // Over the payment header's own limit only: read by no parser, so it is not a payment.
      const badHeader = { ...base, headers: [['payment-signature', 'A'.repeat(8_196)]] };
      for (const method of ['http_request', 'http_request_update']) {
        expect((await http[method](longHeader)).status_code).toBe(431);
        expect((await http[method](longBody)).status_code).toBe(413);
      }
      expect((await http.http_request_update(badHeader)).status_code).toBe(400);
    });

    it('answers with Cache-Control: no-store, from a query and from an update', async () => {
      if (skip) return;
      for (const path of ['/', '/search?q=x', '/no-such-page']) {
        const res = await fetch(`${raw()}${path}`);
        expect(res.headers.get('cache-control'), path).toBe('no-store');
      }
    });

    it('GET /discovery/resources lists paid resources with v2 accepts', async () => {
      if (skip) return;
      const res = await fetch(`${raw()}/discovery/resources`);
      expect(res.status).toBe(200);
      const body = await res.json();
      expect(Array.isArray(body.resources)).toBe(true);
      const search = body.resources.find((r: { resource: string }) =>
        r.resource.endsWith('/search'),
      );
      expect(search).toBeDefined();
      expect(search.x402Version).toBe(2);
      expect(Array.isArray(search.accepts)).toBe(true);
      const evm = search.accepts.find((a: { network: string }) => a.network.startsWith('eip155:'));
      expect(evm.amount).toBe('1000');
      expect(evm.extra.assetTransferMethod).toBe('eip3009');
    });

    // The payments below are authorizations the CANISTER itself signs (signX402Payment), so no
    // external crypto is needed and the EIP-712 domain matches the canister's own chain config.
    const BASE_SEPOLIA_USDC = '0x036CbD53842c5426634e7929541eC2318f3dCF7e';

    it('an HTTP settlement failure returns a v2 SettlementResponse, not a plain error', async () => {
      if (skip) return;
      // 'probe' must exist first: M14 returns 404 for a nonexistent content id BEFORE settling,
      // so without this the handler never reaches the value check this test exercises.
      await actor.uploadContent('probe', 'text/plain', new TextEncoder().encode('probe'));
      // Sign an authorization to the canister for 1000, then present it at /content (needs 5000):
      // settle fails on the value check BEFORE any broadcast, exercising the failure response.
      const canisterAddr = await actor.getEvmAddress();
      const signed = await actor.signX402Payment(
        84532n,
        BASE_SEPOLIA_USDC,
        canisterAddr,
        1000n,
        'USDC',
        '2',
      );
      const res = await fetch(`${raw()}/content/probe`, {
        method: 'GET',
        headers: { 'PAYMENT-SIGNATURE': signed.ok.header as string },
      });
      expect(res.status).toBe(402);
      const s = await res.json();
      expect(s.success).toBe(false);
      expect(typeof s.errorReason).toBe('string');
      expect(s.errorReason.length).toBeGreaterThan(0);
      expect(s.transaction).toBe('');
    });
  });
});
