// SPDX-License-Identifier: MIT
/// Notification identities for agent runs.
///
/// Each run owns two slots derived from its sync ID alone: one for "Finished"
/// or "Failed", one for "Needs your input". Deriving them from the sync ID,
/// not the tap payload, keeps them stable for the run's whole life (deleting
/// its chat rewrites the payload) and across processes, so a later process can
/// still withdraw what an earlier one posted. Separate slots let a cold start
/// tell a stale request from an unread result it must leave alone.
///
/// Both slots stay below 0x50000000, where reminders and schedules begin, and
/// above the chat-completion IDs (at most 0x3fffffff).
library;

/// Android channel that carries every agent-run notification.
const agentRunNotificationChannelId = 'agent_runs';

const _outcomeFirstId = 0x40000000;
const _attentionFirstId = 0x48000000;
const _slotMask = 0x07ffffff;

/// Slot for the run's "Finished" or "Failed" notification.
int agentRunOutcomeNotificationId(String syncId) =>
    _outcomeFirstId | (_stableHash(syncId) & _slotMask);

/// Slot for the run's "Needs your input" notification.
int agentRunAttentionNotificationId(String syncId) =>
    _attentionFirstId | (_stableHash(syncId) & _slotMask);

/// Whether [id] lies in the "Needs your input" slot range.
bool isAgentRunAttentionNotificationId(int id) =>
    id >= _attentionFirstId && id <= _attentionFirstId + _slotMask;

/// 32-bit FNV-1a. `String.hashCode` carries no cross-version guarantee, and
/// a changed hash would strand every notification an older build posted.
int _stableHash(String value) {
  var hash = 0x811c9dc5;
  for (final code in value.codeUnits) {
    hash = ((hash ^ code) * 0x01000193) & 0xffffffff;
  }
  return hash;
}
