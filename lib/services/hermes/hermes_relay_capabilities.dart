// SPDX-License-Identifier: MIT
import 'hermes_relay_protocol.dart';
import 'hermes_relay_wire.dart';
import 'hermes_relay_protocol_v3.dart';

const int hermesMaximumCapabilityRevision = 9007199254740991;

// Known profile values are separate from the features requested by default.
const hermesRelayOptionalCapabilities = <HermesRelayProtocolCapability>{
  HermesRelayProtocolCapability.conversationThreads,
  HermesRelayProtocolCapability.reactionSnapshots,
  HermesRelayProtocolCapability.replyReferences,
  HermesRelayProtocolCapability.richTextEvents,
  HermesRelayProtocolCapability.transientStatus,
  HermesRelayProtocolCapability.interactivePrompts,
  HermesRelayProtocolCapability.linkedThreads,
  HermesRelayProtocolCapability.liveStop,
  HermesRelayProtocolCapability.longText,
  HermesRelayProtocolCapability.privateMedia,
  HermesRelayProtocolCapability.uiBlocksV1,
  HermesRelayProtocolCapability.uiBlocksV2,
  HermesRelayProtocolCapability.uiBlocksV3,
};

const hermesRelayDesiredOptionalCapabilityOrder =
    <HermesRelayProtocolCapability>[
      HermesRelayProtocolCapability.interactivePrompts,
      HermesRelayProtocolCapability.linkedThreads,
      HermesRelayProtocolCapability.liveStop,
      HermesRelayProtocolCapability.longText,
      HermesRelayProtocolCapability.reactionSnapshots,
      HermesRelayProtocolCapability.replyReferences,
      HermesRelayProtocolCapability.richTextEvents,
      HermesRelayProtocolCapability.transientStatus,
      HermesRelayProtocolCapability.uiBlocksV1,
      HermesRelayProtocolCapability.uiBlocksV2,
      HermesRelayProtocolCapability.uiBlocksV3,
    ];

/// Server-owned optional capabilities for one exact recipient generation.
final class HermesRelayCapabilityProfile {
  const HermesRelayCapabilityProfile._({
    required this.deviceId,
    required this.deviceGeneration,
    required this.capabilityRevision,
    required this.capabilities,
  });

  factory HermesRelayCapabilityProfile.fromJson(Map<String, Object?> json) {
    if (json['protocolVersion'] == 3) {
      HermesRelayV3CapabilityProfile.fromJson(json);
    }
    _requireCapabilityProfileKeys(json, const {
      'protocolVersion',
      'deviceId',
      'deviceGeneration',
      'capabilityRevision',
      'capabilities',
    });
    if (json['protocolVersion'] is! int ||
        (json['protocolVersion'] != 2 && json['protocolVersion'] != 3)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    return HermesRelayCapabilityProfile._(
      deviceId: _capabilityId(json['deviceId']),
      deviceGeneration: _capabilityUuid(json['deviceGeneration']),
      capabilityRevision: _capabilityRevision(json['capabilityRevision']),
      capabilities: _optionalCapabilities(json['capabilities']),
    );
  }

  final String deviceId;
  final String deviceGeneration;
  final int capabilityRevision;
  final List<HermesRelayProtocolCapability> capabilities;

  Set<HermesRelayProtocolCapability> effectiveCapabilities(
    HermesRelayProtocolDescriptor protocol,
  ) => Set.unmodifiable({
    ...hermesRelayRequiredBaseCapabilities,
    if (protocol.protocolVersion == 3)
      HermesRelayProtocolCapability.conversationThreads,
    // Gap counts describe this request's history hole, not a stored event
    // projection. They need discovery acceptance, not a profile revision.
    if (protocol.supports(HermesRelayProtocolCapability.historyGapCounts))
      HermesRelayProtocolCapability.historyGapCounts,
    for (final capability in capabilities)
      if (protocol.supports(capability)) capability,
  });
}

/// Result of a profile CAS, including whether the stored set changed.
final class HermesRelayCapabilityProfileUpdate {
  const HermesRelayCapabilityProfileUpdate._({
    required this.profile,
    required this.changed,
  });

  factory HermesRelayCapabilityProfileUpdate.fromJson(
    Map<String, Object?> json,
  ) {
    _requireCapabilityProfileKeys(json, const {
      'protocolVersion',
      'deviceId',
      'deviceGeneration',
      'capabilityRevision',
      'capabilities',
      'changed',
    });
    final changed = json['changed'];
    if (changed is! bool) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    final profileJson = Map<String, Object?>.of(json)..remove('changed');
    return HermesRelayCapabilityProfileUpdate._(
      profile: HermesRelayCapabilityProfile.fromJson(profileJson),
      changed: changed,
    );
  }

  final HermesRelayCapabilityProfile profile;
  final bool changed;
}

/// One immutable capability-profile compare-and-set request.
///
/// The current profile is part of the request so a successful response can be
/// checked completely before local ownership is checked again.
final class HermesRelayCapabilityProfileMutation {
  HermesRelayCapabilityProfileMutation({
    required this.currentProfile,
    required List<HermesRelayProtocolCapability> capabilities,
  }) : capabilities = List.unmodifiable(capabilities);

  final HermesRelayCapabilityProfile currentProfile;
  final List<HermesRelayProtocolCapability> capabilities;

  String get deviceId => currentProfile.deviceId;
  String get deviceGeneration => currentProfile.deviceGeneration;
  int get expectedRevision => currentProfile.capabilityRevision;

  HermesRelayCapabilityProfileUpdate requireMatchingResult(
    HermesRelayCapabilityProfileUpdate update, {
    required HermesRelayProtocolDescriptor protocol,
  }) {
    validateHermesCapabilityProfileIdentity(
      profile: update.profile,
      expectedDeviceId: deviceId,
      expectedDeviceGeneration: deviceGeneration,
      protocol: protocol,
    );
    final sameSet = _sameCapabilityList(
      currentProfile.capabilities,
      capabilities,
    );
    final expectedChanged = !sameSet;
    final expectedResultRevision = expectedRevision + (expectedChanged ? 1 : 0);
    if (!_sameCapabilityList(update.profile.capabilities, capabilities) ||
        update.profile.capabilityRevision != expectedResultRevision ||
        update.changed != expectedChanged) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return update;
  }
}

List<HermesRelayProtocolCapability> hermesDesiredOptionalCapabilities(
  HermesRelayProtocolDescriptor protocol,
) => List.unmodifiable([
  if (protocol.protocolVersion == 3)
    HermesRelayProtocolCapability.conversationThreads,
  ...hermesRelayDesiredOptionalCapabilityOrder.where(protocol.supports),
]);

void validateHermesCapabilityProfileIdentity({
  required HermesRelayCapabilityProfile profile,
  required String expectedDeviceId,
  required String expectedDeviceGeneration,
  required HermesRelayProtocolDescriptor protocol,
}) {
  if (profile.deviceId != expectedDeviceId ||
      profile.deviceGeneration != expectedDeviceGeneration ||
      profile.capabilities.any(
        (capability) => !protocol.supports(capability),
      )) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
}

bool _sameCapabilityList(
  List<HermesRelayProtocolCapability> left,
  List<HermesRelayProtocolCapability> right,
) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

List<HermesRelayProtocolCapability> _optionalCapabilities(Object? value) {
  if (value is! List || value.length > 29) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final capabilities = <HermesRelayProtocolCapability>[];
  String? previous;
  for (final raw in value) {
    if (raw is! String ||
        raw.length > 64 ||
        (previous != null && previous.compareTo(raw) >= 0)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    final capability = hermesRelayOptionalCapabilities
        .cast<HermesRelayProtocolCapability?>()
        .firstWhere(
          (candidate) => candidate?.wireName == raw,
          orElse: () => null,
        );
    if (capability == null) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    capabilities.add(capability);
    previous = raw;
  }
  final serializedLength = capabilities.isEmpty
      ? 0
      : capabilities.fold<int>(
              0,
              (length, capability) => length + capability.wireName.length,
            ) +
            capabilities.length -
            1;
  if (serializedLength > 4096) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  return List.unmodifiable(capabilities);
}

int _capabilityRevision(Object? value) {
  if (value is! int || value < 0 || value > hermesMaximumCapabilityRevision) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
  return value;
}

String _capabilityId(Object? value) {
  if (value is! String || value.isEmpty || value.runes.length > 200) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return value;
}

String _capabilityUuid(Object? value) {
  final valueString = _capabilityId(value);
  if (!RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    caseSensitive: false,
  ).hasMatch(valueString)) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return valueString;
}

void _requireCapabilityProfileKeys(
  Map<String, Object?> value,
  Set<String> expected,
) {
  if (value.keys.toSet().difference(expected).isNotEmpty ||
      expected.difference(value.keys.toSet()).isNotEmpty) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
}
