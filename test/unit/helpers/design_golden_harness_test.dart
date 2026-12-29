// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/open_rail_golden_harness.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'golden font registration is shared by overlapping and later cases',
    () async {
      final messenger = binding.defaultBinaryMessenger;
      final loads = <String, int>{};
      messenger.setMockMessageHandler('flutter/assets', (message) {
        final asset = utf8.decode(
          message!.buffer.asUint8List(
            message.offsetInBytes,
            message.lengthInBytes,
          ),
        );
        loads.update(asset, (count) => count + 1, ifAbsent: () => 1);
        return messenger.delegate.send('flutter/assets', message);
      });
      addTearDown(
        () => messenger.setMockMessageHandler('flutter/assets', null),
      );

      await Future.wait([loadDesignGoldenFonts(), loadDesignGoldenFonts()]);
      expect(loads, isNotEmpty);
      expect(loads.values, everyElement(1));
      final firstLoads = Map<String, int>.of(loads);

      await loadDesignGoldenFonts();
      expect(
        loads,
        firstLoads,
        reason: 'The engine retains registered fonts for the isolate lifetime.',
      );
    },
  );

  testWidgets(
    'loaded fonts can be reused inside a widget test zone',
    (tester) async {
      await pumpOpenRailGolden(
        tester,
        brightness: Brightness.light,
        home: const SizedBox.shrink(),
      );
      expect(find.byType(MaterialApp), findsOneWidget);
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );
}
