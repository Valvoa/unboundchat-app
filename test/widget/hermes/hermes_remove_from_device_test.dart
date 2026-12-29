// SPDX-License-Identifier: MIT
// Settings → Agents "Not on the server" and "Remove from this
// device". Text and keys only, so the same file also runs on slice A.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../e2e/migration_removal_test_support.dart' show MigrationRemote;
import 'remove_from_device_test_support.dart';

const _section = ValueKey('hermes-not-on-server');
const _ghostRow = ValueKey('hermes-not-on-server-$removeGhost');
const _ghostRemove = ValueKey('hermes-not-on-server-remove-$removeGhost');
const _alphaActions = ValueKey('hermes-gateway-actions-$removeAlpha');
const _alphaRemove = ValueKey('hermes-remove-from-device-$removeAlpha');

Future<void> _pump(
  WidgetTester tester,
  MigrationRemote remote, {
  DesignGoldenFormFactor formFactor = DesignGoldenFormFactor.mobile,
  Completer<void>? routesHold,
  SharedPreferences? preferences,
  bool applied = true,
  Locale locale = const Locale('en'),
  double textScale = 1,
}) async {
  prepareDesignGoldenViewport(tester, formFactor);
  await pumpDesignGolden(
    tester,
    brightness: Brightness.light,
    formFactor: formFactor,
    overrides: removeFromDeviceOverrides(
      remote,
      routesHold: routesHold,
      preferences: preferences,
    ),
    home: const HermesManagementScreen(),
    tickerModeEnabled: true,
    locale: locale,
    textScale: textScale,
  );
  signInForRemove(removeContainer(tester.element(removeScreen)));
  await tester.pumpAndSettle();
  if (applied) {
    applyRemoveList(removeContainer(tester.element(removeScreen)));
    await tester.pumpAndSettle();
  }
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets('before an applied list the saved ghost is an "Unknown" card and '
      'no section is shown (positive control)', (tester) async {
    await _pump(tester, removeRemote(), applied: false);
    expect(find.byKey(_section), findsNothing);
    expect(
      find.byKey(const ValueKey('hermes-gateway-$removeGhost')),
      findsOneWidget,
    );
  });

  testWidgets('after an applied list the ghost has its own section with one '
      'action; Remove asks once, writes the mark and the row leaves, with no '
      'relay call (red test 3, 4)', (tester) async {
    final remote = removeRemote();
    await _pump(tester, remote);
    expect(
      find.byKey(const ValueKey('hermes-gateway-$removeGhost')),
      findsNothing,
    );
    await revealInSettings(tester, find.byKey(_ghostRemove));
    expect(find.text('NOT ON THE SERVER'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(_ghostRow),
        matching: find.text(removeGhostLabel),
      ),
      findsOneWidget,
    );

    await tester.tap(find.byKey(_ghostRemove));
    await tester.pumpAndSettle();
    expect(
      find.text('Remove $removeGhostLabel from this device?'),
      findsOneWidget,
    );
    expect(
      find.text(
        'Its chats stay on this device. It comes back here when it connects '
        'again.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('hermes-dialog-confirm')));
    await tester.pumpAndSettle();

    expect(find.byKey(_section), findsNothing);
    // No relay revoke: the relay double still has only its own removal.
    expect(remote.revoked, [removeGhost]);
    final stored = await SharedPreferences.getInstance();
    expect(stored.getStringList(removeMarkKey()), hasLength(1));
  });

  testWidgets('cancel keeps the row and writes nothing', (tester) async {
    await _pump(tester, removeRemote());
    await revealInSettings(tester, find.byKey(_ghostRemove));
    await tester.tap(find.byKey(_ghostRemove));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-dialog-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(_ghostRow), findsOneWidget);
    final stored = await SharedPreferences.getInstance();
    expect(stored.getStringList(removeMarkKey()), isNull);
  });

  testWidgets('each row is one accessible node with its agent and state, and '
      'its one action names the agent', (tester) async {
    final semantics = tester.ensureSemantics();
    await _pump(tester, removeRemote());
    await revealInSettings(tester, find.byKey(_ghostRow));
    final row = tester.getSemantics(find.byKey(_ghostRow));
    expect(row.label, contains(removeGhostLabel));
    expect(row.label, contains('Not on the server'));
    final action = find.bySemanticsLabel(
      'Remove from this device. $removeGhostLabel',
    );
    expect(action, findsOneWidget);
    final data = tester.getSemantics(action).getSemanticsData();
    expect(data.hasAction(SemanticsAction.tap), isTrue);
    expect(data.flagsCollection.isButton, isTrue);
    semantics.dispose();
  });

  testWidgets('an Offline Simple card offers Remove from this device in its '
      'menu; a connected one does not (T3, R2)', (tester) async {
    await _pump(tester, removeRemote());
    await tester.tap(find.byKey(_alphaActions));
    await tester.pumpAndSettle();
    expect(find.byKey(_alphaRemove), findsOneWidget);
    expect(find.text('Remove from this device'), findsWidgets);
    await tester.tap(find.byKey(_alphaRemove));
    await tester.pumpAndSettle();
    expect(
      find.text('Remove $removeAlphaLabel from this device?'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('hermes-dialog-cancel')));
    await tester.pumpAndSettle();

    connectRemoveAlpha(removeContainer(tester.element(removeScreen)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_alphaActions));
    await tester.pumpAndSettle();
    expect(find.byKey(_alphaRemove), findsNothing);
  });

  testWidgets('while the E2E state is loading no card offers it; once known '
      'the Unknown card does (T3)', (tester) async {
    final hold = Completer<void>();
    await _pump(tester, removeRemote(), routesHold: hold, applied: false);
    await tester.tap(find.byKey(_alphaActions));
    await tester.pumpAndSettle();
    expect(find.byKey(_alphaRemove), findsNothing);
    await tester.tapAt(Offset.zero);
    await tester.pumpAndSettle();

    hold.complete();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_alphaActions));
    await tester.pumpAndSettle();
    expect(find.byKey(_alphaRemove), findsOneWidget);
  });

  testWidgets('a failed write shows the error notice and the row stays (T10)', (
    tester,
  ) async {
    await _pump(tester, removeRemote(), preferences: RefusingPreferences());
    await revealInSettings(tester, find.byKey(_ghostRemove));
    await tester.tap(find.byKey(_ghostRemove));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-dialog-confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      find.text("Couldn't remove it from this device. Try again."),
      findsOneWidget,
    );
    expect(find.byKey(_ghostRow), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  for (final (locale, scale) in [
    (const Locale('en'), 1.0),
    (const Locale('de'), 1.3),
    (const Locale('ru'), 1.0),
  ]) {
    testWidgets('the action wraps under the status on a phone in '
        '${locale.languageCode} x$scale; on desktop it sits beside the name '
        'when both fit; never an overflow (T13)', (tester) async {
      await _pump(tester, removeRemote(), locale: locale, textScale: scale);
      await revealInSettings(tester, find.byKey(_ghostRemove));
      expect(tester.takeException(), isNull);
      final texts = find.descendant(
        of: find.byKey(_ghostRow),
        matching: find.byType(Text),
      );
      final row = tester.getRect(find.byKey(_ghostRow));
      final phoneButton = tester.getRect(find.byKey(_ghostRemove));
      // The real gateway-suffix name and the action never fit one phone line.
      expect(
        phoneButton.top,
        greaterThanOrEqualTo(tester.getRect(texts.at(1)).bottom - 0.01),
      );
      expect(phoneButton.right, lessThanOrEqualTo(row.right + 0.01));

      await _pump(
        tester,
        removeRemote(),
        formFactor: DesignGoldenFormFactor.desktop,
        locale: locale,
        textScale: scale,
      );
      await revealInSettings(tester, find.byKey(_ghostRemove));
      expect(tester.takeException(), isNull);
      final desktopButton = tester.getRect(find.byKey(_ghostRemove));
      final desktopLabel = tester.getRect(texts.first);
      final beside = desktopButton.left > desktopLabel.right;
      final below =
          desktopButton.top >= tester.getRect(texts.at(1)).bottom - 0.01;
      expect(beside || below, isTrue);
      expect(
        desktopButton.right,
        lessThanOrEqualTo(tester.getRect(find.byKey(_ghostRow)).right + 0.01),
      );
      // English at normal size fits beside the name on a desktop.
      if (locale.languageCode == 'en') expect(beside, isTrue);
    });
  }

  testWidgets('a long name on a narrow phone wraps the action below the status '
      '(T13)', (tester) async {
    tester.view.physicalSize = const Size(320, 800) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: removeFromDeviceOverrides(removeRemote()),
      home: const HermesManagementScreen(),
      tickerModeEnabled: true,
      locale: const Locale('de'),
      textScale: 1.3,
    );
    signInForRemove(removeContainer(tester.element(removeScreen)));
    await tester.pumpAndSettle();
    applyRemoveList(removeContainer(tester.element(removeScreen)));
    await tester.pumpAndSettle();
    await revealInSettings(tester, find.byKey(_ghostRemove));
    expect(tester.takeException(), isNull);
    final texts = find.descendant(
      of: find.byKey(_ghostRow),
      matching: find.byType(Text),
    );
    expect(
      tester.getRect(find.byKey(_ghostRemove)).top,
      greaterThanOrEqualTo(tester.getRect(texts.at(1)).bottom - 0.01),
    );
  });
}
