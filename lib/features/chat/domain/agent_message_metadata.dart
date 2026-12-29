// SPDX-License-Identifier: MIT
import 'dart:convert';

/// Extracts the agent run syncId a chat message row was linked to when the
/// agent task was sent (`requestMetadata.agentRunSyncId`), or null when the
/// metadata is absent, malformed, or carries no run link.
String? agentRunSyncIdFromRequestMetadata(String? requestMetadata) {
  if (requestMetadata == null || requestMetadata.isEmpty) return null;
  try {
    final decoded = jsonDecode(requestMetadata);
    if (decoded is! Map) return null;
    final value = decoded['agentRunSyncId'];
    return value is String && value.isNotEmpty ? value : null;
  } catch (_) {
    return null;
  }
}

/// Whether request metadata identifies a message as part of an agent or Deep
/// Research run, including the originating user row before a run sync ID has
/// been assigned.
bool isAgentMessageRequestMetadata(String? requestMetadata) {
  if (requestMetadata == null || requestMetadata.isEmpty) return false;
  try {
    final decoded = jsonDecode(requestMetadata);
    if (decoded is! Map) return false;
    return decoded['agentModeVersion'] != null ||
        decoded['agentRunType'] != null ||
        decoded['agentRunSyncId'] != null ||
        decoded['recipeBuiltInKey'] == 'deep_research';
  } catch (_) {
    return false;
  }
}

/// Versioned, per-generation costs saved with an agent message.
///
/// A missing receipt on an older agent message means its stored split cannot
/// be reconstructed from the exact account ledger.
class AgentMessageCostReceipt {
  const AgentMessageCostReceipt({
    this.settled = const {},
    this.held = const {},
    this.legacyCost,
  });

  static const metadataKey = 'agentCostReceipt';
  final Map<String, double> settled;
  final Map<String, double?> held;
  final double? legacyCost;

  /// A receipt only exists on messages written by the per-generation code, so
  /// its split is exact. A cost already on the message when the first
  /// contribution arrived (for example web search) is an exact base, not a
  /// reconstructed legacy split; agent messages WITHOUT a receipt are the
  /// approximate ones.
  bool get isApproximate => false;

  double? get settledCost {
    if (settled.isEmpty && legacyCost == null) return null;
    return (legacyCost ?? 0) + settled.values.fold<double>(0, (a, b) => a + b);
  }

  double? get displayedCost {
    if (held.values.any((amount) => amount == null)) return null;
    final settledTotal = settledCost ?? 0;
    return settledTotal +
        held.values.fold<double>(0, (total, amount) => total + (amount ?? 0));
  }

  Map<String, dynamic> toJson() => {
    'version': 1,
    'settled': settled,
    'held': held,
    if (legacyCost != null) 'legacyCost': legacyCost,
  };

  /// Returns null when there is no complete, recognized receipt.
  static AgentMessageCostReceipt? fromMetadata(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final metadata = jsonDecode(raw);
    if (metadata is! Map) return null;
    final receipt = metadata[metadataKey];
    if (receipt is! Map || receipt['version'] != 1) return null;
    final rawSettled = receipt['settled'];
    final rawHeld = receipt['held'];
    if (rawSettled is! Map || rawHeld is! Map) return null;
    final settled = <String, double>{};
    final held = <String, double?>{};
    for (final entry in rawSettled.entries) {
      if (entry.key is! String ||
          entry.key.isEmpty ||
          entry.value is! num ||
          !((entry.value as num).toDouble().isFinite) ||
          (entry.value as num) < 0) {
        return null;
      }
      settled[entry.key as String] = (entry.value as num).toDouble();
    }
    for (final entry in rawHeld.entries) {
      final value = entry.value;
      if (entry.key is! String ||
          entry.key.isEmpty ||
          (value != null &&
              (value is! num || !value.toDouble().isFinite || value < 0))) {
        return null;
      }
      held[entry.key as String] = (value as num?)?.toDouble();
    }
    final legacy = receipt['legacyCost'];
    if (legacy != null &&
        (legacy is! num || !legacy.toDouble().isFinite || legacy < 0)) {
      return null;
    }
    return AgentMessageCostReceipt(
      settled: settled,
      held: held,
      legacyCost: (legacy as num?)?.toDouble(),
    );
  }
}
