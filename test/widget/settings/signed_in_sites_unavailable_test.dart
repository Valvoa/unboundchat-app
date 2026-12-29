// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/agent/data/providers/agent_browser_controls_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_signed_in_sites_card.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

import '../../helpers/service_failure_logs.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets(
    'pending profile erase displays unavailable, never no sites or stale sites',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final initial = Completer<List<String>>();
      final result = Completer<List<String>>();
      var read = 0;
      final l10n = AppLocalizationsEn();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            agentBrowserSignedInSitesProvider.overrideWith(
              (ref) => read++ == 0 ? initial.future : result.future,
            ),
          ],
          child: const Scaffold(body: RuntimeSignedInSitesCard()),
        ),
      );
      initial.complete(['a.example']);
      await tester.pumpAndSettle();
      expect(find.text('a.example'), findsOneWidget);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(RuntimeSignedInSitesCard)),
      );
      container.invalidate(agentBrowserSignedInSitesProvider);
      await tester.pump();
      expect(find.text('a.example'), findsNothing);
      expect(find.text(l10n.agentBrowserSitesEmpty), findsNothing);
      result.completeError(
        const BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: 'browser_engine_unavailable',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(l10n.agentBrowserSitesLoadFailed), findsOneWidget);
      expect(find.text(l10n.agentBrowserSitesEmpty), findsNothing);
      expect(find.byKey(RuntimeSignedInSitesCard.forgetAllKey), findsNothing);
      expect(
        logs.any((line) => line.contains('event=ui.render_section.degraded')),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
