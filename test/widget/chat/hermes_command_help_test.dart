// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_command_help_sheet.dart';
import 'package:unboundchat/features/hermes/hermes_command_catalog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';

Widget _app({
  Object? identity,
  Object? scope,
  Future<void> Function(String)? send,
}) => createTestApp(
  overrides: const [],
  child: Scaffold(
    body: HermesChatInput(
      accountIdentity: identity,
      sendScope: scope,
      onSend: send ?? (_) async {},
    ),
  ),
);

Future<void> _openHelp(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('hermes-command-help-button')));
  await tester.pumpAndSettle();
}

/// The sheet scrolls, so a row below the fold has to be brought into view.
Future<void> _insert(WidgetTester tester, String name) async {
  final button = find.byKey(ValueKey('hermes-insert-$name'));
  await tester.ensureVisible(button);
  await tester.pump();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

void main() {
  test('every translated control help retains one menu mark', () async {
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = await AppLocalizations.delegate.load(locale);
      expect(
        l10n.hermesControlHelp.split('⋯'),
        hasLength(2),
        reason: '$locale',
      );
    }
  });

  testWidgets(
    'control help keeps its full sentence accessible beside a real menu mark',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_app());
      await _openHelp(tester);
      final l10n = await AppLocalizations.delegate.load(const Locale('en'));
      expect(find.bySemanticsLabel(l10n.hermesControlHelp), findsOneWidget);
      expect(find.byIcon(AppIcons.moreVert), findsOneWidget);
      semantics.dispose();
    },
  );

  testWidgets('reduced motion shows every command row at once', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: HermesCommandHelpSheet(
              onInsert: (_) => HermesCommandInsertionResult.stale,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final first = find.byKey(
      ValueKey('hermes-insert-${hermesCommandCatalog.first.name}'),
    );
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(of: first, matching: find.byType(AnimatedOpacity))
                .first,
          )
          .opacity,
      1,
    );
  });

  testWidgets('command rows enter in order and settle', (tester) async {
    await tester.pumpWidget(_app());
    await tester.tap(find.byKey(const ValueKey('hermes-command-help-button')));
    await tester.pump();
    final first = find.byKey(
      ValueKey('hermes-insert-${hermesCommandCatalog.first.name}'),
    );
    final second = find.byKey(
      ValueKey('hermes-insert-${hermesCommandCatalog[1].name}'),
    );
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(of: first, matching: find.byType(AnimatedOpacity))
                .first,
          )
          .opacity,
      0,
    );
    await tester.pump(const Duration(milliseconds: 30));
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(of: first, matching: find.byType(AnimatedOpacity))
                .first,
          )
          .opacity,
      1,
    );
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(of: second, matching: find.byType(AnimatedOpacity))
                .first,
          )
          .opacity,
      0,
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(of: second, matching: find.byType(AnimatedOpacity))
                .first,
          )
          .opacity,
      1,
    );
  });

  testWidgets('help lists the whole catalog in order with descriptions', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await _openHelp(tester);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    var previousBottom = double.negativeInfinity;
    for (final command in hermesCommandCatalog) {
      final button = find.byKey(
        ValueKey('hermes-insert-${command.name}'),
        skipOffstage: false,
      );
      expect(
        button,
        findsOneWidget,
        reason: '/${command.name} is missing from the sheet',
      );
      final top = tester.getTopLeft(button).dy;
      expect(
        top,
        greaterThan(previousBottom),
        reason: '/${command.name} is out of catalog order',
      );
      previousBottom = top;
      expect(
        find.text(command.descriptionOf(l10n), skipOffstage: false),
        findsOneWidget,
        reason: '/${command.name} has no visible description',
      );
    }

    expect(find.text('/stop', skipOffstage: false), findsOneWidget);
    expect(find.text('/model', skipOffstage: false), findsOneWidget);
    expect(find.textContaining('scheduled work'), findsOneWidget);
    expect(
      find.textContaining('updated relay', skipOffstage: false),
      findsOneWidget,
    );

    // The sheet lists every relay-usable command, so the last row is far
    // below the fold: it has to be reachable by scrolling, not just built.
    expect(hermesCommandCatalog, hasLength(49));
    expect(
      find.byKey(const ValueKey('hermes-insert-sethome'), skipOffstage: false),
      findsNothing,
    );
    expect(
      find.text(l10n.hermesCommandSethomeDescription, skipOffstage: false),
      findsNothing,
    );
    final last = find.byKey(
      ValueKey('hermes-insert-${hermesCommandCatalog.last.name}'),
      skipOffstage: false,
    );
    await tester.ensureVisible(last);
    await tester.pumpAndSettle();
    expect(last.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('steer prepends the complete draft and shifts selection', (
    tester,
  ) async {
    var sends = 0;
    await tester.pumpWidget(_app(send: (_) async => sends++));
    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'alpha beta',
    );
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('hermes-text-field')),
    );
    field.controller!.selection = const TextSelection(
      baseOffset: 1,
      extentOffset: 6,
    );
    await _openHelp(tester);

    await _insert(tester, 'steer');

    expect(field.controller!.text, '/steer alpha beta');
    expect(
      field.controller!.selection,
      const TextSelection(baseOffset: 8, extentOffset: 13),
    );
    expect(field.focusNode!.hasFocus, isTrue);
    expect(sends, 0);
  });

  testWidgets('argument-free command preserves whitespace draft and explains', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      '   ',
    );
    await _openHelp(tester);
    await _insert(tester, 'stop');

    expect(
      find.byKey(const ValueKey('hermes-command-draft-blocked')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .controller!
          .text,
      '   ',
    );
  });

  testWidgets('retry inserts into an empty composer without transport', (
    tester,
  ) async {
    var sends = 0;
    await tester.pumpWidget(_app(send: (_) async => sends++));
    await _openHelp(tester);
    await _insert(tester, 'retry');

    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('hermes-text-field')),
    );
    expect(field.controller!.text, '/retry');
    expect(field.focusNode!.hasFocus, isTrue);
    expect(sends, 0);
  });

  testWidgets('queue preserves exact draft selection and composing range', (
    tester,
  ) async {
    var sends = 0;
    await tester.pumpWidget(_app(send: (_) async => sends++));
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('hermes-text-field')),
    );
    field.controller!.value = const TextEditingValue(
      text: 'alpha beta',
      selection: TextSelection(baseOffset: 2, extentOffset: 7),
      composing: TextRange(start: 1, end: 6),
    );
    await _openHelp(tester);
    await _insert(tester, 'queue');

    expect(field.controller!.text, '/queue alpha beta');
    expect(
      field.controller!.selection,
      const TextSelection(baseOffset: 9, extentOffset: 14),
    );
    expect(
      field.controller!.value.composing,
      const TextRange(start: 8, end: 13),
    );
    expect(field.focusNode!.hasFocus, isTrue);
    expect(sends, 0);
  });

  testWidgets('stop inserts into an empty composer without transport', (
    tester,
  ) async {
    var sends = 0;
    await tester.pumpWidget(_app(send: (_) async => sends++));
    await _openHelp(tester);
    await _insert(tester, 'stop');

    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('hermes-text-field')),
    );
    expect(field.controller!.text, '/stop');
    expect(field.focusNode!.hasFocus, isTrue);
    expect(sends, 0);
  });

  testWidgets('a newly catalogued command inserts like the originals', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await _openHelp(tester);
    await _insert(tester, 'model');

    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .controller!
          .text,
      '/model ',
    );
  });

  testWidgets('a stale insertion leaves the sheet open and inserts nothing', (
    tester,
  ) async {
    final firstIdentity = Object();
    final secondIdentity = Object();
    await tester.pumpWidget(_app(identity: firstIdentity, scope: Object()));
    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'old draft',
    );
    await _openHelp(tester);

    await tester.pumpWidget(_app(identity: secondIdentity, scope: Object()));
    await tester.pump();
    await _insert(tester, 'queue');

    expect(
      tester
          .widget<TextField>(
            find.byKey(
              const ValueKey('hermes-text-field'),
              skipOffstage: false,
            ),
          )
          .controller!
          .text,
      isEmpty,
    );
    expect(
      find.byType(HermesCommandHelpSheet),
      findsOneWidget,
      reason: 'a stale result inserted nothing, so the sheet must stay open',
    );
  });
}
