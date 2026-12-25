/**
 * Canister values as tool results (JSON), and back.
 *
 * An agent passes what one tool returned to the next: a content grant to fetch_content, for example.
 * JSON has no principal, bigint or byte string, so `serialize` writes all three as strings, and
 * `reviveArgs` reads them back by the Candid types of the method they are passed to.
 */

import { IDL } from '@icp-sdk/core/candid';
import { Principal } from '@icp-sdk/core/principal';
import { Ic402Error, exampleIdlFactory } from '@ic402/client';

/**
 * A value for JSON: bigint as decimal text, bytes as hex, a principal as its text, and errors as
 * their public fields.
 */
export function serialize(value: unknown): unknown {
  if (typeof value === 'bigint') return value.toString();
  if (value instanceof Uint8Array) return Buffer.from(value).toString('hex');
  if (Principal.isPrincipal(value)) return value.toText();
  if (value instanceof Ic402Error) {
    return { kind: value.kind, message: value.message, retryable: value.retryable };
  }
  if (value instanceof Error) {
    return { message: value.message };
  }
  if (Array.isArray(value)) return value.map(serialize);
  if (value && typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value)) {
      out[k] = serialize(v);
    }
    return out;
  }
  return value;
}

/** Reads one value back. What it does not recognise it leaves alone: the Candid encoder refuses it. */
class Reviver extends IDL.Visitor<unknown, unknown> {
  visitType(_t: IDL.Type, v: unknown): unknown {
    return v;
  }
  visitNumber(_t: IDL.Type, v: unknown): unknown {
    return typeof v === 'string' && /^-?\d+$/.test(v) ? BigInt(v) : v;
  }
  visitPrincipal(_t: IDL.PrincipalClass, v: unknown): unknown {
    return typeof v === 'string' ? Principal.fromText(v) : v;
  }
  visitVec<T>(_t: IDL.VecClass<T>, item: IDL.Type<T>, v: unknown): unknown {
    if (typeof v === 'string' && item instanceof IDL.FixedNatClass && item._bits === 8) {
      return /^([0-9a-fA-F]{2})*$/.test(v) ? new Uint8Array(Buffer.from(v, 'hex')) : v;
    }
    return Array.isArray(v) ? v.map((x) => item.accept(this, x)) : v;
  }
  visitOpt<T>(_t: IDL.OptClass<T>, some: IDL.Type<T>, v: unknown): unknown {
    return Array.isArray(v) ? v.map((x) => some.accept(this, x)) : v;
  }
  visitTuple<T extends unknown[]>(_t: IDL.TupleClass<T>, parts: IDL.Type[], v: unknown): unknown {
    return Array.isArray(v) ? v.map((x, i) => (parts[i] ? parts[i].accept(this, x) : x)) : v;
  }
  visitRecord(_t: IDL.RecordClass, fields: Array<[string, IDL.Type]>, v: unknown): unknown {
    return this.fields(fields, v);
  }
  visitVariant(_t: IDL.VariantClass, arms: Array<[string, IDL.Type]>, v: unknown): unknown {
    return this.fields(arms, v);
  }
  private fields(types: Array<[string, IDL.Type]>, v: unknown): unknown {
    if (typeof v !== 'object' || v === null || Array.isArray(v)) return v;
    const out: Record<string, unknown> = { ...v };
    for (const [name, type] of types) {
      if (Object.hasOwn(out, name)) out[name] = type.accept(this, out[name]);
    }
    return out;
  }
}

/** Arguments for the canister's `method`, with what `serialize` wrote read back. */
export function reviveArgs(method: string, args: unknown[]): unknown[] {
  const methods = exampleIdlFactory()._fields as Array<[string, IDL.FuncClass]>;
  const types = (methods.find(([name]) => name === method)?.[1].argTypes ?? []) as IDL.Type[];
  const reviver = new Reviver();
  return args.map((arg, i) => (types[i] ? types[i].accept(reviver, arg) : arg));
}
