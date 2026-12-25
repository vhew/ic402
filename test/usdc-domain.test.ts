import { execFileSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { afterAll, describe, expect, it } from 'vitest';
import { domainSeparator } from '../packages/client/node_modules/viem/_esm/index.js';
import { X402_USDC_BY_CHAIN, usdcDomain } from '../packages/client/src';
import { usdcName } from '../example/client/src/evm';

/**
 * DOMAIN_SEPARATOR() of each chain's USDC, read from the contract on 2026-12-25. A signature made
 * under any other EIP-712 name or version is refused there, after the canister paid to broadcast it.
 */
const ON_CHAIN: Record<number, string> = {
  1: '0x06c37168a7db5138defc7866392bb87a741f9b3d104deb5094588ce041cae335',
  10: '0x26d9c34bb1a1c312f69c53b2d93b8be20faafba63af2438c6811713c9b1f933f',
  8453: '0x02fa7265e7c5d81118673727957699e4d68f74cd74b7db77da710fe8a2c7834f',
  42161: '0x08d11903f8419e68b1b8721bcbe2e9fc68569122a77ef18c216f10b3b5112c78',
  43113: '0xfe9fa105a0e9629446730e544caa6b8d05d8d4fc93451750dc50e2ddd6d374b3',
  43114: '0xbbea200329a938bc3438984a49cb0732e66d66d7bd59c127abacc1710e77f7b3',
  84532: '0x71f17a3b2ff373b803d70a5a07c046c1a2bc8e89c09ef722fcb047abe94c9818',
  421614: '0x85944e1292d007732838d6eadfa67589b78ffcededbd4df60488d0af251308bb',
  11155111: '0xb90e5057db141a932946e64d09ccb7ffc9b00bd79fec26f698d29af0c83320a6',
  11155420: '0x09d038a3e46040fc37eb01174dbbcdb7981fbd8eafd9e1a857b1c67805dfb29e',
};

const separator = (domain: ReturnType<typeof usdcDomain>) => domainSeparator({ domain });

/** The chains of an example main.mo: id, token address and advertised name (null = "USD Coin"). */
const chainsIn = (source: string) =>
  [
    ...source.matchAll(
      /chainId = (\d+);\s+recipient = "0x0+";\s+tokens = \[\{ address = "(0x\w+)";.*? name = (null|\?"([^"]+)")/g,
    ),
  ].map((m) => ({ chainId: Number(m[1]), address: m[2], name: m[4] }));

describe("USDC's EIP-712 domain", () => {
  const root = resolve(__dirname, '..');
  const dir = mkdtempSync(join(tmpdir(), 'ic402-domain-'));
  afterAll(() => rmSync(dir, { recursive: true, force: true }));

  it('usdcDomain matches every contract, given the name the contract has', () => {
    expect(Object.keys(X402_USDC_BY_CHAIN).sort()).toEqual(Object.keys(ON_CHAIN).sort());
    for (const [id, onChain] of Object.entries(ON_CHAIN)) {
      const chainId = Number(id);
      const domain = usdcDomain(chainId, X402_USDC_BY_CHAIN[chainId], usdcName(chainId));
      expect(separator(domain), `chain ${id}`).toBe(onChain);
    }
    // Without a name it is the mainnet one, as before.
    expect(separator(usdcDomain(8453, X402_USDC_BY_CHAIN[8453]))).toBe(ON_CHAIN[8453]);
  });

  it('the example advertises the right name, as committed and as patched for the testnets', () => {
    mkdirSync(join(dir, 'example'));
    copyFileSync(join(root, 'example/main.mo'), join(dir, 'example/main.mo'));
    const committed = readFileSync(join(dir, 'example/main.mo'), 'utf8');
    // Sourced from a copy: the script edits example/main.mo of the directory it runs in.
    execFileSync('bash', [
      '-c',
      'source "$1/scripts/patch-local.sh" && cd "$2" && patch_evm_testnet',
      'patch',
      root,
      dir,
    ]);
    const patched = readFileSync(join(dir, 'example/main.mo'), 'utf8');

    const chains = [...chainsIn(committed), ...chainsIn(patched)];
    expect(chains.map((c) => c.chainId).sort()).toEqual(Object.keys(ON_CHAIN).map(Number).sort());
    for (const { chainId, address, name } of chains) {
      expect(separator(usdcDomain(chainId, address, name)), `chain ${chainId}`).toBe(
        ON_CHAIN[chainId],
      );
    }
  });
});
