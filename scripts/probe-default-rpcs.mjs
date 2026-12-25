#!/usr/bin/env node
// Asks each default EVM RPC compiled into @ic402/client for its chain id.
//
// The defaults are third-party endpoints and no test or CI job contacts them, so a dead one is
// otherwise found by a user. Run this before a release (RELEASING.md, pre-release checklist). It
// reads the table from the built client, so build first: pnpm build:client.
//
// Exit 0 when every endpoint answers with its own chain id, 1 otherwise. Needs the network, which
// is why it is not a CI job: a third party's outage must not turn a pull request red.
import { createEvmClient } from '../packages/client/dist/evm.js';

const CHAIN_IDS = [1, 11155111, 8453, 84532, 43114, 43113, 10, 11155420, 42161, 421614];

let failed = 0;
for (const id of CHAIN_IDS) {
  let url = '(no default)';
  try {
    const client = createEvmClient(id);
    url = client.transport.url;
    const got = await client.getChainId();
    if (got === id) {
      console.log(`ok    ${id}  ${url}`);
    } else {
      failed++;
      console.log(`FAIL  ${id}  ${url}: answered as chain ${got}`);
    }
  } catch (e) {
    failed++;
    const why = String(e?.shortMessage ?? e?.message ?? e).split('\n')[0];
    console.log(`FAIL  ${id}  ${url}: ${why}`);
  }
}
if (failed > 0) {
  console.error(`${failed} default endpoint(s) did not answer correctly.`);
  process.exit(1);
}
