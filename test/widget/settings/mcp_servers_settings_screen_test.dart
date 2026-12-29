// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/features/settings/presentation/screens/mcp_servers_settings_screen.dart';
import 'package:unboundchat/services/mcp/mcp_http_client.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/widgets/capability_tag.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

final class _Secure extends SecureStorageService {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

Future<McpServerRepository> _repository() async {
  await initTestPreferences();
  final prefs = await SharedPreferences.getInstance();
  final repo = McpServerRepository(
    Future.value(prefs),
    _Secure(),
    const LocalDataIdentity.guest(),
  );
  await repo.addServer(
    name: 'Home Assistant',
    url: Uri.parse('https://home.example/mcp'),
    initialTools: [
      const McpTool(
        name: 'read',
        description: '',
        inputSchema: {},
        readOnlyHint: true,
        destructiveHint: false,
      ),
    ],
  );
  return repo;
}

void main() {
  setUpAll(loadDesignGoldenFonts);

  testWidgets('shows saved server, switch, add form and delete', (
    tester,
  ) async {
    final repo = await _repository();
    await tester.pumpWidget(
      createTestApp(
        overrides: [mcpServerRepositoryProvider.overrideWithValue(repo)],
        child: const McpServersSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Home Assistant'), findsOneWidget);
    expect(find.textContaining('TOOLS: 1'), findsOneWidget);
    final tagSemantics = find.descendant(
      of: find.byType(CapabilityTag),
      matching: find.byType(Semantics),
    );
    expect(tester.widget<Semantics>(tagSemantics).properties.label, 'Tools: 1');
    expect(find.byType(Switch), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect((await repo.listServers()).single.enabled, isFalse);
    await tester.tap(find.text('Add MCP server'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNWidgets(3));
    expect(
      tester.widget<TextField>(find.byType(TextField).last).obscureText,
      isTrue,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Home Assistant'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(await repo.listServers(), isEmpty);
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} MCP servers golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        final repo = await _repository();
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [mcpServerRepositoryProvider.overrideWithValue(repo)],
          home: const McpServersSettingsScreen(),
        );
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(McpServersSettingsScreen),
          matchesGoldenFile(
            'goldens/mcp_servers_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
