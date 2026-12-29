// SPDX-License-Identifier: MIT
// Phase 10 extensions. These labels never enter the frozen e2e_v1 registry.
import {C, cat, hex, sign, unhex, utf8, verify} from './crypto';
import {exact} from './protocol';

export const label = (name: string) => utf8(`UnboundChat/cloud_v1/${name}\0`);
export const fail = (code: string): never => { throw Error(code); };
export const uint = (n: number, min = 0) => {
  if (!Number.isSafeInteger(n) || n < min || Object.is(n, -0)) fail('invalid_shape');
};
export const bytes = (s: string, n: number) => {
  if (typeof s !== 'string' || !new RegExp(`^[0-9a-f]{${n * 2}}$`).test(s)) fail('invalid_shape');
};
export const binding = (s: string) => {
  if (typeof s !== 'string' || !/^gw-[A-Za-z0-9_-]{1,80}$/.test(s)) fail('invalid_shape');
};
export const bounded = (o: unknown, max: number) => {
  if (C(o).length > max) fail('limit_exceeded');
};
export const window = (issued: number, expires: number, now: number, max: number) => {
  uint(issued); uint(expires); uint(now);
  if (expires <= issued || expires - issued > max || now < issued || now >= expires) fail('expired');
};
export type Signed<T> = {body: T; signature: string};
export async function signed<T>(name: string, body: T, sk: Uint8Array): Promise<Signed<T>> {
  return {body, signature: hex(await sign(sk, cat(label(name), C(body))))};
}
export async function checked<T>(name: string, value: Signed<T>, pk: string, max = 16384) {
  bounded(value, max); exact(value, ['body', 'signature']); bytes(pk, 32); bytes(value.signature, 64);
  if (!await verify(unhex(pk), cat(label(name), C(value.body)), unhex(value.signature))) fail('invalid_signature');
}
export {exact};
