// SPDX-License-Identifier: MIT
import 'dart:ui' show Tristate;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/network/http_client_factory.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/edit_endpoint_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart' show initTestPreferences;
import '../../helpers/test_provider_overrides.dart';

/// Android 14 and newer: double small text, values of 100 and more unchanged.
class _SmallTextScaler extends TextScaler {
  const _SmallTextScaler();

  @override
  double scale(double fontSize) => fontSize < 100 ? fontSize * 2 : fontSize;

  @override
  double get textScaleFactor => 2;
}

/// Holds the connection test's request until [refuse], so the form stays busy.
class _HeldRequest {
  RequestOptions? _options;
  RequestInterceptorHandler? _handler;

  Dio client([BaseOptions? options]) => Dio(options)
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          _options = options;
          _handler = handler;
        },
      ),
    );

  bool get isSent => _handler != null;

  void refuse() => _handler!.reject(
    DioException.connectionError(requestOptions: _options!, reason: 'refused'),
  );
}

/// The form's two action buttons at real phone widths, with the real fonts:
/// a debug build replaces the whole screen when a row overflows.
void main() {
  setUpAll(loadDesignGoldenFonts);

  Future<AppLocalizations> pumpForm(
    WidgetTester tester, {
    required double width,
    Locale locale = const Locale('en'),
    double textScale = 1,
    TextScaler? textScaler,
    bool editing = false,
    HttpClientFactory? httpClientFactory,
  }) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    // Tall enough to build the whole list, so every row is laid out.
    tester.view.physicalSize = Size(width, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpDesignGolden(
      tester,
      home: _withTextScaler(
        textScaler,
        EditEndpointScreen(
          endpoint: editing
              ? SelfHostedEndpoint(
                  id: 'narrow-endpoint',
                  name: 'Local model server',
                  baseUrl: 'http://127.0.0.1:11434/v1',
                  createdAt: DateTime(2026),
                )
              : null,
        ),
      ),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [
        ...overrides,
        if (httpClientFactory != null)
          httpClientFactoryProvider.overrideWithValue(httpClientFactory),
      ],
      locale: locale,
      textScale: textScale,
    );
    return lookupAppLocalizations(locale);
  }

  Finder testButton(String label) => find.byWidgetPredicate(
    (widget) => widget is Interactive && widget.semanticLabel == label,
  );

  RenderParagraph paragraph(WidgetTester tester, Finder button, String label) =>
      tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.descendant(of: button, matching: find.text(label)),
          matching: find.byType(RichText),
        ),
      );

  bool stacked(WidgetTester tester, Finder test) =>
      tester.getRect(test).bottom <= tester.getRect(find.byType(CtaButton)).top;

  testWidgets('add form opens on a 360-point phone without an overflow', (
    tester,
  ) async {
    final l10n = await pumpForm(tester, width: 360);
    expect(tester.takeException(), isNull);
    expect(stacked(tester, testButton(l10n.selfHostedTestConnection)), isTrue);
  });

  for (final locale in AppLocalizations.supportedLocales) {
    for (final editing in [false, true]) {
      testWidgets('$locale ${editing ? 'edit' : 'add'} actions fit narrow '
          'screens at normal and large text', (tester) async {
        for (final width in [320.0, 360.0, 384.0, 412.0, 600.0]) {
          for (final textScale in [1.0, 1.5, 2.0]) {
            final reason = '$locale $width x$textScale editing=$editing';
            final l10n = await pumpForm(
              tester,
              width: width,
              locale: locale,
              textScale: textScale,
              editing: editing,
            );
            expect(tester.takeException(), isNull, reason: reason);

            final saveLabel = editing ? l10n.save : l10n.selfHostedAddEndpoint;
            final test = testButton(l10n.selfHostedTestConnection);
            final save = find.byType(CtaButton);
            final testRect = tester.getRect(test);
            final saveRect = tester.getRect(save);
            final testText = paragraph(
              tester,
              test,
              l10n.selfHostedTestConnection,
            );
            final saveText = paragraph(tester, save, saveLabel);

            // The shared button stops at two lines; only the Greek "add" label
            // needs a third one, at double text.
            final longGreek =
                locale.languageCode == 'el' && !editing && textScale == 2;
            expect(
              saveText.didExceedMaxLines && !longGreek,
              isFalse,
              reason: reason,
            );
            expect(testRect.height, greaterThanOrEqualTo(44), reason: reason);
            expect(saveRect.height, greaterThanOrEqualTo(48), reason: reason);

            if (stacked(tester, test)) {
              expect(testRect.left, AppSpacing.l, reason: reason);
              expect(testRect.right, width - AppSpacing.l, reason: reason);
              expect(saveRect.left, testRect.left, reason: reason);
              expect(saveRect.right, testRect.right, reason: reason);
              expect(saveRect.top - testRect.bottom, AppSpacing.m);
            } else {
              expect(testRect.height, 44 * textScale, reason: reason);
            }
            // The bundled fonts have no Hindi or Thai: tests draw a wide box
            // for every mark and cannot tell how those labels wrap.
            if (!{'hi', 'th'}.contains(locale.languageCode)) {
              expect(
                testText.getMaxIntrinsicHeight(testText.size.width),
                lessThanOrEqualTo(testRect.height - 2),
                reason: reason,
              );
              // Long labels wrap between words, never inside one.
              for (final text in [testText, saveText]) {
                expect(
                  text.size.width + .01,
                  greaterThanOrEqualTo(
                    text.getMinIntrinsicWidth(double.infinity),
                  ),
                  reason: reason,
                );
              }
            }
            await tester.pumpWidget(const SizedBox.shrink());
          }
        }
      });
    }
  }

  testWidgets('a 384-point phone keeps the row', (tester) async {
    for (final (width, expected) in [(381.0, true), (384.0, false)]) {
      final l10n = await pumpForm(tester, width: width);
      expect(tester.takeException(), isNull);
      expect(
        stacked(tester, testButton(l10n.selfHostedTestConnection)),
        expected,
        reason: '$width',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  /// Both labels are complete: no third line, no ellipsis, no broken word.
  void expectWholeLabels(
    WidgetTester tester,
    AppLocalizations l10n,
    String reason,
  ) {
    expect(tester.takeException(), isNull, reason: reason);
    final test = testButton(l10n.selfHostedTestConnection);
    final save = find.byType(CtaButton);
    final testText = paragraph(tester, test, l10n.selfHostedTestConnection);
    final saveText = paragraph(tester, save, l10n.selfHostedAddEndpoint);
    expect(saveText.didExceedMaxLines, isFalse, reason: reason);
    expect(
      testText.getMaxIntrinsicHeight(testText.size.width),
      lessThanOrEqualTo(tester.getRect(test).height - 2),
      reason: reason,
    );
    for (final text in [testText, saveText]) {
      expect(
        text.size.width + .01,
        greaterThanOrEqualTo(text.getMinIntrinsicWidth(double.infinity)),
        reason: reason,
      );
    }
  }

  for (final locale in AppLocalizations.supportedLocales) {
    // No bundled Hindi or Thai font, see above.
    if ({'hi', 'th'}.contains(locale.languageCode)) continue;
    testWidgets('$locale labels stay whole in bold system text', (
      tester,
    ) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(boldText: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      for (final width in [360.0, 384.0, 390.0, 412.0]) {
        final l10n = await pumpForm(tester, width: width, locale: locale);
        expectWholeLabels(tester, l10n, '$locale $width bold');
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  }

  testWidgets('smaller text does not lower the limits', (tester) async {
    final l10n = await pumpForm(
      tester,
      width: 330,
      locale: const Locale('el'),
      textScale: .85,
    );
    expectWholeLabels(tester, l10n, 'el 330 x0.85');
  });

  testWidgets('double text stacks when the system enlarges small text only', (
    tester,
  ) async {
    final l10n = await pumpForm(
      tester,
      width: 412,
      textScaler: const _SmallTextScaler(),
    );
    expect(tester.takeException(), isNull);
    expect(stacked(tester, testButton(l10n.selfHostedTestConnection)), isTrue);
  });

  Future<void> startConnectionTest(
    WidgetTester tester,
    AppLocalizations l10n,
    _HeldRequest request,
  ) async {
    await tester.enterText(find.byType(TextFormField).first, 'Home server');
    await tester.enterText(
      find.descendant(
        of: find.byType(KeyField),
        matching: find.byType(TextField),
      ),
      'http://127.0.0.1:11434/v1',
    );
    await tester.pump();
    await tester.tap(testButton(l10n.selfHostedTestConnection));
    for (var i = 0; i < 20 && !request.isSent; i++) {
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(request.isSent, isTrue);
  }

  Future<void> finishConnectionTest(
    WidgetTester tester,
    AppLocalizations l10n,
    _HeldRequest request,
  ) async {
    final idle = testButton(l10n.selfHostedTestConnection);
    request.refuse();
    for (var i = 0; i < 20 && idle.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(idle, findsOne);
  }

  for (final locale in AppLocalizations.supportedLocales) {
    for (final editing in [false, true]) {
      testWidgets('$locale ${editing ? 'edit' : 'add'} row that fits in one '
          'line keeps its natural sizes', (tester) async {
        for (final width in [384.0, 412.0, 500.0]) {
          final request = _HeldRequest();
          final l10n = await pumpForm(
            tester,
            width: width,
            locale: locale,
            editing: editing,
            httpClientFactory: request.client,
          );
          final save = find.byType(CtaButton);
          double natural(Finder button) => tester
              .renderObject<RenderBox>(button)
              .getMaxIntrinsicWidth(double.infinity);
          const sidePadding = 2 * AppSpacing.l;
          final idle = testButton(l10n.selfHostedTestConnection);
          final saveWidth = natural(save);
          final fits =
              natural(idle) + AppSpacing.s + saveWidth <= width - sidePadding;

          // "Save" as wide as its one-line label, "test" takes the rest.
          void expectNaturalRow(Finder test, String state) {
            final reason = '$locale $width editing=$editing $state';
            final testSize = tester.getSize(test);
            final saveSize = tester.getSize(save);
            expect(saveSize.width, closeTo(saveWidth, .01), reason: reason);
            expect(saveSize.height, 48, reason: reason);
            expect(
              testSize.width,
              closeTo(width - sidePadding - AppSpacing.s - saveWidth, .01),
              reason: reason,
            );
            expect(testSize.height, 44, reason: reason);
          }

          if (fits) {
            expectNaturalRow(idle, 'idle');
            if (!editing) {
              await startConnectionTest(tester, l10n, request);
              expectNaturalRow(testButton(l10n.selfHostedTesting), 'testing');
              await finishConnectionTest(tester, l10n, request);
            }
          }
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        }
      });
    }
  }

  testWidgets('the buttons do not move while the connection is tested', (
    tester,
  ) async {
    // Stacked, a row with wrapped labels, and a row in one line.
    for (final (width, locale) in [
      (360.0, 'en'),
      (384.0, 'de'),
      (384.0, 'en'),
    ]) {
      final request = _HeldRequest();
      final l10n = await pumpForm(
        tester,
        width: width,
        locale: Locale(locale),
        httpClientFactory: request.client,
      );
      final idle = testButton(l10n.selfHostedTestConnection);
      final testRect = tester.getRect(idle);
      final saveRect = tester.getRect(find.byType(CtaButton));

      await startConnectionTest(tester, l10n, request);
      expect(tester.getRect(testButton(l10n.selfHostedTesting)), testRect);
      expect(tester.getRect(find.byType(CtaButton)), saveRect);
      await finishConnectionTest(tester, l10n, request);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('stacked buttons keep their names and roles', (tester) async {
    final semantics = tester.ensureSemantics();
    final l10n = await pumpForm(tester, width: 360);
    for (final label in [
      l10n.selfHostedTestConnection,
      l10n.selfHostedAddEndpoint,
    ]) {
      final node = find.semantics.byPredicate(
        (node) =>
            // The button's name comes first; its visible text repeats it.
            node.label.split('\n').first == label &&
            node.flagsCollection.isButton &&
            node.flagsCollection.isEnabled == Tristate.isTrue,
      );
      expect(node, findsOne, reason: label);
    }
    semantics.dispose();
  });
}

Widget _withTextScaler(TextScaler? textScaler, Widget child) =>
    textScaler == null
    ? child
    : Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: textScaler),
          child: child,
        ),
      );
