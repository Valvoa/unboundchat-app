// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

void main() {
  test('autonomy names round-trip and malformed values fail safely', () {
    for (final mode in AgentAutonomyMode.values) {
      expect(AgentAutonomyMode.tryFromJson(mode.jsonName), mode);
      final restored = AgentPermissionState.fromRunMetadata({
        agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
          mode,
        ).toJson(),
      });
      expect(restored.autonomy, mode);
    }
    expect(AgentAutonomyMode.tryFromJson(42), isNull);
    final unknown = AgentPermissionState.fromRunMetadata({
      agentPermissionsMetadataKey: {
        ...agentPermissionStateForAutonomy(
          AgentAutonomyMode.fullyAutonomous,
        ).toJson(),
        'autonomy': 'unknown',
      },
    });
    expect(unknown.autonomy, AgentAutonomyMode.askEveryTime);
    expect(
      unknown.decisionFor(AgentPermissionCategory.workspaceContentRead),
      AgentPermissionDecision.allow,
    );
    expect(
      unknown.decisionFor(AgentPermissionCategory.webSearch),
      AgentPermissionDecision.needsConfirmation,
    );
    expect(
      AgentChatSettings.fromJson({'autonomy': 'unknown'}).autonomy,
      AgentAutonomyMode.semiAutonomous,
    );
    expect(
      AgentChatSettingsOverride.fromJson({'autonomy': 'unknown'}).autonomy,
      isNull,
    );
  });

  test('seed table is exact and memory reads always run', () {
    const askGrants = {
      AgentPermissionCategory.workspaceMetadataList,
      AgentPermissionCategory.workspaceContentRead,
      AgentPermissionCategory.projectVaultRead,
      AgentPermissionCategory.historyRead,
      AgentPermissionCategory.memoryRead,
    };
    for (final mode in AgentAutonomyMode.values) {
      final seed = agentPermissionStateForAutonomy(mode);
      final expected = mode == AgentAutonomyMode.askEveryTime
          ? askGrants
          : AgentPermissionCategory.values.toSet();
      expect(seed.grants, expected);
      expect(
        seed.askFirst,
        AgentPermissionCategory.values.toSet().difference(expected),
      );
    }
  });

  test('old run metadata keeps its category decision', () {
    final old = AgentPermissionState.fromRunMetadata({
      agentPermissionsMetadataKey: {
        'version': 3,
        'grants': ['workspace_content_read'],
        'denials': [],
        'askFirst': ['web_search'],
        'scopedGrants': [],
        'scopedDenials': [],
        'pending': [],
      },
    });
    expect(old.autonomy, isNull);
    expect(old.toJson()['version'], 3);
    expect(
      old.decisionFor(AgentPermissionCategory.webSearch),
      AgentPermissionDecision.needsConfirmation,
    );
    expect(
      old.decisionFor(AgentPermissionCategory.browserSubmit),
      AgentPermissionDecision.needsConfirmation,
    );
  });

  test('legacy settings collapse to least permissive matching mode', () {
    final allAutomatic = {
      for (final category in AgentPermissionCategory.values)
        category.jsonName: 'automatic',
    };
    expect(
      AgentChatSettings.fromJson({'permissions': allAutomatic}).autonomy,
      AgentAutonomyMode.semiAutonomous,
    );
    expect(
      AgentChatSettings.fromJson({
        'permissions': {...allAutomatic, 'web_search': 'ask_first'},
      }).autonomy,
      AgentAutonomyMode.askEveryTime,
    );
    expect(
      AgentChatSettingsOverride.fromJson({
        'permissions': {'web_search': 'ask_first'},
      }).autonomy,
      AgentAutonomyMode.askEveryTime,
    );
    expect(
      AgentChatSettingsOverride.fromJson({
        'permissions': {'web_search': 'automatic'},
      }).autonomy,
      isNull,
    );
    expect(
      AgentChatSettingsOverride.fromJson({
        'permissions': {'browser_submit': 'ask_first'},
      }).autonomy,
      isNull,
    );
    expect(
      AgentChatSettingsOverride.fromJson({
        'permissions': {'browser_submit': 'automatic'},
      }).autonomy,
      AgentAutonomyMode.semiAutonomous,
    );
    final defaults = AgentChatSettings(
      autonomy: AgentAutonomyMode.fullyAutonomous,
    );
    final inherited = AgentChatSettingsOverride.empty.resolve(defaults);
    expect(inherited.autonomy, AgentAutonomyMode.fullyAutonomous);
    final overridden = AgentChatSettingsOverride(
      autonomy: AgentAutonomyMode.askEveryTime,
    ).resolve(defaults);
    expect(overridden.autonomy, AgentAutonomyMode.askEveryTime);
  });
}
