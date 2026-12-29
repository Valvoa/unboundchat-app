// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/features/settings/presentation/screens/mcp_servers_settings_screen.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/mock_secure_storage_service.dart';

void main() {
  testWidgets('failed MCP list logs before showing the error label', (
    tester,
  ) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final prefs = Completer<SharedPreferences>();
    final repo = McpServerRepository(
      prefs.future,
      MockSecureStorageService(),
      const LocalDataIdentity.guest(),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [mcpServerRepositoryProvider.overrideWithValue(repo)],
        child: const McpServersSettingsScreen(),
      ),
    );
    prefs.completeError(StateError('private-canary'));
    await tester.pumpAndSettle();
    logs.expectFailure(
      event: 'ui.render_section.degraded',
      source: 'mcp_servers_load',
      type: 'StateError',
    );
    expect(
      find.text(
        AppLocalizations.of(
          tester.element(find.byType(McpServersSettingsScreen)),
        )!.couldNotLoadThisSection,
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
