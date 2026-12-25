import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { recoverTypedDataAddress } from 'viem';
import { buyerActionTypedData, createEvmClient, getEvmNonce, Ic402Client } from '../src/index.js';

// Hardhat key #0, and what it signed over job "job-1" of canister "aaaaa-aa". The library accepts these
// same signatures (test/joblimits.test.mo), so typed data that verifies them is what a canister checks.
const BUYER = '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266';
const SIGNATURES = {
  dispute:
    '0x45d14656ad0380d30bd13bf72bc7711a085719ea125fc4e4d7d159222e0b57300cfd4c4de57f6ed2c11e9c44bee9c9eab771d1edbeda36c7a5eae2b06bcaa84f1b',
  confirm:
    '0x69c68ff4e580c9ce6eb97d40a63c4612c1192a7616811e2cc6c1f55f137bc61d63b7ee90c8240ea50ed07a6cc838463adf8a26fa48438e51ee0481dd1ddd7c1f1c',
  read: '0x9e73c124a61e3fd511b409b11602388f1180960978816e956ce997537cac766876cd74edae91fe5df58218ecccd58b5f9d8dfae5c9c0d22996e55f9b8853b91e1c',
} as const;

describe('buyerActionTypedData', () => {
  for (const action of ['dispute', 'confirm', 'read'] as const) {
    it(`is what the library checks for "${action}"`, async () => {
      const job = { jobId: 'job-1', canisterId: 'aaaaa-aa', chainId: 8453 };
      const signer = (typedData: ReturnType<typeof buyerActionTypedData>) =>
        recoverTypedDataAddress({ ...typedData, signature: SIGNATURES[action] });
      expect(await signer(buyerActionTypedData({ action, ...job }))).toBe(BUYER);
      expect(await signer(buyerActionTypedData({ action, ...job, chainId: 1 }))).not.toBe(BUYER);
    });
  }
});

describe('jobs paid on an EVM chain', () => {
  const setup = (actor: Record<string, unknown>) =>
    new Ic402Client({ canisterId: 'aaaaa-aa', actorFactory: () => actor } as never);
  const bytes = Uint8Array.from(Buffer.from(SIGNATURES.read.slice(2), 'hex'));

  it('relays the signature as bytes, from hex or bytes, and answers the result', async () => {
    const getJobResultEvm = vi.fn().mockResolvedValue({ ok: [new Uint8Array([1, 2])] });
    const client = setup({ getJobResultEvm });
    expect(await client.getJobResultEvm('job-1', SIGNATURES.read)).toEqual(new Uint8Array([1, 2]));
    await client.getJobResultEvm('job-1', bytes);
    expect(getJobResultEvm.mock.calls).toEqual([
      ['job-1', bytes],
      ['job-1', bytes],
    ]);
    getJobResultEvm.mockResolvedValue({ ok: [] });
    expect(await client.getJobResultEvm('job-1', bytes)).toBeNull();
    getJobResultEvm.mockResolvedValue({ err: 'Job not found' });
    await expect(client.getJobResultEvm('job-1', bytes)).rejects.toThrow('Job not found');
  });

  it('confirms and disputes, and a refusal is an error', async () => {
    const confirmJobEvm = vi.fn().mockResolvedValue({ ok: null });
    const disputeJobEvm = vi.fn().mockResolvedValue({ ok: null });
    const client = setup({ confirmJobEvm, disputeJobEvm });
    await client.confirmJobEvm('job-1', bytes);
    expect(confirmJobEvm).toHaveBeenCalledWith('job-1', bytes);
    await client.disputeJobEvm('job-1', 'Wrong file', bytes);
    expect(disputeJobEvm).toHaveBeenCalledWith('job-1', bytes, 'Wrong file');
    confirmJobEvm.mockResolvedValue({ err: 'refused' });
    disputeJobEvm.mockResolvedValue({ err: 'refused' });
    await expect(client.confirmJobEvm('job-1', bytes)).rejects.toThrow('refused');
    await expect(client.disputeJobEvm('job-1', '', bytes)).rejects.toThrow('refused');
  });
});

describe('createEvmClient', () => {
  const servers: Server[] = [];
  const listen = async (handler: Parameters<typeof createServer>[1]): Promise<string> => {
    const server = createServer(handler);
    servers.push(server);
    await new Promise<void>((r) => server.listen(0, '127.0.0.1', r));
    return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  };
  afterEach(async () => {
    for (const s of servers.splice(0)) {
      s.closeAllConnections();
      await new Promise((r) => s.close(r));
    }
  });

  it('does not follow a redirect to another host', async () => {
    // Mutation: drop `redirect: 'error'`: a public RPC can send the MCP server to an internal address.
    let reached = 0;
    const internal = await listen((_, res) => {
      reached++;
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify({ jsonrpc: '2.0', id: 1, result: '0x1' }));
    });
    const rpc = await listen((_, res) => {
      res.writeHead(307, { location: internal });
      res.end();
    });
    const client = createEvmClient(8453, rpc);
    await expect(getEvmNonce(client, BUYER)).rejects.toThrow();
    expect(reached).toBe(0);
  }, 20_000);
});
