#!/usr/bin/env node
// =============================================================================
// check-idl-did.mjs — the SDK's exampleIdlFactory matches example/example.did
//
// WHY. packages/client/src/idl.ts is written by hand, while example.did is generated from
// example/main.mo (the did-sync job). Nothing compared the two, so the IDL declared two methods the
// canister does not have, and left out recoverEscrow, which the canister's own answers tell a payer
// to call. A wrong argument or reply shape shows only on a live call, for a reply after the payment.
//
// WHAT. Every method the IDL declares must be in the .did with the same arguments, results and
// query annotation. A .did method the IDL leaves out must be listed in NOT_DECLARED below.
//
// Usage (needs pnpm install; no build):
//   node scripts/check-idl-did.mjs              # gate
//   node scripts/check-idl-did.mjs --self-test  # prove the gate still fails
// =============================================================================
import { readFileSync } from 'node:fs';
import { IDL } from '@icp-sdk/core/candid';
import { exampleIdlFactory } from '../packages/client/src/idl.ts';

// example.did methods the SDK leaves out on purpose. One that a payer, a buyer or a service operator
// may call does not belong here: declare it in idl.ts.
const NOT_DECLARED = [
  // The IC's HTTP gateway calls these.
  'http_request',
  'http_request_update',
  // Controller only: recovery (docs/recovery-runbook.md).
  'checkPayouts',
  'clearEvmPayerCooldowns',
  'clearRefundOwed',
  'forceResolveSession',
  'liftEvmGasStop',
  'liftEvmPayerCooldown',
  'listJobs',
  'listPendingEvmDeposits',
  'listUnconfirmedCharges',
  'listUnfinishedSessions',
  'moneyInFlight',
  'pauseMoney',
  'pendingEvmDepositCount',
  'reconcileEvmDeposit',
  'reconcileJob',
  'reconcileSession',
  'resolveDispute',
  'resolveJob',
  'resumePayouts',
  'sweepEvm',
  'sweepIcp',
  // Controller only: settings, and what the replica suites use.
  'getEvmChains',
  'getEvmDrainMode',
  'precheckEvmPayment',
  'setEvmChains',
  'setEvmDrainMode',
  'setEvmSessionLimits',
  'setEvmSplitCeiling',
  'setReadWaits',
  'setSignatureCheckRate',
  'settleToSplit',
];

const PRIMITIVES = {
  bool: IDL.Bool,
  text: IDL.Text,
  null: IDL.Null,
  reserved: IDL.Reserved,
  empty: IDL.Empty,
  principal: IDL.Principal,
  nat: IDL.Nat,
  nat8: IDL.Nat8,
  nat16: IDL.Nat16,
  nat32: IDL.Nat32,
  nat64: IDL.Nat64,
  int: IDL.Int,
  int8: IDL.Int8,
  int16: IDL.Int16,
  int32: IDL.Int32,
  int64: IDL.Int64,
  float32: IDL.Float32,
  float64: IDL.Float64,
  blob: IDL.Vec(IDL.Nat8),
};

/** The methods of a .did as moc writes it, as IDL functions by name. Throws on anything unknown. */
function parseDid(text) {
  const tokens = text
    .replace(/\/\/.*$/gm, '')
    .match(/"[^"]*"|[A-Za-z_][A-Za-z0-9_]*|->|[{}();:=,]|[^\s]/g);
  let at = 0;
  const peek = (ahead = 0) => tokens[at + ahead];
  const next = () => tokens[at++];
  const expect = (t) => {
    if (next() !== t) {
      throw new Error(
        `expected "${t}", got "${tokens[at - 1]}" after "${tokens.slice(Math.max(0, at - 8), at - 1).join(' ')}"`,
      );
    }
  };
  const name = () => next().replace(/^"|"$/g, '');
  const declared = new Map(); // type name → the position of its definition
  const type = () => {
    const t = next();
    if (t === 'opt') return IDL.Opt(type());
    if (t === 'vec') return IDL.Vec(type());
    if (t === 'record' || t === 'variant') return fields(t);
    if (Object.hasOwn(PRIMITIVES, t)) return PRIMITIVES[t];
    if (!declared.has(t)) throw new Error(`unknown type "${t}"`);
    // moc writes types in any order, so a named one is read where it is defined, at each use.
    const back = at;
    at = declared.get(t);
    const named = type();
    at = back;
    return named;
  };
  const fields = (kind) => {
    const out = [];
    expect('{');
    while (peek() !== '}') {
      if (peek(1) === ':') {
        const label = name();
        expect(':');
        out.push([label, type()]);
      } else if (kind === 'variant') out.push([name(), IDL.Null]);
      else out.push([null, type()]); // a tuple's field
      if (peek() === ';') next();
    }
    expect('}');
    if (kind === 'variant') return IDL.Variant(Object.fromEntries(out));
    if (out.length > 0 && out.every(([label]) => label === null)) {
      return IDL.Tuple(...out.map(([, t]) => t));
    }
    return IDL.Record(Object.fromEntries(out));
  };
  const args = () => {
    const out = [];
    expect('(');
    while (peek() !== ')') {
      if (peek(1) === ':') at += 2; // an argument's name is documentation only
      out.push(type());
      if (peek() === ',') next();
    }
    expect(')');
    return out;
  };

  // First the type names, so that a definition can use a later one.
  while (peek() === 'type') {
    next();
    const label = name();
    expect('=');
    declared.set(label, at);
    for (let depth = 0; depth > 0 || peek() !== ';'; at++) {
      if (peek() === undefined) throw new Error(`type "${label}" has no end`);
      if (peek() === '{') depth++;
      if (peek() === '}') depth--;
    }
    expect(';');
  }
  expect('service');
  expect(':');
  expect('{');
  const methods = new Map();
  while (peek() !== '}') {
    const label = name();
    expect(':');
    const argTypes = args();
    expect('->');
    const retTypes = args();
    const annotations = [];
    while (peek() !== ';') annotations.push(next());
    expect(';');
    methods.set(label, IDL.Func(argTypes, retTypes, annotations));
  }
  return methods;
}

/** What is wrong between a .did and an IDL's methods: one line each, none when they agree. */
function compare(did, idl, notDeclared) {
  const problems = [];
  for (const [method, func] of idl) {
    const inDid = did.get(method);
    if (!inDid) {
      problems.push(`${method}: declared in idl.ts, but example.did has no such method`);
    } else if (inDid.name !== func.name) {
      // Record and variant fields are in hash order in both, so equal types print the same.
      let i = 0;
      while (inDid.name[i] === func.name[i]) i++;
      const from = Math.max(0, i - 40);
      problems.push(
        `${method}: the shapes differ\n      example.did …${inDid.name.slice(from, i + 60)}…\n      idl.ts      …${func.name.slice(from, i + 60)}…`,
      );
    }
    if (notDeclared.includes(method)) {
      problems.push(`${method}: declared in idl.ts, so take it off NOT_DECLARED`);
    }
  }
  for (const method of did.keys()) {
    if (!idl.has(method) && !notDeclared.includes(method)) {
      problems.push(
        `${method}: in example.did, but neither declared in idl.ts nor listed in NOT_DECLARED`,
      );
    }
  }
  for (const method of notDeclared) {
    if (!did.has(method)) problems.push(`${method}: on NOT_DECLARED, but not in example.did`);
  }
  return problems;
}

const DID = readFileSync(new URL('../example/example.did', import.meta.url), 'utf8');
const IDL_METHODS = new Map(exampleIdlFactory()._fields);

function selfTest() {
  const edit = (from, to) => {
    if (!DID.includes(from)) throw new Error(`self-test: "${from}" is not in example.did any more`);
    return DID.replace(from, to);
  };
  const without = (method) => new Map([...IDL_METHODS].filter(([m]) => m !== method));
  // What is planted, the method the gate must name (null: none), and what differs from the real input.
  const cases = [
    ['nothing', null, {}],
    [
      'a renamed argument',
      null,
      { did: edit('(sessionId: text, amount: nat)', '(id: text, n: nat)') },
    ],
    [
      'a method the canister lost',
      'recoverEscrow',
      { did: edit('  recoverEscrow:', '  recover:') },
    ],
    [
      'a new method',
      'refundMe',
      { did: edit('  search: (', '  refundMe: () -> ();\n  search: (') },
    ],
    ['a changed argument', 'recoverEscrow', { did: edit('amount: nat) ->', 'amount: nat64) ->') }],
    [
      'a new arm in a named result',
      'endSession',
      { did: edit('   settlementPending: text;', '   settlementPending: text;\n   parked;') },
    ],
    [
      'a new field in a named record',
      'requestSession',
      { did: edit('   minDeposit: opt nat;', '   minDeposit: opt nat;\n   tip: nat;') },
    ],
    [
      'a query made an update',
      'listContent',
      { did: edit('ContentEntry) query', 'ContentEntry)') },
    ],
    ['a method dropped from idl.ts', 'setEvmPayout', { idl: without('setEvmPayout') }],
    ['a stale list entry', 'gone', { list: [...NOT_DECLARED, 'gone'] }],
    ['a list entry that is declared', 'search', { list: [...NOT_DECLARED, 'search'] }],
  ];
  let failed = 0;
  for (const [planted, method, { did = DID, idl = IDL_METHODS, list = NOT_DECLARED }] of cases) {
    const problems = compare(parseDid(did), idl, list);
    const caught = problems.some((p) => p.startsWith(`${method}:`));
    if (method === null ? problems.length === 0 : caught) continue;
    failed++;
    console.error(`✗ self-test FAILED: ${planted}: expected ${method ?? 'no problem'}, got:`);
    console.error(problems);
  }
  if (failed > 0) process.exit(1);
  console.log(`OK: self-test, ${cases.length} cases`);
}

if (process.argv.includes('--self-test')) {
  selfTest();
} else {
  const did = parseDid(DID);
  const problems = compare(did, IDL_METHODS, NOT_DECLARED);
  if (problems.length > 0) {
    console.error('packages/client/src/idl.ts and example/example.did disagree:');
    for (const p of problems) console.error(`  ✗ ${p}`);
    process.exit(1);
  }
  console.log(
    `OK: the ${IDL_METHODS.size} methods in idl.ts match example.did (${did.size} methods)`,
  );
}
