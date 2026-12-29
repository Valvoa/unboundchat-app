// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  test('visuals round-trip and old or unknown values default to normal', () {
    for (final level in VisualsLevel.values) {
      final settings = AgentChatSettings.defaults().copyWith(
        visualsLevel: level,
      );
      final restored = AgentChatSettings.fromJson(
        jsonDecode(jsonEncode(settings.toJson())) as Map<String, dynamic>,
      );
      expect(restored, settings);
      expect(restored.hashCode, settings.hashCode);
      expect(restored.visualsLevel, level);
      expect(
        AgentChatSettingsOverride.empty.resolve(settings).visualsLevel,
        level,
      );
    }
    for (final json in <Map<String, dynamic>>[
      {},
      {'visualsLevel': null},
      {'visualsLevel': 'future'},
      {'visualsLevel': 3},
    ]) {
      expect(
        AgentChatSettings.fromJson(json).visualsLevel,
        VisualsLevel.normal,
      );
    }
    expect(
      AgentChatSettings(visualsLevel: VisualsLevel.off).isDefault,
      isFalse,
    );
  });

  test('SSH chat trust survives override storage and run metadata', () {
    final stored = AgentChatSettingsOverride(
      sshTrustedTargetIds: const {'target-1'},
    ).toJson();
    final restored = AgentChatSettingsOverride.fromJson(stored);
    expect(restored.sshTrustedTargetIds, {'target-1'});
    final settings = restored.resolve(AgentChatSettings.defaults());
    expect(settings.sshTrustedTargetIds, {'target-1'});
    expect(
      (settings.toSafeMetadata()[agentChatSettingsMetadataKey]
          as Map)['sshTrustedTargetIds'],
      ['target-1'],
    );
    expect(
      AgentChatSettingsOverride.fromJson({
        'sshTrustedTargetIds': [42],
      }).sshTrustedTargetIds,
      isEmpty,
    );
  });

  test('browser sign-in defaults on and persists both flag values', () {
    expect(AgentChatSettings.defaults().agentBrowserPersistentSignIn, isTrue);
    final disabled = AgentChatSettings.defaults().copyWith(
      agentBrowserPersistentSignIn: false,
    );
    expect(
      AgentChatSettings.fromJson(
        disabled.toJson(),
      ).agentBrowserPersistentSignIn,
      isFalse,
    );
    expect(
      AgentChatSettings.fromJson(
        AgentChatSettings.defaults().toJson(),
      ).agentBrowserPersistentSignIn,
      isTrue,
    );
  });

  test('legacy settings omit retired fields on the next save', () {
    final restored = AgentChatSettings.fromJson({
      'version': 1,
      'effort': 'deep',
      'chatSkillMemoryEnabled': true,
      'memoryHydrationEnabled': true,
      'persona': 'Old voice',
      'autonomy': 'semi_autonomous',
    });
    final json = restored.toJson();
    expect(json, isNot(contains('effort')));
    expect(json, isNot(contains('chatSkillMemoryEnabled')));
    expect(json, isNot(contains('memoryHydrationEnabled')));
    expect(json, isNot(contains('persona')));
    expect(restored.autonomy, AgentAutonomyMode.semiAutonomous);
  });

  test('privacy, autonomy and SSH target survive per-chat storage', () {
    final override = AgentChatSettingsOverride(
      autonomy: AgentAutonomyMode.askEveryTime,
      privateChat: true,
      sshActiveTargetId: 'pc-1',
      sshTrustedTargetIds: const {'pc-1'},
    );
    final restored = AgentChatSettingsOverride.decode(
      jsonEncode(override.toJson()),
    );
    expect(restored.privateChat, isTrue);
    expect(restored.sshActiveTargetId, 'pc-1');
    expect(restored.sshTrustedTargetIds, {'pc-1'});
    expect(
      restored.resolve(AgentChatSettings.defaults()).autonomy,
      AgentAutonomyMode.askEveryTime,
    );
    expect(restored.copyWith(clearPrivateChat: true).privateChat, isNull);
  });

  test('a per-chat legacy persona survives edits to other overrides', () {
    final stored = AgentChatSettingsOverride.decode(
      jsonEncode({'version': 1, 'persona': 'Talk like a pirate.'}),
    );
    expect(stored.legacyPersona, 'Talk like a pirate.');
    // Writers store null for an empty override; the old voice must keep the
    // column alive until something migrates it.
    expect(stored.isEmpty, isFalse);
    expect(stored.overrideCount, 0);

    final edited = stored
        .copyWith(privateChat: true)
        .copyWith(clearPrivateChat: true, clearAutonomy: true);
    expect(edited.isEmpty, isFalse);
    expect(edited.toJson()['persona'], 'Talk like a pirate.');
    expect(
      AgentChatSettingsOverride.fromJson({'persona': '  '}).legacyPersona,
      isNull,
    );
  });

  // Ported from "legacy JSON without skill keys loads them as false": the
  // skill toggles are gone, but a pre-autonomy blob must still load as the
  // conservative mode.
  test('legacy JSON without autonomy or permissions loads conservatively', () {
    final restored = AgentChatSettings.fromJson({
      'version': 1,
      'effort': 'deep',
    });
    expect(restored.autonomy, AgentAutonomyMode.askEveryTime);
  });

  // Ported from "legacy chatSkillWebSearchEnabled key is tolerated and
  // ignored".
  test('a retired chatSkillWebSearchEnabled key is tolerated and dropped', () {
    final restored = AgentChatSettings.fromJson({
      'version': 1,
      'autonomy': 'semi_autonomous',
      'chatSkillWebSearchEnabled': true,
    });
    expect(restored.autonomy, AgentAutonomyMode.semiAutonomous);
    expect(restored.toJson().containsKey('chatSkillWebSearchEnabled'), false);
  });

  // Ported from "toSafeMetadata reports the skill booleans": run metadata
  // summarises permissions as counts and never embeds the permission map.
  test('toSafeMetadata omits the permission map', () {
    final metadata =
        AgentChatSettings(
              autonomy: AgentAutonomyMode.askEveryTime,
            ).toSafeMetadata()[agentChatSettingsMetadataKey]
            as Map<String, dynamic>;
    expect(metadata.containsKey('permissions'), isFalse);
    expect(metadata['autonomy'], AgentAutonomyMode.askEveryTime.jsonName);
    expect(
      (metadata['permissionModeAutomaticCount'] as int) +
          (metadata['permissionModeAskFirstCount'] as int),
      AgentPermissionCategory.values.length,
    );
  });

  group('AgentChatSettingsOverride', () {
    // Ported from "resolve falls back per field to defaults".
    test('resolve falls back per field to defaults', () {
      final defaults = AgentChatSettings(
        autonomy: AgentAutonomyMode.askEveryTime,
        memoryWriteEnabled: false,
      );
      final resolved = AgentChatSettingsOverride(
        privateChat: true,
      ).resolve(defaults);
      expect(resolved.autonomy, AgentAutonomyMode.askEveryTime);
      expect(resolved.memoryWriteEnabled, isFalse);

      final overridden = AgentChatSettingsOverride(
        autonomy: AgentAutonomyMode.semiAutonomous,
      ).resolve(defaults);
      expect(overridden.autonomy, AgentAutonomyMode.semiAutonomous);
      expect(overridden.memoryWriteEnabled, isFalse);
    });

    // Ported from "isEmpty and overrideCount include skill overrides".
    test('isEmpty and overrideCount include every live override', () {
      expect(AgentChatSettingsOverride.empty.isEmpty, isTrue);
      expect(AgentChatSettingsOverride.empty.overrideCount, 0);
      final override = AgentChatSettingsOverride(
        autonomy: AgentAutonomyMode.askEveryTime,
        sshTrustedTargetIds: const {'pc-1'},
        privateChat: false,
        sshActiveTargetId: 'pc-1',
      );
      expect(override.isEmpty, isFalse);
      expect(override.overrideCount, 4);
    });

    // Ported from "toJson emits only present skill keys and fromJson
    // round-trips".
    test('toJson emits only present keys and fromJson round-trips', () {
      final override = AgentChatSettingsOverride(
        permissionModes: {
          AgentPermissionCategory.webSearch: AgentPermissionMode.askFirst,
        },
      );
      final json = override.toJson();
      expect(json.containsKey('autonomy'), isTrue);
      expect(json.containsKey('privateChat'), isFalse);
      expect(json.containsKey('sshActiveTargetId'), isFalse);

      final restored = AgentChatSettingsOverride.fromJson(json);
      expect(restored.privateChat, isNull);
      expect(
        restored.modeFor(AgentPermissionCategory.webSearch),
        AgentPermissionMode.askFirst,
      );
    });

    // Ported from "copyWith clear flags null out skill overrides".
    test('copyWith clear flags null out overrides', () {
      final override = AgentChatSettingsOverride(
        autonomy: AgentAutonomyMode.askEveryTime,
        privateChat: true,
        sshActiveTargetId: 'pc-1',
      );
      final cleared = override.copyWith(
        clearAutonomy: true,
        clearSshActiveTargetId: true,
        privateChat: false,
      );
      expect(cleared.autonomy, isNull);
      expect(cleared.sshActiveTargetId, isNull);
      expect(cleared.privateChat, isFalse);
    });

    // Ported from "decode handles null, blank, malformed, and valid input".
    test('decode handles null, blank, malformed, and valid input', () {
      expect(AgentChatSettingsOverride.decode(null).isEmpty, isTrue);
      expect(AgentChatSettingsOverride.decode('').isEmpty, isTrue);
      expect(AgentChatSettingsOverride.decode('{broken').isEmpty, isTrue);
      expect(AgentChatSettingsOverride.decode('[1, 2]').isEmpty, isTrue);

      final decoded = AgentChatSettingsOverride.decode(
        jsonEncode({'version': 1, 'privateChat': true}),
      );
      expect(decoded.privateChat, isTrue);
      expect(decoded.autonomy, isNull);
    });

    // Ported from "decode ignores a legacy chatSkillWebSearchEnabled key".
    test('decode ignores a legacy chatSkillWebSearchEnabled key', () {
      final decoded = AgentChatSettingsOverride.decode(
        jsonEncode({'version': 1, 'chatSkillWebSearchEnabled': true}),
      );
      expect(decoded.isEmpty, isTrue);
    });

    // Ported from "malformed decode logs degradation and returns empty
    // settings".
    test('malformed decode logs degradation and returns empty settings', () {
      final emittedLines = <String>[];
      AppLogger.instance.installSessionSink(emittedLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final decoded = AgentChatSettingsOverride.decode('{malformed');

      expect(decoded.isEmpty, isTrue);
      expect(
        emittedLines.where(
          (line) => line.contains(
            LogEvents.agentChatSettingsOverrideDecodeDegraded.id,
          ),
        ),
        hasLength(1),
      );
    });
  });
}
