// SPDX-License-Identifier: MIT
import { resolveHermesBinary } from './hermes-binary';
import { existsSync, openSync, closeSync, mkdirSync, readFileSync, writeFileSync, fsyncSync, linkSync, unlinkSync } from 'node:fs';
import { randomBytes } from 'node:crypto';
import { dirname, join } from 'node:path';
import { hermesProfileHome } from './hermes-state-path';
import { credentialsHelper } from './hermes-credentials-helper';
import { hermesHelperCommand } from './hermes-credentials-runtime';
import { validateCredentialRequest, validateCredentialResult, type CredentialVerification, type CredentialProvider, type CredentialRequest } from '../../../protocol/reference/ts/agent-credentials';

export interface OAuthProcess {
  challenge: Promise<{ verification_uri: string; user_code: string; expires_in: number }>;
  done: Promise<void>;
  cancel(): Promise<void>;
}
export interface CredentialsProcess {
  close?(): Promise<void>;
  recover?(): Promise<void>;
  providers(): Promise<CredentialProvider[]>;
  status(): Promise<any>;
  verify(): Promise<CredentialVerification>;
  setKey(request: CredentialRequest): Promise<void>;
  setDefault(provider: string, model?: string): Promise<void>;
  remove(provider: string): Promise<void>;
  prepareRestart(): Promise<void>;
  restart(): Promise<void>;
  oauth(provider: string, authorize: () => void): OAuthProcess;
}
/** A bounded machine pipe. Upstream stdout/stderr never reaches connector logs. */
export class HermesCredentialsProcess implements CredentialsProcess {
  readonly env: NodeJS.ProcessEnv;
  private readonly revisionKey: string;
  private readonly active = new Set<() => Promise<void>>();
  private closed = false;
  private closing: Promise<void> | undefined;
  constructor(readonly profile: string, readonly options: { hermes?: string; python?: string; env?: NodeJS.ProcessEnv; helper?: string; revisionKeyPath?: string; readinessTimeoutMs?: number; commandTimeoutMs?: number; scheduleTimeout?: (expire: () => void, ms: number) => () => void; log?: (code: string, count?: number) => void; logBatch?: (events: ReadonlyArray<readonly [string, number?]>) => void } = {}) {
    this.env = { ...(options.env ?? process.env), HERMES_HOME: hermesProfileHome(profile, options.env ?? process.env), PYTHONUNBUFFERED: '1' };
    try {
      // Initialize connector-private state independently of status/recovery. A
      // complete key is linked atomically so concurrent constructors never read
      // a partial key or replace one another's stable revisions.
      const path = options.revisionKeyPath ?? join(this.env.HERMES_HOME!, '.unbound-credentials-revision-key');
      mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
      if (!existsSync(path)) {
        const temporary = path + '.' + randomBytes(16).toString('hex');
        const fd = openSync(temporary, 'wx', 0o600);
        try {
          writeFileSync(fd, randomBytes(32)); fsyncSync(fd);
          try { linkSync(temporary, path); }
          catch (error) { if ((error as NodeJS.ErrnoException).code !== 'EEXIST') throw error; }
        } finally { closeSync(fd); unlinkSync(temporary); }
      }
      const key = readFileSync(path);
      if (key.length !== 32) throw Error('credentials_revision_key_invalid');
      this.revisionKey = key.toString('hex');
    } catch (error) {
      this.options.log?.('credentials_revision_key_failed');
      this.options.log?.('credentials_error_type_exception');
      this.options.log?.('credentials_revision_key_unavailable');
      throw Error('credentials_revision_key_unavailable');
    }
  }
  private async helperCommand(signal: AbortSignal): Promise<{ command: string[]; managed: boolean }> {
    const hermes = resolveHermesBinary({ binary: this.options.hermes, env: this.env, log: this.options.log });
    if (!hermes) throw Error('credentials_hermes_unavailable');
    const command = await hermesHelperCommand(hermes, this.options.helper ?? credentialsHelper, this.env, signal, this.options.python);
    return { command, managed: command[1] === '-I' };
  }
  private start(request: unknown, authorized?: () => void, timeoutMs = this.options.commandTimeoutMs ?? 12000) {
    if (this.closed) { this.options.log?.('credentials_command_cancelled'); throw Error('credentials_cancelled'); }
    const controller = new AbortController();
    const started = performance.now();
    let helperStarted: number | undefined;
    this.options.log?.('credentials_command_budget_ms', authorized ? 600000 : timeoutMs);
    let child: Bun.Subprocess<'pipe', 'pipe', 'ignore'> | undefined;
    let challengeResolve!: (v: any) => void, challengeReject!: (e: Error) => void;
    const challenge = new Promise<any>((resolve, reject) => { challengeResolve = resolve; challengeReject = reject; });
    // Non-OAuth commands do not consume a challenge.
    void challenge.catch(() => undefined);
    let sawOk = false, reply: any, cancelled = false, timedOut = false, bytes = 0;
    const schedule = this.options.scheduleTimeout ?? ((expire: () => void, ms: number) => {
      const timer = setTimeout(expire, ms);
      return () => clearTimeout(timer);
    });
    const verifying = (request as { command: string }).command === 'verify';
    let verifyReady = false;
    if (verifying) this.options.log?.('credentials_verify_startup_budget_ms', 60_000);
    const expire = () => { timedOut = true; controller.abort(); };
    // Stock's verification imports can take 30 s on a loaded runner. Keep
    // startup bounded separately; the 14 s inference budget starts at readiness.
    let cancelTimeout = schedule(expire, authorized ? 600000 : verifying ? 60_000 : timeoutMs);
    // Register cancellation before discovery can spawn a process. Closing owns
    // discovery and helper exit, including work still queued on the microtask.
    const done = Promise.resolve().then(async () => {
      try {
        controller.signal.throwIfAborted();
        const runtime = await this.helperCommand(controller.signal);
        this.options.log?.('credentials_discovery_duration_ms', Math.round(performance.now() - started));
        controller.signal.throwIfAborted();
        helperStarted = performance.now();
        this.options.log?.(runtime.managed ? 'credentials_runtime_managed' : 'credentials_runtime_legacy');
        child = Bun.spawn(runtime.command, { env: { ...this.env, UNBOUND_CREDENTIALS_MANAGED_RUNTIME: runtime.managed ? '1' : '0' }, signal: controller.signal, killSignal: 'SIGKILL', stdin: 'pipe', stdout: 'pipe', stderr: 'ignore' });
        child.stdin.write(JSON.stringify({ ...(request as Record<string, unknown>), revision_key: this.revisionKey }) + '\n'); await child.stdin.flush();
        const reader = child.stdout.getReader(); const decoder = new TextDecoder(); let pending = '';
        try {
          for (;;) {
            const part = await reader.read(); if (part.done) break;
            bytes += part.value.length; if (bytes > 65536) throw Error('credentials_output_limit');
            pending += decoder.decode(part.value, { stream: true });
            for (;;) {
              const end = pending.indexOf('\n'); if (end < 0) break;
              const line = pending.slice(0, end); pending = pending.slice(end + 1);
              const value = JSON.parse(line);
              if (value.type === 'diagnostic' && Object.keys(value).sort().join() === 'code,count,type' && ['credentials_provider_alias_unsupported', 'credentials_pool_cleanup_ok', 'credentials_restart_operation', 'credentials_pool_cleanup_failed', 'credentials_cleanup_external_supervisor_blocked'].includes(value.code) && Number.isSafeInteger(value.count) && value.count > 0 && value.count <= 2147483647) { this.options.log?.(value.code, value.count); }
              else if (value.type === 'ready') {
                if (!verifying || verifyReady || Object.keys(value).join() !== 'type') throw Error('credentials_invalid_shape');
                verifyReady = true;
                cancelTimeout(); cancelTimeout = schedule(expire, timeoutMs);
                this.options.log?.('credentials_verify_ready');
                this.options.log?.('credentials_verify_startup_duration_ms', Math.round(performance.now() - started));
              }
              else if (value.type === 'challenge') {
                if (!authorized || Object.keys(value).sort().join() !== 'expires_in,type,user_code,verification_uri' || !Number.isSafeInteger(value.expires_in) || value.expires_in < 1 || value.expires_in > 600) throw Error('credentials_invalid_shape');
                challengeResolve(value);
              }
              else if (value.type === 'authorized') { if (!authorized || cancelled) throw Error('credentials_cancelled'); authorized(); child.stdin.write('{"commit":true}\n'); await child.stdin.flush(); }
              else if (value.type === 'failed') throw Error(['credentials_timed_out', 'credentials_restart_failed', 'credentials_restart_scope_unavailable', 'credentials_restart_path_changed', 'credentials_key_rejected', 'credentials_validation_failed', 'credentials_oauth_expired', 'credentials_oauth_failed'].includes(value.code) ? value.code : 'credentials_hermes_failed');
              else if ((request as { command: string }).command === 'cleanup' && value.type === 'cleanup' && Object.keys(value).sort().join() === 'pending,type' && typeof value.pending === 'boolean') { reply = value; sawOk = true; }
              else if ((request as { command: string }).command === 'restart_plan' && value.type === 'restart_plan' && Object.keys(value).sort().join() === 'kind,scoped,type' && typeof value.scoped === 'boolean' && [null, 'systemd', 'launchd', 'windows', 'external'].includes(value.kind)) { reply = value; sawOk = true; }
              else if ((request as { command: string }).command === 'restart' && value.type === 'restart_result' && Object.keys(value).sort().join() === 'state,type' && value.state === 'ok') { reply = value; sawOk = true; }
              else if (value.type === 'ok' && Object.keys(value).join() === 'type') { reply = value; sawOk = true; }
              else if ((request as { command: string }).command === 'default_model' && value.type === 'default_model' && Object.keys(value).sort().join() === 'model,type' && typeof value.model === 'string' && value.model.length <= 200 && !/[\x00-\x1f\x7f]/.test(value.model)) { reply = value; sawOk = true; }
              else if (['status', 'providers', 'verify'].includes((request as { command: string }).command) && value.command === (request as { command: string }).command) {
                validateCredentialResult(value); reply = value; sawOk = true;
              } else throw Error('credentials_invalid_shape');
            }
          }
        } finally { reader.releaseLock(); }
        const code = await child.exited;
        if (timedOut || code === 124) throw Error(authorized ? 'credentials_oauth_expired' : 'credentials_timed_out');
        if (cancelled) throw Error('credentials_cancelled');
        if (code !== 0 || !sawOk || pending) throw Error('credentials_hermes_failed');
        return reply;
      } catch (error) {
        if (timedOut && verifying && !verifyReady) this.options.log?.('credentials_verify_startup_timed_out');
        child?.kill('SIGKILL'); if (child) await child.exited;
        const classified = timedOut ? Error(authorized ? 'credentials_oauth_expired' : 'credentials_timed_out') : cancelled ? Error('credentials_cancelled') : error;
        const safe = classified instanceof Error && /^credentials_[a-z_]+$/.test(classified.message) ? classified : Error('credentials_hermes_failed');
        challengeReject(safe); throw safe;
      } finally {
        this.active.delete(cancel);
        cancelTimeout(); child?.stdin.end();
        this.logBatch([
          // Cancellation is terminal only after the child is joined. Commit
          // it with its duration evidence instead of fsyncing before abort.
          ...(cancelled ? [['credentials_command_cancelled'] as const] : []),
          helperStarted !== undefined
            ? ['credentials_helper_duration_ms', Math.round(performance.now() - helperStarted)]
            : ['credentials_discovery_duration_ms', Math.round(performance.now() - started)],
          ['credentials_command_duration_ms', Math.round(performance.now() - started)],
        ]);
      }
    });
    const cancel = async () => {
      if (!cancelled) { cancelled = true; controller.abort(); }
      // The returned command promise reports the cancellation to its owner.
      await done.catch(() => undefined);
    };
    this.active.add(cancel);
    void done.catch(() => undefined);
    return { challenge, done, cancel };
  }
  private logBatch(events: ReadonlyArray<readonly [string, number?]>): void {
    // Adjacent diagnostics describe one outcome. Persist them in one FULL-sync
    // transaction so cancellation does not pay an fsync for every field.
    if (this.options.logBatch) this.options.logBatch(events);
    else for (const [code, count] of events) this.options.log?.(code, count);
  }
  async recover(): Promise<void> {
    this.options.log?.('credentials_pool_recovery_started');
    try {
      if ((await this.start({ command: 'cleanup' }).done).pending) {
        await this.prepareRestart(); await this.restart();
      }
      this.options.log?.('credentials_pool_recovery_ok');
    } catch (error) {
      const code = error instanceof Error && ['credentials_cancelled', 'credentials_timed_out', 'credentials_restart_failed', 'credentials_hermes_unavailable', 'credentials_restart_scope_unavailable', 'credentials_restart_path_changed'].includes(error.message) ? error.message : 'credentials_hermes_failed';
      this.logBatch([
        [code === 'credentials_cancelled' ? 'credentials_pool_recovery_cancelled' : code === 'credentials_timed_out' ? 'credentials_pool_recovery_timed_out' : 'credentials_pool_recovery_failed'],
        ['credentials_error_type_exception'], [code],
      ]);
      throw error;
    }
  }
  async providers(): Promise<CredentialProvider[]> { return (await this.start({ command: 'providers' }).done).providers; }
  async status(): Promise<any> { return this.start({ command: 'status' }).done; }
  async verify(): Promise<CredentialVerification> {
    const status = await this.status();
    if (!status.default_provider || !status.default_model) throw Error('credentials_model_required');
    validateCredentialRequest({ command: 'set_default', provider: status.default_provider, model: status.default_model });
    try { return await this.start({ command: 'verify' }, undefined, 14000).done; }
    catch (error) {
      if (!(error instanceof Error) || error.message !== 'credentials_timed_out') throw error;
      this.options.log?.('credentials_verify_timed_out');
      return { command: 'verify', state: 'unknown', provider: status.default_provider, model: status.default_model, credential_revision: status.credential_revision };
    }
  }
  async setKey(request: CredentialRequest): Promise<void> {
    // On a loaded 2-vCPU host, cold stock imports and Python teardown alone
    // consumed the old 12 s budget, even with an immediate local probe reply.
    // Include stock's separate 10.5 s credential probe and startup/exit margin
    // in one bounded deadline; progress never renews a mutating command.
    await this.start(request, undefined, this.options.commandTimeoutMs ?? 30_000).done;
  }
  private async cli(args: string[]): Promise<void> {
    if (this.closed) { this.options.log?.('credentials_command_cancelled'); throw Error('credentials_cancelled'); }
    const binary = resolveHermesBinary({ binary: this.options.hermes, env: this.env, log: this.options.log });
    if (!binary) throw Error('credentials_hermes_unavailable');
    const child = Bun.spawn([binary, '--profile', this.profile, ...args], { env: this.env, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' });
    let timedOut = false, cancelled = false;
    const cancel = async () => {
      if (!cancelled) { cancelled = true; this.options.log?.('credentials_command_cancelled'); child.kill('SIGKILL'); }
      await child.exited;
    };
    this.active.add(cancel);
    const timer = setTimeout(() => { timedOut = true; child.kill('SIGKILL'); }, 12000);
    let code: number; try { code = await child.exited; } finally { clearTimeout(timer); this.active.delete(cancel); }
    if (timedOut) throw Error('credentials_timed_out');
    if (cancelled) throw Error('credentials_cancelled');
    if (code !== 0) throw Error('credentials_hermes_failed');
  }
  async setDefault(provider: string, model?: string): Promise<void> {
    this.options.log?.('credentials_default_started');
    try {
      const selected = model ?? (await this.start({ command: 'default_model', provider }).done).model;
      if (!selected) throw Error('credentials_model_required');
      validateCredentialRequest({ command: 'set_default', provider, model: selected });
      await this.start({ command: 'set_default', provider, model: selected }).done;
      this.options.log?.('credentials_default_ok');
    } catch (error) {
      const code = error instanceof Error ? error.message : '';
      this.options.log?.(code === 'credentials_cancelled' ? 'credentials_default_cancelled' : code === 'credentials_timed_out' ? 'credentials_default_timed_out' : 'credentials_default_failed');
      this.options.log?.('credentials_error_type_exception');
      throw error;
    }
  }

  async remove(provider: string): Promise<void> {
    // Stock logout refuses OpenRouter; the helper clears its stored keys instead.
    if (provider === 'openrouter') await this.start({ command: 'remove', provider }).done;
    else await this.cli(['auth', 'logout', provider]);
  }
  private restartPlan: { kind: string | null; scoped: boolean } | undefined;
  async prepareRestart(): Promise<void> {
    this.restartPlan = await this.start({ command: 'restart_plan' }).done;
    this.options.log?.(`credentials_restart_path_${this.restartPlan!.kind ?? 'manual'}`);
    this.options.log?.(this.restartPlan!.scoped ? 'credentials_restart_scope_enabled' : 'credentials_restart_scope_disabled');
  }
  async restart(): Promise<void> {
    try {
      if (!this.restartPlan) throw Error('credentials_restart_not_prepared');
      const binary = resolveHermesBinary({ binary: this.options.hermes, env: this.env, log: this.options.log });
      if (!binary) throw Error('credentials_hermes_unavailable');
      const wait = this.options.readinessTimeoutMs ?? 30000;
      await this.start({ command: 'restart', kind: this.restartPlan.kind, scoped: this.restartPlan.scoped, hermes: binary, profile: this.profile, wait_ms: wait }, undefined, wait + 12000).done;
    } finally { this.restartPlan = undefined; }
  }
  oauth(provider: string, authorize: () => void): OAuthProcess {
    const process = this.start({ command: 'oauth_start', provider }, authorize);
    return { ...process, done: process.done.then(() => undefined) };
  }
  close(): Promise<void> { return this.closing ??= this.shutdown(); }
  private async shutdown(): Promise<void> {
    this.closed = true;
    const started = performance.now();
    // Stop every helper before synchronous diagnostic storage can block. The
    // pending promises still join them before the durable terminal verdict.
    const pending = [...this.active].map(cancel => cancel());
    // Both lifecycle records are durable on return. Joining first also means
    // a failing diagnostic cannot release the helper ownership obligation.
    await Promise.all(pending);
    this.logBatch([
      ['credentials_process_shutdown_started', pending.length],
      ['credentials_process_shutdown_ok', Math.round(performance.now() - started)],
    ]);
  }
}
