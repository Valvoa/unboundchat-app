// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { attachTurnstileScript } from './TurnstileChallenge';

test('failed script is replaced on remount, including a failure after unmount', () => {
  const originalDocument = Object.getOwnPropertyDescriptor(globalThis, 'document');
  const originalWindow = Object.getOwnPropertyDescriptor(globalThis, 'window');
  const originalWarn = console.warn;
  const events: string[] = [];
  const scripts: Script[] = [];
  class Script extends EventTarget {
    src = ''; async = false; defer = false; removed = false;
    remove() { this.removed = true; }
  }
  Object.defineProperty(globalThis, 'document', { configurable: true, value: {
    querySelector: () => scripts.find(script => !script.removed) ?? null,
    createElement: () => new Script(),
    head: { appendChild: (script: Script) => { scripts.push(script); } },
  } });
  Object.defineProperty(globalThis, 'window', { configurable: true, value: {} });
  console.warn = event => { events.push(String(event)); };
  try {
    let loaded = 0, failed = 0;
    const onLoad = () => { loaded++; }, onError = () => { failed++; };
    const detachFirst = attachTurnstileScript(onLoad, onError);
    scripts[0].dispatchEvent(new Event('error'));
    expect(failed).toBe(1);
    detachFirst();
    const detachSecond = attachTurnstileScript(onLoad, onError);
    expect(scripts.length).toBe(2);
    detachSecond();
    scripts[1].dispatchEvent(new Event('error'));
    expect(failed).toBe(1);
    const detachThird = attachTurnstileScript(onLoad, onError);
    expect(scripts.length).toBe(3);
    scripts[2].dispatchEvent(new Event('load'));
    expect(loaded).toBe(1);
    expect(events.map(event => JSON.parse(event).errorCode)).toEqual([
      'verification_script_unavailable', 'verification_script_unavailable',
    ]);
    expect(events.map(event => JSON.parse(event).event)).toEqual([
      'support.challenge_load.failed', 'support.challenge_load.failed',
    ]);
    expect(events.join('')).not.toContain('https:');
    detachThird();
  } finally {
    if (originalDocument) Object.defineProperty(globalThis, 'document', originalDocument);
    else Reflect.deleteProperty(globalThis, 'document');
    if (originalWindow) Object.defineProperty(globalThis, 'window', originalWindow);
    else Reflect.deleteProperty(globalThis, 'window');
    console.warn = originalWarn;
  }
});
