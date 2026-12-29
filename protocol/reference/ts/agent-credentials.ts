// SPDX-License-Identifier: MIT
/** Additive, owner-device-only app_v3 extension. No plaintext credentials in receipts. */
export const agentCredentials = 'agent_credentials_v1';
export const credentialCommands = ['status', 'verify', 'providers', 'set_api_key', 'oauth_start', 'oauth_poll', 'oauth_cancel', 'remove', 'set_default'] as const;
export type CredentialCommand = typeof credentialCommands[number];
export type CredentialRequest = { command: CredentialCommand; provider?: string; key?: string; makeDefault?: boolean; session?: string; model?: string; action_id?: string };
export const verificationStates = ['verified', 'auth_failed', 'no_credit', 'model_unavailable', 'rate_limited', 'provider_outage', 'unknown'] as const;
export type CredentialVerification = { command: 'verify'; state: typeof verificationStates[number]; provider: string; model: string; credential_revision?: string };
export type CredentialProvider = { provider: string; auth_types: ('api_key' | 'oauth')[]; remote_oauth: boolean; oauth_unavailable_code: string | null };
export type ConfiguredCredentialProvider = { provider: string; auth: 'api_key' | 'oauth' };
export const credentialFailureCodes = ['credentials_key_rejected', 'credentials_unreachable', 'credentials_oauth_expired', 'credentials_oauth_failed', 'credentials_applied_restart_failed', 'credentials_unsupported_provider', 'credentials_unauthorized_device'] as const;
const fail = (): never => { throw Error('credentials_invalid_shape'); };
const exact = (v: any, keys: string[]) => { if (!v || typeof v !== 'object' || Array.isArray(v) || Object.keys(v).sort().join() !== [...keys].sort().join()) fail(); };
const text = (v: any, cap: number) => typeof v === 'string' && v.length > 0 && v.length <= cap && !/[\x00-\x1f\x7f]/.test(v);
const model = (v: any) => text(v, 200) && !/\$|%[^%]*%/.test(v);
export function validateCredentialFailure(v: any): void {
  exact(v, ['code']);
  if (!credentialFailureCodes.includes(v.code)) fail();
}
export const credentialProviderId = (v: any): v is string => typeof v === 'string' && /^[a-z][a-z0-9-]{0,63}$/.test(v);
export function validateCredentialRequest(v: any): asserts v is CredentialRequest {
  if (!v || !credentialCommands.includes(v.command)) fail();
  const keys: Record<CredentialCommand, string[]> = { status: ['command', ...(v.action_id === undefined ? [] : ['action_id'])], verify: ['command'], providers: ['command'], set_api_key: ['command', 'provider', 'key', 'makeDefault'], oauth_start: ['command', 'provider'], oauth_poll: ['command', 'session'], oauth_cancel: ['command', 'session'], remove: ['command', 'provider'], set_default: ['command', 'provider', ...(v.model === undefined ? [] : ['model'])] };
  exact(v, keys[v.command as CredentialCommand]);
  if ('action_id' in v && (typeof v.action_id !== 'string' || !/^[a-f0-9]{32}$/.test(v.action_id))) fail();
  if ('provider' in v && !credentialProviderId(v.provider)) fail();
  if ('session' in v && (typeof v.session !== 'string' || !/^[a-f0-9]{32}$/.test(v.session))) fail();
  if (v.command === 'set_api_key' && (!text(v.key, 8192) || v.key.trim() !== v.key || typeof v.makeDefault !== 'boolean')) fail();
  if ('model' in v && (!model(v.model) || v.model.trim() !== v.model)) fail();
}
export function validateCredentialResult(v: any): void {
  if (!v || !credentialCommands.includes(v.command) || Buffer.byteLength(JSON.stringify(v)) > 49152) fail();
  if (v.credential_revision !== undefined && (typeof v.credential_revision !== 'string' || !/^[a-f0-9]{64}$/.test(v.credential_revision))) fail();
  if (v.command === 'providers') {
    exact(v, ['command', 'providers']);
    if (!Array.isArray(v.providers) || v.providers.length > 128) fail();
    const ids = new Set<string>();
    for (const p of v.providers) {
      exact(p, ['provider', 'auth_types', 'remote_oauth', 'oauth_unavailable_code']);
      if (!credentialProviderId(p.provider) || ids.has(p.provider) || !Array.isArray(p.auth_types) || p.auth_types.length > 2 || new Set(p.auth_types).size !== p.auth_types.length || !p.auth_types.every((a: unknown) => ['api_key', 'oauth'].includes(a as string)) || typeof p.remote_oauth !== 'boolean' || p.remote_oauth && !p.auth_types.includes('oauth') || !(p.oauth_unavailable_code === null || ['credentials_return_code_required', 'credentials_external_login_required'].includes(p.oauth_unavailable_code))) fail();
      ids.add(p.provider);
    }
  } else if (v.command === 'status') {
    exact(v, ['command', 'providers', 'default_provider', 'default_model', ...(v.action === undefined ? [] : ['action']), ...(v.credential_revision === undefined ? [] : ['credential_revision'])]);
    if (!Array.isArray(v.providers) || v.providers.length > 128 || !(v.default_provider === null || credentialProviderId(v.default_provider)) || !(v.default_model === null || model(v.default_model))) fail();
    if (v.action !== undefined) {
      exact(v.action, ['state', 'result', 'code']);
      if (!['not_found', 'unknown', 'done'].includes(v.action.state)) fail();
      if (v.action.state !== 'done') { if (v.action.result !== null || v.action.code !== null) fail(); }
      else if (v.action.code !== null) { if (v.action.result !== null || !/^credentials_[a-z_]{1,48}$/.test(v.action.code)) fail(); }
      else { if (!v.action.result || ['status', 'providers', 'oauth_poll'].includes(v.action.result.command)) fail(); validateCredentialResult(v.action.result); }
    }
    const ids = new Set<string>();
    for (const p of v.providers) {
      exact(p, ['provider', 'auth']);
      if (!credentialProviderId(p.provider) || ids.has(p.provider) || !['api_key', 'oauth'].includes(p.auth)) fail();
      ids.add(p.provider);
    }
  } else if (v.command === 'verify') {
    exact(v, ['command', 'state', 'provider', 'model', ...(v.credential_revision === undefined ? [] : ['credential_revision'])]);
    if (!verificationStates.includes(v.state) || !credentialProviderId(v.provider) || !model(v.model) || v.model.trim() !== v.model) fail();
  } else if (v.command === 'oauth_start') {
    exact(v, ['command', 'session', 'verification_uri', 'user_code', 'expires_at']);
    if (!/^[a-f0-9]{32}$/.test(v.session) || !text(v.verification_uri, 2048) || !text(v.user_code, 128) || !Number.isSafeInteger(v.expires_at) || v.expires_at < 0) fail();
    let u: URL; try { u = new URL(v.verification_uri); } catch { return fail(); }
    if (u.protocol !== 'https:' || u.username || u.password || !u.hostname) fail();
  } else if (v.command === 'oauth_poll' || v.command === 'oauth_cancel') {
    exact(v, ['command', 'session', 'state', 'code']);
    if (!/^[a-f0-9]{32}$/.test(v.session) || !['pending', 'ok', 'failed', 'cancelled'].includes(v.state) || !(v.code === null || typeof v.code === 'string' && /^credentials_[a-z_]{1,48}$/.test(v.code)) || (v.state === 'failed') !== (v.code !== null) || v.command === 'oauth_poll' && v.state === 'cancelled' || v.command === 'oauth_cancel' && v.state === 'pending') fail();
  } else {
    exact(v, ['command', 'state']); if (!['ok', 'applied_restart_failed'].includes(v.state)) fail();
  }
}
