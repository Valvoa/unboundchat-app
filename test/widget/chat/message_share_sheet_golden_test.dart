// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/message_share_sheet.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

import '../../helpers/open_rail_golden_harness.dart';

void main() {
  for (final brightness in Brightness.values) {
    for (final formFactor in [
      OpenRailFormFactor.phone,
      OpenRailFormFactor.desktop,
    ]) {
      testWidgets('Share ${brightness.name} ${formFactor.name} golden', (
        tester,
      ) async {
        await pumpOpenRailGolden(
          tester,
          home: const _ShareLaunch(),
          brightness: brightness,
          formFactor: formFactor,
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/message_share_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }

  testWidgets('Share right-to-left phone golden', (tester) async {
    await pumpOpenRailGolden(
      tester,
      home: const _ShareLaunch(),
      brightness: Brightness.light,
      textDirection: TextDirection.rtl,
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/message_share_light_phone_rtl.png'),
    );
  });

  for (final (size, scale, locale) in <(Size, double, Locale)>[
    (const Size(892, 412), 1, const Locale('en')),
    (const Size(892, 412), 1.3, const Locale('en')),
    (const Size(640, 360), 1, const Locale('de')),
    (const Size(360, 640), 2, const Locale('ru')),
  ]) {
    testWidgets('Share fits $size at ${scale}x in $locale', (tester) async {
      await pumpOpenRailGolden(
        tester,
        home: _LocalizedShareLaunch(locale),
        brightness: Brightness.light,
        textScale: scale,
      );
      tester.view.physicalSize = size;
      await tester.pump();
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}

class _LocalizedShareLaunch extends StatelessWidget {
  const _LocalizedShareLaunch(this.locale);

  final Locale locale;

  @override
  Widget build(BuildContext context) => Localizations.override(
    context: context,
    locale: locale,
    child: const _ShareLaunch(),
  );
}

class _ShareLaunch extends StatelessWidget {
  const _ShareLaunch();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: TextButton(
        onPressed: () => showAppSheet<MessageShareChoice>(
          context: context,
          builder: (_) => const MessageShareSheet(),
        ),
        child: const Text('Open'),
      ),
    ),
  );
}
