// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/settings/presentation/widgets/diagnostic_log_export_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

class _Logger implements AppLogger {
  final modes = <LogExportMode>[];
  final anchors = <Rect?>[];
  final events = <LogEvent>[];
  final fields = <Map<String, LogValue>>[];
  bool fail = false;
  bool saved = true;
  @override
  Future<bool> exportLogsWithOutcome({
    LogExportMode mode = LogExportMode.fullDiagnostic,
    Rect? sharePositionOrigin,
  }) async {
    await exportLogs(mode: mode, sharePositionOrigin: sharePositionOrigin);
    return saved;
  }

  @override
  Future<void> exportLogs({
    LogExportMode mode = LogExportMode.fullDiagnostic,
    Rect? sharePositionOrigin,
  }) async {
    modes.add(mode);
    anchors.add(sharePositionOrigin);
    if (fail) throw StateError('synthetic export failure');
  }

  @override
  void event(
    LogEvent event, {
    Map<String, LogValue> fields = const {},
    Object? error,
    ({LogValue type, String code, String bucket})? errorMetadata,
    StackTrace? stackTrace,
    bool releaseVisible = false,
    bool localErrorDetail = false,
    bool localOnly = false,
  }) {
    events.add(event);
    this.fields.add(fields);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final mode in LogExportMode.values) {
    for (final fail in [false, true]) {
      testWidgets(
        '$mode export runs before the database and router; fail=$fail',
        (tester) async {
          final logger = _Logger()..fail = fail;
          late AppLocalizations l10n;
          final container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWith(
                (_) => throw StateError('Unexpected database open'),
              ),
            ],
          );
          addTearDown(container.dispose);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: AppTheme.light,
                locale: const Locale('en'),
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: Builder(
                  builder: (context) {
                    l10n = AppLocalizations.of(context)!;
                    return Scaffold(
                      body: TextButton(
                        onPressed: () =>
                            showDiagnosticLogExport(context, logger: logger),
                        child: const Text('export fixture'),
                      ),
                    );
                  },
                ),
              ),
            ),
          );
          await tester.tap(find.text('export fixture'));
          await tester.pumpAndSettle();
          await tester.tap(
            find.text(
              mode == LogExportMode.fullDiagnostic
                  ? l10n.exportLogsFullDiagnostic
                  : l10n.exportLogsMetadataOnly,
            ),
          );
          await tester.pumpAndSettle();
          expect(container.exists(databaseProvider), isFalse);
          expect(logger.modes, [mode]);
          expect(logger.anchors.single, isNotNull);
          expect(logger.anchors.single!.isEmpty, isFalse);
          expect(logger.anchors.single!.isFinite, isTrue);
          expect(logger.events, [
            LogEvents.settingsDiagnosticLogsExportStarted,
            fail
                ? LogEvents.settingsDiagnosticLogsExportFailed
                : LogEvents.settingsDiagnosticLogsExportOk,
          ]);
          if (fail) {
            expect(
              find.text(l10n.failedToExportLogs(l10n.unknownError)),
              findsOneWidget,
            );
            expect(
              logger.fields.last['errorCode']?.encoded,
              'diagnostic_log_export_failed',
            );
            expect(
              logger.fields.last['errorRuntimeType']?.encoded,
              'StateError',
            );
          }
        },
      );
    }
  }
  for (final desktop in [false, true]) {
    for (final outcome in ['saved', 'cancelled', 'failed']) {
      testWidgets('startup export desktop=$desktop outcome=$outcome', (
        tester,
      ) async {
        PlatformUI.debugIsDesktopOverride = desktop;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        final logger = _Logger()
          ..fail = outcome == 'failed'
          ..saved = outcome != 'cancelled';
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWith(
              (_) => throw StateError('Database must remain closed'),
            ),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () => showDiagnosticLogExport(
                      context,
                      logger: logger,
                      source: 'startup_screen',
                    ),
                    child: const Text('export fixture'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('export fixture'));
        await tester.pumpAndSettle();
        final l = AppLocalizations.of(
          tester.element(find.byType(AlertDialog)),
        )!;
        await tester.tap(find.text(l.exportLogsMetadataOnly));
        await tester.pumpAndSettle();
        expect(container.exists(databaseProvider), isFalse);
        expect(logger.events, [
          LogEvents.settingsDiagnosticLogsExportStarted,
          outcome == 'failed'
              ? LogEvents.settingsDiagnosticLogsExportFailed
              : outcome == 'cancelled'
              ? LogEvents.settingsDiagnosticLogsExportCancelled
              : LogEvents.settingsDiagnosticLogsExportOk,
        ]);
        for (final fields in logger.fields) {
          expect(fields['source']?.encoded, 'startup_screen');
        }
        expect(
          find.text(l.startupLogReady),
          desktop && outcome == 'saved' ? findsOneWidget : findsNothing,
        );
        if (outcome == 'failed') {
          expect(
            logger.fields.last['errorCode']?.encoded,
            'diagnostic_log_export_failed',
          );
          expect(logger.fields.last['errorRuntimeType']?.encoded, 'StateError');
          expect(
            find.text(l.failedToExportLogs(l.unknownError)),
            findsOneWidget,
          );
        }
      });
    }
  }
}
