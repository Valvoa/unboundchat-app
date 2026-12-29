// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// Mounts [LocalDataBoundary] where `lib/app.dart` does: the
/// `MaterialApp.router` builder replaces the routed child until the partition
/// is ready, so no Navigator sits above the boundary.
final class LocalDataBoundaryRouterHarness {
  LocalDataBoundaryRouterHarness({required this.isError});

  final bool isError;

  /// Stands in for `localDataPartition.isReady` in the app's builder.
  final ready = ValueNotifier<bool>(false);

  /// How often the routed app content was built.
  var routedBuilds = 0;

  late final _router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (context, state) {
          routedBuilds++;
          return const Text('routed-content');
        },
      ),
    ],
  );

  Widget app() => MaterialApp.router(
    routerConfig: _router,
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    builder: (context, child) => ValueListenableBuilder<bool>(
      valueListenable: ready,
      builder: (context, isReady, _) =>
          isReady ? child! : LocalDataBoundary(isError: isError),
    ),
  );

  AppLocalizations l10n(WidgetTester tester) =>
      AppLocalizations.of(tester.element(find.byType(LocalDataBoundary)))!;

  /// Taps the desktop log button and expects the mode dialog.
  ///
  /// Uses fixed pumps because the slow view never stops animating.
  Future<void> openLogExport(WidgetTester tester) async {
    final l10n = this.l10n(tester);
    expect(
      find.ancestor(
        of: find.byType(LocalDataBoundary),
        matching: find.byType(Navigator),
      ),
      findsNothing,
    );
    await tester.tap(find.text(l10n.startupSaveLog));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(l10n.exportLogs), findsOneWidget);
    expect(find.text(l10n.exportLogsFullDiagnostic), findsOneWidget);
    expect(find.text(l10n.exportLogsMetadataOnly), findsOneWidget);
    expect(tester.takeException(), isNull);
    expectRoutedContentUnbuilt();
  }

  /// Taps Cancel and expects only the dialog to close.
  Future<void> cancelLogExport(WidgetTester tester) async {
    await tester.tap(find.text(l10n(tester).cancel));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expectDialogClosed(tester);
  }

  /// The dialog is gone and the boundary still covers the app.
  void expectDialogClosed(WidgetTester tester) {
    expect(tester.takeException(), isNull);
    expect(find.text(l10n(tester).exportLogs), findsNothing);
    expect(find.byType(LocalDataBoundary), findsOneWidget);
    expectRoutedContentUnbuilt();
  }

  void expectRoutedContentUnbuilt() {
    expect(find.text('routed-content'), findsNothing);
    expect(routedBuilds, 0);
  }

  void dispose() {
    _router.dispose();
    ready.dispose();
  }
}
