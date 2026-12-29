// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/log_settings_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_cleanup_service.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';
import 'package:unboundchat/services/logging/performance_settings_provider.dart';

import '../../helpers/test_app.dart';

const _marker = 'PRIVATE_LOG_OPERATION_MARKER';

final class _ThrowingAppLogger implements AppLogger {
  final events = <LogEvent>[];
  String? content;

  @override
  Future<String> describeLogSources() =>
      Future.error(StateError('$_marker-load'));

  @override
  Future<String> getLogContent({int? tailChars}) => content == null
      ? Future.error(StateError('$_marker-load'))
      : Future.value(content);

  @override
  Future<void> exportLogs({
    LogExportMode mode = LogExportMode.fullDiagnostic,
    Rect? sharePositionOrigin,
  }) => Future.error(StateError('$_marker-export'));

  @override
  Future<void> clearLogs() => Future.error(StateError('$_marker-clear'));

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
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _DisabledPerformanceSettingsNotifier
    extends PerformanceSettingsNotifier {
  @override
  PerformanceSettings build() => const PerformanceSettings(
    enabled: false,
    logSummaries: false,
    logSevereJankImmediately: false,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late _ThrowingAppLogger logger;
  late AppLogger cleanupLogger;

  setUp(() async {
    await initTestPreferences();
    TestWidgetsFlutterBinding
        .instance
        .platformDispatcher
        .views
        .first
        .physicalSize = const Size(
      800,
      1200,
    );
    TestWidgetsFlutterBinding
            .instance
            .platformDispatcher
            .views
            .first
            .devicePixelRatio =
        1;
    tempRoot = Directory.systemTemp.createTempSync(
      'log_settings_raw_exception_',
    );
    logger = _ThrowingAppLogger();
    cleanupLogger = AppLogger.forTesting(
      logFile: File('${tempRoot.path}/cleanup.log')
        ..writeAsStringSync('diagnostic'),
    );
  });

  tearDown(() {
    TestWidgetsFlutterBinding.instance.platformDispatcher.views.first
        .resetPhysicalSize();
    TestWidgetsFlutterBinding.instance.platformDispatcher.views.first
        .resetDevicePixelRatio();
    tempRoot.deleteSync(recursive: true);
  });

  Future<AppLocalizations> pumpScreen(WidgetTester tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          appLoggerProvider.overrideWithValue(logger),
          logCleanupServiceProvider.overrideWithValue(
            LogCleanupService(logger: cleanupLogger),
          ),
          performanceMonitorServiceProvider.overrideWithValue(
            PerformanceMonitorService(),
          ),
          performanceSettingsProvider.overrideWith(
            _DisabledPerformanceSettingsNotifier.new,
          ),
        ],
        child: const LogSettingsScreen(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return AppLocalizations.of(tester.element(find.byType(LogSettingsScreen)))!;
  }

  Future<void> tapAction(WidgetTester tester, String label) async {
    final action = find.text(label);
    await tester.ensureVisible(action);
    await tester.pump();
    await tester.tap(action);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('log viewer hides the read exception marker', (tester) async {
    final l10n = await pumpScreen(tester);

    await tapAction(tester, l10n.viewLogs);

    expect(find.text(l10n.failedToLoadLogs(l10n.unknownError)), findsOneWidget);
    expect(find.textContaining(_marker), findsNothing);
    expect(logger.events, contains(LogEvents.settingsDiagnosticLogsLoadFailed));
  });

  testWidgets('view logs expands a short level-coloured preview', (
    tester,
  ) async {
    logger.content = '[2026-09-28] INFO loaded\n[2026-09-28] WARN retry';
    final l10n = await pumpScreen(tester);

    await tapAction(tester, l10n.viewLogs);

    expect(find.text('INFO'), findsOneWidget);
    expect(find.text('loaded'), findsOneWidget);
    expect(find.text('WARN'), findsOneWidget);
    expect(find.text('retry'), findsOneWidget);
  });

  testWidgets('retention slider saves the selected period', (tester) async {
    await pumpScreen(tester);
    final slider = find.byType(Slider).first;
    await tester.ensureVisible(slider);
    await tester.drag(slider, const Offset(500, 0));
    await tester.pump();

    final container = ProviderScope.containerOf(
      tester.element(find.byType(LogSettingsScreen)),
    );
    expect(
      container.read(logSettingsProvider).retentionPeriod,
      LogRetentionPeriod.forever,
    );
  });

  testWidgets('log export hides the export exception marker', (tester) async {
    final l10n = await pumpScreen(tester);

    await tapAction(tester, l10n.exportLogs);
    await tester.tap(
      find
          .ancestor(
            of: find.text(l10n.exportLogsFullDiagnostic),
            matching: find.byType(InkWell),
          )
          .first,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text(l10n.failedToExportLogs(l10n.unknownError)),
      findsOneWidget,
    );
    expect(find.textContaining(_marker), findsNothing);
    expect(
      logger.events,
      contains(LogEvents.settingsDiagnosticLogsExportFailed),
    );
  });

  testWidgets('log clear hides the destructive-write exception marker', (
    tester,
  ) async {
    final l10n = await pumpScreen(tester);

    await tapAction(tester, l10n.clearLogs);
    await tester.tap(find.widgetWithText(TextButton, l10n.clearLogs));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text(l10n.failedToClearLogs(l10n.unknownError)),
      findsOneWidget,
    );
    expect(find.textContaining(_marker), findsNothing);
    expect(
      logger.events,
      contains(LogEvents.settingsDiagnosticLogsClearFailed),
    );
  });
}
