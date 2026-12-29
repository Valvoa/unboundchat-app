// SPDX-License-Identifier: MIT
import { validateCredentialRequest, validateCredentialResult, type CredentialRequest } from '../../../protocol/reference/ts/agent-credentials';
import { HermesCredentialsProcess, type CredentialsProcess, type OAuthProcess } from '../core/hermes-credentials-process';
import { join } from 'node:path';
import type { DeliveryStore } from '../core/store';
import { E2EStore } from './store';
import { hex, random } from './crypto';

type Receipt = { fingerprint: string; state: 'started' | 'done'; result?: any; error?: string };
type Session = { owner: string; epoch: number; expires: number; state: 'pending' | 'ok' | 'failed' | 'cancelled'; code: string | null; committed?: boolean };
/** One owner per profile binding. Receipts contain hashes/outcomes, never keys. */
export class AgentCredentials {
  private readonly live = new Map<string, { process: OAuthProcess; timer: ReturnType<typeof setTimeout>; finished: Promise<void> }>();
  private serial: Promise<unknown> = Promise.resolve();
  private closed = false;
  private closing?: Promise<void>;
  private shutdownDiagnostics: Array<readonly [string, number?]> | undefined;
  private diagnostics(events: ReadonlyArray<readonly [string, number?]>): void {
    if (this.shutdownDiagnostics) { this.shutdownDiagnostics.push(...events); return; }
    this.core.transaction(() => { for (const [code, count] of events) this.core.log(code, count); });
  }
  constructor(readonly core: DeliveryStore, readonly store: E2EStore, readonly binding: string,
    private runner: CredentialsProcess | undefined = undefined, readonly now = Date.now) {
    // Recovery is serialized before owner commands. A missing Hermes runtime
    // must not disable the connector's unrelated messaging surfaces.
    if (this.core.bindings().find(b => b.id === this.binding)?.kind === 'hermes') {
      // Defer construction too: legacy profile names can be rejected before a
      // helper exists. They must not break the surrounding encrypted transport.
      this.serial = Promise.resolve().then(async () => {
        if (!this.closed) await this.process.recover?.();
      }).catch(error => {
        const code = error instanceof Error && ['credentials_cancelled', 'credentials_timed_out', 'credentials_restart_failed', 'credentials_revision_key_unavailable', 'credentials_hermes_unavailable', 'credentials_restart_scope_unavailable', 'credentials_restart_path_changed'].includes(error.message) ? error.message : 'credentials_hermes_failed';
        this.diagnostics([
          [code === 'credentials_cancelled' ? 'credentials_pool_startup_recovery_cancelled' : code === 'credentials_timed_out' ? 'credentials_pool_startup_recovery_timed_out' : 'credentials_pool_startup_recovery_failed'],
          ['credentials_error_type_exception'], [code],
        ]);
      });
    }
  }
  private get process(): CredentialsProcess {
    return this.runner ??= new HermesCredentialsProcess(this.core.binding(this.binding).profile, { revisionKeyPath: join(this.core.dataDir, 'credentials-revision.key'), log: (code, count) => this.diagnostics([count === undefined ? [code] : [code, count]]), logBatch: events => this.diagnostics(events) });
  }
  private authorize(owner: string, epoch?: number): void {
    if (this.closed) throw Error('credentials_unauthorized_device');
    const list = this.store.list(this.binding);
    if (this.core.bindings().find(b => b.id === this.binding)?.kind !== 'hermes' || !list.body.devices.some(d => d.id === owner && d.admin) || epoch !== undefined && epoch !== list.body.epoch) throw Error('credentials_unauthorized_device');
    if (this.store.get(this.binding, 'restore_blocked')) throw Error('credentials_unauthorized_device');
  }
  handle(owner: string, id: string, input: unknown): Promise<any> {
    const result = this.serial.then(() => this.run(owner, id, input));
    this.serial = result.catch(() => undefined); return result;
  }
  private async run(owner: string, id: string, input: unknown): Promise<any> {
    const start = performance.now(); this.core.log('credentials_operation_started');
    try {
      this.authorize(owner); validateCredentialRequest(input);
      // Read commands never recover. Mutations join cleanup to the one restart
      // after the final config write, including the app's post-save status read.
      if (!/^[a-f0-9]{32}$/.test(id)) throw Error('credentials_invalid_shape');
      this.core.log(`credentials_command_${input.command}`);
      const key = `${owner}_${id}`, fingerprint = this.store.fingerprint(input);
      const saved = this.store.get<Receipt>(this.binding, 'credentials_receipt', key);
      const mutation = !['status', 'providers', 'oauth_poll'].includes(input.command);
      if (saved) {
        if (saved.fingerprint !== fingerprint) throw Error('credentials_idempotency_conflict');
        if (saved.state !== 'done') throw Error('credentials_outcome_unknown');
        if (saved.error) throw Error(saved.error);
        this.core.log(saved.result.state === 'applied_restart_failed' ? 'credentials_operation_degraded' : 'credentials_operation_ok'); return saved.result;
      }
      this.takeBudget(input.command === 'oauth_start');
      if (mutation) {
        if (this.store.entries(this.binding, 'credentials_receipt').length >= 10000) throw Error('credentials_receipt_limit');
      }
      // The durable started receipt precedes the first call that can change
      // anything, so a refusal before it leaves no receipt and the next tap
      // runs as new. Callers invoke it synchronously before that call; the
      // re-check sees a receipt another run wrote during earlier awaits.
      const begin = () => {
        if (!mutation) return;
        const current = this.store.get<Receipt>(this.binding, 'credentials_receipt', key);
        if (current) throw Error(current.fingerprint !== fingerprint ? 'credentials_idempotency_conflict' : 'credentials_outcome_unknown');
        this.store.put(this.binding, 'credentials_receipt', key, { fingerprint, state: 'started' });
      };
      let result: any;
      try { result = await this.dispatch(owner, input, begin); }
      catch (error) {
        // A refused pre-save probe is a final no-write outcome. Exact retries
        // must not probe, add a row or restart again.
        if (mutation && error instanceof Error && ['credentials_key_rejected', 'credentials_model_required'].includes(error.message)) this.store.put(this.binding, 'credentials_receipt', key, { fingerprint, state: 'done', error: error.message });
        throw error;
      }
      this.authorize(owner); validateCredentialResult(result);
      if (mutation) this.store.put(this.binding, 'credentials_receipt', key, { fingerprint, state: 'done', result });
      this.core.log(result.state === 'applied_restart_failed' ? 'credentials_operation_degraded' : 'credentials_operation_ok', Math.round(performance.now() - start)); return result;
    } catch (error) {
      const code = error instanceof Error && /^credentials_[a-z_]{1,48}$/.test(error.message) ? error.message : 'credentials_hermes_failed';
      this.core.log(code === 'credentials_cancelled' ? 'credentials_operation_cancelled' : code === 'credentials_timed_out' || code === 'credentials_outcome_unknown' ? 'credentials_operation_timed_out' : 'credentials_operation_failed');
      this.core.log('credentials_error_type_exception'); this.core.log(code);
      throw Error(code);
    }
  }
  private takeBudget(oauth: boolean): void {
    const now = this.now(), old = this.store.get<any>(this.binding, 'credentials_budget') ?? { minute: now, count: 0, hour: now, starts: 0 };
    if (now >= old.minute + 60000) { old.minute = now; old.count = 0; }
    if (now >= old.hour + 3600000) { old.hour = now; old.starts = 0; }
    if (old.count >= 30 || oauth && old.starts >= 5) throw Error('credentials_rate_limited');
    old.count++; if (oauth) old.starts++;
    this.store.put(this.binding, 'credentials_budget', 'current', old);
  }
  private async dispatch(owner: string, r: CredentialRequest, begin: () => void): Promise<any> {
    if (r.command === 'providers') return { command: r.command, providers: await this.process.providers() };
    if (r.command === 'status') {
      let result: any;
      try { result = await this.process.status(); }
      catch (error) {
        // The app already has a translated restart warning. The outer run
        // boundary reports this failure without exposing private worker errors.
        if (error instanceof Error && error.message === 'credentials_restart_failed') throw Error('credentials_applied_restart_failed');
        throw error;
      }
      if (r.action_id !== undefined) {
        const receipt = this.store.get<Receipt>(this.binding, 'credentials_receipt', `${owner}_${r.action_id}`);
        result.action = !receipt ? { state: 'not_found', result: null, code: null } : receipt.state !== 'done' ? { state: 'unknown', result: null, code: null } : { state: 'done', result: receipt.result ?? null, code: receipt.error ?? null };
      }
      return result;
    }
    if (r.command === 'oauth_poll' || r.command === 'oauth_cancel') return this.session(owner, r, begin);
    if (r.command === 'verify') {
      if (this.live.size) throw Error('credentials_busy');
      begin();
      const started = performance.now(); this.core.log('credentials_verify_started');
      try {
        const result = await this.process.verify(); this.authorize(owner);
        validateCredentialResult(result);
        this.core.log(result.state === 'verified' ? 'credentials_verify_ok' : result.state === 'unknown' ? 'credentials_verify_timed_out' : 'credentials_verify_failed', Math.round(performance.now() - started));
        if (result.state !== 'verified') this.core.log(`credentials_verify_${result.state}`);
        return result;
      } catch (error) { this.core.log(error instanceof Error && error.message === 'credentials_cancelled' ? 'credentials_verify_cancelled' : 'credentials_verify_failed', Math.round(performance.now() - started)); throw error; }
    }
    const providers = await this.process.providers();
    validateCredentialResult({ command: 'providers', providers });
    this.authorize(owner);
    const p = providers.find(p => p.provider === r.provider);
    if (!p) throw Error('credentials_unsupported_provider');
    if (r.command === 'oauth_start') {
      if (!p.remote_oauth) throw Error(p.oauth_unavailable_code ?? 'credentials_unsupported_provider');
      await this.process.prepareRestart(); this.authorize(owner);
      return this.start(owner, r.provider!, begin);
    }
    if (this.live.size) throw Error('credentials_busy');
    if (r.command !== 'set_api_key' || r.makeDefault) await this.process.prepareRestart();
    this.authorize(owner);
    if (r.command === 'set_api_key') {
      if (!p.auth_types.includes('api_key')) throw Error('credentials_unsupported_provider');
      begin(); await this.process.setKey(r); this.authorize(owner);
      if (r.makeDefault) await this.process.setDefault(r.provider!);
      else return { command: r.command, state: 'ok' };
    } else if (r.command === 'remove') { begin(); await this.process.remove(r.provider!); }
    else if (r.command === 'set_default') { begin(); await this.process.setDefault(r.provider!, r.model); }
    this.authorize(owner);
    return { command: r.command, state: await this.restart() };
  }
  private async restart(): Promise<'ok' | 'applied_restart_failed'> {
    const started = performance.now();
    this.core.log('credentials_restart_started');
    try {
      await this.process.restart(); this.core.log('credentials_restart_ok', Math.round(performance.now() - started)); return 'ok';
    } catch (error) {
      if (error instanceof Error && error.message === 'credentials_cancelled') {
        this.core.log('credentials_restart_cancelled', Math.round(performance.now() - started));
        this.core.log('credentials_error_type_exception'); this.core.log('credentials_cancelled');
        throw error;
      }
      const timedOut = error instanceof Error && error.message === 'credentials_timed_out';
      this.core.log(timedOut ? 'credentials_restart_timed_out' : 'credentials_restart_failed', Math.round(performance.now() - started));
      if (timedOut) throw Error('credentials_outcome_unknown');
      this.core.log('credentials_error_type_exception'); this.core.log('credentials_applied_restart_failed');
      if (error instanceof Error && ['credentials_restart_scope_unavailable', 'credentials_restart_path_changed'].includes(error.message)) this.core.log(error.message);
      return 'applied_restart_failed';
    }
  }
  private async start(owner: string, provider: string, begin: () => void): Promise<any> {
    if (this.live.size) throw Error('credentials_busy');
    begin();
    const id = hex(random(16)), epoch = this.store.list(this.binding).body.epoch;
    const state: Session = { owner, epoch, expires: this.now() + 600000, state: 'pending', code: null };
    this.store.put(this.binding, 'credentials_session', id, state);
    const proc = this.process.oauth(provider, () => {
      this.authorize(owner, epoch);
      const current = this.store.get<Session>(this.binding, 'credentials_session', id)!;
      if (current.state !== 'pending' || this.now() >= current.expires) throw Error('credentials_oauth_expired');
      current.committed = true;
      this.store.put(this.binding, 'credentials_session', id, current);
    });
    const timer = setTimeout(() => { void this.stop(id, 'credentials_oauth_expired'); }, 600000); timer.unref();
    const live = { process: proc, timer, finished: Promise.resolve() };
    this.live.set(id, live);
    // Join settlement as well as process exit. Cancel cannot claim rollback once
    // the private persistence handshake was admitted.
    live.finished = proc.done.then(async () => {
      this.authorize(owner, epoch);
      const current = this.store.get<Session>(this.binding, 'credentials_session', id);
      if (!current || current.state !== 'pending') return;
      const restarted = await this.restart();
      current.state = restarted === 'ok' ? 'ok' : 'failed';
      current.code = restarted === 'ok' ? null : 'credentials_applied_restart_failed';
      this.store.put(this.binding, 'credentials_session', id, current);
      this.core.log(current.state === 'ok' ? 'credentials_oauth_ok' : 'credentials_oauth_failed');
    }).catch(error => {
      const current = this.store.get<Session>(this.binding, 'credentials_session', id);
      if (!current || current.state !== 'pending') {
        this.core.log('credentials_oauth_cancelled'); this.core.log('credentials_error_type_exception'); this.core.log('credentials_cancelled'); return;
      }
      current.state = 'failed'; current.code = current.committed ? 'credentials_outcome_unknown' : error instanceof Error && /^credentials_[a-z_]{1,48}$/.test(error.message) ? error.message : 'credentials_oauth_failed';
      this.store.put(this.binding, 'credentials_session', id, current);
      this.core.log(current.code === 'credentials_timed_out' || current.code === 'credentials_outcome_unknown' ? 'credentials_oauth_timed_out' : 'credentials_oauth_failed');
      this.core.log('credentials_error_type_exception'); this.core.log(current.code);
    }).finally(() => { clearTimeout(live.timer); this.live.delete(id); });
    let challengeTimer: ReturnType<typeof setTimeout> | undefined;
    try {
      const challenge = await Promise.race([proc.challenge, new Promise<never>((_, reject) => { challengeTimer = setTimeout(() => reject(Error('credentials_timed_out')), 10000); challengeTimer.unref(); })]);
      if (!Number.isFinite(challenge.expires_in) || challenge.expires_in <= 0) throw Error('credentials_invalid_shape');
      state.expires = Math.min(state.expires, this.now() + Math.floor(challenge.expires_in) * 1000);
      const result = { command: 'oauth_start', session: id, verification_uri: challenge.verification_uri, user_code: challenge.user_code, expires_at: state.expires };
      validateCredentialResult(result); this.authorize(owner, epoch);
      const current = this.store.get<Session>(this.binding, 'credentials_session', id)!;
      current.expires = state.expires;
      this.store.put(this.binding, 'credentials_session', id, current);
      clearTimeout(live.timer);
      live.timer = setTimeout(() => { void this.stop(id, 'credentials_oauth_expired'); }, Math.max(1, state.expires - this.now())); live.timer.unref();
      return result;
    } catch (error) { await this.stop(id, 'credentials_cancelled'); throw error; }
    finally { clearTimeout(challengeTimer); }
  }
  private async stop(id: string, code: string): Promise<void> {
    const live = this.live.get(id);
    const state = this.store.get<Session>(this.binding, 'credentials_session', id);
    if (!state) {
      if (live) { clearTimeout(live.timer); await live.process.cancel(); await live.finished; this.live.delete(id); }
      this.core.log('credentials_oauth_cancelled');
      return;
    }
    if (state.state !== 'pending') return;
    if (state.committed && live && code === 'credentials_cancelled') {
      await live.finished; return;
    }
    state.state = code === 'credentials_cancelled' ? 'cancelled' : 'failed';
    state.code = state.state === 'cancelled' ? null : state.committed ? 'credentials_outcome_unknown' : code;
    this.store.put(this.binding, 'credentials_session', id, state);
    if (live) { clearTimeout(live.timer); await live.process.cancel(); await live.finished; this.live.delete(id); }
    this.core.log(code === 'credentials_cancelled' ? 'credentials_oauth_cancelled' : 'credentials_oauth_timed_out');
    if (state.code) { this.core.log('credentials_error_type_exception'); this.core.log(state.code); }
  }
  private async session(owner: string, r: CredentialRequest, begin: () => void): Promise<any> {
    const id = r.session!, state = this.store.get<Session>(this.binding, 'credentials_session', id);
    if (!state || state.owner !== owner) throw Error('credentials_session_unavailable');
    begin();
    if (state.state === 'pending' && (!this.live.has(id) || this.now() >= state.expires || state.epoch !== this.store.list(this.binding).body.epoch)) await this.stop(id, this.now() >= state.expires ? 'credentials_oauth_expired' : 'credentials_session_lost');
    if (r.command === 'oauth_cancel') await this.stop(id, 'credentials_cancelled');
    const current = this.store.get<Session>(this.binding, 'credentials_session', id)!;
    return { command: r.command, session: id, state: current.state === 'cancelled' && r.command === 'oauth_poll' ? 'failed' : current.state, code: current.state === 'cancelled' && r.command === 'oauth_poll' ? 'credentials_cancelled' : current.code };
  }
  close(): Promise<void> { return this.closing ??= this.shutdown(); }
  private async shutdown(): Promise<void> {
    this.closed = true;
    // Shutdown owns the helper and startup outcomes. Collect only diagnostics,
    // never hold a SQLite transaction across asynchronous child termination.
    this.shutdownDiagnostics = [];
    // Cancel before joining the serial chain or OAuth settlement: either can
    // be waiting on cold discovery, a helper, or a stock CLI child.
    const results = await Promise.allSettled([this.runner?.close?.(), (async () => {
      for (const id of this.live.keys()) await this.stop(id, 'credentials_session_lost');
      await this.serial;
    })()]);
    const events = this.shutdownDiagnostics;
    this.shutdownDiagnostics = undefined;
    // Persist every collected event before shutdown returns, in one FULL sync.
    this.diagnostics(events);
    const failures = results.filter(result => result.status === 'rejected');
    if (failures.length === 1) throw failures[0]!.reason;
    if (failures.length) throw new AggregateError(failures.map(result => result.reason), 'credentials_shutdown_failed');
  }
}
