// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import 'agent_permission.dart';

const agentChatSettingsMetadataKey = 'agentChatSettings';

Set<String> _trustedSshTargetIds(Object? value) {
  if (value is! List || value.length > 64) return const {};
  final ids = <String>{};
  for (final item in value) {
    if (item is! String || item.isEmpty || item.length > 128) return const {};
    ids.add(item);
  }
  return ids;
}

enum AgentPermissionMode {
  automatic,
  askFirst;

  String get jsonName => switch (this) {
    AgentPermissionMode.automatic => 'automatic',
    AgentPermissionMode.askFirst => 'ask_first',
  };

  static AgentPermissionMode? tryFromJson(Object? value) {
    final raw = value?.toString();
    for (final mode in AgentPermissionMode.values) {
      if (mode.jsonName == raw || mode.name == raw) return mode;
    }
    return null;
  }
}

AgentAutonomyMode _autonomyFromLegacyModes(
  Map<AgentPermissionCategory, AgentPermissionMode> modes,
) {
  for (final category in AgentPermissionCategory.values) {
    if ((modes[category] ?? AgentChatSettings.defaultModeFor(category)) ==
        AgentPermissionMode.askFirst) {
      return AgentAutonomyMode.askEveryTime;
    }
  }
  return AgentAutonomyMode.semiAutonomous;
}

AgentAutonomyMode _autonomyFromExplicitModes(
  Map<AgentPermissionCategory, AgentPermissionMode> modes,
) => modes.values.contains(AgentPermissionMode.askFirst)
    ? AgentAutonomyMode.askEveryTime
    : AgentAutonomyMode.semiAutonomous;

AgentAutonomyMode? _overrideAutonomyFromLegacyModes(
  Map<AgentPermissionCategory, AgentPermissionMode> modes,
) {
  if (modes.entries.every(
    (entry) => entry.value == AgentChatSettings.defaultModeFor(entry.key),
  )) {
    return null;
  }
  return _autonomyFromExplicitModes(modes);
}

/// How often the assistant is invited to add visuals to its answers.
enum VisualsLevel {
  /// Do not add visual-answer guidance to the prompt.
  off,

  /// Prefer text, with one visual only when it is needed.
  less,

  /// Allow up to three useful visuals per answer.
  normal;

  /// Stable stored value for this preference.
  String get jsonName => name;

  /// Reads stored values, keeping older settings at the normal default.
  static VisualsLevel fromJson(Object? value) {
    for (final level in values) {
      if (level.jsonName == value?.toString()) return level;
    }
    return normal;
  }
}

/// Global permissions and device settings consumed by runtime v2.
class AgentChatSettings {
  AgentChatSettings({
    Map<AgentPermissionCategory, AgentPermissionMode>? permissionModes,
    AgentAutonomyMode? autonomy,
    this.memoryWriteEnabled = true,
    this.visualsLevel = VisualsLevel.normal,
    Set<String> sshTrustedTargetIds = const {},
    this.agentBrowserPersistentSignIn = true,
  }) : sshTrustedTargetIds = Set.unmodifiable(sshTrustedTargetIds),
       autonomy =
           autonomy ??
           (permissionModes == null
               ? AgentAutonomyMode.semiAutonomous
               : _autonomyFromExplicitModes(permissionModes));

  AgentChatSettings.defaults() : this();

  final AgentAutonomyMode autonomy;
  final bool memoryWriteEnabled;

  /// Global preference for visual-answer prompt guidance.
  final VisualsLevel visualsLevel;
  final Set<String> sshTrustedTargetIds;
  final bool agentBrowserPersistentSignIn;

  Map<AgentPermissionCategory, AgentPermissionMode> get permissionModes =>
      Map.unmodifiable({
        for (final category in AgentPermissionCategory.values)
          category: modeFor(category),
      });

  static AgentPermissionMode defaultModeFor(AgentPermissionCategory category) =>
      category.allowsByDefault
      ? AgentPermissionMode.automatic
      : AgentPermissionMode.askFirst;

  AgentPermissionMode modeFor(AgentPermissionCategory category) =>
      agentAutonomyGrants[autonomy]!.contains(category)
      ? AgentPermissionMode.automatic
      : AgentPermissionMode.askFirst;

  bool get isDefault => this == AgentChatSettings.defaults();

  AgentChatSettings copyWith({
    Map<AgentPermissionCategory, AgentPermissionMode>? permissionModes,
    AgentAutonomyMode? autonomy,
    bool? memoryWriteEnabled,
    VisualsLevel? visualsLevel,
    Set<String>? sshTrustedTargetIds,
    bool? agentBrowserPersistentSignIn,
  }) => AgentChatSettings(
    autonomy:
        autonomy ??
        (permissionModes == null
            ? this.autonomy
            : _autonomyFromExplicitModes(permissionModes)),
    memoryWriteEnabled: memoryWriteEnabled ?? this.memoryWriteEnabled,
    visualsLevel: visualsLevel ?? this.visualsLevel,
    sshTrustedTargetIds: sshTrustedTargetIds ?? this.sshTrustedTargetIds,
    agentBrowserPersistentSignIn:
        agentBrowserPersistentSignIn ?? this.agentBrowserPersistentSignIn,
  );

  AgentChatSettings withPermissionMode(
    AgentPermissionCategory category,
    AgentPermissionMode mode,
  ) => copyWith(permissionModes: {...permissionModes, category: mode});

  AgentPermissionState toPermissionState() =>
      agentPermissionStateForAutonomy(autonomy);

  Map<String, dynamic> toJson() => {
    'version': 1,
    'autonomy': autonomy.jsonName,
    'memoryWriteEnabled': memoryWriteEnabled,
    'visualsLevel': visualsLevel.jsonName,
    if (sshTrustedTargetIds.isNotEmpty)
      'sshTrustedTargetIds': sshTrustedTargetIds.toList()..sort(),
    'agentBrowserPersistentSignIn': agentBrowserPersistentSignIn,
    'permissions': {
      for (final category in AgentPermissionCategory.values)
        category.jsonName: modeFor(category).jsonName,
    },
  };

  Map<String, dynamic> toSafeMetadata() {
    final automaticCount = permissionModes.values
        .where((mode) => mode == AgentPermissionMode.automatic)
        .length;
    return {
      agentChatSettingsMetadataKey: {
        'version': 1,
        'autonomy': autonomy.jsonName,
        'memoryWriteEnabled': memoryWriteEnabled,
        if (sshTrustedTargetIds.isNotEmpty)
          'sshTrustedTargetIds': sshTrustedTargetIds.toList()..sort(),
        'permissionModeAutomaticCount': automaticCount,
        'permissionModeAskFirstCount':
            AgentPermissionCategory.values.length - automaticCount,
      },
    };
  }

  factory AgentChatSettings.fromJson(Map<String, dynamic> json) {
    final rawPermissions = json['permissions'];
    final modes = <AgentPermissionCategory, AgentPermissionMode>{};
    var invalidLegacyPermission = false;
    if (rawPermissions is Map) {
      for (final entry in rawPermissions.entries) {
        final category = agentPermissionCategoryFromJson(entry.key?.toString());
        if (category == null) continue;
        final mode = AgentPermissionMode.tryFromJson(entry.value);
        if (mode == null) {
          invalidLegacyPermission = true;
          continue;
        }
        modes[category] = mode;
      }
    }
    return AgentChatSettings(
      autonomy: json.containsKey('autonomy')
          ? AgentAutonomyMode.tryFromJson(json['autonomy']) ??
                AgentAutonomyMode.semiAutonomous
          : invalidLegacyPermission
          ? AgentAutonomyMode.askEveryTime
          : _autonomyFromLegacyModes(modes),
      visualsLevel: VisualsLevel.fromJson(json['visualsLevel']),
      memoryWriteEnabled:
          _nullableBoolFromJson(json['memoryWriteEnabled']) ?? true,
      sshTrustedTargetIds: _trustedSshTargetIds(json['sshTrustedTargetIds']),
      agentBrowserPersistentSignIn:
          _nullableBoolFromJson(json['agentBrowserPersistentSignIn']) ?? true,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AgentChatSettings &&
          other.autonomy == autonomy &&
          other.memoryWriteEnabled == memoryWriteEnabled &&
          other.visualsLevel == visualsLevel &&
          other.agentBrowserPersistentSignIn == agentBrowserPersistentSignIn &&
          other.sshTrustedTargetIds.length == sshTrustedTargetIds.length &&
          other.sshTrustedTargetIds.containsAll(sshTrustedTargetIds);

  @override
  int get hashCode => Object.hashAll([
    autonomy,
    memoryWriteEnabled,
    visualsLevel,
    agentBrowserPersistentSignIn,
    ...sshTrustedTargetIds.toList()..sort(),
  ]);
}

/// Per-chat runtime v2 choices stored in the existing conversation column.
class AgentChatSettingsOverride {
  AgentChatSettingsOverride({
    Map<AgentPermissionCategory, AgentPermissionMode>? permissionModes,
    AgentAutonomyMode? autonomy,
    Set<String> sshTrustedTargetIds = const {},
    this.privateChat,
    this.sshActiveTargetId,
    this.legacyPersona,
  }) : sshTrustedTargetIds = Set.unmodifiable(sshTrustedTargetIds),
       autonomy =
           autonomy ??
           (permissionModes == null
               ? null
               : _overrideAutonomyFromLegacyModes(permissionModes));

  static final empty = AgentChatSettingsOverride();

  final AgentAutonomyMode? autonomy;
  final Set<String> sshTrustedTargetIds;
  final bool? privateChat;
  final String? sshActiveTargetId;

  /// The retired per-chat voice, kept verbatim through every save so an
  /// edit to another override cannot erase it. It is not an active setting
  /// and is not counted in [overrideCount].
  final String? legacyPersona;

  Map<AgentPermissionCategory, AgentPermissionMode> get permissionModes =>
      autonomy == null
      ? const {}
      : Map.unmodifiable({
          for (final category in AgentPermissionCategory.values)
            category: modeFor(category)!,
        });

  AgentPermissionMode? modeFor(AgentPermissionCategory category) =>
      autonomy == null
      ? null
      : agentAutonomyGrants[autonomy]!.contains(category)
      ? AgentPermissionMode.automatic
      : AgentPermissionMode.askFirst;

  bool get isEmpty =>
      autonomy == null &&
      sshTrustedTargetIds.isEmpty &&
      privateChat == null &&
      sshActiveTargetId == null &&
      legacyPersona == null;

  int get overrideCount =>
      (autonomy == null ? 0 : 1) +
      (sshTrustedTargetIds.isEmpty ? 0 : 1) +
      (privateChat == null ? 0 : 1) +
      (sshActiveTargetId == null ? 0 : 1);

  AgentChatSettings resolve(AgentChatSettings defaults) => defaults.copyWith(
    autonomy: autonomy,
    sshTrustedTargetIds: sshTrustedTargetIds,
  );

  AgentChatSettingsOverride copyWith({
    Map<AgentPermissionCategory, AgentPermissionMode>? permissionModes,
    AgentAutonomyMode? autonomy,
    bool clearAutonomy = false,
    Set<String>? sshTrustedTargetIds,
    bool? privateChat,
    bool clearPrivateChat = false,
    String? sshActiveTargetId,
    bool clearSshActiveTargetId = false,
  }) => AgentChatSettingsOverride(
    autonomy: clearAutonomy
        ? null
        : autonomy ??
              (permissionModes == null
                  ? this.autonomy
                  : _overrideAutonomyFromLegacyModes(permissionModes)),
    sshTrustedTargetIds: sshTrustedTargetIds ?? this.sshTrustedTargetIds,
    privateChat: clearPrivateChat ? null : (privateChat ?? this.privateChat),
    sshActiveTargetId: clearSshActiveTargetId
        ? null
        : (sshActiveTargetId ?? this.sshActiveTargetId),
    legacyPersona: legacyPersona,
  );

  AgentChatSettingsOverride withPermissionMode(
    AgentPermissionCategory category,
    AgentPermissionMode? mode,
  ) => mode == null
      ? copyWith(clearAutonomy: true)
      : copyWith(
          autonomy: mode == AgentPermissionMode.askFirst
              ? AgentAutonomyMode.askEveryTime
              : AgentAutonomyMode.semiAutonomous,
        );

  Map<String, dynamic> toJson() => {
    'version': 1,
    if (autonomy != null) 'autonomy': autonomy!.jsonName,
    if (sshTrustedTargetIds.isNotEmpty)
      'sshTrustedTargetIds': sshTrustedTargetIds.toList()..sort(),
    if (privateChat != null) 'privateChat': privateChat,
    if (sshActiveTargetId != null) 'sshActiveTargetId': sshActiveTargetId,
    if (legacyPersona != null) 'persona': legacyPersona,
    if (permissionModes.isNotEmpty)
      'permissions': {
        for (final entry in permissionModes.entries)
          entry.key.jsonName: entry.value.jsonName,
      },
  };

  factory AgentChatSettingsOverride.fromJson(Map<String, dynamic> json) {
    final rawPermissions = json['permissions'];
    final modes = <AgentPermissionCategory, AgentPermissionMode>{};
    if (rawPermissions is Map) {
      for (final entry in rawPermissions.entries) {
        final category = agentPermissionCategoryFromJson(entry.key?.toString());
        if (category == null) continue;
        final mode = AgentPermissionMode.tryFromJson(entry.value);
        if (mode != null) modes[category] = mode;
      }
    }
    return AgentChatSettingsOverride(
      autonomy: json.containsKey('autonomy')
          ? AgentAutonomyMode.tryFromJson(json['autonomy'])
          : _overrideAutonomyFromLegacyModes(modes),
      sshTrustedTargetIds: _trustedSshTargetIds(json['sshTrustedTargetIds']),
      privateChat: _nullableBoolFromJson(json['privateChat']),
      sshActiveTargetId:
          json['sshActiveTargetId'] is String &&
              (json['sshActiveTargetId'] as String).trim().isNotEmpty
          ? json['sshActiveTargetId'] as String
          : null,
      legacyPersona:
          json['persona'] is String &&
              (json['persona'] as String).trim().isNotEmpty
          ? json['persona'] as String
          : null,
    );
  }

  static AgentChatSettingsOverride decode(String? raw) {
    if (raw == null || raw.isEmpty) return empty;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return AgentChatSettingsOverride.fromJson(decoded);
      }
      if (decoded is Map) {
        return AgentChatSettingsOverride.fromJson(
          decoded.map((key, value) => MapEntry(key.toString(), value)),
        );
      }
      throw const FormatException('Expected chat settings object');
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentChatSettingsOverrideDecodeDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      return empty;
    }
  }
}

bool? _nullableBoolFromJson(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  final raw = value?.toString().trim().toLowerCase();
  if (raw == 'true' || raw == '1' || raw == 'yes') return true;
  if (raw == 'false' || raw == '0' || raw == 'no') return false;
  return null;
}
