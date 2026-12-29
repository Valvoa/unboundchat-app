// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/locale_provider.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/error_boundary.dart';

const _registerWidgetTest = testWidgets;
void _silent(String? _, {int? wrapWidth}) {}

void main() {
  late void Function(FlutterErrorDetails)? originalErrorHandler;
  late ErrorWidgetBuilder originalErrorWidgetBuilder;
  late (DebugPrintCallback, FlutterExceptionHandler) printers;

  // The binding resets debugPrint before the callback and checks it afterwards.
  void testWidgets(String name, WidgetTesterCallback body) {
    _registerWidgetTest(name, (tester) {
      originalErrorHandler = FlutterError.onError;
      debugPrint = _silent;
      return body(tester).whenComplete(() {
        FlutterError.onError = originalErrorHandler;
        debugPrint = tester.binding.debugPrintOverride;
      });
    });
  }

  setUp(() {
    originalErrorWidgetBuilder = ErrorWidget.builder;
    printers = (debugPrint, FlutterError.presentError);
    debugPrint = _silent;
    FlutterError.presentError = (_) {};
  });

  tearDown(() {
    ErrorWidget.builder = originalErrorWidgetBuilder;
    debugPrint = printers.$1;
    FlutterError.presentError = printers.$2;
  });

  testWidgets(
    'descendant build failure shows fallback and forwards exactly once',
    (tester) async {
      final file = File('unused');
      final logger = AppLogger.forTesting(logFile: file, initialized: false);
      final rows = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, row) async {
          if (row['p_event'] == 'ui.framework_error.failed') rows.add(row);
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      addTearDown(() => AppLogger.instanceForTesting = null);
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        await analytics.setEnabled(true);
        await analytics.initialize();
      });
      AppLogger.instanceForTesting = logger;
      logger.installRemoteSink(analytics);
      final records = <String>[];
      logger.installSessionSink(records.add);
      final forwarded = <FlutterErrorDetails>[];
      final caught = <Object>[];
      FlutterError.onError = (details) {
        forwarded.add(details);
      };

      await tester.pumpWidget(
        MaterialApp(
          home: ErrorBoundary(
            onError: (error, _) => caught.add(error),
            child: const _ThrowingWidget(),
          ),
        ),
      );
      await tester.pump();
      FlutterError.onError = originalErrorHandler;

      expect(find.text('Something went wrong'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      expect(caught, hasLength(1));
      expect(caught.single, isA<StateError>());
      expect(forwarded, hasLength(1));
      expect(forwarded.single.exception, same(caught.single));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(analytics.flushForTesting);
      analytics.dispose();
      expect(rows.length, 1);
      expect(rows.single['p_fields']['source'] == 'error_boundary', isTrue);
      final record = records.singleWhere(
        (line) => line.contains('] event=ui.framework_error.failed '),
      );
      expect(
        RegExp(
          r'^[^\n]+\] event=ui\.framework_error\.failed errorCode=unknown_general detail=[0-9a-f]{32}$',
        ).hasMatch(record),
        isTrue,
      );
    },
  );

  testWidgets('retry rebuilds after the descendant stops throwing', (
    tester,
  ) async {
    var shouldThrow = true;
    FlutterError.onError = (_) {};

    await tester.pumpWidget(
      MaterialApp(
        home: ErrorBoundary(child: _ToggleThrowingWidget(() => shouldThrow)),
      ),
    );
    await tester.pump();
    FlutterError.onError = originalErrorHandler;
    expect(find.text('Something went wrong'), findsOneWidget);

    shouldThrow = false;
    await tester.tap(find.text('Retry'));
    await tester.pump();

    expect(find.text('healthy child'), findsOneWidget);
    expect(find.text('Something went wrong'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('root boundary renders fallback and retries above MaterialApp', (
    tester,
  ) async {
    var shouldThrow = true;
    final forwarded = <FlutterErrorDetails>[];
    FlutterError.onError = forwarded.add;
    await tester.pumpWidget(
      ErrorBoundary(
        child: MaterialApp(home: _ToggleThrowingWidget(() => shouldThrow)),
      ),
    );
    await tester.pump();
    FlutterError.onError = originalErrorHandler;

    expect(forwarded, hasLength(1));
    expect(find.text('Something went wrong'), findsOneWidget);
    expect(tester.takeException(), isNull);
    shouldThrow = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('healthy child'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('root fallback uses the selected app locale', (tester) async {
    var shouldThrow = true;
    final forwarded = <FlutterErrorDetails>[];
    FlutterError.onError = forwarded.add;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [localeProvider.overrideWith(_GermanLocaleNotifier.new)],
        child: ErrorBoundary(
          child: MaterialApp(home: _ToggleThrowingWidget(() => shouldThrow)),
        ),
      ),
    );
    await tester.pump();
    FlutterError.onError = originalErrorHandler;

    expect(forwarded, hasLength(1));
    expect(find.text('Etwas ist schiefgelaufen'), findsOneWidget);
    expect(find.text('Erneut versuchen'), findsOneWidget);
    shouldThrow = false;
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('healthy child renders without fallback or handler calls', (
    tester,
  ) async {
    final forwarded = <FlutterErrorDetails>[];
    final caught = <Object>[];
    FlutterError.onError = (details) {
      forwarded.add(details);
    };

    await tester.pumpWidget(
      MaterialApp(
        home: ErrorBoundary(
          onError: (error, _) => caught.add(error),
          child: const Text('healthy child'),
        ),
      ),
    );
    FlutterError.onError = originalErrorHandler;

    expect(find.text('healthy child'), findsOneWidget);
    expect(find.text('Something went wrong'), findsNothing);
    expect(caught, isEmpty);
    expect(forwarded, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final phase in _RenderFailurePhase.values) {
    testWidgets('descendant ${phase.name} failure shows fallback once', (
      tester,
    ) async {
      final forwarded = <FlutterErrorDetails>[];
      final caught = <Object>[];
      FlutterError.onError = forwarded.add;

      await tester.pumpWidget(
        MaterialApp(
          home: ErrorBoundary(
            onError: (error, _) => caught.add(error),
            child: _ThrowingRenderWidget(phase),
          ),
        ),
      );
      await tester.pump();
      FlutterError.onError = originalErrorHandler;

      expect(find.text('Something went wrong'), findsOneWidget);
      expect(caught, hasLength(1));
      expect(forwarded, hasLength(1));
      expect(forwarded.single.exception, same(caught.single));

      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}

class _GermanLocaleNotifier extends LocaleNotifier {
  @override
  Locale? build() => const Locale('de');
}

class _ThrowingWidget extends StatelessWidget {
  const _ThrowingWidget();

  @override
  Widget build(BuildContext context) {
    Error.throwWithStackTrace(
      StateError('descendant build failed'),
      StackTrace.fromString(
        '#0      build (package:unboundchat/worker.dart:42:3)',
      ),
    );
  }
}

class _ToggleThrowingWidget extends StatelessWidget {
  const _ToggleThrowingWidget(this.shouldThrow);

  final bool Function() shouldThrow;

  @override
  Widget build(BuildContext context) {
    if (shouldThrow()) throw StateError('descendant build failed');
    return const Text('healthy child');
  }
}

enum _RenderFailurePhase { layout, paint }

class _ThrowingRenderWidget extends LeafRenderObjectWidget {
  const _ThrowingRenderWidget(this.phase);

  final _RenderFailurePhase phase;

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _ThrowingRenderBox(phase);
  }
}

class _ThrowingRenderBox extends RenderBox {
  _ThrowingRenderBox(this.phase);

  final _RenderFailurePhase phase;

  @override
  void performLayout() {
    size = constraints.constrain(const Size(20, 20));
    if (phase == _RenderFailurePhase.layout) {
      throw StateError('descendant layout failed');
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (phase == _RenderFailurePhase.paint) {
      throw StateError('descendant paint failed');
    }
  }
}
