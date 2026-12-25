import { describe, it, expect, beforeAll, beforeEach } from 'vitest';
import { execSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { keccak_256 } from '@noble/hashes/sha3.js';
import { secp256k1 } from '@noble/curves/secp256k1.js';
import { createLocalAgent, createExampleActor, getCanisterId } from './helpers.js';
import { Actor, HttpAgent } from '@icp-sdk/core/agent';
import { Secp256k1KeyIdentity } from '@icp-sdk/core/identity/secp256k1';
import { IDL } from '@icp-sdk/core/candid';

/**
 * EVM-OUTBOUND hermetic integration tests (production-readiness item B3).
 *
 * Exercises the full outbound rail — real tECDSA signing + RLP encoding inside the
 * example canister, then broadcast → receipt-poll → confirm/park — against a
 * SCRIPTABLE mock of the DFINITY EVM RPC canister (example/evm-rpc-mock). No funded
 * testnet and no HTTPS outcall: every RPC round-trip is answered by the mock, so CI
 * can gate the state machine the demo could only show on a live chain (and can force
 * revert / pending / inconsistent-fee outcomes a real testnet won't produce on demand).
 *
 * Fixture setup (the example must point at the mock, not the real evm_rpc):
 *   pnpm setup:local
 *   bash scripts/setup-evm-outbound.sh
 *
 * Run:
 *   IC402_REQUIRE_EVM_OUTBOUND=1 pnpm exec vitest run test/evm-outbound.test.ts
 */

// sweepEvm is a controller-only operator escape hatch — deliberately NOT in the
// public @ic402/client IDL, so declare the minimal slice this suite drives.
const sweepResult = IDL.Variant({
  confirmed: IDL.Text,
  reverted: IDL.Text,
  pending: IDL.Text,
  err: IDL.Text,
});
const PendingDeposit = IDL.Record({
  txHash: IDL.Text,
  payer: IDL.Principal,
  payerEvmAddress: IDL.Text,
  chainId: IDL.Nat,
  token: IDL.Text,
  amount: IDL.Nat,
  createdAt: IDL.Int,
});
// 2.24.0: settleToSplit's argument and result (mirrors packages/client/src/idl.ts).
const PaymentSignatureIdl = IDL.Record({
  scheme: IDL.Text,
  network: IDL.Text,
  signature: IDL.Vec(IDL.Nat8),
  publicKey: IDL.Opt(IDL.Vec(IDL.Nat8)),
  sender: IDL.Text,
  nonce: IDL.Vec(IDL.Nat8),
  authorization: IDL.Opt(
    IDL.Record({
      from: IDL.Text,
      to: IDL.Text,
      value: IDL.Nat,
      validAfter: IDL.Nat,
      validBefore: IDL.Nat,
      nonce: IDL.Vec(IDL.Nat8),
      v: IDL.Nat8,
      r: IDL.Vec(IDL.Nat8),
      s: IDL.Vec(IDL.Nat8),
    }),
  ),
  asset: IDL.Opt(IDL.Text),
});
const PaymentResultIdl = IDL.Variant({
  ok: IDL.Record({
    id: IDL.Text,
    amount: IDL.Nat,
    token: IDL.Text,
    sender: IDL.Text,
    recipient: IDL.Text,
    network: IDL.Text,
    timestamp: IDL.Int,
    txHash: IDL.Opt(IDL.Text),
    sessionId: IDL.Opt(IDL.Text),
    refunded: IDL.Opt(IDL.Nat),
  }),
  insufficientFunds: IDL.Text,
  invalidSignature: IDL.Text,
  expired: IDL.Text,
  policyDenied: IDL.Text,
  tokenNotAccepted: IDL.Text,
  networkNotSupported: IDL.Text,
  settlementFailed: IDL.Text,
  settlementPending: IDL.Text,
  reputationTooLow: IDL.Nat,
  depositBelowMinimum: IDL.Nat,
});

const exampleIdl = () =>
  IDL.Service({
    sweepEvm: IDL.Func([IDL.Nat, IDL.Text, IDL.Text, IDL.Nat], [sweepResult], []),
    // 2.23.1: lift every EVM payer cooldown (controller-only).
    clearEvmPayerCooldowns: IDL.Func([], [IDL.Nat], []),
    liftEvmPayerCooldown: IDL.Func([IDL.Nat, IDL.Text, IDL.Text], [IDL.Bool], []),
    // 2.23.2: lift a chain's gas stop (controller-only).
    liftEvmGasStop: IDL.Func([IDL.Nat], [IDL.Bool], []),
    // 2.27.0: wait bounds on the library's read calls (controller-only).
    setReadWaits: IDL.Func(
      [IDL.Record({ evmSecs: IDL.Opt(IDL.Nat), ledgerSecs: IDL.Opt(IDL.Nat) })],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    // 2.24.0: split payees (controller-only).
    setEvmSplitCeiling: IDL.Func(
      [IDL.Opt(IDL.Nat)],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    settleToSplit: IDL.Func(
      [PaymentSignatureIdl, IDL.Opt(IDL.Nat), IDL.Text, IDL.Nat],
      [PaymentResultIdl],
      [],
    ),
    // 2.31.0: the inspect filter (controller-only).
    precheckEvmPayment: IDL.Func(
      [PaymentSignatureIdl, IDL.Nat],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      ['query'],
    ),
    // 2.22.0: controller-only recovery endpoints, also absent from the public client IDL.
    reconcileSession: IDL.Func([IDL.Text], [IDL.Variant({ ok: IDL.Text, err: IDL.Text })], []),
    // Controller-only: the limits on opening EVM sessions, and the hold after a restored snapshot.
    setEvmSessionLimits: IDL.Func(
      [IDL.Record({ reopenDelaySeconds: IDL.Nat, maxPerHour: IDL.Opt(IDL.Nat) })],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    listUnfinishedSessions: IDL.Func(
      [],
      [IDL.Vec(IDL.Record({ id: IDL.Text, payerEvmAddress: IDL.Opt(IDL.Text) }))],
      ['query'],
    ),
    checkPayouts: IDL.Func(
      [],
      [IDL.Record({ sessions: IDL.Opt(IDL.Text), jobs: IDL.Opt(IDL.Text) })],
      [],
    ),
    forceResolveSession: IDL.Func([IDL.Text], [IDL.Variant({ ok: IDL.Null, err: IDL.Text })], []),
    resumePayouts: IDL.Func([], [IDL.Record({ sessions: IDL.Bool, jobs: IDL.Bool })], []),
    // 2.34.0: the pause before an upgrade, and charges that got no receipt (controller-only).
    pauseMoney: IDL.Func([IDL.Bool], [], []),
    moneyInFlight: IDL.Func(
      [],
      [
        IDL.Record({
          paused: IDL.Bool,
          payments: IDL.Nat,
          jobPayouts: IDL.Nat,
          evmDeposits: IDL.Nat,
        }),
      ],
      ['query'],
    ),
    listUnconfirmedCharges: IDL.Func(
      [],
      [
        IDL.Vec(
          IDL.Record({
            chainId: IDL.Nat,
            token: IDL.Text,
            from: IDL.Text,
            to: IDL.Text,
            amount: IDL.Nat,
            authNonce: IDL.Vec(IDL.Nat8),
            txHash: IDL.Opt(IDL.Text),
            since: IDL.Nat,
          }),
        ),
      ],
      ['query'],
    ),
    // 2.34.0: a buyer paying from an EVM address reads and disputes with a wallet signature.
    getJobResultEvm: IDL.Func(
      [IDL.Text, IDL.Vec(IDL.Nat8)],
      [IDL.Variant({ ok: IDL.Opt(IDL.Vec(IDL.Nat8)), err: IDL.Text })],
      ['query'],
    ),
    disputeJobEvm: IDL.Func(
      [IDL.Text, IDL.Vec(IDL.Nat8), IDL.Text],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    resolveDispute: IDL.Func(
      [IDL.Text, IDL.Bool],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    setEvmPayout: IDL.Func([IDL.Text], [IDL.Variant({ ok: IDL.Null, err: IDL.Text })], []),
    setGatewayDerivationPath: IDL.Func(
      [IDL.Vec(IDL.Vec(IDL.Nat8))],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    listPendingEvmDeposits: IDL.Func([], [IDL.Vec(PendingDeposit)], ['query']),
    reconcileEvmDeposit: IDL.Func(
      [IDL.Text],
      [
        IDL.Variant({
          refunded: IDL.Text,
          reverted: IDL.Null,
          stillPending: IDL.Null,
          notFound: IDL.Null,
          err: IDL.Text,
        }),
      ],
      [],
    ),
  });

const ReceiptMode = IDL.Variant({
  confirmed: IDL.Null,
  reverted: IDL.Null,
  pendingThenConfirmed: IDL.Nat,
  inconsistent: IDL.Null,
  error: IDL.Null,
  undecodable: IDL.Null,
});
const FeeMode = IDL.Variant({
  consistent: IDL.Null,
  inconsistentOutlier: IDL.Null,
  inconsistentApart: IDL.Null,
  unavailable: IDL.Null,
});
const SendMode = IDL.Variant({
  ok: IDL.Null,
  nonceTooHigh: IDL.Null,
  nonceTooLow: IDL.Null,
  insufficientFunds: IDL.Null,
  insufficientFundsInconsistent: IDL.Null,
  undecodable: IDL.Null,
});
const AuthStateMode = IDL.Variant({
  unused: IDL.Null,
  used: IDL.Null,
  error: IDL.Null,
  undecodable: IDL.Null,
});
const SimulationMode = IDL.Variant({
  ok: IDL.Null,
  reverted: IDL.Null,
  revertedInconsistent: IDL.Null,
  revertedUsed: IDL.Null,
  revertedSilent: IDL.Null,
  inconsistent: IDL.Null,
  error: IDL.Null,
});
// The token's EIP-3009 events (eth_getLogs) after a reverted transfer whose authorization reads used.
const LogsMode = IDL.Variant({
  none: IDL.Null,
  cancelled: IDL.Null,
  cancelledOther: IDL.Null,
  executed: IDL.Nat,
  error: IDL.Null,
  inconsistent: IDL.Null,
});
// 2.27.0: the pending-nonce read once a tx has been sent (the re-read after a gas refusal).
const NonceRereadMode = IDL.Variant({
  ok: IDL.Null,
  error: IDL.Null,
  inconsistent: IDL.Null,
  hold: IDL.Null,
});
const BlockTag = IDL.Variant({
  Earliest: IDL.Null,
  Safe: IDL.Null,
  Finalized: IDL.Null,
  Latest: IDL.Null,
  Number: IDL.Nat,
  Pending: IDL.Null,
});
const GetLogsArgs = IDL.Record({
  fromBlock: IDL.Opt(BlockTag),
  toBlock: IDL.Opt(BlockTag),
  addresses: IDL.Vec(IDL.Text),
  topics: IDL.Opt(IDL.Vec(IDL.Vec(IDL.Text))),
});
const mockIdl = () =>
  IDL.Service({
    setReceiptMode: IDL.Func([ReceiptMode], [], []),
    setFeeMode: IDL.Func([FeeMode], [], []),
    setSendMode: IDL.Func([SendMode], [], []),
    setPendingNonce: IDL.Func([IDL.Opt(IDL.Nat)], [], []),
    setLatestNonce: IDL.Func([IDL.Nat], [], []),
    setAuthStateMode: IDL.Func([AuthStateMode], [], []),
    reset: IDL.Func([], [], []),
    sentTxCount: IDL.Func([], [IDL.Nat], ['query']),
    getSentTxs: IDL.Func([], [IDL.Vec(IDL.Text)], ['query']),
    getReceiptPolls: IDL.Func([], [IDL.Nat], ['query']),
    getEthCalls: IDL.Func([], [IDL.Nat], ['query']),
    setSimulationMode: IDL.Func([SimulationMode], [], []),
    setLogsMode: IDL.Func([LogsMode], [], []),
    getLogsCalls: IDL.Func([], [IDL.Nat], ['query']),
    getLastLogsFilter: IDL.Func([], [IDL.Opt(GetLogsArgs)], ['query']),
    getLastReceiptHash: IDL.Func([], [IDL.Opt(IDL.Text)], ['query']),
    setHoldSimulations: IDL.Func([IDL.Bool], [], []),
    setNonceRereadMode: IDL.Func([NonceRereadMode], [], []),
    setHoldReceipts: IDL.Func([IDL.Bool], [], []),
    setNonceReadFails: IDL.Func([IDL.Bool], [], []),
    getSimulations: IDL.Func([], [IDL.Nat], ['query']),
    getLastSimulation: IDL.Func(
      [],
      [
        IDL.Opt(
          IDL.Record({
            to: IDL.Opt(IDL.Text),
            from: IDL.Opt(IDL.Text),
            gas: IDL.Opt(IDL.Nat),
            input: IDL.Text,
          }),
        ),
      ],
      ['query'],
    ),
  });

// A signed EIP-1559 tx (0x02 || rlp([chainId, nonce, maxPriorityFee, maxFee, gasLimit, to, value,
// data, accessList, yParity, r, s])), read here with another library than the canister's: a minimal
// RLP walk, noble's keccak256 and noble's signer recovery.
type Tx = {
  chainId: bigint;
  gasLimit: bigint;
  to: string;
  value: bigint;
  data: string;
  from: string;
  hash: string;
};
function decodeTx(rawTx: string): Tx {
  const all = Uint8Array.from(Buffer.from(rawTx.replace(/^0x/, ''), 'hex'));
  expect(all[0]).toBe(2);
  // One item: where its payload starts and ends.
  const item = (at: number): [number, number] => {
    const c = all[at];
    const len = (n: number) => all.slice(at + 1, at + 1 + n).reduce((a, x) => a * 256 + x, 0);
    if (c < 0x80) return [at, at + 1];
    if (c <= 0xb7) return [at + 1, at + 1 + (c - 0x80)];
    if (c <= 0xbf) return [at + 1 + (c - 0xb7), at + 1 + (c - 0xb7) + len(c - 0xb7)];
    if (c <= 0xf7) return [at + 1, at + 1 + (c - 0xc0)];
    return [at + 1 + (c - 0xf7), at + 1 + (c - 0xf7) + len(c - 0xf7)];
  };
  const [start, end] = item(1);
  expect(end).toBe(all.length);
  const items: Uint8Array[] = [];
  let unsignedEnd = 0; // where the nine signed fields end
  for (let p = start; p < end;) {
    const [a, b] = item(p);
    items.push(all.slice(a, b));
    p = b;
    if (items.length === 9) unsignedEnd = p;
  }
  expect(items.length).toBe(12);
  const n = (x: Uint8Array) => x.reduce((a, y) => a * 256n + BigInt(y), 0n);
  const hex = (x: Uint8Array) => '0x' + Buffer.from(x).toString('hex');
  const body = all.slice(start, unsignedEnd);
  const size = body.length;
  const head =
    size < 56 ? [0xc0 + size] : size < 256 ? [0xf8, size] : [0xf9, size >> 8, size & 255];
  const signedHash = keccak_256(Uint8Array.from([2, ...head, ...body]));
  const signer = new secp256k1.Signature(n(items[10]), n(items[11]), Number(n(items[9])))
    .recoverPublicKey(signedHash)
    .toBytes(false);
  return {
    chainId: n(items[0]),
    gasLimit: n(items[4]),
    to: hex(items[5]),
    value: n(items[6]),
    data: hex(items[7]),
    from: hex(keccak_256(signer.slice(1)).slice(12)),
    hash: hex(keccak_256(all)),
  };
}
// The calldata of ERC-20 transfer(to, amount), written out.
const transferData = (to: string, amount: bigint) =>
  '0xa9059cbb' +
  to.toLowerCase().replace(/^0x/, '').padStart(64, '0') +
  amount.toString(16).padStart(64, '0');

const hexBytes = (h: string) => Uint8Array.from(Buffer.from(h.replace(/^0x/, ''), 'hex'));

// Base mainnet — EvmRpc.rpcServices supports it; the mock ignores service selection.
const CHAIN_ID = 8453n;
const USDC = '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913';
const TO = '0x0000000000000000000000000000000000000001';
const AMOUNT = 1000n;
const NO_LIMITS = { reopenDelaySeconds: 0n, maxPerHour: [] as [] | [bigint] };

describe('ic402 EVM outbound (hermetic, mock EVM-RPC)', () => {
  let agent: HttpAgent;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  let example: any;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  let mock: any;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  let full: any; // the example through the public client IDL (signX402Payment, openSession, …)
  let exampleId = '';
  let skip = false;

  beforeAll(async () => {
    try {
      agent = await createLocalAgent();
      exampleId = getCanisterId('example');
      const mockId = getCanisterId('evm_rpc_mock'); // throws if the fixture isn't deployed
      example = Actor.createActor(exampleIdl, { agent, canisterId: exampleId });
      mock = Actor.createActor(mockIdl, { agent, canisterId: mockId });
      full = createExampleActor(agent, exampleId);
    } catch {
      skip = true;
      return;
    }
    // A freshly installed example derives its EVM address by a timer; until then it takes no payment.
    await until(async () => (await full.gatewayRecipient()).length === 1);
    // The snapshot test of an earlier run stays in the canister's history, and a reinstall holds
    // payouts for it, as it should.
    await example.checkPayouts();
    await example.resumePayouts();
  });

  // Skip-enforcement: this suite needs the example RE-POINTED at the mock (a plain
  // `pnpm setup:local` wires the REAL evm_rpc), so it keys off its OWN flag — NOT
  // IC402_REQUIRE_REPLICA, which the test-integration job sets without this fixture.
  // Without the flag a missing fixture just warns, so `vitest run` stays green locally.
  it('mock EVM-RPC fixture is deployed (enforced when IC402_REQUIRE_EVM_OUTBOUND=1)', () => {
    if (process.env.IC402_REQUIRE_EVM_OUTBOUND === '1') {
      expect(skip).toBe(false);
    } else if (skip) {
      console.warn(
        '[evm-outbound] mock fixture not deployed — suite SKIPPED. Run `pnpm setup:local` then `bash scripts/setup-evm-outbound.sh`.',
      );
    }
  });

  // 2.23.1: most payments in this suite come from one payer (the canister signs for itself), and a
  // sent transfer that reverts or stays unconfirmed cools that payer down (an hour, or 5 minutes).
  // Several tests do that on purpose, so every test starts with no payer cooling down.
  beforeEach(async () => {
    if (skip) return;
    await example.clearEvmPayerCooldowns();
    await example.liftEvmGasStop(CHAIN_ID); // 2.23.2: an InsufficientFunds test stops the chain
    // Most sessions here come from one wallet, one after another: no limits, except in their own tests.
    await example.setEvmSessionLimits(NO_LIMITS);
  });

  const sweep = () => example.sweepEvm(CHAIN_ID, USDC, TO, AMOUNT);
  // The n-th tx sent since the mock's reset, and its hash (which the mock answers too, as the real
  // EVM-RPC canister does).
  const sentTx = async (n: number) => decodeTx((await mock.getSentTxs())[n - 1]);
  const sendHash = async (n: number) => (await sentTx(n)).hash;

  it('confirmed receipt (status=1) → #confirmed, and a real signed tx was broadcast exactly once', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ confirmed: null });
    const res = await sweep();
    expect(res).toHaveProperty('confirmed');
    // Broadcast genuinely happened (not a no-op) AND exactly once — and the bytes the canister
    // handed us are a real signed RLP tx (hex), proving the tECDSA-sign + RLP path actually ran.
    const sent: string[] = await mock.getSentTxs();
    expect(sent.length).toBe(1);
    // The money: this token, this payee, this amount, from the canister's own address (vacuous-tests-1).
    const tx = decodeTx(sent[0]);
    expect(tx).toMatchObject({
      chainId: CHAIN_ID,
      to: USDC.toLowerCase(),
      value: 0n,
      data: transferData(TO, AMOUNT),
      from: ((await full.gatewayRecipient())[0] as string).toLowerCase(),
    });
    expect(res.confirmed).toBe(tx.hash);
    expect(await mock.getReceiptPolls()).toBe(1n); // confirmed on the first poll
  });

  it('2.22.0: an ERC-20 transfer is signed with a 100_000 gas limit (65_000 left <10% for a first-time recipient)', async () => {
    if (skip) return;
    await mock.reset();
    const res = await sweep();
    expect(res).toHaveProperty('confirmed');
    const sent: string[] = await mock.getSentTxs();
    expect(decodeTx(sent[0]).gasLimit).toBe(100_000n);
  });

  it('reverted receipt (status=0) → #reverted, with the tx still broadcast once', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ reverted: null });
    const res = await sweep();
    expect(res).toHaveProperty('reverted');
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('never-mined within the poll budget → #pending (caller must not deliver value)', async () => {
    if (skip) return;
    await mock.reset();
    // 99 ≫ the 4-poll confirm budget → every poll returns null (not yet mined).
    await mock.setReceiptMode({ pendingThenConfirmed: 99n });
    const res = await sweep();
    expect(res).toHaveProperty('pending');
    expect(await mock.sentTxCount()).toBe(1n);
    expect(await mock.getReceiptPolls()).toBe(4n); // exhausted the budget, then parked
  });

  it('pending then mined within the budget → #confirmed (multi-poll confirmation)', async () => {
    if (skip) return;
    await mock.reset();
    // null for 2 polls, then status=1 on poll 3 (inside the 4-poll budget).
    await mock.setReceiptMode({ pendingThenConfirmed: 2n });
    const res = await sweep();
    expect(res).toHaveProperty('confirmed');
    expect(await mock.getReceiptPolls()).toBe(3n);
  });

  it('providers that report base fees far apart stop the send before it is signed', async () => {
    if (skip) return;
    await mock.reset();
    // Before, the lower of the two was used: a tx signed with it never mines, and every later send
    // waits behind it. The sent-nothing answer is safe to retry.
    await mock.setFeeMode({ inconsistentApart: null });
    const res = await sweep();
    expect(res.err).toContain('fee data unavailable');
    expect(await mock.sentTxCount()).toBe(0n);
    await mock.setFeeMode({ consistent: null });
    expect(await sweep()).toHaveProperty('confirmed');
  });

  it('inconsistent fee response (providers disagree, one outlier) → fee arm decodes + folds, no grief-park', async () => {
    if (skip) return;
    await mock.reset();
    // Providers return DIFFERENT fee histories (#Inconsistent), one a 9000-gwei outlier. This exercises
    // getFeeData's #Inconsistent arm end-to-end in the real canister: the Candid decode (the same arm
    // family that originally TRAPPED on RpcError), the per-provider base-fee fold, agreedBaseFee, and
    // feeFromBase — all without trapping or parking the send. A clean #confirmed proves that path is
    // wired and survivable. NOTE: this end-to-end check can't distinguish robust-median from the
    // outlier (the mock's send always succeeds and feeFromBase clamps any base to 10_000 gwei), so the
    // SEC-2 property itself — agreedBaseFee picks the LOWER MEDIAN, not the outlier — is asserted on
    // exact values in test/evmsender.test.mo.
    await mock.setFeeMode({ inconsistentOutlier: null });
    await mock.setReceiptMode({ confirmed: null });
    const res = await sweep();
    expect(res).toHaveProperty('confirmed');
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('ambiguous broadcast (#maybeSent via NonceTooHigh) → #pending with the tx recorded, not a hash-less failure (G5/G6)', async () => {
    if (skip) return;
    await mock.reset();
    // The send is ambiguous (NonceTooHigh) — the raw tx WAS dispatched and may have reached a
    // mempool. The library must surface it as pending WITH the tx hash, never as a clean
    // safe-to-retry failure. (Exercises the outbound #maybeSent path, which the G5/G6 inbound
    // change now mirrors: preserve the hash instead of collapsing to a hash-less #settlementFailed.)
    await mock.setSendMode({ nonceTooHigh: null });
    // 2.22.0: a #maybeSent is confirm-polled before it parks — keep the receipt unmined so it parks.
    await mock.setReceiptMode({ pendingThenConfirmed: 99n });
    const res = await sweep();
    expect(res).toHaveProperty('pending');
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('2.21.1: NonceTooLow after dispatch → #pending with the tx recorded, never a safe-to-retry failure', async () => {
    if (skip) return;
    await mock.reset();
    // A node whose copy of the tx arrives after another node's copy was included answers "nonce
    // too low" for that same tx. Treating it as "not broadcast" let callers send again.
    await mock.setSendMode({ nonceTooLow: null });
    await mock.setReceiptMode({ pendingThenConfirmed: 99n }); // 2.22.0: unmined, so it parks
    const res = await sweep();
    expect(res).toHaveProperty('pending');
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('2.22.0: a maybe-sent tx that DID land is confirmed by polling its hash, not parked', async () => {
    if (skip) return;
    await mock.reset();
    // NonceTooLow for this very tx (it was included) and its receipt is there: before 2.22.0 the
    // outbound #maybeSent parked as #pending with no poll, leaving a landed transfer to a manual
    // reconcile. Never re-sent either way.
    await mock.setSendMode({ nonceTooLow: null });
    await mock.setReceiptMode({ confirmed: null });
    const res = await sweep();
    expect(res).toHaveProperty('confirmed');
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('2.22.0: InsufficientFunds with the pending nonce unmoved → #err (nothing broadcast, safe to retry)', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSendMode({ insufficientFunds: null });
    await mock.setPendingNonce([7n]); // the re-read finds the same nonce: nobody holds the tx
    const res = await sweep();
    expect(res).toHaveProperty('err');
    // 2.23.2: any send that could not pay gas stops every send on the chain (GasStops).
    expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(true);
  });

  it('2.22.0: InsufficientFunds but the pending nonce moved past the tx → maybe sent (#pending), never a retry', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSendMode({ insufficientFunds: null }); // pending nonce advances per read
    await mock.setReceiptMode({ pendingThenConfirmed: 99n });
    const res = await sweep();
    expect(res).toHaveProperty('pending');
    expect(await mock.sentTxCount()).toBe(1n);
    expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(false); // 2.23.2: it may be sent — no stop
  });

  it('2.23.2: providers that disagree, one reporting no gas and none accepting, stop the chain too; the send stays maybe-sent', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSendMode({ insufficientFundsInconsistent: null });
    await mock.setReceiptMode({ pendingThenConfirmed: 99n });
    const res = await sweep();
    expect(res).toHaveProperty('pending'); // maybe sent: polled, never re-sent
    expect(await mock.sentTxCount()).toBe(1n);
    expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(true);
  });

  // 2.27.0: only an agreed pending nonce at or below the tx's means "not sent". Fails on: the
  // re-read's error or disagreement read as "not moved" (2.22.0-2.26.0), which answered #err.
  it('2.27.0: InsufficientFunds and a nonce re-read that errors → maybe sent (#pending), the chain stopped', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSendMode({ insufficientFunds: null });
    await mock.setNonceRereadMode({ error: null });
    await mock.setReceiptMode({ pendingThenConfirmed: 99n });
    const res = await sweep();
    expect(res).toHaveProperty('pending'); // never #err: a third provider may hold the tx
    expect(await mock.sentTxCount()).toBe(1n);
    expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(true); // two providers did report no gas
  });

  it('2.27.0: InsufficientFunds and a nonce re-read the providers disagree on → maybe sent (#pending)', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSendMode({ insufficientFunds: null });
    await mock.setNonceRereadMode({ inconsistent: null });
    await mock.setReceiptMode({ pendingThenConfirmed: 99n });
    const res = await sweep();
    expect(res).toHaveProperty('pending');
    expect(await mock.sentTxCount()).toBe(1n);
    expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(true);
  });

  // 2.27.0 (setReadWaits): a read that times out is handled as a rejected read. Fails on: the
  // receipt read left unbounded (it would wait out the mock's hold and answer #confirmed).
  it('2.27.0: with an EVM read wait set, a receipt read that never answers ends the sweep as pending within seconds; sent once', async () => {
    if (skip) return;
    await mock.reset();
    expect(await example.setReadWaits({ evmSecs: [10n], ledgerSecs: [] })).toHaveProperty('ok');
    await mock.setHoldReceipts(true);
    try {
      const t0 = Date.now();
      const res = await sweep();
      expect(res).toHaveProperty('pending'); // status unknown: polled again later, never re-sent
      expect(Date.now() - t0).toBeLessThan(40_000);
      expect(await mock.sentTxCount()).toBe(1n);
    } finally {
      await mock.setHoldReceipts(false);
      await example.setReadWaits({ evmSecs: [], ledgerSecs: [] });
    }
  });

  it('2.23.2: only a controller can lift a gas stop', async () => {
    if (skip) return;
    const stranger = Actor.createActor(exampleIdl, {
      agent: await HttpAgent.create({
        identity: Secp256k1KeyIdentity.generate(),
        host: 'http://localhost:4944',
        shouldFetchRootKey: true,
      }),
      canisterId: exampleId,
    });
    await expect(stranger.liftEvmGasStop(CHAIN_ID)).rejects.toThrow();
  });

  // ── Inbound EIP-3009 through a paid HTTP route, GET /search (2.22.0) ──
  //
  // The canister signs the authorization itself (signX402Payment, as test/integration.test.ts
  // does): its EvmSigner and the gateway recipient share key and path, so from == to == the
  // canister's address — the mock never moves funds, so that is fine. Base mainnet USDC with the
  // default domain ("USD Coin" / "2"), the chain config the fixture runs on.
  const raw = () => `http://${exampleId}.raw.localhost:4944`;
  // The PAYMENT-SIGNATURE header a stock x402 client sends: no server nonce. /search costs 1000.
  async function settleBody(amount: bigint): Promise<string> {
    const payTo = (await full.gatewayRecipient())[0] as string;
    const signed = await full.signX402Payment(CHAIN_ID, USDC, payTo, amount, 'USD Coin', '2');
    return signed.ok.header as string;
  }
  type SettleResult = { success: boolean; errorReason?: string; transaction?: string };
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  function editHeader(header: string, edit: (payment: any) => void): string {
    const payment = JSON.parse(Buffer.from(header, 'base64').toString('utf8'));
    edit(payment);
    return Buffer.from(JSON.stringify(payment)).toString('base64');
  }
  // Pays for one /search and returns the settlement the canister reports, paid (200) or not (402).
  async function postSettle(header: string): Promise<SettleResult> {
    const res = await fetch(`${raw()}/search?q=x`, { headers: { 'PAYMENT-SIGNATURE': header } });
    const settlement = JSON.parse(
      Buffer.from(res.headers.get('payment-response') ?? '', 'base64').toString('utf8') || 'null',
    );
    expect(settlement, `HTTP ${res.status} without a settlement`).not.toBeNull();
    expect(res.status).toBe(settlement.success ? 200 : 402);
    return settlement;
  }

  // 2.31.0: the replay of a payment that settled says so (it read settlement_pending before).
  it('2.22.0 (E5): the same authorization is broadcast once — a replay of a settled one is refused, naming its tx', async () => {
    if (skip) return;
    await mock.reset();
    const body = await settleBody(1000n);
    const first = await postSettle(body);
    expect(first.success).toBe(true);
    const replay = await postSettle(body);
    expect(replay.success).toBe(false);
    expect(replay.errorReason).toBe('settlement_pending'); // what every client reads as "do not pay again"
    expect(replay.transaction).toBe(first.transaction);
    expect(await mock.sentTxCount()).toBe(1n); // not broadcast again
  });

  it('2.22.0 (E5): a send that failed BEFORE broadcasting frees the authorization for a retry', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setFeeMode({ unavailable: null }); // no fee data → refused before signing/sending
    const body = await settleBody(1000n);
    const first = await postSettle(body);
    expect(first.success).toBe(false);
    expect(first.errorReason).toBe('settlement_retry'); // 2.23.1: nothing sent, retry the same payment
    expect(await mock.sentTxCount()).toBe(0n);
    await mock.setFeeMode({ consistent: null });
    const retry = await postSettle(body);
    expect(retry.success).toBe(true);
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('2.22.0 (E7): a reverted transfer whose authorization is USED is pending (funds may have arrived), not "no funds moved"', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ reverted: null });
    await mock.setAuthStateMode({ used: null }); // another tx executed it first
    const res = await postSettle(await settleBody(1000n));
    expect(res.success).toBe(false);
    expect(res.errorReason).toBe('settlement_pending');
    expect(await mock.getEthCalls()).toBe(1n);
    // 2.23.1: any revert of a sent transfer cools the payer down, whatever the token then says.
    expect(await example.clearEvmPayerCooldowns()).toBe(1n);
  });

  it('2.22.0 (E7): a reverted transfer whose authorization is still UNUSED fails (no funds moved)', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ reverted: null });
    await mock.setAuthStateMode({ unused: null });
    const res = await postSettle(await settleBody(1000n));
    expect(res.success).toBe(false);
    expect(res.errorReason).toBe('invalid_transaction_state');
  });

  it('2.27.0: a payment whose broadcast is refused for gas while the nonce re-read fails is pending, never "nothing moved"', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSendMode({ insufficientFunds: null });
    await mock.setNonceRereadMode({ error: null });
    await mock.setReceiptMode({ pendingThenConfirmed: 99n });
    const res = await postSettle(await settleBody(1000n));
    expect(res.success).toBe(false);
    // Was invalid_transaction_state (#settlementFailed, the authorization released): the payer
    // could pay again while a third provider still held the first transfer.
    expect(res.errorReason).toBe('settlement_pending');
    expect(await mock.sentTxCount()).toBe(1n);
    expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(true);
  });

  // The re-read's timeout arm (a rejected read takes the same catch). Fails on: the catch read as
  // "not moved" — the payment would fail and its authorization be released, as before 2.27.0.
  it('2.27.0: a payment refused for gas whose nonce re-read times out is pending, and the chain stopped', async () => {
    if (skip) return;
    await mock.reset();
    expect(await example.setReadWaits({ evmSecs: [10n], ledgerSecs: [] })).toHaveProperty('ok');
    await mock.setSendMode({ insufficientFunds: null });
    await mock.setNonceRereadMode({ hold: null });
    await mock.setReceiptMode({ pendingThenConfirmed: 99n });
    try {
      const t0 = Date.now();
      const res = await postSettle(await settleBody(1000n));
      expect(res.success).toBe(false);
      expect(res.errorReason).toBe('settlement_pending');
      expect(Date.now() - t0).toBeLessThan(55_000); // the hold would last a minute
      expect(await mock.sentTxCount()).toBe(1n);
      expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(true);
    } finally {
      await mock.setNonceRereadMode({ ok: null });
      await example.setReadWaits({ evmSecs: [], ledgerSecs: [] });
    }
  });

  it('2.27.0: with an EVM read wait set, a simulation that never answers refuses the payment within seconds; nothing signed or sent', async () => {
    if (skip) return;
    await mock.reset();
    expect(await example.setReadWaits({ evmSecs: [10n], ledgerSecs: [] })).toHaveProperty('ok');
    await mock.setHoldSimulations(true);
    try {
      const t0 = Date.now();
      const res = await postSettle(await settleBody(1000n));
      expect(res.success).toBe(false); // unbounded, it would wait out the hold, then settle
      expect(res.errorReason).toBe('settlement_retry'); // no answer: retry the same payment
      expect(Date.now() - t0).toBeLessThan(40_000);
      expect(await mock.sentTxCount()).toBe(0n);
    } finally {
      await mock.setHoldSimulations(false);
      await example.setReadWaits({ evmSecs: [], ledgerSecs: [] });
    }
  });

  // ── Simulate before signing; one inbound transfer in flight per payer (2.23.1) ──
  //
  // Every payment in this suite is signed by the canister for itself, so they all share one payer.

  it('2.23.1: a transfer the token refuses in simulation is not signed or sent; the same payment goes through once it would succeed', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSimulationMode({ reverted: null }); // e.g. a payer holding no USDC
    const body = await settleBody(1000n);
    const refused = await postSettle(body);
    expect(refused.success).toBe(false);
    expect(refused.errorReason).toBe('invalid_transaction_state');
    expect(await mock.getSimulations()).toBe(1n);
    expect(await mock.sentTxCount()).toBe(0n);
    await mock.setSimulationMode({ ok: null });
    // Nothing was sent, so the authorization claim and the payer slot were both freed.
    expect((await postSettle(body)).success).toBe(true);
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('2.23.1: a simulation with no agreed answer is refused too — nothing signed or sent', async () => {
    if (skip) return;
    for (const [mode, reason] of [
      [{ revertedInconsistent: null }, 'invalid_transaction_state'], // every provider reverts: final
      [{ inconsistent: null }, 'settlement_retry'], // no agreed answer: retry the same payment
      [{ error: null }, 'settlement_retry'],
    ] as const) {
      await mock.reset();
      await mock.setSimulationMode(mode);
      const res = await postSettle(await settleBody(1000n));
      expect(res.success).toBe(false);
      expect(res.errorReason).toBe(reason);
      expect(await mock.getSimulations()).toBe(1n);
      expect(await mock.sentTxCount()).toBe(0n);
    }
  });

  it('2.23.1: the simulation is the exact call then sent, against the paid token', async () => {
    if (skip) return;
    await mock.reset();
    expect((await postSettle(await settleBody(1000n))).success).toBe(true);
    const [sim] = await mock.getLastSimulation();
    expect((sim.to[0] as string).toLowerCase()).toBe(USDC.toLowerCase());
    // Run as the broadcast runs: from the canister's own address, with its gas limit.
    const self = (await full.gatewayRecipient())[0] as string;
    expect((sim.from[0] as string).toLowerCase()).toBe(self.toLowerCase());
    expect(sim.gas).toEqual([120_000n]);
    const [rawTx] = (await mock.getSentTxs()) as string[];
    expect(rawTx.toLowerCase()).toContain((sim.input as string).replace(/^0x/, '').toLowerCase());
  });

  it('2.23.1: a session deposit the token refuses in simulation opens nothing and sends nothing', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSimulationMode({ reverted: null });
    const res = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(res.err).toContain('simulation before signing reverted');
    expect(await mock.sentTxCount()).toBe(0n);
  });

  it('2.23.2: a broadcast the canister cannot pay gas for stops payments and sends on the chain, before signing (a payment before its simulation)', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSendMode({ insufficientFunds: null });
    await mock.setPendingNonce([7n]); // the re-read finds the same nonce: nothing was sent
    // The simulation passes (it has no gas price), so the deposit is signed; the broadcast fails.
    const first = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(first.err).toContain('Insufficient ETH for gas');
    expect(first.err).toContain('refused for the next 10 minutes');
    expect(await mock.getSimulations()).toBe(1n);
    expect(await mock.sentTxCount()).toBe(1n);
    // Funded or not, the chain stays stopped: refused before the simulation, so no check, no
    // signature and no send.
    await mock.setSendMode({ ok: null });
    await mock.setPendingNonce([]);
    const body = await settleBody(1000n);
    const stopped = await postSettle(body);
    expect(stopped.success).toBe(false);
    expect(stopped.errorReason).toBe('invalid_transaction_state'); // the operator's to fix: final
    const open = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(open.err).toContain('cannot pay gas on chain 8453');
    const swept = await sweep(); // outbound sends too
    expect(swept.err).toContain('cannot pay gas on chain 8453');
    expect(await mock.getSimulations()).toBe(1n);
    expect(await mock.sentTxCount()).toBe(1n);
    // The operator lifts the stop once the address is funded; the same payment then goes through,
    // since nothing of it was held.
    expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(true);
    expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(false);
    expect((await postSettle(body)).success).toBe(true);
    expect(await mock.sentTxCount()).toBe(2n);
    expect(await example.clearEvmPayerCooldowns()).toBe(0n); // the payer was never at fault
  });

  it('a payer close whose refund is signed but refused for gas parks it with its tx; nothing is sent again until the operator reconciles', async () => {
    if (skip) return;
    await mock.reset();
    const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(opened).toHaveProperty('ok');
    const sends = await mock.sentTxCount(); // the deposit
    await mock.setSendMode({ insufficientFunds: null });
    await mock.setPendingNonce([7n]); // the re-read finds the same nonce
    try {
      const first = await full.endSession(opened.ok.id);
      // Two providers refused the signed refund, but a third may have accepted it: maybe sent, so
      // the session is parked under that tx. Before, it reopened "safe to retry", and the next close
      // (the payer's, or the sweep's once the session idled out and the stop ended) signed it again.
      const [rawRefund] = ((await mock.getSentTxs()) as string[]).slice(-1);
      const refundHash = '0x' + Buffer.from(keccak_256(hexBytes(rawRefund))).toString('hex');
      expect(first.settlementPending).toContain('refused it for lack of gas');
      expect(first.settlementPending).toContain(refundHash);
      expect(await mock.sentTxCount()).toBe(sends + 1n);
      const again = await full.endSession(opened.ok.id);
      expect(again.settlementFailed).toContain('a close is in progress (#closing)');
      // Funded and lifted: still nothing is sent; the operator's confirm-only reconcile finds it mined.
      await mock.setSendMode({ ok: null });
      await mock.setPendingNonce([]);
      expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(true);
      const reconciled = await example.reconcileSession(opened.ok.id);
      expect(reconciled.ok).toContain('Refund confirmed on-chain');
      expect(reconciled.ok).toContain(refundHash);
      expect(await mock.sentTxCount()).toBe(sends + 1n);
    } finally {
      // Whatever failed above, free the payer's one session slot for the tests after this one.
      await mock.setSendMode({ ok: null });
      await mock.setPendingNonce([]);
      await example.liftEvmGasStop(CHAIN_ID);
      await full.endSession(opened.ok.id); // refused once parked or closed
    }
  });

  // ── Limits on opening EVM sessions, and the hold after a restored snapshot ──

  it('a wallet that closed a session waits before its next one; the refusal checks, signs and sends nothing', async () => {
    if (skip) return;
    await mock.reset();
    // Opened before the wait is on: the tests above closed sessions of this same wallet.
    const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(opened).toHaveProperty('ok');
    expect(
      await example.setEvmSessionLimits({ reopenDelaySeconds: 600n, maxPerHour: [] }),
    ).toHaveProperty('ok');
    expect(await full.endSession(opened.ok.id)).toHaveProperty('ok');
    const sent = await mock.sentTxCount();
    const simulated = await mock.getSimulations();
    const again = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(again.err).toContain('closed a session a short while ago');
    expect(again.err).toContain('Nothing was charged');
    expect(await mock.sentTxCount()).toBe(sent);
    expect(await mock.getSimulations()).toBe(simulated);
    // The operator can lift it; the wallet then opens and closes as before.
    await example.setEvmSessionLimits(NO_LIMITS);
    const next = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(next).toHaveProperty('ok');
    expect(await full.endSession(next.ok.id)).toHaveProperty('ok');
  });

  it('the hourly total: an open that sent its deposit counts, one refused in simulation does not', async () => {
    if (skip) return;
    await mock.reset();
    // The count starts here: beforeEach took the limit off.
    await example.setEvmSessionLimits({ reopenDelaySeconds: 0n, maxPerHour: [1n] });
    await mock.setSimulationMode({ reverted: null });
    for (let i = 0; i < 3; i++) {
      const refused = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
      expect(refused.err).toContain('simulation before signing reverted');
    }
    await mock.setSimulationMode({ ok: null });
    const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(opened).toHaveProperty('ok');
    const sent = await mock.sentTxCount();
    expect(await full.endSession(opened.ok.id)).toHaveProperty('ok');
    const over = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(over.err).toContain('as many EVM sessions as it does in an hour');
    expect(await mock.sentTxCount()).toBe(sent + 1n); // the refund only
  });

  it('after a snapshot of the canister is loaded, a session it already paid out is not paid again', async () => {
    if (skip) return;
    const icp = (args: string) =>
      execSync(`icp canister ${args} -e local --identity local-dev`, { encoding: 'utf-8' });
    await mock.reset();
    const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(opened).toHaveProperty('ok');
    expect(await example.checkPayouts()).toEqual({ sessions: [], jobs: [] });
    icp('stop example');
    const id = /[0-9a-f]{20,}/.exec(icp('snapshot create example'))![0];
    icp('start example');
    try {
      expect(await full.endSession(opened.ok.id)).toHaveProperty('ok');
      const sent = await mock.sentTxCount(); // the deposit and its refund
      icp('stop example');
      icp(`snapshot restore example ${id}`);
      icp('start example');
      // The session reads as open again. Before, this close sent the refund a second time.
      const again = await full.endSession(opened.ok.id);
      expect(again.settlementFailed).toContain('a snapshot of this canister was loaded');
      expect(await mock.sentTxCount()).toBe(sent);
      const held = await example.checkPayouts();
      expect(held.sessions[0]).toContain('Payouts are on hold');
      expect(held.jobs[0]).toContain('Payouts are on hold');
      // The operator finds it, closes it without a payment and resumes; the next session pays out as usual.
      const listed = () =>
        example
          .listUnfinishedSessions()
          .then((l: { id: string; payerEvmAddress: string[] }[]) =>
            l.find((s) => s.id === opened.ok.id),
          );
      expect((await listed()).payerEvmAddress[0]).toMatch(/^0x[0-9a-fA-F]{40}$/);
      expect(await example.forceResolveSession(opened.ok.id)).toHaveProperty('ok');
      expect(await listed()).toBeUndefined();
      expect(await example.resumePayouts()).toEqual({ sessions: true, jobs: true });
      expect(await example.checkPayouts()).toEqual({ sessions: [], jobs: [] });
      expect(await mock.sentTxCount()).toBe(sent);
      await example.setEvmSessionLimits(NO_LIMITS);
      const next = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
      expect(next).toHaveProperty('ok');
      expect(await full.endSession(next.ok.id)).toHaveProperty('ok');
      expect(await mock.sentTxCount()).toBe(sent + 2n);
    } finally {
      icp(`snapshot delete example ${id}`);
    }
  });

  it('only a controller can set the session limits, or see or lift the payout hold', async () => {
    if (skip) return;
    const stranger = Actor.createActor(exampleIdl, {
      agent: await HttpAgent.create({
        identity: Secp256k1KeyIdentity.generate(),
        host: 'http://localhost:4944',
        shouldFetchRootKey: true,
      }),
      canisterId: exampleId,
    });
    await expect(stranger.setEvmSessionLimits(NO_LIMITS)).rejects.toThrow();
    await expect(stranger.checkPayouts()).rejects.toThrow();
    await expect(stranger.resumePayouts()).rejects.toThrow();
    await expect(stranger.listUnfinishedSessions()).rejects.toThrow();
  });

  it('a job is checked before its payment: oversized parameters are refused before anything is charged', async () => {
    if (skip) return;
    await mock.reset();
    const register = async (verification: string) => {
      const r = await full.registerService(
        `evm-outbound ${verification} ${Date.now()}`,
        'evm-outbound suite',
        { Async: null },
        { Exact: 1_000n },
        verification,
        [],
        [],
        { Poll: null },
        3_600n,
      );
      expect(await full.enableService(r.ok)).toHaveProperty('ok');
      return r.ok as string;
    };
    const confirmed = await register('BuyerConfirm:3600');
    const auto = await register('AutoSettle');
    const networks = async (id: string) =>
      (await full.submitServiceRequest(id, [], [])).paymentRequired.map(
        (r: { network: string }) => r.network.split(':')[0],
      );
    // 2.34.0: a wallet can dispute (disputeJobEvm), so a buyer-confirmed service is sold to it too.
    expect(new Set(await networks(confirmed))).toEqual(new Set(['icp', 'eip155']));
    expect(new Set(await networks(auto))).toEqual(new Set(['icp', 'eip155']));
    const http = (id: string) => fetch(`${raw()}/service/${id}`);
    expect((await http(confirmed)).status).toBe(402);
    expect((await http(auto)).status).toBe(402);

    const sig = await evmSessionSig(50_000n);
    const buy = (id: string, params: Uint8Array) => full.submitServiceRequest(id, params, [sig]);
    expect((await buy(auto, randomBytes(262_145))).error).toContain('Request too large');
    // Within the limits it goes on to the payment, which was signed for another amount.
    expect((await buy(auto, randomBytes(8))).error).not.toMatch(/too large/);
    expect(await mock.sentTxCount()).toBe(0n);
    for (const id of [confirmed, auto]) await full.disableService(id);
  });

  // ── Split payees (2.24.0) ──
  //
  // The 0xSplits push split v2.2 (no owner) paying a finder its share and the canister the rest.
  // Computed here independently of the canister's EvmSplits (same formula; pinned by vectors the
  // deployed factory returns), so the two cross-check.
  const FINDER = '0x9f8e7d6c5b4a39281706fedcba9876543210fedc';
  function splitAddress(finder: string, seller: string, shareBps: number): string {
    const w = (n: bigint | number) => BigInt(n).toString(16).padStart(64, '0');
    const a = (x: string) => x.toLowerCase().replace(/^0x/, '').padStart(64, '0');
    const enc =
      w(0x40) +
      w(0) +
      w(0x80) +
      w(0xe0) +
      w(10000) +
      w(0) +
      w(2) +
      a(finder) +
      a(seller) +
      w(2) +
      w(shareBps) +
      w(10000 - shareBps) +
      w(0);
    const inner = Buffer.from(keccak_256(Buffer.from(enc, 'hex'))).toString('hex');
    const pre =
      'ff' +
      '8e8eb0cc6ae34a38b67d5cf91aca38f60bc3ecf4' +
      inner +
      '45b1cff75f6e3ad2b2df0c59635a8d507669cada88ba862dcce929e591ea7356';
    return (
      '0x' +
      Buffer.from(keccak_256(Buffer.from(pre, 'hex')))
        .toString('hex')
        .slice(24)
    );
  }
  // A canister-signed authorization paying `payTo`, as a PaymentSignature.
  async function sigTo(payTo: string, amount: bigint) {
    const signed = await full.signX402Payment(CHAIN_ID, USDC, payTo, amount, 'USD Coin', '2');
    const au = signed.ok.authorization;
    const sig = hexBytes(au.signature as string);
    return {
      scheme: 'exact',
      network: 'eip155:8453',
      signature: [],
      publicKey: [],
      sender: au.from,
      nonce: [],
      authorization: [
        {
          from: au.from,
          to: au.to,
          value: au.value,
          validAfter: au.validAfter,
          validBefore: au.validBefore,
          nonce: hexBytes(au.nonce as string),
          v: sig[64],
          r: sig.slice(0, 32),
          s: sig.slice(32, 64),
        },
      ],
      asset: [USDC],
    };
  }

  it('2.24.0: split payees are off by default — a payment to a split is refused before anything is signed', async () => {
    if (skip) return;
    await mock.reset();
    expect(await example.setEvmSplitCeiling([])).toHaveProperty('ok');
    const self = (await full.gatewayRecipient())[0] as string;
    const split = splitAddress(FINDER, self, 500);
    const res = await example.settleToSplit(await sigTo(split, 1000n), [1000n], FINDER, 500n);
    expect(res.policyDenied).toContain('Split payees are off');
    expect(await mock.getSimulations()).toBe(0n);
    expect(await mock.sentTxCount()).toBe(0n);
  });

  it('2.24.0: with a ceiling set, a payment to the exact split settles; the transfer pays the split and the receipt names it', async () => {
    if (skip) return;
    await mock.reset();
    expect(await example.setEvmSplitCeiling([1000n])).toHaveProperty('ok');
    const self = (await full.gatewayRecipient())[0] as string;
    const split = splitAddress(FINDER, self, 500);
    // Signed with the split spelled in upper case: the receipt still names the canonical form.
    const res = await example.settleToSplit(
      await sigTo('0x' + split.slice(2).toUpperCase(), 1000n),
      [1000n],
      FINDER,
      500n,
    );
    expect(res.ok.recipient).toBe(split);
    expect(res.ok.amount).toBe(1000n); // the full payment; the canister's share arrives on distribution
    const [rawTx] = (await mock.getSentTxs()) as string[];
    expect(rawTx.toLowerCase()).toContain(split.slice(2)); // transferWithAuthorization(…, to = split, …)
    const [sim] = await mock.getLastSimulation();
    expect((sim.input as string).toLowerCase()).toContain(split.slice(2));
    expect(await example.setEvmSplitCeiling([])).toHaveProperty('ok');
  });

  it('2.24.0: another split, a share over the ceiling, or a bad ceiling is refused; plain settle still refuses a split', async () => {
    if (skip) return;
    await mock.reset();
    expect(await example.setEvmSplitCeiling([1000n])).toHaveProperty('ok');
    const self = (await full.gatewayRecipient())[0] as string;
    const split = splitAddress(FINDER, self, 500);
    // Signed to the 500-bps split, claimed at 600: the recomputed split differs.
    const wrong = await example.settleToSplit(await sigTo(split, 1000n), [1000n], FINDER, 600n);
    expect(wrong.invalidSignature).toContain('must be the split');
    const over = await example.settleToSplit(
      await sigTo(splitAddress(FINDER, self, 1001), 1000n),
      [1000n],
      FINDER,
      1001n,
    );
    expect(over.policyDenied).toContain('ceiling of 1000');
    // settle's own recipient check is unchanged: a split is not this canister (the paid HTTP
    // routes call settle).
    const signed = await full.signX402Payment(CHAIN_ID, USDC, split, 1000n, 'USD Coin', '2');
    const plain = await postSettle(signed.ok.header as string);
    expect(plain.success).toBe(false);
    expect(await mock.getSimulations()).toBe(0n);
    expect(await mock.sentTxCount()).toBe(0n);
    expect(await example.setEvmSplitCeiling([10000n])).toHaveProperty('err');
    expect(await example.setEvmSplitCeiling([0n])).toHaveProperty('err');
    expect(await example.setEvmSplitCeiling([])).toHaveProperty('ok');
  });

  it('2.24.0: only a controller can set the ceiling or settle to a split', async () => {
    if (skip) return;
    const stranger = Actor.createActor(exampleIdl, {
      agent: await HttpAgent.create({
        identity: Secp256k1KeyIdentity.generate(),
        host: 'http://localhost:4944',
        shouldFetchRootKey: true,
      }),
      canisterId: exampleId,
    });
    await expect(stranger.setEvmSplitCeiling([1000n])).rejects.toThrow();
    const self = (await full.gatewayRecipient())[0] as string;
    await expect(
      stranger.settleToSplit(
        await sigTo(splitAddress(FINDER, self, 500), 1000n),
        [1000n],
        FINDER,
        500n,
      ),
    ).rejects.toThrow();
  });

  // Poll until `cond` holds (a held simulation has been reached), or fail.
  async function until(cond: () => Promise<boolean>): Promise<void> {
    for (let k = 0; k < 100; k++) {
      if (await cond()) return;
      await new Promise((r) => setTimeout(r, 100));
    }
    throw new Error('condition not reached');
  }
  const simulationReached = async () => (await mock.getSimulations()) === 1n;

  it('2.23.1: one transfer in flight per payer — a second payment from the same wallet is refused as busy, then goes through', async () => {
    if (skip) return;
    await mock.reset();
    const b1 = await settleBody(1000n);
    const b2 = await settleBody(1000n);
    await mock.setHoldSimulations(true); // the first settle stays in flight, holding the payer's slot
    const first = postSettle(b1);
    try {
      await until(simulationReached);
      const busy = await postSettle(b2);
      expect(busy.success).toBe(false);
      expect(busy.errorReason).toBe('settlement_retry'); // busy: nothing sent, retry the same payment
      // The refusal left the first payment's slot held: a third is busy too.
      expect((await postSettle(await settleBody(1000n))).errorReason).toBe('settlement_retry');
    } finally {
      await mock.setHoldSimulations(false);
    }
    expect((await first).success).toBe(true);
    expect(await mock.getSimulations()).toBe(1n); // the busy one was refused before its simulation
    expect(await mock.sentTxCount()).toBe(1n);
    // The slot was freed when the first returned: the refused payment goes through unchanged.
    expect((await postSettle(b2)).success).toBe(true);
    expect(await mock.sentTxCount()).toBe(2n);
  });

  it('2.23.1: settle and session open share the payer slot', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ reverted: null }); // the deposit reverts, so no session is left open
    await mock.setHoldSimulations(true);
    const opening = full.openSession(sessionCfg, await evmSessionSig(50_000n));
    try {
      await until(simulationReached); // the open holds the payer's slot
      const busy = await postSettle(await settleBody(1000n));
      expect(busy.success).toBe(false);
      expect(busy.errorReason).toBe('settlement_retry');
    } finally {
      await mock.setHoldSimulations(false);
    }
    expect((await opening).err).toContain('Settlement failed');
    expect(await mock.getSimulations()).toBe(1n);
    await mock.setReceiptMode({ confirmed: null });
    // Its deposit reverted with the authorization unused, which cools the payer down; lift that
    // to see that the open also freed the slot when it returned.
    expect(await example.clearEvmPayerCooldowns()).toBe(1n);
    expect((await postSettle(await settleBody(1000n))).success).toBe(true);
  });

  // A payment on a paid route carries the server nonce of its 402 challenge
  // (accepted.extra.ic402Nonce), as @ic402/client sends it.
  async function searchChallenge() {
    const challenge = await fetch(`${raw()}/search?q=x`);
    expect(challenge.status).toBe(402);
    return (await challenge.json()).accepts.find(
      (a: { network: string }) => a.network === 'eip155:8453',
    );
  }
  async function searchPayment(): Promise<string> {
    return searchPaymentFor(await searchChallenge());
  }
  // A fresh authorization (its own EIP-3009 nonce) under the challenge `req` (its server nonce).
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  async function searchPaymentFor(req: any): Promise<string> {
    const signed = await full.signX402Payment(
      CHAIN_ID,
      USDC,
      req.payTo,
      BigInt(req.amount),
      'USD Coin',
      '2',
    );
    const payload = JSON.parse(Buffer.from(signed.ok.header as string, 'base64').toString('utf8'));
    payload.accepted = req;
    return Buffer.from(JSON.stringify(payload)).toString('base64');
  }
  const paySearch = (header: string) =>
    fetch(`${raw()}/search?q=x`, { headers: { 'PAYMENT-SIGNATURE': header } });

  it('2.23.1: a payment refused as busy frees its server nonce — retried unchanged, it goes through', async () => {
    if (skip) return;
    await mock.reset();
    const h1 = await searchPayment();
    const h2 = await searchPayment();
    await mock.setHoldSimulations(true);
    const first = paySearch(h1);
    try {
      await until(simulationReached);
      expect((await paySearch(h2)).status).toBe(402); // busy
    } finally {
      await mock.setHoldSimulations(false);
    }
    expect((await first).status).toBe(200);
    expect((await paySearch(h2)).status).toBe(200); // its nonce was unlocked, not left in flight
    expect(await mock.sentTxCount()).toBe(2n);
  });

  // ── 2.26.0: a server nonce's lock belongs to one payment ──

  // The settlement result a paid route returns (its 402 body).
  async function paidRouteResult(res: Response): Promise<SettleResult> {
    expect(res.status).toBe(402);
    return res.json();
  }
  // `header` with a forged signature: its authorization's s changed (no longer verifies).
  function forged(header: string): string {
    const p = JSON.parse(Buffer.from(header, 'base64').toString('utf8'));
    const sig: string = p.payload.signature;
    p.payload.signature = sig.slice(0, 70) + (sig[70] === '1' ? '2' : '1') + sig.slice(71);
    return Buffer.from(JSON.stringify(p)).toString('base64');
  }

  it('2.26.0: while a payment holds its server nonce, another payment with that nonce is refused and a forgery is refused for its signature; only the same payment hears pending', async () => {
    // Mutations (Gateway.settleCore): answer a locked nonce before the signature check (the
    // forgery and the other payment read settlement_pending, as in 2.25.0); key the holder on
    // `from` alone (the payer's other authorization reads pending); unlock on a refusal before
    // the lock (the forgery frees the first payment's nonce, and the replay then locks it anew).
    if (skip) return;
    await mock.reset();
    const req = await searchChallenge();
    const h1 = await searchPaymentFor(req);
    const other = await searchPaymentFor(req); // same payer, another authorization, h1's server nonce
    await mock.setHoldSimulations(true);
    const first = paySearch(h1);
    try {
      await until(simulationReached);
      const fake = await paidRouteResult(await paySearch(forged(h1)));
      expect(fake.errorReason).toBe('invalid_exact_evm_payload_authorization_signature');
      const held = await paidRouteResult(await paySearch(other));
      expect(held.success).toBe(false);
      expect(held.errorReason).toBe('unexpected_settle_error'); // #policyDenied(NONCE_HELD_BY_ANOTHER_PAYMENT): nothing moved
      const same = await paidRouteResult(await paySearch(h1));
      expect(same.errorReason).toBe('settlement_pending'); // the very payment in flight
    } finally {
      await mock.setHoldSimulations(false);
    }
    const done = await first;
    expect(done.status).toBe(200);
    expect(await mock.getSimulations()).toBe(1n); // none of the others reached a simulation
    expect(await mock.sentTxCount()).toBe(1n);
  });

  // ── 2.31.0: a replay of a settled payment, and who may pay ──

  // `header` under the challenge `req` and with other authorization fields, not signed again.
  function altered(header: string, req: unknown, fields: Record<string, string> = {}): string {
    const p = JSON.parse(Buffer.from(header, 'base64').toString('utf8'));
    p.accepted = req;
    Object.assign(p.payload.authorization, fields);
    return Buffer.from(JSON.stringify(p)).toString('base64');
  }
  const soon = () => ({ validBefore: String(Math.floor(Date.now() / 1000) + 30) });

  it('2.31.0: a replay of a settled payment is final and names its tx: with a fresh server nonce, and after its window', async () => {
    // Mutations (Gateway.settleCore): drop noteSettled on #confirmed (no tx named); drop the
    // lookup, or move it below the validity window (the last one reads expired).
    if (skip) return;
    await mock.reset();
    const h = await searchPayment();
    expect((await paySearch(h)).status).toBe(200);
    const fresh = await searchChallenge();
    const replays = [
      altered(h, fresh), // a fresh server nonce
      altered(h, fresh, soon()), // less than MIN_VALIDITY_SECONDS left
      forged(altered(h, fresh)), // no signature is needed: the settled tx is public
    ];
    for (const replay of replays) {
      const r = await paidRouteResult(await paySearch(replay)); // a 402: no second result
      expect(r.success).toBe(false);
      expect(r.errorReason).toBe('settlement_pending');
      expect(r.transaction).toBe(await sendHash(1));
    }
    expect(await mock.getSimulations()).toBe(1n);
    expect(await mock.sentTxCount()).toBe(1n);
    // The replays left the fresh server nonce alone: a real payment uses it.
    expect((await paySearch(await searchPaymentFor(fresh))).status).toBe(200);
    // The same authorization nonce from another payer is another authorization.
    const other = altered(h, await searchChallenge(), {
      from: '0x2222222222222222222222222222222222222222',
    });
    expect((await paidRouteResult(await paySearch(other))).errorReason).toBe(
      'invalid_exact_evm_payload_authorization_signature',
    );
  });

  it('2.31.0: a replay of a payment still pending is not told "nothing was sent" when its window closes', async () => {
    // Mutation (Gateway.settleCore): apply the validity window to a remembered authorization (the
    // altered replay reads ..._valid_before, whose text asks for a new authorization).
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ pendingThenConfirmed: 999n }); // never mined
    const h = await searchPayment();
    expect((await paidRouteResult(await paySearch(h))).errorReason).toBe('settlement_pending');
    const fresh = await searchChallenge();
    const replay = await paidRouteResult(await paySearch(altered(h, fresh)));
    expect(replay.errorReason).toBe('settlement_pending'); // as before
    // 2.34.0: the pending answer names the tx to look up, as the first answer did.
    expect(replay.transaction).toBe(await sendHash(1));
    // Mutation: a refusal by the payer's policy for a remembered authorization ("..._error").
    const policy = await full.getPolicyConfig();
    await full.setPolicy({ ...policy, maxPerTransaction: [1n] });
    try {
      const limited = await paidRouteResult(await paySearch(altered(h, await searchChallenge())));
      expect(limited.errorReason).toBe('settlement_pending');
    } finally {
      await full.setPolicy(policy);
    }
    // Past the window check, the altered field fails the signature.
    const late = await paidRouteResult(await paySearch(altered(h, fresh, soon())));
    expect(late.errorReason).toBe('invalid_exact_evm_payload_authorization_signature');
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('2.31.0: a replay of a session deposit names its tx, while the session is open and after it closed', async () => {
    // Mutations (Sessions): drop noteSettled where the session is stored ("already broadcast");
    // drop the lookup in openSession ("Max concurrent sessions" while the session is open).
    if (skip) return;
    await mock.reset();
    const sig = await evmSessionSig(50_000n);
    const opened = await full.openSession(sessionCfg, sig);
    expect(opened).toHaveProperty('ok');
    let replay;
    try {
      replay = await full.openSession(sessionCfg, sig);
    } finally {
      expect(await full.endSession(opened.ok.id)).toHaveProperty('ok');
    }
    expect(replay.err).toContain(
      `already broadcast by this canister in tx ${await sendHash(1)} and settled there`,
    );
    expect(replay.err).toContain('do NOT retry payment');
    const sent = await mock.sentTxCount();
    expect((await full.openSession(sessionCfg, sig)).err).toBe(replay.err);
    expect(await mock.sentTxCount()).toBe(sent);
  });

  it('2.31.0: precheckEvmPayment passes a late replay of a settled payment, so settle can answer it', async () => {
    // Mutation (Gateway.precheckEvmPayment): ignore the remembered authorization. An integrator's
    // inspect then drops the replay, and the payer never hears "already settled".
    if (skip) return;
    await mock.reset();
    const sig = await evmSessionSig(50_000n);
    const validBefore = BigInt(soon().validBefore); // less than MIN_VALIDITY_SECONDS left
    const late = { ...sig, authorization: [{ ...sig.authorization[0], validBefore }] };
    expect(await example.precheckEvmPayment(late, 50_000n)).toEqual({
      err: 'invalid_exact_evm_payload_authorization_valid_before',
    });
    const opened = await full.openSession(sessionCfg, sig);
    expect(opened).toHaveProperty('ok');
    expect(await full.endSession(opened.ok.id)).toHaveProperty('ok');
    expect(await example.precheckEvmPayment(late, 50_000n)).toEqual({ ok: null });
  });

  it('2.31.0: the anonymous principal cannot open a session on either rail or buy content; nothing is checked or sent', async () => {
    // Mutations: drop the isAnonymous check in Sessions.openSession (both opens go on), or the one in
    // the example's getContent (it quotes, then answers "Not found" for this id; for a real one it
    // sells a grant anybody can use).
    if (skip) return;
    await mock.reset();
    const noIdentity = await HttpAgent.create({
      host: 'http://localhost:4944',
      shouldFetchRootKey: true,
    });
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    const anonymous: any = createExampleActor(noIdentity, exampleId);
    const evm = await evmSessionSig(50_000n);
    const icp = { ...evm, network: 'icp:1', sender: '2vxsx-fae', authorization: [] };
    for (const sig of [evm, icp]) {
      const res = await anonymous.openSession(sessionCfg, sig);
      expect(res.err).toContain('The anonymous principal cannot open a paid session');
    }
    const self = (await full.gatewayRecipient())[0] as string;
    expect((await anonymous.getContent('any', [])).error).toContain('Nothing was charged');
    const bought = await anonymous.getContent('any', [await sigTo(self, 5_000n)]);
    expect(bought.error).toContain('anyone can call as the anonymous one');
    expect(await mock.getSimulations()).toBe(0n);
    expect(await mock.sentTxCount()).toBe(0n);
    // The refused deposit authorization is still good for a caller with an identity.
    const opened = await full.openSession(sessionCfg, evm);
    expect(opened).toHaveProperty('ok');
    expect(await full.endSession(opened.ok.id)).toHaveProperty('ok');
  });

  // ── A parked tx that can never land (2.22.0, F1) ──

  // An EVM session-open signature from a canister-signed deposit authorization.
  async function evmSessionSig(deposit: bigint) {
    const payTo = (await full.gatewayRecipient())[0] as string;
    const signed = await full.signX402Payment(CHAIN_ID, USDC, payTo, deposit, 'USD Coin', '2');
    const a = signed.ok.authorization;
    const sig = hexBytes(a.signature as string);
    return {
      scheme: 'exact',
      network: 'eip155:8453',
      signature: [],
      publicKey: [randomBytes(32)],
      sender: a.from,
      nonce: [],
      authorization: [
        {
          from: a.from,
          to: a.to,
          value: a.value,
          validAfter: a.validAfter,
          validBefore: a.validBefore,
          nonce: hexBytes(a.nonce as string),
          v: sig[64],
          r: sig.slice(0, 32),
          s: sig.slice(32, 64),
        },
      ],
      asset: [],
    };
  }
  const sessionCfg = { maxDeposit: 50_000n, autoClose: false, idleTimeout: [] };

  it('2.22.0 (F1): a pending deposit whose nonce another tx took is dropped by reconcileEvmDeposit', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ pendingThenConfirmed: 999n }); // never mined
    const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(opened).toHaveProperty('err'); // "Settlement pending …": tracked, no session
    expect(await example.clearEvmPayerCooldowns()).toBe(1n); // 2.23.1: the payer is held meanwhile
    const txHash = await sendHash(1);
    const deps: { txHash: string }[] = await example.listPendingEvmDeposits();
    expect(deps.map((d) => d.txHash)).toContain(txHash);
    expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('stillPending');
    await mock.setLatestNonce(1_000_000n); // the account has mined past that nonce
    expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('reverted'); // dropped
  });

  it('round 2 (F1): a receipt read that gives NO answer is never reported dropped', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ pendingThenConfirmed: 999n });
    expect(await full.openSession(sessionCfg, await evmSessionSig(50_000n))).toHaveProperty('err');
    const txHash = await sendHash(1);
    await mock.setLatestNonce(1_000_000n); // the nonce IS taken…
    // …but providers disagree, or error: a mined deposit read during lag looks like this. Before
    // round 2 both were "dropped" and, with the authorization read as unused, the tracker of a
    // deposit that may have landed was deleted. P4: such a read is an error (the chain could not
    // be read), no longer "still pending"; the entry is kept either way.
    await mock.setReceiptMode({ inconsistent: null });
    const disagree = await example.reconcileEvmDeposit(txHash);
    expect(disagree.err).toContain('receipt poll failed');
    expect(disagree.err).toContain('providers disagree');
    await mock.setReceiptMode({ error: null });
    const failed = await example.reconcileEvmDeposit(txHash);
    expect(failed.err).toContain('receipt poll failed');
    expect(failed.err).toContain('Provider: no permission');
    expect(
      ((await example.listPendingEvmDeposits()) as { txHash: string }[]).map((d) => d.txHash),
    ).toContain(txHash);
    await mock.setReceiptMode({ pendingThenConfirmed: 999n }); // an agreed "no receipt"
    expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('reverted');
  });

  it('round 2 (F1): a dropped deposit whose authorization is used, or unreadable, is kept and reported', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ pendingThenConfirmed: 999n });
    expect(await full.openSession(sessionCfg, await evmSessionSig(50_000n))).toHaveProperty('err');
    const txHash = await sendHash(1);
    await mock.setLatestNonce(1_000_000n);
    await mock.setAuthStateMode({ used: null }); // another tx executed it (or it was cancelled)
    const used = await example.reconcileEvmDeposit(txHash);
    expect(used.err).toContain('used on chain');
    const deps: { txHash: string }[] = await example.listPendingEvmDeposits();
    expect(deps.map((d) => d.txHash)).toContain(txHash); // still tracked
    await mock.setAuthStateMode({ error: null });
    const unknown = await example.reconcileEvmDeposit(txHash);
    expect(unknown.err).toContain('could not be checked');
    await mock.setAuthStateMode({ unused: null });
    expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('reverted'); // clean up
  });

  it('round 2 (E5): the guard is kept when the transfer reverted — a replay is not broadcast', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ reverted: null }); // authorization still unused (mock default)
    const body = await settleBody(1000n);
    expect((await postSettle(body)).success).toBe(false);
    const replay = await postSettle(body);
    expect(replay.success).toBe(false);
    expect(replay.errorReason).toBe('settlement_pending'); // the guard, checked before the cooldown
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('round 2 (E5): the guard is kept on a maybe-sent broadcast — a replay is not broadcast', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSendMode({ nonceTooHigh: null });
    await mock.setReceiptMode({ pendingThenConfirmed: 999n });
    const body = await settleBody(1000n);
    expect((await postSettle(body)).success).toBe(false);
    expect((await postSettle(body)).success).toBe(false);
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('round 2 (E7, E5): a reverted session deposit — pending if the authorization is used, failed if unused, never re-broadcast', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ reverted: null });
    await mock.setAuthStateMode({ used: null });
    const used = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(used.err).toContain('Settlement pending');
    expect(await example.clearEvmPayerCooldowns()).toBe(1n); // 2.23.1: any revert cools the payer
    await mock.setAuthStateMode({ unused: null });
    const sig = await evmSessionSig(50_000n);
    const unused = await full.openSession(sessionCfg, sig);
    expect(unused.err).toContain('Settlement failed');
    const sent = await mock.sentTxCount();
    const replay = await full.openSession(sessionCfg, sig);
    expect(replay.err).toContain('already broadcast');
    expect(await mock.sentTxCount()).toBe(sent);
  });

  it('round 2: re-applying the current derivation path keeps the sender — its guard survives', async () => {
    if (skip) return;
    await mock.reset();
    const body = await settleBody(1000n);
    expect((await postSettle(body)).success).toBe(true);
    expect(await example.setGatewayDerivationPath([])).toHaveProperty('ok');
    await postSettle(body); // a rebuilt sender would have forgotten it and broadcast again
    expect(await mock.sentTxCount()).toBe(1n);
  });

  it('2.22.0 (F1): reconcileSession reports a parked close tx that appears not to have landed', async () => {
    if (skip) return;
    await mock.reset();
    const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(opened).toHaveProperty('ok');
    await mock.setReceiptMode({ pendingThenConfirmed: 999n }); // the refund never mines
    const closed = await full.endSession(opened.ok.id);
    expect(closed).toHaveProperty('settlementPending'); // refund leg parked
    const still = await example.reconcileSession(opened.ok.id);
    expect(still.err).toContain('still pending');
    await mock.setLatestNonce(1_000_000n);
    const dead = await example.reconcileSession(opened.ok.id);
    expect(dead.err).toContain('appears not to have landed');
    expect(dead.err).toContain('verify on chain before forcing');
  });
  // ── A reply the canister cannot decode (the mock's #undecodable modes) ──
  //
  // The canister traps decoding the reply after its await, where no `catch` runs; the call that made
  // the outcall is rejected, and that reject reaches whoever awaited it.

  it('a close whose receipt reply cannot be decoded parks the refund under its tx, and reconcileSession confirms it', async () => {
    if (skip) return;
    await mock.reset();
    const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(opened).toHaveProperty('ok');
    const sends: bigint = await mock.sentTxCount(); // the deposit
    await mock.setReceiptMode({ undecodable: null });
    try {
      // The refund was broadcast, then its confirm call was rejected. Before, the reject went up
      // through the close: the session rested #closing with no parked tx, and reconcileSession
      // answered "no parked tx — use forceResolveSession".
      const closed = await full.endSession(opened.ok.id);
      const refundHash = await sendHash(Number(sends) + 1);
      expect(closed.settlementPending).toContain(refundHash);
      await mock.setReceiptMode({ confirmed: null });
      const reconciled = await example.reconcileSession(opened.ok.id);
      expect(reconciled.ok).toContain('Refund confirmed on-chain');
      expect(reconciled.ok).toContain(refundHash);
      expect(await mock.sentTxCount()).toBe(sends + 1n); // sent once
    } finally {
      await mock.setReceiptMode({ confirmed: null });
      await full.endSession(opened.ok.id); // refused once parked or closed
    }
  });

  it('a close whose send reply cannot be decoded parks the refund as maybe broadcast; the send lock is released', async () => {
    if (skip) return;
    await mock.reset();
    const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(opened).toHaveProperty('ok');
    const sends: bigint = await mock.sentTxCount();
    await mock.setSendMode({ undecodable: null });
    try {
      // The mock had the raw tx before its reply failed: it may be in a mempool, with no hash back.
      const closed = await full.endSession(opened.ok.id);
      expect(closed.settlementPending).toContain('may have been broadcast');
      expect(await mock.sentTxCount()).toBe(sends + 1n);
      const reconciled = await example.reconcileSession(opened.ok.id);
      expect(reconciled.err).toContain('no tx hash came back');
      // The sender trapped after taking its single-flight send lock; its `finally` released it.
      await mock.setSendMode({ ok: null });
      expect(await sweep()).toHaveProperty('confirmed');
    } finally {
      await mock.setSendMode({ ok: null });
      await full.endSession(opened.ok.id);
    }
  });

  // A pending session deposit: tracked by reconcileEvmDeposit under the first send's hash.
  async function pendingDeposit(): Promise<string> {
    await mock.setReceiptMode({ pendingThenConfirmed: 999n });
    expect(await full.openSession(sessionCfg, await evmSessionSig(50_000n))).toHaveProperty('err');
    expect(await example.clearEvmPayerCooldowns()).toBe(1n); // 2.23.1: the payer is held meanwhile
    return sendHash(1);
  }
  const tracked = async (txHash: string) =>
    ((await example.listPendingEvmDeposits()) as { txHash: string }[]).some(
      (d) => d.txHash === txHash,
    );

  it('reconcileEvmDeposit keeps a deposit tracked when its receipt read is rejected', async () => {
    if (skip) return;
    await mock.reset();
    const txHash = await pendingDeposit();
    await mock.setReceiptMode({ undecodable: null });
    // Before, the entry was removed before the read, and the reject lost it: a retry answered
    // #notFound, and pendingEvmDepositCount() read 0 for the drain check before an upgrade.
    const res = await example.reconcileEvmDeposit(txHash);
    expect(res.err).toContain('rejected');
    expect(await tracked(txHash)).toBe(true);
    await mock.setReceiptMode({ pendingThenConfirmed: 999n });
    await mock.setLatestNonce(1_000_000n);
    expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('reverted'); // clean up
  });

  it('reconcileEvmDeposit keeps a deposit tracked when its authorization read is rejected', async () => {
    if (skip) return;
    await mock.reset();
    const txHash = await pendingDeposit();
    await mock.setLatestNonce(1_000_000n); // its nonce was taken and no receipt: it appears dropped
    await mock.setAuthStateMode({ undecodable: null });
    const res = await example.reconcileEvmDeposit(txHash);
    expect(res.err).toContain('could not be checked');
    expect(await tracked(txHash)).toBe(true);
    await mock.setAuthStateMode({ unused: null });
    expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('reverted'); // clean up
  });

  it('reconcileEvmDeposit does not restore a deposit whose refund send was rejected: the refund may have gone out', async () => {
    if (skip) return;
    await mock.reset();
    const txHash = await pendingDeposit();
    await mock.setReceiptMode({ confirmed: null }); // the deposit mined
    await mock.setSendMode({ undecodable: null }); // the refund's send reply cannot be decoded
    const sends: bigint = await mock.sentTxCount();
    const res = await example.reconcileEvmDeposit(txHash);
    expect(res.err).toContain('may have been broadcast');
    expect(await mock.sentTxCount()).toBe(sends + 1n);
    expect(await tracked(txHash)).toBe(false);
    await mock.setSendMode({ ok: null });
    expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('notFound'); // no second refund
    expect(await mock.sentTxCount()).toBe(sends + 1n);
  });

  it('reconcileEvmDeposit does not restore a deposit whose refund was signed but refused for gas: it may have gone out', async () => {
    if (skip) return;
    await mock.reset();
    const txHash = await pendingDeposit();
    await mock.setReceiptMode({ confirmed: null }); // the deposit mined
    await mock.setSendMode({ insufficientFunds: null });
    await mock.setPendingNonce([7n]); // the re-read finds the same nonce
    try {
      const sends: bigint = await mock.sentTxCount();
      // Two providers refused the signed refund, but a third may have accepted it. Before, the entry
      // was restored ("nothing broadcast"), and the next reconcile signed the refund again.
      const res = await example.reconcileEvmDeposit(txHash);
      const [rawRefund] = ((await mock.getSentTxs()) as string[]).slice(-1);
      const refundHash = '0x' + Buffer.from(keccak_256(hexBytes(rawRefund))).toString('hex');
      expect(res.err).toContain('may have gone out');
      expect(res.err).toContain(refundHash);
      expect(await mock.sentTxCount()).toBe(sends + 1n);
      expect(await tracked(txHash)).toBe(false);
      await mock.setSendMode({ ok: null });
      await mock.setPendingNonce([]);
      expect(await example.liftEvmGasStop(CHAIN_ID)).toBe(true);
      expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('notFound'); // no second refund
      expect(await mock.sentTxCount()).toBe(sends + 1n);
    } finally {
      // Whatever failed above, leave no 10-minute gas stop for the tests after this one.
      await mock.setSendMode({ ok: null });
      await mock.setPendingNonce([]);
      await example.liftEvmGasStop(CHAIN_ID);
    }
  });

  it('reconcileEvmDeposit keeps a reverted deposit whose authorization is used, or unreadable, and reports it', async () => {
    if (skip) return;
    await mock.reset();
    const txHash = await pendingDeposit();
    await mock.setReceiptMode({ reverted: null });
    // Anyone can submit the authorization: another tx may have executed it first, and the deposit
    // arrived. Before, the revert alone dropped the entry, and the runbook said "re-sign".
    await mock.setAuthStateMode({ used: null });
    expect((await example.reconcileEvmDeposit(txHash)).err).toContain('used on chain');
    expect(await tracked(txHash)).toBe(true);
    await mock.setAuthStateMode({ error: null });
    expect((await example.reconcileEvmDeposit(txHash)).err).toContain('could not be checked');
    expect(await tracked(txHash)).toBe(true);
    await mock.setAuthStateMode({ unused: null });
    expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('reverted');
    expect(await tracked(txHash)).toBe(false);
  });

  // ── A revert whose authorization reads used: cancelled, or executed by another transaction? ──
  //
  // The library reads the token's events (eth_getLogs). The mock answers per setLogsMode, shaped by
  // the library's filter; #none (the default) matches nothing, which the library answers as it did
  // before it read events. Every payment here comes from the canister's own address.

  const evTopic = (sig: string) => '0x' + Buffer.from(keccak_256(Buffer.from(sig))).toString('hex');
  const AUTH_USED = evTopic('AuthorizationUsed(address,bytes32)');
  const AUTH_CANCELED = evTopic('AuthorizationCanceled(address,bytes32)');
  const ERC20_TRANSFER = evTopic('Transfer(address,address,uint256)');
  const topicOf = (a: string) => '0x' + a.replace(/^0x/, '').toLowerCase().padStart(64, '0');
  const hexOf = (b: Uint8Array | number[]) => '0x' + Buffer.from(b).toString('hex');
  const MOCK_RECEIPT_BLOCK = 24_000_000n; // the block of every receipt the mock reports

  // Seconds left on the payer's cooldown, read from the refusal of a session open (its text names
  // the end). The refusal comes before the open's simulation, so nothing is checked or sent.
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  async function coolingSecondsLeft(sig?: any): Promise<number> {
    const sims: bigint = await mock.getSimulations();
    const res = await full.openSession(sessionCfg, sig ?? (await evmSessionSig(50_000n)));
    const m = /refused until (\d+) \(Unix seconds\)/.exec(String(res.err));
    expect(m).not.toBeNull();
    expect(await mock.getSimulations()).toBe(sims);
    return Number(m![1]) - Math.floor(Date.now() / 1000);
  }

  // A settle whose answer text comes back (settleToSplit over Candid), paying the 500-bps split.
  async function splitSettle(amount: bigint) {
    expect(await example.setEvmSplitCeiling([1000n])).toHaveProperty('ok');
    try {
      const self = (await full.gatewayRecipient())[0] as string;
      const split = splitAddress(FINDER, self, 500);
      const res = await example.settleToSplit(await sigTo(split, amount), [amount], FINDER, 500n);
      return { res, split };
    } finally {
      await example.setEvmSplitCeiling([]);
    }
  }

  const settleRevertsUsed = async () => {
    await mock.reset();
    await mock.setReceiptMode({ reverted: null });
    await mock.setAuthStateMode({ used: null });
  };

  it('a revert whose authorization the payer CANCELLED fails: nothing moved, an hour of cooldown, its server nonce freed', async () => {
    if (skip) return;
    await settleRevertsUsed();
    await mock.setLogsMode({ cancelled: null });
    const req = await searchChallenge();
    const paid = await searchPaymentFor(req);
    const res = await paySearch(paid);
    expect(res.status).toBe(402);
    expect((await res.json()).errorReason).toBe('invalid_transaction_state'); // final, not pending
    expect(await mock.getLogsCalls()).toBe(1n);
    expect(await mock.getLastReceiptHash()).toEqual([await sendHash(1)]); // the reverted tx's, read again
    // The read: the token's three events for (payer, nonce) or (payer → payee), over the 500 blocks
    // up to the reverted tx's block.
    const [f] = await mock.getLastLogsFilter();
    const self = (await full.gatewayRecipient())[0] as string;
    expect(f.addresses).toEqual([USDC.toLowerCase()]);
    expect(f.toBlock).toEqual([{ Number: MOCK_RECEIPT_BLOCK }]);
    expect(f.fromBlock).toEqual([{ Number: MOCK_RECEIPT_BLOCK - 499n }]);
    const [topics] = f.topics;
    expect(topics[0]).toEqual([AUTH_USED, AUTH_CANCELED, ERC20_TRANSFER]);
    expect(topics[1]).toEqual([topicOf(self)]);
    // The authorization's own nonce, not the server's.
    const signedNonce = JSON.parse(Buffer.from(paid, 'base64').toString('utf8')).payload
      .authorization.nonce as string;
    expect(topics[2][0].toLowerCase()).toBe(signedNonce.toLowerCase());
    expect(topics[2][1]).toBe(topicOf(req.payTo as string));
    expect(await coolingSecondsLeft()).toBeGreaterThan(3000); // the full hour
    // The server nonce was unlocked: a fresh authorization under the same challenge goes through.
    await example.clearEvmPayerCooldowns();
    await mock.setReceiptMode({ confirmed: null });
    expect((await paySearch(await searchPaymentFor(req))).status).toBe(200);
    // The answer says so.
    await mock.setReceiptMode({ reverted: null });
    const { res: split } = await splitSettle(1000n);
    expect(split.settlementFailed).toContain('the payer cancelled the authorization on chain');
    expect(split.settlementFailed).toContain('nothing moved');
  });

  it('a revert whose authorization another tx EXECUTED is pending and says the payment arrived; 5-minute hold, its server nonce kept', async () => {
    if (skip) return;
    await settleRevertsUsed();
    const req = await searchChallenge();
    await mock.setLogsMode({ executed: BigInt(req.amount) });
    const res = await paySearch(await searchPaymentFor(req));
    expect((await res.json()).errorReason).toBe('settlement_pending');
    expect(await mock.getLogsCalls()).toBe(1n);
    const left = await coolingSecondsLeft();
    expect(left).toBeGreaterThan(200);
    expect(left).toBeLessThanOrEqual(300); // held for 5 minutes, not cooled for the hour
    // The server nonce stays locked with an unknown outcome: the same challenge does not go through.
    // 2.26.0: a new authorization under it is another payment, refused (NONCE_HELD_BY_ANOTHER_PAYMENT).
    await example.clearEvmPayerCooldowns();
    await mock.setReceiptMode({ confirmed: null });
    const again = await paySearch(await searchPaymentFor(req));
    expect((await again.json()).errorReason).toBe('unexpected_settle_error');
    await mock.setReceiptMode({ reverted: null });
    await mock.setLogsMode({ executed: 1000n });
    const { res: split, split: splitAddr } = await splitSettle(1000n);
    // The payee read is the authorization's signed `to` (here the split, not the payer).
    const [f] = await mock.getLastLogsFilter();
    const self = (await full.gatewayRecipient())[0] as string;
    expect(f.topics[0][1]).toEqual([topicOf(self)]);
    expect(f.topics[0][2][1]).toBe(topicOf(splitAddr));
    expect(await mock.getLastReceiptHash()).toEqual([await sendHash(2)]);
    expect(split.settlementPending).toContain('the payment ARRIVED through that transaction');
    expect(split.settlementPending).toContain(`1000 reached the split ${splitAddr}`);
    expect(split.settlementPending).toContain('not both');
    expect(split).not.toHaveProperty('ok'); // no receipt
  });

  it('a revert whose events cannot be read (or tell nothing) stays "funds may have arrived", now with the hour of cooldown', async () => {
    // 2.26.0: an hour, not 5 minutes: a copier's execution reads as executed, so what is left is an
    // unreadable chain or the payer's own doing (its nonce spent on another authorization).
    if (skip) return;
    await settleRevertsUsed();
    await mock.setLogsMode({ error: null });
    const req = await searchChallenge();
    const res = await paySearch(await searchPaymentFor(req));
    expect((await res.json()).errorReason).toBe('settlement_pending');
    expect(await coolingSecondsLeft()).toBeGreaterThan(3000);
    await example.clearEvmPayerCooldowns();
    await mock.setReceiptMode({ confirmed: null });
    const again = await paySearch(await searchPaymentFor(req)); // server nonce kept: another payment is refused
    expect((await again.json()).errorReason).toBe('unexpected_settle_error');
    await mock.setReceiptMode({ reverted: null });
    for (const mode of [{ error: null }, { inconsistent: null }, { none: null }]) {
      await example.clearEvmPayerCooldowns();
      await mock.setLogsMode(mode);
      const { res: split } = await splitSettle(1000n);
      expect(split.settlementPending).toContain('Funds may have arrived');
      expect(split.settlementPending).toContain('could not tell which');
    }
  });

  it('a reverted session deposit: failed if the payer cancelled; pending "ARRIVED" if another tx executed it; pending "could not tell" otherwise', async () => {
    if (skip) return;
    await settleRevertsUsed();
    await mock.setLogsMode({ cancelled: null });
    const cancelled = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(cancelled.err).toContain('Settlement failed');
    expect(cancelled.err).toContain('the payer cancelled the deposit authorization on chain');
    expect(await coolingSecondsLeft()).toBeGreaterThan(3000);
    expect(await mock.getLastReceiptHash()).toEqual([await sendHash(1)]);
    await example.clearEvmPayerCooldowns();
    // From another payer, so the payer and the payee the read names differ.
    await mock.setLogsMode({ executed: 50_000n });
    const otherFrom = (await full.evmAddressAt(OTHER_PATH)).ok as string;
    const payTo = (await full.gatewayRecipient())[0] as string;
    const deposit = await otherPayerSessionSig(OTHER_PATH, 50_000n);
    const executed = await full.openSession(sessionCfg, deposit);
    expect(executed.err).toContain('Settlement pending');
    expect(executed.err).toContain('the deposit ARRIVED through that transaction');
    const [f] = await mock.getLastLogsFilter();
    expect(f.topics[0][1]).toEqual([topicOf(otherFrom)]);
    expect(f.topics[0][2][0]).toBe(hexOf(deposit.authorization[0].nonce));
    expect(f.topics[0][2][1]).toBe(topicOf(payTo));
    expect(await mock.getLastReceiptHash()).toEqual([await sendHash(2)]);
    let left = await coolingSecondsLeft(await otherPayerSessionSig(OTHER_PATH, 50_000n));
    expect(left).toBeGreaterThan(200);
    expect(left).toBeLessThanOrEqual(300);
    await example.clearEvmPayerCooldowns();
    // An event about another authorization says nothing about this one.
    await mock.setLogsMode({ cancelledOther: null });
    const foreign = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(foreign.err).toContain('could not tell which');
    await example.clearEvmPayerCooldowns();
    await mock.setLogsMode({ error: null });
    const unreadable = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(unreadable.err).toContain('Settlement pending');
    expect(unreadable.err).toContain('could not tell which');
    left = await coolingSecondsLeft();
    expect(left).toBeGreaterThan(3000); // 2.26.0: an hour
    expect(await mock.getLogsCalls()).toBe(4n);
    expect(await mock.sentTxCount()).toBe(4n);
  });

  it('reconcileEvmDeposit: a reverted deposit the payer cancelled is dropped; one another tx executed is kept as arrived; unreadable events keep it', async () => {
    if (skip) return;
    await mock.reset();
    // A pending deposit from another payer, so the payer and the payee the read names differ.
    await mock.setReceiptMode({ pendingThenConfirmed: 999n });
    const deposit = await otherPayerSessionSig(OTHER_PATH, 50_000n);
    expect(await full.openSession(sessionCfg, deposit)).toHaveProperty('err');
    expect(await example.clearEvmPayerCooldowns()).toBe(1n);
    const txHash = await sendHash(1);
    expect(await tracked(txHash)).toBe(true);
    await mock.setReceiptMode({ reverted: null });
    await mock.setAuthStateMode({ used: null });
    await mock.setLogsMode({ error: null });
    expect((await example.reconcileEvmDeposit(txHash)).err).toContain('could not tell which');
    const [f] = await mock.getLastLogsFilter();
    expect(f.topics[0][1]).toEqual([topicOf((await full.evmAddressAt(OTHER_PATH)).ok as string)]);
    expect(f.topics[0][2][0]).toBe(hexOf(deposit.authorization[0].nonce));
    expect(f.topics[0][2][1]).toBe(topicOf((await full.gatewayRecipient())[0] as string));
    expect(await mock.getLastReceiptHash()).toEqual([txHash]);
    expect(await tracked(txHash)).toBe(true);
    await mock.setLogsMode({ executed: 50_000n });
    expect((await example.reconcileEvmDeposit(txHash)).err).toContain(
      'the deposit ARRIVED through that transaction',
    );
    expect(await tracked(txHash)).toBe(true);
    await mock.setLogsMode({ cancelled: null });
    expect(await example.reconcileEvmDeposit(txHash)).toHaveProperty('reverted');
    expect(await tracked(txHash)).toBe(false);
    expect(await mock.getLogsCalls()).toBe(3n);
  });

  // ── confirmTransaction answers #err when the chain could not be read (P4) ──

  it('a deposit whose receipt reads end in a provider error or a disagreement is "confirmation unavailable"; not mined is "not yet confirmed"', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ error: null });
    const failed = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(failed.err).toContain(
      'confirmation unavailable: Receipt read failed (Provider: no permission)',
    );
    expect(await mock.getReceiptPolls()).toBe(4n); // every poll was tried
    await example.clearEvmPayerCooldowns();
    await mock.setReceiptMode({ inconsistent: null });
    const disagree = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(disagree.err).toContain(
      'confirmation unavailable: Receipt read failed (providers disagree)',
    );
    await example.clearEvmPayerCooldowns();
    await mock.setReceiptMode({ pendingThenConfirmed: 999n });
    const notMined = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(notMined.err).toContain('broadcast but not yet confirmed');
    expect(notMined.err).not.toContain('confirmation unavailable');
    // All three were broadcast and are tracked for reconcileEvmDeposit.
    for (const n of [1, 2, 3]) expect(await tracked(await sendHash(n))).toBe(true);
  });

  // ── 2.34.0 ──

  // What GET /content/<id> sells here: one small chunk.
  async function storedContent(id: string): Promise<string> {
    const bytes = new TextEncoder().encode('paid for once');
    const stored = await full.uploadContent(id, 'text/plain', bytes);
    if (!('ok' in stored)) expect(JSON.stringify(stored)).toMatch(/exists/i);
    return `/content/${id}`;
  }
  // A signed payment for `path`, under its own 402 challenge, from the payer at `derivation`.
  async function paymentFor(path: string, derivation: Uint8Array[] = OTHER_PATH): Promise<string> {
    const challenge = await fetch(`${raw()}${path}`);
    expect(challenge.status).toBe(402);
    const req = (await challenge.json()).accepts.find(
      (a: { network: string }) => a.network === 'eip155:8453',
    );
    const amount = BigInt(req.amount);
    const a = await otherPayerAuthorization(derivation, amount);
    return editHeader(await settleBody(1000n), (payment) => {
      payment.accepted = req;
      payment.payload = {
        signature: a.signature,
        authorization: {
          from: a.from,
          to: a.payTo,
          value: amount.toString(),
          validAfter: '0',
          validBefore: a.validBefore.toString(),
          nonce: hexOf(a.nonce),
        },
      };
    });
  }
  const pay = (path: string, header: string) =>
    fetch(`${raw()}${path}`, { headers: { 'PAYMENT-SIGNATURE': header } });
  const settlementOf = (res: Response): SettleResult =>
    JSON.parse(Buffer.from(res.headers.get('payment-response') ?? '', 'base64').toString('utf8'));

  it('2.34.0: a payer whose answer was lost sends the same request again and gets what it bought, charged once', async () => {
    // Mutations (example): drop the paidBefore check of a route (the repeat answers
    // settlement_pending with nothing delivered); or drop its URL comparison (one payment collects
    // every resource). (Library) settledReceipt ignores the server nonce.
    if (skip) return;
    await mock.reset();
    const path = await storedContent('lost-answer');
    const paid = await paymentFor(path);
    const first = await pay(path, paid);
    expect(first.status).toBe(200);
    expect(await first.text()).toBe('paid for once');
    const again = await pay(path, paid);
    expect(again.status).toBe(200);
    expect(await again.text()).toBe('paid for once');
    expect(settlementOf(again)).toEqual(settlementOf(first));
    expect(settlementOf(first).transaction).toBe(await sendHash(1));
    // Not for another resource, and not without the server nonce the payment settled with: the
    // rest of a payment is public on chain.
    const other = await pay(await storedContent('lost-answer-2'), paid);
    expect((await paidRouteResult(other)).errorReason).toBe('settlement_pending');
    const stranger = altered(paid, (await (await fetch(`${raw()}${path}`)).json()).accepts[0]);
    expect((await paidRouteResult(await pay(path, stranger))).errorReason).toBe(
      'settlement_pending',
    );
    const search = await paymentFor('/search?q=x');
    const results = await (await pay('/search?q=x', search)).text();
    expect(await (await pay('/search?q=x', search)).text()).toBe(results);
    expect((await pay('/search?q=y', search)).status).toBe(402);
    expect(await mock.sentTxCount()).toBe(2n);
    // Deleted since: the answer says that the payment went through, and where. (Mutation: refuse the
    // request before looking whether it was paid for.)
    expect(await full.deleteContent('lost-answer')).toHaveProperty('ok');
    const gone = await pay(path, paid);
    expect(gone.status).toBe(404);
    expect(settlementOf(gone)).toEqual(settlementOf(first));
  });

  it('2.34.0: a payment sent but not confirmed names its tx in the answer, and the operator finds it listed', async () => {
    // Mutations: settleResultJson names a tx only for a settled payment (the payer is told "pending"
    // with nothing to look up); or settleCore does not note the charge on its #pending path.
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ pendingThenConfirmed: 999n });
    const path = await storedContent('unconfirmed');
    const paid = await paymentFor(path);
    const res = await paidRouteResult(await pay(path, paid));
    const tx = await sentTx(1);
    expect(res).toMatchObject({ success: false, errorReason: 'settlement_pending' });
    expect(res.transaction).toBe(tx.hash);
    const listed = (await example.listUnconfirmedCharges()) as {
      txHash: string[];
      from: string;
      amount: bigint;
      since: bigint;
    }[];
    const mine = listed.find((c) => c.txHash[0] === tx.hash)!;
    expect(mine.amount).toBe(5_000n);
    expect(Math.abs(Number(mine.since) - Date.now() / 1000)).toBeLessThan(300);
    expect(tx.data.slice(0, 10)).toBe('0xe3ee160e'); // transferWithAuthorization
    expect(tx.data).toContain(mine.from.toLowerCase().slice(2));
  });

  it('2.34.0: an authorization the token says is already used is never answered "failed, pay again"', async () => {
    // As after an upgrade that made the canister forget the payment. Mutations (Gateway.settleCore,
    // Sessions.openEvmSession): answer every simulation revert as failed: the payer pays twice; or
    // take an unreadable authorization for an unused one.
    // Seven refused checks: the budget is 10, and one more every 6 seconds.
    if (skip) return;
    const pending = ['settlement_pending', 'Settlement pending'] as const;
    const failed = ['invalid_transaction_state', 'Settlement failed'] as const;
    for (const [revert, state, [reason, open], reads, session] of [
      [{ revertedUsed: null }, { unused: null }, pending, 0n, true], // the revert's own words say it
      [{ reverted: null }, { used: null }, failed, 0n, false], // a short balance: checked after the nonce
      [{ revertedSilent: null }, { used: null }, pending, 1n, false], // no reason: the token is asked
      [{ revertedSilent: null }, { error: null }, pending, 2n, true],
      [{ revertedSilent: null }, { unused: null }, failed, 1n, false],
    ] as const) {
      await mock.reset();
      await mock.setSimulationMode(revert);
      await mock.setAuthStateMode(state);
      const charge = await paidRouteResult(await paySearch(await searchPayment()));
      expect(charge.errorReason).toBe(reason);
      await example.clearEvmPayerCooldowns();
      if (session) {
        const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
        expect(opened.err).toContain(open);
        await example.clearEvmPayerCooldowns();
      }
      expect(await mock.getEthCalls()).toBe(reads);
      expect(await mock.sentTxCount()).toBe(0n);
    }
  });

  it('2.34.0: a bought file in chunks of the largest size can be read', async () => {
    // Mutation (ContentStore): decrypt with mo:chacha again: the query runs out of instructions
    // (IC0522) after the buyer has paid.
    if (skip) return;
    await mock.reset();
    const size = 1_572_864;
    const chunk = (k: number) => Uint8Array.from({ length: size }, (_, i) => (i * 7 + k + 1) & 255);
    const id = `big-${Date.now()}`;
    const mime = 'application/octet-stream';
    expect(await full.uploadContentInit(id, mime, 2n * BigInt(size), 2n)).toHaveProperty('ok');
    for (const k of [0, 1]) {
      expect(await full.uploadContentChunk(id, BigInt(k), chunk(k))).toHaveProperty('ok');
    }
    const self = (await full.gatewayRecipient())[0] as string;
    const bought = await full.getContent(id, [await sigTo(self, 5_000n)]);
    for (const k of [0, 1]) {
      const [got] = await full.getChunk(bought.ok.grant, BigInt(k));
      expect(Buffer.compare(Buffer.from(got), Buffer.from(chunk(k)))).toBe(0);
    }
  });

  it('2.34.0: a send whose nonce read fails sends nothing, and the same payment or deposit goes through later', async () => {
    // Mutations: sign on an unreadable nonce; or keep the authorization claimed after a refusal
    // that sent nothing (Sessions.openEvmSession, Gateway.settleCore): the retry reads "already
    // broadcast".
    if (skip) return;
    await mock.reset();
    await mock.setNonceReadFails(true);
    const paid = await searchPayment();
    const deposit = await evmSessionSig(50_000n);
    expect((await paidRouteResult(await paySearch(paid))).errorReason).toBe('settlement_retry');
    expect((await full.openSession(sessionCfg, deposit)).err).toContain('retry this same payment');
    expect(await sweep()).toHaveProperty('err');
    expect(await mock.sentTxCount()).toBe(0n);
    await mock.setNonceReadFails(false);
    expect((await paySearch(paid)).status).toBe(200);
    const opened = await full.openSession(sessionCfg, deposit);
    expect(opened).toHaveProperty('ok');
    expect(await full.endSession(opened.ok.id)).toHaveProperty('ok');
    expect(await mock.sentTxCount()).toBe(3n); // the charge, the deposit, its refund
    // The refund: the whole unused deposit, to the wallet that paid it.
    expect(await sentTx(3)).toMatchObject({
      to: USDC.toLowerCase(),
      data: transferData(deposit.sender, 50_000n),
    });
  });

  it('2.34.0: while money is paused nothing is sent or charged, and the same payment goes through afterwards', async () => {
    if (skip) return;
    await mock.reset();
    const opened = await full.openSession(sessionCfg, await evmSessionSig(50_000n));
    expect(opened).toHaveProperty('ok');
    const paid = await searchPayment();
    const deposit = await evmSessionSig(50_000n);
    // A payment that runs when the pause begins is counted until it ends.
    await mock.reset();
    await mock.setHoldSimulations(true);
    const held = await searchPayment();
    const running = paySearch(held);
    await until(simulationReached);
    await example.pauseMoney(true);
    try {
      expect(await example.moneyInFlight()).toMatchObject({ paused: true, payments: 1n });
      // Sent again while the first try runs: not "nothing was charged".
      expect((await paidRouteResult(await paySearch(held))).errorReason).toBe('settlement_pending');
      await mock.setHoldSimulations(false);
      expect((await running).status).toBe(200);
      expect((await paySearch(held)).status).toBe(200); // bought before the pause: served
      expect((await paidRouteResult(await pay('/search?q=y', held))).errorReason).toBe(
        'settlement_pending',
      );
      expect(await example.moneyInFlight()).toMatchObject({ payments: 0n, jobPayouts: 0n });
      expect((await paidRouteResult(await paySearch(paid))).errorReason).toBe('settlement_retry');
      expect((await full.openSession(sessionCfg, deposit)).err).toContain('paused for an upgrade');
      expect((await full.endSession(opened.ok.id)).settlementFailed).toContain('paused');
      expect(await mock.sentTxCount()).toBe(1n);
    } finally {
      await mock.setHoldSimulations(false);
      await example.pauseMoney(false);
    }
    expect((await paySearch(paid)).status).toBe(200);
    expect(await full.endSession(opened.ok.id)).toHaveProperty('ok');
    const stranger = Actor.createActor(exampleIdl, {
      agent: await HttpAgent.create({ host: 'http://localhost:4944', shouldFetchRootKey: true }),
      canisterId: exampleId,
    });
    await expect(stranger.pauseMoney(true)).rejects.toThrow();
    await expect(stranger.moneyInFlight()).rejects.toThrow();
    await expect(stranger.listUnconfirmedCharges()).rejects.toThrow();
  });

  it('2.34.0: a wallet buys a job over HTTP, reads the result and disputes it with its signature; the refund and a payout pay the right account', async () => {
    // Mutations (example): start a second job for a repeated payment; or let anyone read the result.
    // (Library) EvmSender.sendErc20Transfer: swap the calldata words, or pay another amount.
    if (skip) return;
    await mock.reset();
    const registered = await full.registerService(
      `evm-outbound wallet buyer ${Date.now()}`,
      'evm-outbound suite',
      { Async: null },
      { Exact: 1_000n },
      'BuyerConfirm:3600',
      [],
      [],
      { Poll: null },
      3_600n,
    );
    const service = registered.ok as string;
    expect(await full.enableService(service)).toHaveProperty('ok');
    const payout = '0x' + '5a'.repeat(20);
    expect(await example.setEvmPayout(payout)).toHaveProperty('ok');
    const path = `/service/${service}`;
    const buyer = (await full.evmAddressAt(OTHER_PATH)).ok as string;
    // The typed data of the library's buyerActionDigest, signed as a wallet signs it.
    const sign = async (action: string, jobId: string): Promise<Uint8Array> => {
      const k256 = (b: Uint8Array) => Buffer.from(keccak_256(b));
      const text = (s: string) => k256(Buffer.from(s, 'utf8'));
      const domain = k256(
        Buffer.concat([
          text(
            'EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)',
          ),
          text('ic402 buyer action'),
          text('1'),
          Buffer.from(CHAIN_ID.toString(16).padStart(64, '0'), 'hex'),
          Buffer.alloc(32),
        ]),
      );
      const struct = k256(
        Buffer.concat([
          text('BuyerAction(string action,string jobId,string canister)'),
          text(action),
          text(jobId),
          text(exampleId),
        ]),
      );
      return hexBytes((await full.signTypedDataAt(OTHER_PATH, domain, struct)).ok.signature);
    };
    try {
      const jobs: string[] = [];
      for (let k = 0; k < 2; k++) {
        const paid = await paymentFor(path);
        const bought = await pay(path, paid);
        expect(bought.status).toBe(200);
        const { jobId } = await bought.json();
        // The answer was lost: the same payment names the same job.
        expect((await (await pay(path, paid)).json()).jobId).toBe(jobId);
        expect(await full.claimJob(jobId)).toHaveProperty('ok');
        const result = new TextEncoder().encode('the result');
        expect(await full.submitJobResult(jobId, result, [], [])).toHaveProperty('ok');
        jobs.push(jobId);
      }
      expect(new Set(jobs).size).toBe(2);
      expect(await mock.sentTxCount()).toBe(2n);
      const [disputed, accepted] = jobs;
      const read = await example.getJobResultEvm(disputed, await sign('read', disputed));
      expect(Buffer.from(read.ok[0]).toString()).toBe('the result');
      const wrong = await example.getJobResultEvm(accepted, await sign('read', disputed));
      expect(wrong.err).toContain('does not authorize');
      expect(
        await example.disputeJobEvm(disputed, await sign('dispute', disputed), 'not as described'),
      ).toHaveProperty('ok');
      expect(await example.resolveDispute(disputed, true)).toHaveProperty('ok');
      expect(await example.resolveDispute(accepted, false)).toHaveProperty('ok');
      const self = ((await full.gatewayRecipient())[0] as string).toLowerCase();
      const usdc = { chainId: CHAIN_ID, to: USDC.toLowerCase(), value: 0n, from: self };
      expect(await sentTx(3)).toMatchObject({ ...usdc, data: transferData(buyer, 1_000n) });
      expect(await sentTx(4)).toMatchObject({ ...usdc, data: transferData(payout, 1_000n) });
    } finally {
      await full.disableService(service);
    }
  });

  // ── Cooldown and the budget of refused checks (2.23.1). Keep these last: the budget test leaves
  // the budget spent for about a minute. ──

  // An authorization from another payer: the canister's signer at another derivation path, so the
  // cooldown it triggers leaves the suite's usual payer alone. EIP-712 hashed here, signed there.
  const OTHER_PATH = [Uint8Array.of(0x23, 0x01)];
  const u256 = (n: bigint) => Buffer.from(n.toString(16).padStart(64, '0'), 'hex');
  const word = (a: string) =>
    Buffer.from(a.replace(/^0x/, '').toLowerCase().padStart(64, '0'), 'hex');
  const k256 = (b: Uint8Array) => Buffer.from(keccak_256(b));
  // An EIP-3009 authorization signed by the canister's signer at `path`, for `value` to the gateway.
  async function otherPayerAuthorization(path: Uint8Array[], value: bigint) {
    const payTo = (await full.gatewayRecipient())[0] as string;
    const from = (await full.evmAddressAt(path)).ok as string;
    const validBefore = BigInt(Math.floor(Date.now() / 1000) + 3600);
    const nonce = randomBytes(32);
    const text = (t: string) => Buffer.from(t);
    const domainSeparator = k256(
      Buffer.concat([
        k256(
          text(
            'EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)',
          ),
        ),
        k256(text('USD Coin')),
        k256(text('2')),
        u256(CHAIN_ID),
        word(USDC),
      ]),
    );
    const structHash = k256(
      Buffer.concat([
        k256(
          text(
            'TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)',
          ),
        ),
        word(from),
        word(payTo),
        u256(value),
        u256(0n),
        u256(validBefore),
        nonce,
      ]),
    );
    const signed = await full.signTypedDataAt(path, domainSeparator, structHash);
    return { from, payTo, validBefore, nonce, signature: signed.ok.signature as string };
  }

  async function otherPayerSettleBody(path: Uint8Array[] = OTHER_PATH): Promise<string> {
    const a = await otherPayerAuthorization(path, 1000n);
    return editHeader(await settleBody(1000n), (payment) => {
      payment.payload = {
        signature: a.signature,
        authorization: {
          from: a.from,
          to: a.payTo,
          value: '1000',
          validAfter: '0',
          validBefore: a.validBefore.toString(),
          nonce: '0x' + a.nonce.toString('hex'),
        },
      };
    });
  }

  // An EVM session-open signature from another payer (see evmSessionSig).
  async function otherPayerSessionSig(path: Uint8Array[], deposit: bigint) {
    const a = await otherPayerAuthorization(path, deposit);
    const sig = hexBytes(a.signature);
    return {
      scheme: 'exact',
      network: 'eip155:8453',
      signature: [],
      publicKey: [randomBytes(32)],
      sender: a.from,
      nonce: [],
      authorization: [
        {
          from: a.from,
          to: a.payTo,
          value: deposit,
          validAfter: 0n,
          validBefore: a.validBefore,
          nonce: a.nonce,
          v: sig[64],
          r: sig.slice(0, 32),
          s: sig.slice(32, 64),
        },
      ],
      asset: [],
    };
  }

  it('2.23.1: a payer whose transfer reverts with its authorization unused is cooled down; others are not', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ reverted: null }); // passes the simulation, reverts, authorization unused
    const first = await postSettle(await otherPayerSettleBody());
    expect(first.success).toBe(false);
    expect(first.errorReason).toBe('invalid_transaction_state');
    expect(await mock.sentTxCount()).toBe(1n);
    const next = await postSettle(await otherPayerSettleBody());
    expect(next.success).toBe(false);
    expect(next.errorReason).toBe('unexpected_settle_error'); // cooling down: final, not "retry"
    expect(await mock.getSimulations()).toBe(1n); // refused before its simulation
    expect(await mock.sentTxCount()).toBe(1n);
    await mock.setReceiptMode({ confirmed: null });
    expect((await postSettle(await settleBody(1000n))).success).toBe(true); // the usual payer is not cooled
    expect(await example.clearEvmPayerCooldowns()).toBe(1n);
    expect((await postSettle(await otherPayerSettleBody())).success).toBe(true); // lifted
  });

  it('2.23.1: an asset spelled without 0x still cools the payer down after a revert', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ reverted: null });
    const header = editHeader(await settleBody(1000n), (payment) => {
      payment.accepted.asset = USDC.replace(/^0x/, '');
    });
    const res = await postSettle(header);
    expect(res.errorReason).toBe('invalid_transaction_state'); // the token was read: authorization unused
    expect(await mock.getEthCalls()).toBe(1n);
    expect(await example.clearEvmPayerCooldowns()).toBe(1n);
  });

  it('2.23.1: a payer whose transfer is unconfirmed after the polls is held; an operator can lift one payer', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setReceiptMode({ pendingThenConfirmed: 999n });
    expect((await postSettle(await settleBody(1000n))).errorReason).toBe('settlement_pending');
    await mock.setReceiptMode({ confirmed: null });
    const held = await postSettle(await settleBody(1000n));
    expect(held.errorReason).toBe('unexpected_settle_error'); // held: final for now, nothing sent
    expect(await mock.sentTxCount()).toBe(1n);
    const self = (await full.gatewayRecipient())[0] as string;
    expect(await example.liftEvmPayerCooldown(CHAIN_ID, USDC, self)).toBe(true);
    expect((await postSettle(await settleBody(1000n))).success).toBe(true);
  });

  it('2.23.1: the budget bounds simulations in flight — a burst of opens from many wallets checks at most 10', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSimulationMode({ reverted: null }); // unfunded wallets: every check refuses
    // Distinct callers (no shared open lock), each paying from its own wallet. Candid calls reach
    // the canister together; HTTP through the local gateway arrives about ten at a time.
    const N = 16;
    const payers = [];
    for (let i = 0; i < N; i++) {
      const caller = await HttpAgent.create({
        identity: Secp256k1KeyIdentity.generate(),
        host: 'http://localhost:4944',
        shouldFetchRootKey: true,
      });
      payers.push({
        actor: createExampleActor(caller, exampleId),
        sig: await otherPayerSessionSig([Uint8Array.of(0x30, i)], 50_000n),
      });
    }
    await mock.setHoldSimulations(true);
    let returned = 0;
    let results: { err?: string }[] = [];
    try {
      const opens = payers.map((p) =>
        p.actor.openSession(sessionCfg, p.sig).then((r: { err?: string }) => {
          returned++;
          return r;
        }),
      );
      // Every open is then either held in its check or already refused.
      await until(async () => (await mock.getSimulations()) + BigInt(returned) >= BigInt(N));
      // At most the 10 tokens, plus one if a refill fell inside the burst (one every 6 s).
      expect(await mock.getSimulations()).toBeLessThanOrEqual(11n);
      await mock.setHoldSimulations(false);
      results = await Promise.all(opens);
    } finally {
      await mock.setHoldSimulations(false);
    }
    const unchecked = results.filter((r) =>
      String(r.err).includes('budget for checking payments'),
    ).length;
    expect(BigInt(unchecked) + (await mock.getSimulations())).toBe(BigInt(N));
    expect(await mock.sentTxCount()).toBe(0n);
  });

  it('2.23.1: refused checks are budgeted — after about 10 in a minute, payments are not checked until one refills', async () => {
    if (skip) return;
    await mock.reset();
    await mock.setSimulationMode({ reverted: null }); // every check refuses, as for an unfunded payer
    let refusedUnchecked = false;
    for (let i = 0; i < 30 && !refusedUnchecked; i++) {
      const sig = await evmSessionSig(50_000n); // sign first, so the open follows the last refusal closely
      const before = await mock.getSimulations();
      const res = await full.openSession(sessionCfg, sig);
      if (String(res.err).includes('budget for checking payments')) {
        expect(String(res.err)).toContain('retry this same payment');
        expect(await mock.getSimulations()).toBe(before); // not checked: no outcall
        refusedUnchecked = true;
      }
    }
    expect(refusedUnchecked).toBe(true);
    expect(await mock.sentTxCount()).toBe(0n);
  });
});
