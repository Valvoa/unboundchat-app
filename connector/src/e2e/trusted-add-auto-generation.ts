// SPDX-License-Identifier: MIT
import { E2EStore } from './store';
import { codeHash } from './trusted-add-code-wire';

type Control = { generation: number; mode: 'creation' | 'recovery'; previous: string };
/** Protected SQLite journal. Transport ACKs never establish enrollment authority.
 * Callers hold the same transaction as membership, snapshot and seal writes. */
export class AutoGenerations {
  private captured: number | undefined;
  constructor(readonly store: E2EStore, readonly binding: string) {}
  current(): Control | null {
    const c = this.store.get<Control>(this.binding, 'auto_control');
    const rows = this.store.entries<Control>(this.binding, 'auto_generation');
    if (!c) {
      if (rows.length || this.store.entries(this.binding, 'auto_group').length) throw Error('unavailable');
      return null;
    }
    if (!Number.isSafeInteger(c.generation) || c.generation < 1 || !['creation', 'recovery'].includes(c.mode) ||
      rows.length !== c.generation) throw Error('unavailable');
    let previous = '00'.repeat(32);
    for (let n = 1; n <= c.generation; n++) {
      const row = this.store.get<Control>(this.binding, 'auto_generation', String(n));
      if (!row || row.generation !== n || row.previous !== previous || !['creation', 'recovery'].includes(row.mode)) throw Error('unavailable');
      previous = codeHash(row);
    }
    if (previous !== codeHash(c)) throw Error('unavailable');
    return c;
  }
  transition(mode: Control['mode'], force = false): number {
    const old = this.current();
    if (old?.mode === mode && !force) return old.generation;
    const next: Control = { generation: (old?.generation ?? 0) + 1, mode, previous: old ? codeHash(old) : '00'.repeat(32) };
    this.store.put(this.binding, 'auto_generation', String(next.generation), next);
    this.store.put(this.binding, 'auto_control', 'current', next);
    return next.generation;
  }
  enable() { this.captured = this.transition('creation', true); }
  suspend() { this.captured = undefined; }
  require(): number {
    const c = this.current();
    if (!c || c.mode !== 'creation' || c.generation !== this.captured) throw Error('upgrade_required');
    return c.generation;
  }
  /** Immutable exact source authority, saved with the accepting transaction. */
  establish(group: string, kind: string, value: unknown) {
    const generation = this.require(), fingerprint = codeHash(value), key = `${group}_${kind}_${fingerprint}`;
    const old = this.store.get<any>(this.binding, 'auto_authority', key);
    if (old) {
      if (codeHash(old.value) !== fingerprint || old.generation > generation) throw Error('unavailable');
      return;
    }
    this.store.put(this.binding, 'auto_authority', key, { group, kind, generation, value });
  }
  source(group: string, kind: string, value: unknown): number {
    const c = this.current(), fingerprint = codeHash(value);
    const row = this.store.get<any>(this.binding, 'auto_authority', `${group}_${kind}_${fingerprint}`);
    if (!c || !row || row.group !== group || row.kind !== kind || codeHash(row.value) !== fingerprint ||
      !Number.isSafeInteger(row.generation) || row.generation < 1 || row.generation > c.generation ||
      c.mode === 'recovery' && row.generation >= c.generation ||
      this.store.get<Control>(this.binding, 'auto_generation', String(row.generation))?.mode !== 'creation') throw Error('unavailable');
    return row.generation;
  }
}
