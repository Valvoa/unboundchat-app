// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_display.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  testWidgets('A2 waiting shows SAS and mismatch but requires B confirmation', (
    tester,
  ) async {
    var approved = 0, rejected = 0;
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: AddCodeScreen(
        screen: AddCodeFrame.a2Waiting,
        sas: '4f2a91c37de0',
        onPrimary: () => approved++,
        onMismatch: () => rejected++,
      ),
    );
    expect(find.text('4F2A-91C3-7DE0'), findsOneWidget);
    expect(
      find.text('Waiting for the other device to confirm…'),
      findsOneWidget,
    );
    expect(
      find.widgetWithText(CtaButton, 'They match — add device'),
      findsNothing,
    );
    await tester.tap(find.text("They don't match"));
    expect(rejected, 1);
    expect(approved, 0);
  });
  testWidgets('A and B render the identical uppercase grouped SAS', (
    tester,
  ) async {
    final vectors = protocolMap(
      jsonDecode(
        File('protocol/vectors/trusted-add-code-v1.json').readAsStringSync(),
      ),
    );
    final protocolSas = (await TrustedAddCode.pairValues(
      protocolMap(vectors['transcript']),
      vectors['offer']['body']['invitation']['body']['qr']['secret'],
    ))['sas']!;
    for (final frame in [AddCodeFrame.a2, AddCodeFrame.b3]) {
      await pumpDesignGolden(
        tester,
        brightness: Brightness.dark,
        formFactor: DesignGoldenFormFactor.mobile,
        home: AddCodeScreen(
          screen: frame,
          sas: protocolSas,
          onPrimary: () {},
          onMismatch: () {},
        ),
      );
      expect(find.text(formatAddCodeSas(protocolSas)), findsOneWidget);
    }
  });
  testWidgets('verified B confirmation removes the note and enables A', (
    tester,
  ) async {
    var approvals = 0;
    for (final frame in [AddCodeFrame.a2Waiting, AddCodeFrame.a2]) {
      await pumpDesignGolden(
        tester,
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        home: AddCodeScreen(
          screen: frame,
          sas: '4f2a91c37de0',
          onPrimary: () => approvals++,
          onMismatch: () {},
        ),
      );
      final action = find.widgetWithText(CtaButton, 'They match — add device');
      expect(action, frame == AddCodeFrame.a2 ? findsOneWidget : findsNothing);
      if (frame == AddCodeFrame.a2) {
        expect(tester.widget<CtaButton>(action).onPressed, isNotNull);
      }
      expect(
        find.text('Waiting for the other device to confirm…'),
        frame == AddCodeFrame.a2 ? findsNothing : findsOneWidget,
      );
    }
    await tester.tap(find.text('They match — add device'));
    expect(approvals, 1);
  });
  testWidgets('B readiness follows a painted immutable comparison once', (
    tester,
  ) async {
    var painted = 0;
    Future<void> compare(String generation) => pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: AddCodeScreen(
        key: ValueKey(generation),
        screen: AddCodeFrame.b3,
        sas: '4f2a91c37de0',
        onPresented: () => painted++,
      ),
    );
    await compare('first');
    expect(painted, 1);
    await compare('first');
    expect(painted, 1);
    await compare('second');
    expect(painted, 2);
  });
  testWidgets('unsupported connector uses B4 frame and exact approved text', (
    tester,
  ) async {
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      locale: const Locale('ru'),
      home: AddCodeScreen(screen: AddCodeFrame.b4Upgrade, onNewCode: () {}),
    );
    expect(
      find.text(
        'Сначала нужно обновить коннектор этого агента. '
        'После обновления попросите новый код.',
      ),
      findsOneWidget,
    );
    expect(find.text('Ввести новый код'), findsOneWidget);
  });
  testWidgets('code field disables learning, correction and suggestions', (
    tester,
  ) async {
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: const AddCodeScreen(screen: AddCodeFrame.b1Empty),
    );
    final field = tester.widget<TextFormField>(find.byType(TextFormField));
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    expect(editable.autocorrect, isFalse);
    expect(editable.enableSuggestions, isFalse);
    expect(editable.enableIMEPersonalizedLearning, isFalse);
    expect(field, isNotNull);
  });
  testWidgets('B0 preserves separate server and other-device actions', (
    tester,
  ) async {
    var server = 0, code = 0;
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: AddCodeScreen(
        screen: AddCodeFrame.b0,
        onServer: () => server++,
        onPrimary: () => code++,
      ),
    );
    await tester.tap(find.text('Connect an agent you use on another device'));
    expect(code, 1);
    expect(server, 0);
    await tester.tap(find.text('Set up a new server'));
    expect(code, 1);
    expect(server, 1);
  });
}
