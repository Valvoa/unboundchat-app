// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/theme_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/startup_storage_unavailable_app.dart';

void main() {
  for (final mode in AppThemeMode.values) {
    testWidgets(
      'keyring failure remains readable in ${mode.name} at large text',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'theme_mode': mode.index,
          'app_locale': 'en',
        });
        tester.view.physicalSize = const Size(360, 480);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final semantics = tester.ensureSemantics();
        try {
          var closed = false;
          await tester.pumpWidget(
            ProviderScope(
              child: StartupStorageUnavailableApp(onClose: () => closed = true),
            ),
          );
          await tester.pumpAndSettle();
          final context = tester.element(find.byType(Scaffold));
          final l10n = AppLocalizations.of(context)!;
          expect(
            find.text(l10n.startupStorageUnavailableTitle),
            findsOneWidget,
          );
          expect(find.text(l10n.startupStorageUnavailableBody), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.ensureVisible(find.byType(FilledButton));
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pump();
          expect(closed, isTrue);
          expect(tester.takeException(), isNull);
        } finally {
          semantics.dispose();
        }
      },
    );
  }
}
