// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/models/data/providers/model_capability_overrides_provider.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_capability_overrides_section.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_row.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_settings_sheet.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  for (final desktop in [false, true]) {
    for (final outcome in ['loaded', 'failed', 'retired']) {
      testWidgets('capability readiness $outcome (desktop=$desktop)', (
        tester,
      ) async {
        PlatformUI.debugIsDesktopOverride = desktop;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        tester.view.physicalSize = const Size(1600, 4000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        const model = testModelGpt4o;
        await initTestPreferences(
          values: {
            'model_capability_user_overrides_v1': jsonEncode({
              model.uniqueKey: {'vision': false, 'audio': true},
            }),
          },
        );
        final prefs = await SharedPreferences.getInstance();
        Completer<SharedPreferences>? pending;
        final fixture = createTestOverrides(models: [model]);
        addTearDown(fixture.db.close);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...fixture.overrides,
              localDataSharedPreferencesProvider.overrideWith(
                (ref, identity) => pending?.future ?? Future.value(prefs),
              ),
            ],
            child: const ModelSelectionScreen(),
          ),
        );
        await tester.pumpAndSettle();
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(ModelSelectionScreen)),
        );
        expect(scope.read(modelSettingsProvider.notifier).isResolved, isTrue);

        // Reproduce independent store readiness while model settings stay ready.
        pending = Completer<SharedPreferences>();
        scope.invalidate(
          localDataSharedPreferencesProvider(const LocalDataIdentity.guest()),
        );
        scope.invalidate(modelCapabilityOverridesProvider);
        await tester.pump();
        expect(
          scope.read(modelCapabilityOverridesProvider.notifier).isResolved,
          isFalse,
        );
        tester
            .widget<ModelRow>(find.byType(ModelRow).first)
            .onOpenSettings!
            .call();
        await tester.pumpAndSettle();

        if (outcome == 'failed') {
          final logs = SilentErrorLogCapture()..install();
          addTearDown(logs.clear);
          pending.completeError(StateError('private-canary'));
          await tester.pumpAndSettle();
          expect(find.byType(ModelSettingsSheet), findsNothing);
          expect(
            logs.lines,
            contains(
              allOf(
                contains('event=model.capability_overrides_load.degraded'),
                contains('errorRuntimeType=StateError'),
              ),
            ),
          );
          expect(logs.lines.join(), isNot(contains('private-canary')));
          return;
        }
        if (outcome == 'retired') {
          scope
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated('next-owner'));
          scope.read(modelSettingsProvider);
          pending.complete(prefs);
          await tester.pumpAndSettle();
          expect(find.byType(ModelSettingsSheet), findsNothing);
          return;
        }
        pending.complete(prefs);
        await tester.pumpAndSettle();
        expect(find.byType(ModelSettingsSheet), findsOneWidget);
        // An unrelated save preserves both overrides; an explicit Auto still clears.
        final save = find.byWidgetPredicate(
          (w) =>
              w is Interactive &&
              w.semanticLabel == AppLocalizationsEn().saveSettings,
        );
        await tester.ensureVisible(save);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(
          scope.read(modelCapabilityOverridesProvider).userFor(model.uniqueKey),
          {ModelCapability.vision: false, ModelCapability.audio: true},
        );

        expect(
          jsonDecode(
            prefs.getString('model_capability_user_overrides_v1')!,
          )[model.uniqueKey],
          {'vision': false, 'audio': true},
        );
        tester
            .widget<ModelRow>(find.byType(ModelRow).first)
            .onOpenSettings!
            .call();
        await tester.pumpAndSettle();
        tester
            .widget<ModelCapabilityOverridesSection>(
              find.byType(ModelCapabilityOverridesSection),
            )
            .onChanged(ModelCapability.vision, null);
        await tester.pump();
        await tester.ensureVisible(save);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(
          scope.read(modelCapabilityOverridesProvider).userFor(model.uniqueKey),
          {ModelCapability.audio: true},
        );
        expect(
          jsonDecode(
            prefs.getString('model_capability_user_overrides_v1')!,
          )[model.uniqueKey],
          {'audio': true},
        );
      });
    }
  }
}
