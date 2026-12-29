// SPDX-License-Identifier: MIT
declare module 'bun:test' {
  type TestBody = () => void | Promise<void>;

  export function describe(name: string, body: TestBody): void;
  export function test(name: string, body: TestBody): void;

  interface Matchers {
    readonly not: Matchers;
    toBe(expected: unknown): void;
    toContain(expected: unknown): void;
    toEqual(expected: unknown): void;
    toHaveLength(expected: number): void;
    toHaveProperty(expected: string): void;
    toMatch(expected: RegExp | string): void;
    toBeNull(): void;
    toBeGreaterThan(expected: number): void;
    toBeLessThanOrEqual(expected: number): void;
  }

  export function expect(actual: unknown): Matchers;
}
