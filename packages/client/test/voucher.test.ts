import { describe, it, expect } from 'vitest';
import { encodeVoucherPayload, signVoucher, type VoucherSigner } from '../src/voucher.js';

// M-7: voucher payload is CBOR array(4) [canisterId, sessionId, cumulativeAmount, sequence].

describe('encodeVoucherPayload', () => {
  it('produces CBOR output starting with array marker 0x84', () => {
    const payload = encodeVoucherPayload('cid-1', 'sess-1', 100n, 1n);
    expect(payload[0]).toBe(0x84); // CBOR array(4)
  });

  it('produces deterministic output', () => {
    const a = encodeVoucherPayload('cid-1', 'sess-1', 100n, 1n);
    const b = encodeVoucherPayload('cid-1', 'sess-1', 100n, 1n);
    expect(a).toEqual(b);
  });

  it('different inputs produce different output', () => {
    const a = encodeVoucherPayload('cid-1', 'sess-1', 100n, 1n);
    const b = encodeVoucherPayload('cid-1', 'sess-1', 200n, 1n);
    expect(a).not.toEqual(b);
  });

  it('different canisterId produces different output (cross-canister binding)', () => {
    const a = encodeVoucherPayload('cid-1', 'sess-1', 100n, 1n);
    const b = encodeVoucherPayload('cid-2', 'sess-1', 100n, 1n);
    expect(a).not.toEqual(b);
  });

  // CROSS-BOUNDARY GOLDEN VECTOR. The canister rebuilds and Ed25519-verifies this exact byte string
  // in Sessions.encodeVoucherPayload; test/sessions.test.mo asserts the SAME vector on the mo:cbor
  // side. If cborg (here) and mo:cbor (canister) ever diverge, one of the two tests fails — the
  // client↔canister check that was missing when a voucher-payload mismatch could only surface on a
  // live session (a signed voucher that "does not verify against the registered public key").
  it('matches the canister golden vector byte-for-byte (aaaaa-aa / sess-1 / 1000 / 2)', () => {
    const payload = encodeVoucherPayload('aaaaa-aa', 'sess-1', 1000n, 2n);
    // prettier-ignore
    expect(Array.from(payload)).toEqual([
      132, 104, 97, 97, 97, 97, 97, 45, 97, 97, 102, 115, 101, 115, 115, 45, 49, 25, 3, 232, 2,
    ]);
  });

  // The vector above only reaches 2-byte integers; real USDC cumulative amounts pass 2^32 (4,295
  // USDC at 6 decimals). These pin the 4- and 8-byte encodings on both sides (mirrored in
  // test/sessions.test.mo), so a cborg major (6.0 changed some map encodings) is checked here.
  it('matches the canister golden vectors for 4- and 8-byte integers', () => {
    // prettier-ignore
    expect(Array.from(encodeVoucherPayload('aaaaa-aa', 'sess-1', 5_000_000_000n, 70_000n))).toEqual([
      132, 104, 97, 97, 97, 97, 97, 45, 97, 97, 102, 115, 101, 115, 115, 45, 49,
      27, 0, 0, 0, 1, 42, 5, 242, 0, 26, 0, 1, 17, 112,
    ]);
    // prettier-ignore
    expect(Array.from(encodeVoucherPayload('aaaaa-aa', 'sess-1', 18_446_744_073_709_551_615n, 4_294_967_296n))).toEqual([
      132, 104, 97, 97, 97, 97, 97, 45, 97, 97, 102, 115, 101, 115, 115, 45, 49,
      27, 255, 255, 255, 255, 255, 255, 255, 255, 27, 0, 0, 0, 1, 0, 0, 0, 0,
    ]);
  });

  // The vectors above use an 8-character canister id and never an integer from 24 to 255, so they
  // skip two CBOR forms every real voucher uses: a text of 24 bytes or more (a canister id is 27
  // characters: header 0x78 then the length) and the one-byte integer (0x18 then the value).
  // Added with cborg 7, which rewrote its encoder. The expected bytes were written out from
  // RFC 8949 by hand, not taken from either encoder. Mirrored in test/sessions.test.mo.
  it('matches the canister golden vectors for a 27-character canister id and 1-byte integers', () => {
    // prettier-ignore
    const prefix = [
      132, 120, 27, 114, 121, 106, 108, 51, 45, 116, 121, 97, 97, 97, 45, 97, 97, 97, 97, 97, 45,
      97, 97, 97, 98, 97, 45, 99, 97, 105, 102, 115, 101, 115, 115, 45, 49,
    ];
    const cid = 'ryjl3-tyaaa-aaaaa-aaaba-cai';
    // 255 and 24: the two ends of the one-byte form.
    expect(Array.from(encodeVoucherPayload(cid, 'sess-1', 255n, 24n))).toEqual([
      ...prefix,
      24,
      255,
      24,
      24,
    ]);
    // 256 and 23: one past each end (two-byte form, and the value in the header byte).
    expect(Array.from(encodeVoucherPayload(cid, 'sess-1', 256n, 23n))).toEqual([
      ...prefix,
      25,
      1,
      0,
      23,
    ]);
  });
});

describe('signVoucher', () => {
  it('passes encoded payload to signer', async () => {
    let receivedPayload: Uint8Array | null = null;

    const mockSigner: VoucherSigner = {
      async sign(payload: Uint8Array): Promise<Uint8Array> {
        receivedPayload = payload;
        return new Uint8Array(64); // mock 64-byte signature
      },
      async getPublicKey(): Promise<Uint8Array> {
        return new Uint8Array(32);
      },
    };

    const signature = await signVoucher(mockSigner, 'cid-1', 'sess-1', 100n, 1n);
    expect(signature).toHaveLength(64);
    expect(receivedPayload).not.toBeNull();
    // The payload should be valid CBOR starting with array(4)
    expect(receivedPayload![0]).toBe(0x84);
  });

  it('encodes canisterId, sessionId, cumulativeAmount, and sequence into payload', async () => {
    let receivedPayload: Uint8Array | null = null;

    const mockSigner: VoucherSigner = {
      async sign(payload: Uint8Array): Promise<Uint8Array> {
        receivedPayload = payload;
        return new Uint8Array(64);
      },
      async getPublicKey(): Promise<Uint8Array> {
        return new Uint8Array(32);
      },
    };

    await signVoucher(mockSigner, 'cid-1', 'sess-1', 100n, 1n);
    const expected = encodeVoucherPayload('cid-1', 'sess-1', 100n, 1n);
    expect(receivedPayload).toEqual(expected);
  });
});
