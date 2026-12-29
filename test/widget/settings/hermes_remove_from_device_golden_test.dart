// SPDX-License-Identifier: MIT
// The "Not on the server" section, the card menu item and the
// "Remove from this device" confirmation, light and dark, phone and desktop.
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../hermes/remove_from_device_test_support.dart';

const _section = ValueKey('hermes-not-on-server');
const _ghostRemove = ValueKey('hermes-not-on-server-remove-$removeGhost');

Future<void> _pump(
  WidgetTester tester, {
  required Brightness brightness,
  required DesignGoldenFormFactor formFactor,
  Locale locale = const Locale('en'),
  double textScale = 1,
}) async {
  prepareDesignGoldenViewport(tester, formFactor);
  await pumpDesignGolden(
    tester,
    brightness: brightness,
    formFactor: formFactor,
    overrides: removeFromDeviceOverrides(removeRemote()),
    home: const HermesManagementScreen(),
    tickerModeEnabled: true,
    locale: locale,
    textScale: textScale,
  );
  signInForRemove(removeContainer(tester.element(removeScreen)));
  await tester.pumpAndSettle();
  applyRemoveList(removeContainer(tester.element(removeScreen)));
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
    FlutterSecureStorage.setMockInitialValues({});
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      final suffix = '${brightness.name}_${formFactor.name}';

      testWidgets('$suffix Not on the server section golden', (tester) async {
        await _pump(tester, brightness: brightness, formFactor: formFactor);
        await revealInSettings(tester, find.byKey(_ghostRemove));
        expect(find.text(removeGhostLabel), findsOneWidget);
        await expectLater(
          find.byKey(_section),
          matchesGoldenFile('goldens/hermes_not_on_server_section_$suffix.png'),
        );
      });

      testWidgets('$suffix card menu with Remove from this device golden', (
        tester,
      ) async {
        await _pump(tester, brightness: brightness, formFactor: formFactor);
        await tester.tap(
          find.byKey(const ValueKey('hermes-gateway-actions-$removeAlpha')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('hermes-remove-from-device-$removeAlpha')),
          findsOneWidget,
        );
        await expectLater(
          find.byType(Overlay).first,
          matchesGoldenFile(
            'goldens/hermes_remove_from_device_menu_$suffix.png',
          ),
        );
      });

      testWidgets('$suffix Remove from this device dialog golden', (
        tester,
      ) async {
        await _pump(tester, brightness: brightness, formFactor: formFactor);
        await revealInSettings(tester, find.byKey(_ghostRemove));
        await tester.tap(find.byKey(_ghostRemove));
        await tester.pumpAndSettle();
        expect(
          find.text('Remove $removeGhostLabel from this device?'),
          findsOneWidget,
        );
        await expectLater(
          find.byType(Overlay).first,
          matchesGoldenFile(
            'goldens/hermes_remove_from_device_dialog_$suffix.png',
          ),
        );
      });
    }
  }

  testWidgets('German large-text phone section golden: the action wraps '
      'under the status (T13)', (tester) async {
    await _pump(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      locale: const Locale('de'),
      textScale: 1.3,
    );
    await revealInSettings(tester, find.byKey(_ghostRemove));
    expect(tester.takeException(), isNull);
    expect(find.text('Von diesem Gerät entfernen'), findsOneWidget);
    await expectLater(
      find.byKey(_section),
      matchesGoldenFile(
        'goldens/hermes_not_on_server_section_de_light_mobile.png',
      ),
    );
  });
}
