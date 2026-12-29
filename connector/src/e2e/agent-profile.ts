// SPDX-License-Identifier: MIT
import { exact } from './wire';

export interface AgentCapabilities {
  modelAccess: boolean; historyImport: boolean; branch: boolean;
  rollback: boolean; modelSwitch: boolean; slashCommands: boolean;
  voiceTranscription: boolean;
}
export interface AgentProfile {
  v: 1; engine: 'hermes' | 'openclaw'; engineVersion: string | null;
  displayName: string | null; state: 'ready' | 'approval_required' | 'unreachable';
  approval: { requestId: string } | null;
  capabilities: AgentCapabilities; limits: { maxUploadBytes: number | null };
}
export const hermesCapabilities: AgentCapabilities = {
  modelAccess: true, historyImport: true, branch: true, rollback: true,
  modelSwitch: true, slashCommands: true, voiceTranscription: true,
};
export const openclawCapabilities: AgentCapabilities = {
  modelAccess: false, historyImport: false, branch: false, rollback: false,
  modelSwitch: false, slashCommands: false, voiceTranscription: false,
};
export function validateAgentProfileRequest(value: unknown): void {
  exact(value, ['command']);
  if ((value as any).command !== 'get') throw Error('agent_profile_invalid');
}
function optionalText(value: unknown, limit: number, pattern?: RegExp): void {
  if (value === null) return;
  if (typeof value !== 'string' || [...value].length > limit || /[\x00-\x1f\x7f-\x9f]/.test(value) || pattern && !pattern.test(value)) throw Error('agent_profile_invalid');
}
export function validateAgentProfile(value: unknown): asserts value is AgentProfile {
  exact(value, ['v', 'engine', 'engineVersion', 'displayName', 'state', 'approval', 'capabilities', 'limits']);
  const p = value as AgentProfile;
  if (p.v !== 1 || !['hermes', 'openclaw'].includes(p.engine) || !['ready', 'approval_required', 'unreachable'].includes(p.state)) throw Error('agent_profile_invalid');
  optionalText(p.engineVersion, 40, /^[0-9A-Za-z.+-]+$/);
  optionalText(p.displayName, 80);
  if ((p.state === 'approval_required') !== (p.approval !== null)) throw Error('agent_profile_invalid');
  if (p.approval !== null) {
    exact(p.approval, ['requestId']);
    if (p.approval.requestId === null) throw Error('agent_profile_invalid');
    optionalText(p.approval.requestId, 128, /^[0-9A-Za-z_-]+$/);
  }
  exact(p.capabilities, Object.keys(hermesCapabilities));
  if (Object.values(p.capabilities).some(v => typeof v !== 'boolean')) throw Error('agent_profile_invalid');
  exact(p.limits, ['maxUploadBytes']);
  if (p.limits.maxUploadBytes !== null && (!Number.isSafeInteger(p.limits.maxUploadBytes) || p.limits.maxUploadBytes < 0)) throw Error('agent_profile_invalid');
}

/** Sources contain live engine evidence, never a guess based on a URL or ID. */
export interface AgentProfileSource {
  engine: 'hermes' | 'openclaw'; connected: boolean;
  displayName: string | null; engineVersion?: string | null;
  approvalRequestId?: string | null; maxUploadBytes?: number | null;
  credentialsAvailable?: boolean;
}
export function agentProfile(source: AgentProfileSource, log?: (code: string) => void): AgentProfile {
  const reportedVersion = source.engineVersion ?? null;
  const engineVersion = typeof reportedVersion === 'string' && /^[0-9A-Za-z.+-]{1,40}$/.test(reportedVersion) ? reportedVersion : null;
  if (reportedVersion !== null && engineVersion === null) log?.('agent_profile_version_dropped');
  if (source.maxUploadBytes != null && (!Number.isSafeInteger(source.maxUploadBytes) || source.maxUploadBytes < 0)) throw Error('agent_profile_invalid');
  const approval = source.engine === 'openclaw' && !source.connected && source.approvalRequestId != null
    ? { requestId: source.approvalRequestId } : null;
  const result: AgentProfile = {
    v: 1, engine: source.engine, engineVersion,
    displayName: source.displayName,
    state: source.connected ? 'ready' : approval ? 'approval_required' : 'unreachable',
    approval,
    capabilities: source.engine === 'hermes'
      ? { ...hermesCapabilities, modelAccess: source.credentialsAvailable === true }
      : { ...openclawCapabilities },
    limits: { maxUploadBytes: source.engine === 'openclaw' && source.maxUploadBytes != null
      ? Math.min(source.maxUploadBytes, 20 * 1024 * 1024) : null },
  };
  validateAgentProfile(result);
  return result;
}

/** Runtime hook: the socket owner supplies current connection/helper evidence. */
export function bindingAgentProfile(
  core: import('../core/store').DeliveryStore,
  binding: string,
  engines: import('../core/engines').OpenClawBindings | undefined,
  hermesConnected: boolean,
  credentialsAvailable: boolean,
): AgentProfile {
  const config = core.bindings().find(b => b.id === binding);
  if (!config) throw Error('binding_not_found');
  return config.kind === 'hermes'
    ? agentProfile({ engine: 'hermes', connected: hermesConnected,
      displayName: config.profile, credentialsAvailable }, code => core.log(code))
    : agentProfile({ engine: 'openclaw', displayName: null,
      ...(engines?.agentProfileState(binding) ?? { connected: false }) }, code => core.log(code));
}
