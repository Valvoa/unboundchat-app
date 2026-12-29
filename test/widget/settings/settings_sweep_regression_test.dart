// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/store_config.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/features/settings/presentation/widgets/system_prompt_editor_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/update_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/update_info.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';

UpdateState _offer({bool forced = false}) => UpdateState(
  lastResult: UpdateCheckResult.available(
    updateInfo: UpdateInfo.fromLegacyAndroidJson({
      'version': '1.5.180',
      'build_number': 565,
      'download_url': 'https://unboundchat.net/download',
    }),
    currentVersion: '1.5.179',
    currentBuildNumber: 560,
    isForced: forced,
  ),
);

class _Notifier extends UpdateNotifier {
  _Notifier(this.forced);
  final bool forced;
  @override
  UpdateState build() {
    super.build();
    return _offer(forced: forced);
  }
}

class _Service extends AppUpdateService {
  final launch = Completer<void>();
  @override
  Future<void> openDirectDownloadPage() => launch.future;
  @override
  Future<void> openStorePage() => launch.future;
  @override
  Future<void> openPlayStore() => launch.future;
}

void main() {
  setUp(initTestPreferences);

  for (final forced in [false, true]) {
    testWidgets('system Back respects forced=$forced; programmatic pop works', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            updateNotifierProvider.overrideWith(() => _Notifier(forced)),
          ],
          child: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () => showUpdateDialog(context, ref),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), forced ? findsOneWidget : findsNothing);
      if (forced) {
        Navigator.of(tester.element(find.byType(AppDialog))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(AppDialog), findsNothing);
      }
    });
  }

  for (final succeeds in [false, true]) {
    testWidgets(
      'external update launch waits and closes only on success=$succeeds',
      (tester) async {
        final service = _Service();
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              appUpdateServiceProvider.overrideWithValue(service),
              updateNotifierProvider.overrideWith(() => _Notifier(false)),
            ],
            child: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => showUpdateDialog(context, ref),
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Open Store'));
        await tester.pumpAndSettle();
        expect(find.byType(AppDialog), findsOneWidget);
        if (succeeds) {
          service.launch.complete();
        } else {
          service.launch.completeError(StateError('launch_failed'));
        }
        await tester.pumpAndSettle();
        expect(
          find.byType(AppDialog),
          succeeds ? findsNothing : findsOneWidget,
        );
        if (!succeeds) {
          expect(find.byType(AppCallout), findsOneWidget);
          expect(
            logs.lines.join('\n'),
            contains('event=settings.update_store_open.failed'),
          );
          expect(
            logs.lines.join('\n'),
            contains('event=settings.update_dialog.failed'),
          );
        }
      },
      skip: !StoreConfig.isStoreVersion,
    );
  }

  for (final destination in ['direct', 'microsoft', 'play']) {
    for (final succeeds in [false, true]) {
      test('typed $destination launch result success=$succeeds', () async {
        final service = _Service();
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final container = ProviderContainer(
          overrides: [appUpdateServiceProvider.overrideWithValue(service)],
        );
        addTearDown(container.dispose);
        final notifier = container.read(updateNotifierProvider.notifier);
        final result = switch (destination) {
          'direct' => notifier.openDirectDownloadPage(),
          'microsoft' => notifier.openStorePage(),
          _ => notifier.openPlayStore(),
        };
        if (succeeds) {
          service.launch.complete();
        } else {
          service.launch.completeError(StateError('launch_failed'));
        }
        await expectLater(
          result,
          completion(
            predicate<Object?>(
              (value) =>
                  value.toString() ==
                  (succeeds
                      ? 'UpdatePageLaunchResult.opened'
                      : 'UpdatePageLaunchResult.failed'),
            ),
          ),
        );
        expect(
          container.read(updateNotifierProvider).error,
          succeeds ? isNull : isNotNull,
        );
        if (!succeeds) {
          expect(
            logs.lines.join('\n'),
            contains('event=settings.update_store_open.failed'),
          );
        }
      });
    }
  }

  test(
    'direct launcher refusal is a typed failure with diagnostic evidence',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final container = ProviderContainer(
        overrides: [
          appUpdateServiceProvider.overrideWithValue(
            AppUpdateService(directDownloadLauncher: (_) async => false),
          ),
        ],
      );
      addTearDown(container.dispose);
      final result = container
          .read(updateNotifierProvider.notifier)
          .openDirectDownloadPage();
      await expectLater(
        result,
        completion(
          predicate<Object?>(
            (value) => value.toString() == 'UpdatePageLaunchResult.failed',
          ),
        ),
      );
      expect(container.read(updateNotifierProvider).error, isNotNull);
      expect(
        logs.lines.join('\n'),
        contains('event=settings.update_store_open.failed'),
      );
    },
  );

  test('every locale identifies every prompt icon distinctly', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      final labels = systemPromptPickerIconNames()
          .map((name) => l10n.conversationIconName(name.replaceAll('-', '_')))
          .toList();
      expect(labels, everyElement(isNot(l10n.icon)), reason: '$locale');
      expect(labels.toSet().length, labels.length, reason: '$locale');
    }
  });

  testWidgets(
    'prompt choices have localized selected semantics and keyboard activation',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Builder(
              builder: (context) => TextButton(
                onPressed: () => showSystemPromptEditor(context),
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Icon'));
        await tester.pumpAndSettle();
        final l10n = AppLocalizations.of(
          tester.element(find.byTooltip('Icon')),
        )!;
        for (final name in systemPromptPickerIconNames()) {
          expect(
            find.bySemanticsLabel(
              l10n.conversationIconName(name.replaceAll('-', '_')),
            ),
            findsOneWidget,
          );
        }
        expect(
          tester.getSemantics(find.bySemanticsLabel('Robot')),
          matchesSemantics(
            label: 'Robot',
            isButton: true,
            isSelected: true,
            hasSelectedState: true,
            isFocusable: true,
            hasTapAction: true,
            hasFocusAction: true,
          ),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(
          tester.getSemantics(find.bySemanticsLabel('Robot')),
          matchesSemantics(
            label: 'Robot',
            isButton: true,
            isSelected: true,
            hasSelectedState: true,
            isFocusable: true,
            isFocused: true,
            hasTapAction: true,
            hasFocusAction: true,
          ),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel('Robot'), findsNothing);
      } finally {
        semantics.dispose();
      }
    },
  );
}
