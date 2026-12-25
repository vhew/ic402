/**
 * 2.27.0 — wiring of the operator limits, checked in the source.
 *
 * setReadWaits reaches every read site, and no send. What a timed-out read does is pinned on the
 * replica (test/evm-outbound.test.ts, test/ledger-faults.test.ts) at a few sites. This source
 * check pins the rest: every EVM-RPC read in the sender goes through a read wrapper (EvmSender.mo,
 * module level) with the sender's wait, every ledger read in Gateway and Sessions through LedgerReads
 * with the ledger wait (one documented exception), a rebuilt sender gets the wait, and the
 * broadcast and transfers stay unbounded. A site added or edited without its wait turns this red.
 *
 * setSignatureCheckRate goes through tokenBucketRateChange, whose arithmetic
 * test/operatorlimits.test.mo checks with an explicit clock: the test interpreter's clock reads
 * 42 ns and never moves, so no gateway-level test can see idle time credited.
 */
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';

const src = (file: string) =>
  readFileSync(new URL(`../src/ic402/${file}`, import.meta.url), 'utf8');

// A bounded-wait call: Motoko's `(with ...; timeout = t)` parenthetical on a send.
const BOUNDED_CALL = /\(with [^)]*\btimeout\s*=/;
const BOUNDED_CALLS = /\(with [^)]*\btimeout\s*=/g;

const EVM_READS = [
  'eth_getTransactionCount',
  'eth_getTransactionReceipt',
  'eth_feeHistory',
  'eth_call',
  'eth_getLogs',
];

describe('2.27.0: read waits reach every read site', () => {
  it('the sender makes no EVM-RPC read except through the read wrappers', () => {
    const s = src('EvmSender.mo');
    for (const m of EVM_READS) expect(s).not.toMatch(new RegExp(`evmRpc\\.${m}\\(`));
  });

  it("every wrapper call in the sender passes the sender's readWait (10 sites)", () => {
    const calls = [
      ...src('EvmSender.mo').matchAll(
        /\bread(?:TransactionCount|TransactionReceipt|FeeHistory|Call|Logs)\(\s*evmRpc,\s*(\w+)/g,
      ),
    ];
    expect(calls.length).toBe(10);
    for (const c of calls) expect(c[1]).toBe('readWait');
  });

  it('the only bounded calls in the sender are the five read wrappers; the broadcast is unbounded', () => {
    const sender = src('EvmSender.mo');
    expect([...sender.matchAll(BOUNDED_CALLS)].length).toBe(EVM_READS.length);
    for (const m of EVM_READS) {
      expect(sender).toMatch(
        new RegExp(
          `case \\(\\?t\\) \\{ await \\(with cycles = EvmRpc\\.RPC_CYCLES; timeout = t\\) rpc\\.${m}\\(`,
        ),
      );
    }
    expect(sender).toMatch(
      /await \(with cycles = EvmRpc\.RPC_CYCLES\) evmRpc\.eth_sendRawTransaction\(/,
    );
    // EvmRpc.mo stays free of awaits: synchronous tests (candid-mirrors) import it.
    expect(src('EvmRpc.mo')).not.toMatch(/\bawait\b/);
  });

  it('a sender rebuilt by setEvmDerivationPath gets the EVM wait and the freezing reserve', () => {
    expect(src('Gateway.mo')).toMatch(
      /case \(#ok\(snd\)\) \{ snd\.setReadWait\(evmReadWait\); snd\.setFreezingReserve\(freezingReserve\); \?snd \}/,
    );
  });

  it("Gateway's ledger fee read uses the ledger wait; no raw ledger read is left", () => {
    const g = src('Gateway.mo');
    expect(g).not.toMatch(/await ledger\.icrc1_(?:fee|balance_of)\(/);
    const calls = [...g.matchAll(/LedgerReads\.(?:fee|balance)\(\s*ledger,\s*(\w+)/g)];
    expect(calls.length).toBe(1);
    expect(calls[0][1]).toBe('ledgerReadWait');
  });

  it("Sessions' ledger reads use the ledger wait, except the failed open's refund fee (5 sites + 1)", () => {
    const s = src('Sessions.mo');
    const calls = [...s.matchAll(/LedgerReads\.(?:fee|balance)\(\s*ledger,\s*(\w+)/g)];
    expect(calls.length).toBe(5);
    for (const c of calls) expect(c[1]).toBe('ledgerReadWait');
    // The documented exception: its failure path guesses the fee, so it stays unbounded.
    const raw = [...s.matchAll(/await ledger\.icrc1_(?:fee|balance_of)\([^\n]*/g)].map((m) => m[0]);
    expect(raw).toEqual(['await ledger.icrc1_fee() } catch (_) { 10_000 };']);
  });

  it('transfers are never bounded', () => {
    for (const f of ['Gateway.mo', 'Sessions.mo', 'Escrow.mo', 'ServiceRegistry.mo']) {
      // The one bounded call that is not a read: the proof verifier, which moves nothing.
      const s = src(f).replace(
        'await (with timeout = VERIFIER_WAIT_SECONDS) verifier.verify_groth16(',
        '',
      );
      expect(s).not.toMatch(BOUNDED_CALL);
    }
  });

  it('the proof verifier is waited for at most 300 seconds', () => {
    const s = src('ServiceRegistry.mo');
    expect(s).toMatch(/let VERIFIER_WAIT_SECONDS\b[^=]*= 300;/);
    expect(s).toMatch(/await \(with timeout = VERIFIER_WAIT_SECONDS\) verifier\.verify_groth16\(/);
  });
});

describe('2.27.0: setSignatureCheckRate wiring', () => {
  it('the setter changes the bucket through tokenBucketRateChange, at the old burst and interval', () => {
    expect(src('Gateway.mo')).toMatch(
      /let changed = tokenBucketRateChange\(facilitatorTokens, facilitatorLastRefill, Time\.now\(\), facilitatorBurst, facilitatorIntervalNs\(\), r\.burst\);\s*facilitatorTokens := changed\.tokens;\s*facilitatorLastRefill := changed\.lastRefill;\s*facilitatorBurst := r\.burst;\s*facilitatorPerMinute := r\.perMinute;/,
    );
  });

  it('admission refills at the current burst and the interval derived from perMinute', () => {
    const g = src('Gateway.mo');
    expect(g).toMatch(
      /tokenBucketStepEvery\(facilitatorTokens, facilitatorLastRefill, Time\.now\(\), facilitatorBurst, facilitatorIntervalNs\(\)\)/,
    );
    expect(g).toMatch(
      /func facilitatorIntervalNs\(\) : Nat \{ 60_000_000_000 \/ facilitatorPerMinute \}/,
    );
  });
});

/**
 * The example's HTTP handlers and diagnostics, which only a replica can run. What an oversized
 * request and a stranger's call get back is in test/integration.test.ts; the order of the checks
 * shows only in what a refusal costs, so it is checked here.
 */
describe('the example refuses before it does work', () => {
  const main = readFileSync(new URL('../example/main.mo', import.meta.url), 'utf8');
  // A public function's text, up to the next one, without comments.
  const body = (name: string) => {
    const from = main.search(new RegExp(`\\n  public [^\\n]*\\bfunc ${name}\\(`));
    expect(from, name).toBeGreaterThan(-1);
    const to = main.indexOf('\n  public ', from + 1);
    return main.slice(from, to === -1 ? undefined : to).replace(/\/\/.*/g, '');
  };

  it('both HTTP methods refuse an oversized request before they read it', () => {
    for (const name of ['http_request', 'http_request_update']) {
      expect(body(name)).toMatch(
        /^[^{]*\{\s*switch \(Http\.oversizedRequest\(request, MAX_HTTP_BODY_BYTES\)\) \{ case \(\?refusal\) \{ return refusal \}/,
      );
    }
  });

  it('the cycle floor comes before the payment header is parsed', () => {
    const b = body('http_request_update');
    const floor = b.indexOf('if (gate.cyclesBelowFloor()) { return');
    const parse = b.search(/Http\.parse\w*PaymentHeader\(/);
    expect(floor).toBeGreaterThan(-1);
    expect(parse).toBeGreaterThan(floor);
  });

  it('the keccak256 and Ed25519 diagnostics check the caller before they compute', () => {
    for (const [name, work] of [
      ['keccak256', 'EvmAddress.keccak256('],
      ['ed25519Verify', 'Ed25519.verify('],
      ['ed25519VerifyCost', 'Ed25519.verify('],
    ]) {
      const b = body(name);
      const gate = b.indexOf('requireController(msg.caller);');
      expect(gate, name).toBeGreaterThan(-1);
      expect(b.indexOf(work), name).toBeGreaterThan(gate);
    }
  });
});
